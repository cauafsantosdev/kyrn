#!/usr/bin/env bash
# B2 and A7: lint, schema, rendering and publication checks. Needs no cluster.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
# shellcheck source=bootstrap/foundation.sh
source "$KYRN_ROOT/bootstrap/foundation.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --dev
cd "$KYRN_ROOT"
OUT=$(mktemp -d); trap 'rc=$?; rm -rf "$OUT"; exit "$rc"' EXIT
# shellcheck source=clusters/profiles.sh
source "$KYRN_ROOT/clusters/profiles.sh"
# shellcheck disable=SC2034  # read by the renderers; no instance is involved
STATE_DIR=$OUT STACK=''
instance_defaults
HTTP=charts/http-service BACK=charts/reference-backend
GWAPI=(--api-versions gateway.networking.k8s.io/v1/HTTPRoute)
CI=(-f "$HTTP/ci/second-service.values.yaml")
D=sha256:$(printf '0%.0s' {1..64})

mapfile -t scripts < <(scripts/source-files.sh | grep '\.sh$')
check B2 "shell scripts pass shellcheck" "$KYRN_BIN/shellcheck" -x -S style "${scripts[@]}"
lint() { HELM_CACHE_HOME=$OUT/h HELM_CONFIG_HOME=$OUT/h HELM_DATA_HOME=$OUT/h "$KYRN_BIN/helm" lint --strict --quiet --kube-version "$KUBERNETES_VERSION" "$@"; }
check B2 "http-service chart lints" lint "$HTTP" --set route.enabled=false "${CI[@]}" --set route.enabled=false
check B2 "gateway chart lints" lint platform/gateway --set "envoyImage=example.test/x@$D,nodePort=30080"
check B2 "reference-backend chart lints" lint "$BACK" --set "image=example.test/x@$D,postgresImage=example.test/y@$D"

mkdir "$OUT/m"
ensure_metrics_tls; reference_image
check B2 "foundation renders" render_foundation "$OUT/m"
check B2 "workload renders" render_workload "$OUT/m"
# shellcheck source=bootstrap/platform.sh
source "$KYRN_ROOT/bootstrap/platform.sh"
mkdir -m 700 "$OUT/sealing"; new_sealing_key "$OUT/sealing"
# shellcheck disable=SC2034  # read by render_platform
GIT_REPOSITORY=https://example.test/kyrn.git GIT_REVISION=main
check B2 "GitOps platform renders" render_platform "$OUT/m"
second() { helm_template second "$HTTP" -n second "${CI[@]}" "$@"; }
second "${GWAPI[@]}" > "$OUT/m/95-second.yaml"

second_image() { equals "$(sed -n 's/^  repository: //p' "$HTTP/ci/second-service.values.yaml")@$(sed -n 's/^  digest: //p' "$HTTP/ci/second-service.values.yaml")" "$(image_repo "$IMAGE_AGNHOST")@$(image_digest "$IMAGE_AGNHOST")"; }
check B2 "the second service uses the pinned test image" second_image
# Custom resources have no upstream JSON schema here; the API server validates
# them on every apply. Everything built in is validated strictly.
conform() {
  mkdir -p "$KYRN_CACHE/schemas"
  "$KYRN_BIN/kubeconform" -strict -summary -cache "$KYRN_CACHE/schemas" -kubernetes-version "${KUBERNETES_VERSION#v}" \
    -skip CustomResourceDefinition,Application,AppProject,Gateway,GatewayClass,HTTPRoute,EnvoyProxy,BackendTrafficPolicy \
    -schema-location "https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$KUBE_SCHEMA_COMMIT/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json" "$@"
}
check B2 "rendered manifests match the Kubernetes schemas" conform "$OUT/m"
skipped() { conform -verbose -output json "$OUT/m" | jq -er '[.resources[]|select(.status=="statusSkipped")|.kind]|group_by(.)|map("\(.[0]) \(length)")|join(", ")'; }
check B2 "kinds that only the API server validates" skipped
printf 'apiVersion: v1\nkind: Service\nmetadata: {name: x}\nspec: {ports: [{port: 80}]}\n' > "$OUT/good.yaml"
sed 's/ports:/prots:/' "$OUT/good.yaml" > "$OUT/bad.yaml"
# The tool failing for any other reason, such as a missing schema, is no proof.
detects_typo() {
  local out rc=0
  conform "$OUT/good.yaml" >/dev/null || { echo "the correct manifest was rejected"; return 1; }
  out=$(conform -output json "$OUT/bad.yaml") || rc=$?
  ((rc == 1)) || { echo "status $rc instead of 1"; return 1; }
  jq -er '.resources|select(length==1)|.[0]|select(.status=="statusInvalid" and .kind=="Service")|.msg|select(test("prots"))' <<<"$out" ||
    { echo "not reported as an invalid field: $out"; return 1; }
}
check B2 "control: schema validation names a misspelled field" detects_typo

