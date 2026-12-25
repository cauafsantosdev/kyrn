#!/usr/bin/env bash
# A5: Metrics API content, freshness and certificate verification.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"
open_instance

api_trust() {
  kc get apiservice v1beta1.metrics.k8s.io -o json | jq -er '
    if any(.status.conditions[]; .type=="Available" and .status=="True") and (.spec.insecureSkipTLSVerify|not) and (.spec.caBundle|length>0)
    then "Available, caBundle set" else error("untrusted or unavailable") end'
}
no_insecure() {
  local a; a=$(kc -n kube-system get deployment metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}')
  [[ $a != *insecure* && $a == *--kubelet-certificate-authority=* ]] && echo "kubelet CA configured, no insecure flag"
}
fresh_nodes() {
  kc get --raw /apis/metrics.k8s.io/v1beta1/nodes | jq -er --arg want "$(expected_nodes | sort | paste -sd,)" '
    (now) as $now | [.items[]|{n:.metadata.name,cpu:.usage.cpu,mem:.usage.memory,age:($now-(.timestamp|fromdate))}] as $m
    | if ($m|map(.n)|sort|join(","))==$want and all($m[]; (.cpu|test("^[1-9][0-9]*[num]?$")) and (.mem|test("^[1-9][0-9]*Ki$")) and .age<120)
      then ($m|map("\(.n) \(.cpu) \(.mem)")|join("; ")) else error($m|tostring) end'
}
pod_metrics() {
  kc get --raw "/apis/metrics.k8s.io/v1beta1/namespaces/$TNS/pods/load" |
    jq -er 'if (.containers[0].usage.cpu|test("^[1-9]")) and (.containers[0].usage.memory|test("^[1-9]")) then "\(.containers[0].usage)" else error("empty usage") end'
}
kubelet_tls() {  # <ca-file> <expected outcome>
  local n ip
  for n in $(expected_nodes); do
    ip=$(docker inspect "$n" | jq -er --arg n "$NETWORK" '.[0].NetworkSettings.Networks[$n].IPAddress')
    equals "$(tls_outcome "$ip:10250" "$1" "$ip")" "$2" || { echo "on $n"; return 1; }
  done | sort | uniq -c | xargs
}

check A5 "aggregated API is verified, not skipped" api_trust
check A5 "metrics-server verifies kubelets" no_insecure
CA=$(mktemp); kc config view --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$CA"
check A5 "kubelet certificates verify against the cluster CA and the node IP" kubelet_tls "$CA" OK
check A5 "control: an unrelated CA is rejected as an unknown issuer" kubelet_tls "$STATE_DIR/metrics-tls/ca.crt" UNTRUSTED
check A5 "control: the same kubelets still answer with the right CA" kubelet_tls "$CA" OK
rm -f "$CA"
check A5 "current CPU and memory for every node" eventually 60 fresh_nodes
test_namespace met
test_pod load "$(expected_workers | head -1)" idle
check A5 "test Pod Ready" pods_ready load
# The load runs detached inside the Pod. A local background job would keep the
# instance lock after this group has ended.
in_pod load sh -c 'timeout 25 sh -c "while :; do :; done" >/dev/null 2>&1 &'
check A5 "current CPU and memory for a test Pod" eventually 90 pod_metrics
