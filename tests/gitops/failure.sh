#!/usr/bin/env bash
# C8: admission control that fails. While Kyverno hangs or restarts, new Pods of the
# workload are refused, running ones keep serving and other namespaces are not
# affected. Scaled to zero, Kyverno removes its own webhooks and nothing is checked:
# Argo CD has to bring it back, and the open time is measured.
# Interrupts deployments on purpose and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts admission control; use: make resilience INSTANCE=$INSTANCE"
FROZEN=()
thaw() { ((${#FROZEN[@]} == 0)) || docker exec "${FROZEN[0]}" kill -CONT "${FROZEN[1]}" 2>/dev/null || true; FROZEN=(); }
trap 'rc=$?; thaw; exit "$rc"' EXIT
DEPLOYMENT=kyverno-admission-controller
attempt() {  # <namespace> [image]
  KC_TIMEOUT=60s kc -n "$1" create --dry-run=server -o name -f - <<Y
{apiVersion: v1, kind: Pod, metadata: {name: "failure-$RUN"}, spec: {securityContext: {runAsNonRoot: true, runAsUser: 65532, seccompProfile: {type: RuntimeDefault}},
 containers: [{name: c, image: "${2:-$IMAGE_PUBLISHED}", securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}}]}}
Y
}
no_answer() { refuses "failed calling webhook" attempt kyrn-app "$@"; }
unsigned_denied() { refuses "no signatures found" attempt kyrn-app "$IMAGE_UNSIGNED"; }
kyverno_pod() { kc -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o json | jq -er '[.items[]|select(.metadata.deletionTimestamp==null)]|if length==1 then .[0].metadata.name else error("not exactly one Pod") end'; }

# Try without a pause until Kyverno judges again. One acceptance is a failure, and at
# least one attempt must have met the outage.
closed_until_ready() {
  local out missed=0 end=$((SECONDS + 180))
  while ((SECONDS < end)); do
    if out=$(attempt kyrn-app "$IMAGE_UNSIGNED" 2>&1); then echo "accepted after $missed refusals"; return 1; fi
    case $out in
      *"failed calling webhook"*) missed=$((missed + 1)) ;;
      *"no signatures found"*) ((missed == 0)) || { echo "$missed attempts refused without a verdict, then denied"; return 0; } ;;
      *) echo "unexpected answer: $out"; return "$INCONCLUSIVE" ;;
    esac
  done
  echo "Kyverno did not answer again, or the outage was not seen ($missed)"; return "$INCONCLUSIVE"
}

check C8 "control: a signed Pod is accepted" attempt kyrn-app
check C8 "control: an unsigned Pod is denied" unsigned_denied
START=$(images)

pod=$(kyverno_pod)
read -r -a FROZEN < <(pod_process kyverno "$pod")
docker exec "${FROZEN[0]}" kill -STOP "${FROZEN[1]}"
check C8 "while Kyverno hangs, a signed Pod is refused" no_answer
check C8 "another namespace still accepts Pods" attempt default
check C8 "the running workload keeps serving" works
check C8 "and is unchanged" equals "$(images)" "$START"
thaw
check C8 "the signed Pod is accepted again" eventually 120 attempt kyrn-app

pod=$(kyverno_pod)
kc -n kyverno delete pod "$pod" --grace-period=0 --force >/dev/null 2>&1
check C8 "no unsigned Pod is accepted at any moment of a restart" closed_until_ready
check C8 "after the restart the signed Pod is accepted" eventually 120 attempt kyrn-app

opened() { attempt kyrn-app "$IMAGE_UNSIGNED"; }
kc -n kyverno scale deployment "$DEPLOYMENT" --replicas=0 >/dev/null
check C8 "known limit: scaled to zero, Kyverno checks nothing" eventually 60 opened
began=$(mono_ms)
check C8 "Argo CD brings it back and unsigned Pods are denied again" eventually 300 unsigned_denied
measured C8 "$began" "without a check after scaling to zero"
check C8 "the workload is unchanged" equals "$(images)" "$START"
check C8 "every Application is synchronized and healthy" eventually 180 applications_ready
