#!/usr/bin/env bash
# Offline regression. Every runtime call is intercepted, including dispatch.
set -euo pipefail
export W=. INCONCLUSIVE=77
# shellcheck source=tests/gitops/observers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/observers.sh"
mock_id=$(printf '%064d' 1)
is_expected_node() { [[ $1 == worker ]]; }
kc() {
  cat <<JSON
{"metadata":{"name":"admit","namespace":"kyverno","uid":"abc","labels":{"app.kubernetes.io/component":"admission-controller"}},"spec":{"nodeName":"worker"},"status":{"containerStatuses":[{"name":"kyverno","state":{"running":{}},"containerID":"containerd://$mock_id"}]}}
JSON
}
docker() {
  case "$*" in
    "exec worker crictl inspect -o json $mock_id")
      [[ $mode != unavailable ]] || return 1
      cat <<JSON
{"status":{"id":"$mock_id","state":"$state","metadata":{"name":"kyverno"},"labels":{"io.kubernetes.pod.uid":"$mock_uid","io.kubernetes.pod.name":"admit","io.kubernetes.pod.namespace":"kyverno"}},"info":{"pid":$value}}
JSON
      ;;
    "exec worker ctr -n k8s.io tasks ls") echo "$mock_id 42 RUNNING" ;;
    *) echo "$*" ;;
  esac
}
valid="$mock_id"
for sig in STOP KILL CONT; do
  for mode in 0 1 -2 null '"42"' 2.5 4294967296 43 unavailable exited stale changed valid; do
    value=42 state=CONTAINER_RUNNING mock_uid=abc mock_id=$valid
    case $mode in
      exited) state=CONTAINER_EXITED ;;
      stale) mock_uid=def ;;
      changed) mock_id=$(printf '%064d' 2) ;;
      valid|unavailable) ;;
      *) value=$mode ;;
    esac
    rc=0
    out=$(signal_admission "$sig" admit "worker abc $valid 42" 2>/dev/null) || rc=$?
    if [[ $mode == valid ]]; then
      [[ $rc == 0 && $out == "exec worker ctr -n k8s.io tasks kill --signal SIG$sig $valid" ]]
    else
      [[ $rc == 77 && -z $out ]]
    fi
  done
  echo "$sig PASS"
done
