#!/usr/bin/env bash
# C8: admission control that does not answer. New Pods of the workload are refused,
# running ones keep serving, other namespaces are not affected.
# Interrupts deployments on purpose and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts admission control; use: make resilience INSTANCE=$INSTANCE"
trap 'rc=$?; kc -n kyverno delete networkpolicy "kyrn-test-$RUN" --ignore-not-found >/dev/null; exit "$rc"' EXIT
attempt() {  # <namespace>
  KC_TIMEOUT=60s kc -n "$1" create --dry-run=server -o name -f - <<Y
{apiVersion: v1, kind: Pod, metadata: {name: "failure-$RUN"}, spec: {securityContext: {runAsNonRoot: true, runAsUser: 65532, seccompProfile: {type: RuntimeDefault}},
 containers: [{name: c, image: "$IMAGE_PUBLISHED", securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}}]}}
Y
}
check C8 "control: a signed Pod is accepted" attempt kyrn-app
START=$(images)
kc apply -f - >/dev/null <<Y
{apiVersion: networking.k8s.io/v1, kind: NetworkPolicy, metadata: {name: "kyrn-test-$RUN", namespace: kyverno}, spec: {podSelector: {}, policyTypes: [Ingress]}}
Y
cut_off() { refuses "failed calling webhook" attempt kyrn-app; }
check C8 "without an answer from Kyverno the same Pod is refused" eventually 90 cut_off
check C8 "another namespace still accepts Pods" attempt default
check C8 "the running workload keeps serving" works
check C8 "and is unchanged" equals "$(images)" "$START"
kc -n kyverno delete networkpolicy "kyrn-test-$RUN" >/dev/null
check C8 "the Pod is accepted again" eventually 90 attempt kyrn-app
check C8 "every Application is synchronized and healthy" eventually 180 applications_ready
