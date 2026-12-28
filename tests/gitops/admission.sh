#!/usr/bin/env bash
# C5: signatures, digests and privileges at the API server. Every denial must state
# its reason; a registry or Sigstore that does not answer gives no verdict.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
test_namespace admission   # nothing is verified there: it shows what else could refuse a Pod
trap 'rc=$?; kc delete namespace "$TNS" --wait=false >/dev/null 2>&1; for ns in kyrn-app envoy-gateway-system; do kc -n $ns delete pod -l "kyrn.local/test=$RUN" --wait=false >/dev/null 2>&1; done; exit "$rc"' EXIT

pod() {  # <name> <image> [jq program]
  jq -cn --arg n "admission-$RUN-$1" --arg i "$2" --arg run "$RUN" '{apiVersion:"v1",kind:"Pod",metadata:{name:$n,labels:{"kyrn.local/test":$run}},
    spec:{automountServiceAccountToken:false,restartPolicy:"Never",terminationGracePeriodSeconds:0,securityContext:{runAsNonRoot:true,runAsUser:65532,seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"c",image:$i,securityContext:{allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,capabilities:{drop:["ALL"]}}}]}}' | jq -c "${3:-.}"
}
# No dry run: an accepted Pod really exists and is removed at the end.
accepted() { local out; out=$(kc -n "$1" create -f - <<<"$2" 2>&1) || { echo "$out"; ! cannot_judge "$out" || return "$INCONCLUSIVE"; return 1; }; echo "$out"; }
denied() {  # <namespace> <layer> <reason> <Pod JSON>
  local out layer=unknown
  if out=$(KC_TIMEOUT=60s kc -n "$1" create -f - <<<"$4" 2>&1); then echo "accepted: $out"; return 1; fi
  ! cannot_judge "$out" || { echo "no verdict: $out"; return "$INCONCLUSIVE"; }
  [[ $out != *'violates PodSecurity'* ]] || layer="Pod Security"
  [[ $out != *'admission webhook'*kyverno* ]] || layer=Kyverno
  [[ $layer == "$2" && $out == *"$3"* ]] || { echo "$layer: $out"; return 1; }
  # Refused at the API server: no Pod exists that could later fail to pull or start.
  absent -n "$1" pod "$(jq -r .metadata.name <<<"$4")" >/dev/null || return 1
  echo "denied by $layer: $3"
}
check C5 "the published image is accepted" accepted kyrn-app "$(pod ours "$IMAGE_PUBLISHED")"
check C5 "EXP-09: an unsigned image is denied" denied kyrn-app Kyverno "no signatures found" "$(pod unsigned "$IMAGE_UNSIGNED")"
check C5 "EXP-10: an image signed by another identity is denied" denied kyrn-app Kyverno "no matching CertificateIdentity found" "$(pod foreign "$IMAGE_SIGNED_BUNDLE")"
check C5 "the published image by tag is denied" denied kyrn-app Kyverno "does not have a digest" "$(pod tag "$ID_IMAGE:src-$BUILD_ID")"
check C5 "an unsigned init container is denied" denied kyrn-app Kyverno "init container is not signed" "$(pod init "$IMAGE_PUBLISHED" ".spec.initContainers=[.spec.containers[0]|.name=\"i\"|.image=\"$IMAGE_UNSIGNED\"]")"

