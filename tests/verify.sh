#!/usr/bin/env bash
# Test an instance and write evidence.
#   verify.sh                 every group that leaves the workload undisturbed
#   verify.sh disruptive      only the groups that interrupt it on purpose
#   verify.sh repeat          repeat the setup and prove that nothing changed; for
#                             disposable instances, it injects and removes drift
#   verify.sh <group>...      selected undisturbing groups
#   verify.sh --plan <mode> <stack>   print the groups of a mode and stop
# Interruption is a mode of this command. No environment variable enables it.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=scripts/images.sh
source "$KYRN_ROOT/scripts/images.sh"
# shellcheck source=tests/evidence.sh
source "$KYRN_ROOT/tests/evidence.sh"

SAFE=(foundation/network foundation/storage foundation/metrics workload/gateway workload/isolation workload/e2e
  gitops/projects gitops/admission gitops/drift)
plan() {  # <mode> <stack>
  local g
  case $1 in
    default)
      for g in "${SAFE[@]}"; do
        [[ $g == workload/* && -z $2 || $g == gitops/* && $2 != gitops ]] || echo "$g"
      done ;;
    disruptive)
      [[ -n $2 ]] || die "the reference workload is not deployed"
      printf '%s\n' "workload/e2e --replace-database" "workload/reliability --interrupt"
      # Under Argo CD a release is a commit, so a local build cannot be deployed.
      if [[ $2 == gitops ]]; then printf '%s\n' "gitops/release --interrupt" "gitops/failure --interrupt" "gitops/recovery --interrupt" "gitops/rekey --interrupt"
      else echo "workload/release --interrupt"; fi ;;
    repeat) echo repeatability ;;
    *) die "unknown mode: $1" ;;
  esac
}
if [[ ${1:-} == --plan ]]; then plan "${2:-default}" "${3:-}"; exit 0; fi

mode=${1:-default}
if [[ $mode != default && $mode != disruptive && $mode != repeat ]]; then
  for g in "$@"; do has_line "$(printf '%s\n' "${SAFE[@]}")" "$g" || die "unknown group: $g"; done
fi
open_instance
case $mode in
  default | disruptive | repeat) (($# <= 1)) || die "mode '$mode' takes no further arguments"; groups=$(plan "$mode" "$STACK") ;;
  *) mode=selected groups=$(printf '%s\n' "$@") ;;
esac
export INSTANCE
evidence_open "$INSTANCE-$mode" "tests/verify.sh $mode: $(paste -sd, <<<"$groups")"
end_on_signals
load_images "$(expected_workers)" "$IMAGE_AGNHOST"
rc=0
if [[ $mode == disruptive ]]; then
  # One at a time. The next one needs a workload that has recovered.
  while read -r -a group <&3; do ((rc != 0)) || run_group "${group[@]}" || rc=1; done 3<<<"$groups"
else
  pids=()
  for g in $groups; do run_group "$g" & pids+=($!); done
  wait_all "${pids[@]}" || rc=1
fi
evidence_close "$rc"
exit "$EVIDENCE_STATUS"