kinds() { grep -hE '^kind: ' | cut -d' ' -f2 | LC_ALL=C sort -u | paste -sd,; }
only() { equals "$("$@" | kinds)" "$WANT"; }
WANT=Deployment,HTTPRoute,HorizontalPodAutoscaler,NetworkPolicy,Service,ServiceAccount
check B2 "second service from values only; no optional CRD, no optional resource" only second "${GWAPI[@]}"
WANT=Deployment,HTTPRoute,HorizontalPodAutoscaler,NetworkPolicy,Service,ServiceAccount,ServiceMonitor
check B2 "ServiceMonitor appears once its CRD exists" only second "${GWAPI[@]}" --api-versions monitoring.coreos.com/v1/ServiceMonitor
WANT=HTTPRoute,HorizontalPodAutoscaler,NetworkPolicy,Rollout,Service,ServiceAccount
check B2 "Rollout replaces Deployment once its CRD exists" only second "${GWAPI[@]}" --api-versions argoproj.io/v1alpha1/Rollout --set workload.kind=Rollout
no_replicas() { equals "$(second "${GWAPI[@]}" | grep -c '^  replicas:' || true)" 0; }
check B2 "autoscaling leaves replicas unmanaged" no_replicas
untouched() { equals "$(grep -rlE 'agnhost|second\.|kyrn_api|api\.kyrn|postgres' "$HTTP/templates" || true)" ""; }
check B2 "common templates contain nothing workload-specific" untouched

# --- publication surfaces -----------------------------------------------------
PRIVATE='(^|/)(AGENTS(\.override)?\.md|CLAUDE(\.local)?\.md|GEMINI\.md|PROMPT\.md|kubeconfig|\.env)$|(^|/)\.(agents|claude|codex|agent|cache)/|\.(pem|key|log)$'
no_private_files() { local f; f=$(scripts/source-files.sh | grep -E "$PRIVATE" || true); equals "$f" "" && echo "$(scripts/source-files.sh | wc -l) public files"; }
check A7 "source inventory has no private files" no_private_files
no_host_data() {
  local hits
  hits=$(scripts/source-files.sh | tr '\n' '\0' | xargs -0 grep -nIE "/home/[a-z]|BEGIN [A-Z ]*PRIVATE KEY" | grep -v '^tests/static.sh:' || true)
  equals "$hits" ""
}
check A7 "sources contain no home directory path or key material" no_host_data
chart_inventory() {
  local c; for c in "$HTTP" "$BACK"; do
    HELM_CACHE_HOME=$OUT/h HELM_CONFIG_HOME=$OUT/h HELM_DATA_HOME=$OUT/h "$KYRN_BIN/helm" package "$c" -d "$OUT/pkg" >/dev/null
  done
  local bad; bad=$(for p in "$OUT"/pkg/*.tgz; do tar -tzf "$p"; done | grep -vE '^(http-service|reference-backend)/(Chart\.yaml|values\.yaml|values\.schema\.json|templates/[a-z_-]+\.(yaml|tpl)|files/init-roles\.sh|ci/[a-z-]+\.values\.yaml)$' || true)
  equals "$bad" ""
}
check A7 "chart packages contain only expected files" chart_inventory
if [[ -e .git ]]; then
  ignored() { local f; for f in AGENTS.md CLAUDE.md; do [[ ! -e $f ]] || { git check-ignore -q "$f" && [[ -z $(git ls-files -- "$f") ]] || { echo "$f is not protected"; return 1; }; }; done; echo "private instructions ignored and untracked"; }
  check A7 "local instruction files are ignored and untracked" ignored
fi