# Images that are only mounted (spec.volumes[].image). The same unsigned image is
# first mounted where nothing is verified. So it can be pulled, the Pod is valid and
# Pod Security allows it: only the signature policy is left to refuse it.
volume() { echo ".spec.volumes=[{name:\"v\",image:{reference:\"$1\"}}]|.spec.containers[0].volumeMounts=[{name:\"v\",mountPath:\"/v\",readOnly:true}]"; }
test_pod mounts "$(expected_workers | head -1)" idle "$(jq -cn --arg i "$IMAGE_UNSIGNED" '{volumes:[{name:"v",image:{reference:$i}}]}')"
mounted() { pods_ready mounts && in_pod mounts ls /data | paste -sd' ' | grep -w whoami; }
check C5 "A10 control: without the policy an unsigned image is pulled and mounted as a volume" mounted
check C5 "A10 control: the published image as a volume is accepted" accepted kyrn-app "$(pod volume-ours "$IMAGE_PUBLISHED" "$(volume "$IMAGE_PUBLISHED")")"
container_created() { kc -n kyrn-app get pod "admission-$RUN-volume-ours" -o json | jq -er '.status.containerStatuses[0].containerID|select(startswith("containerd://"))|.[0:25]'; }
check C5 "A10 control: and its container is created with that volume" eventually 60 container_created
check C5 "A10: an unsigned image as a volume is denied" denied kyrn-app Kyverno "image of a volume is not signed" "$(pod volume-unsigned "$IMAGE_PUBLISHED" "$(volume "$IMAGE_UNSIGNED")")"
check C5 "A10: a volume signed by another identity is denied" denied kyrn-app Kyverno "no matching CertificateIdentity found" "$(pod volume-foreign "$IMAGE_PUBLISHED" "$(volume "$IMAGE_SIGNED_BUNDLE")")"
check C5 "A10: a volume by tag is denied" denied kyrn-app Kyverno "does not have a digest" "$(pod volume-tag "$IMAGE_PUBLISHED" "$(volume "$ID_IMAGE:src-$BUILD_ID")")"
check C5 "A10: an unsigned volume is denied in kyrn-data as well" denied kyrn-data Kyverno "image of a volume is not signed" "$(pod volume-data "$IMAGE_POSTGRES" "$(volume "$IMAGE_UNSIGNED")")"
# A newer Kubernetes may add another place for an image. Then this list changes.
# rbd.image is no container image: it names a block device of Ceph.
image_fields() { kc explain pod.spec --recursive | awk '/^FIELDS:/ {on=1; next} on && NF {match($0, /^ */); d=RLENGTH/2; p[d]=$1; if ($1=="image" || $1=="reference") print p[d-1] "." $1}' | LC_ALL=C sort | paste -sd' '; }
check C5 "A10: the API server knows no other image field of a Pod" yields "containers.image ephemeralContainers.image image.reference initContainers.image rbd.image volumes.image" image_fields
check C5 "A10: a Ceph device is refused by Pod Security" denied kyrn-app "Pod Security" 'restricted volume type "rbd"' "$(pod volume-rbd "$IMAGE_PUBLISHED" '.spec.volumes=[{name:"v",rbd:{monitors:["192.0.2.1"],image:"x"}}]')"

# Kyverno notes its verdict in an annotation between its two webhooks.
forged() { accepted kyrn-app "$(pod probe "$IMAGE_PUBLISHED")" >/dev/null && kc -n kyrn-app get pod "admission-$RUN-probe" -o json | jq -c '.metadata.annotations // {}'; }
NOTES=$(forged)
check C5 "a copied verdict of an accepted Pod does not help" denied kyrn-app Kyverno "no signatures found" \
  "$(pod forged "$IMAGE_UNSIGNED" ".metadata.annotations=${NOTES//$IMAGE_PUBLISHED/$IMAGE_UNSIGNED}")"
running=$(pod_of kyrn-app app.kubernetes.io/name=api)
debug() {  # an ephemeral container in a running Pod
  local out
  if out=$(kc -n kyrn-app patch pod "$running" --subresource=ephemeralcontainers --type=strategic --dry-run=server -p \
    "$(jq -cn --arg i "$1" '{spec:{ephemeralContainers:[{name:"debug",image:$i,securityContext:{allowPrivilegeEscalation:false,runAsNonRoot:true,capabilities:{drop:["ALL"]}}}]}}')" 2>&1); then echo accepted; return 0; fi
  echo "$out"; ! cannot_judge "$out" || return "$INCONCLUSIVE"; return 1
}
check C5 "control: the published image as an ephemeral container is accepted" debug "$IMAGE_PUBLISHED"
check C5 "an unsigned ephemeral container is denied" refuses "ephemeral container is not signed" debug "$IMAGE_UNSIGNED"
container=$(kc -n kyrn-app get pod "$running" -o jsonpath='{.spec.containers[0].name}')
swap() { kc -n kyrn-app set image "pod/$running" "$container=$IMAGE_UNSIGNED" --dry-run=server -o name; }
check C5 "changing a running Pod to an unsigned image is denied" refuses "no signatures found" swap
label_only() { kc -n kyrn-app label pod "$running" kyrn.local/test-label=x --dry-run=server -o name; }
check C5 "control: a label of a running Pod can be changed" label_only

check C5 "control: the pinned Envoy is accepted next to the gateway" accepted envoy-gateway-system "$(pod envoy "$IMAGE_ENVOY")"
check C5 "another image is denied next to the gateway" denied envoy-gateway-system Kyverno "not in the list of approved digests" "$(pod other "$IMAGE_UNSIGNED")"
check C5 "A10 control: the pinned Envoy as a volume is accepted next to the gateway" accepted envoy-gateway-system "$(pod envoy-volume "$IMAGE_ENVOY" "$(volume "$IMAGE_ENVOY")")"
check C5 "A10: another image as a volume is denied next to the gateway" denied envoy-gateway-system Kyverno "not in the list of approved digests" "$(pod other-volume "$IMAGE_ENVOY" "$(volume "$IMAGE_UNSIGNED")")"
check C5 "EXP-11: a privileged Pod with the published image is denied" denied kyrn-app "Pod Security" "violates PodSecurity" "$(pod privileged "$IMAGE_PUBLISHED" '.spec.containers[0].securityContext={privileged:true}')"
