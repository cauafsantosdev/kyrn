#!/usr/bin/env bash
# A3: topology, Pod networking, service discovery, DNS and policy enforcement.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"
open_instance

topology() {
  kc get nodes -o json | jq -er --arg cp "$CLUSTER-control-plane" --argjson w "$(expected_workers | wc -l)" '
    [.items[] | {name:.metadata.name, cp:(.metadata.labels|has("node-role.kubernetes.io/control-plane")),
      ready:any(.status.conditions[]; .type=="Ready" and .status=="True"), v:.status.nodeInfo.kubeletVersion}] as $n
    | if ([$n[]|select(.cp)]|length)==1 and ([$n[]|select(.cp|not)]|length)==$w and all($n[]; .ready)
      then "1 control plane, \($w) worker(s) Ready, \($n[0].v)" else error($n|tostring) end'
}
cni() {
  kc -n kube-system get daemonset -o json | jq -er --argjson n "$(expected_nodes | wc -l)" '
    [.items[]|{name:.metadata.name,ready:.status.numberReady}] as $d
    | if ($d|map(.name)|sort)==["calico-node","kube-proxy"] and all($d[]; .ready==$n)
      then "calico-node and kube-proxy ready on \($n) nodes, no other CNI" else error($d|tostring) end'
}
pinned_images() {
  local bad
  bad=$(kc get pods -A -o json | jq -r '.items[] | select(.metadata.namespace|startswith("kyrn-test-")|not)
    | select(.metadata.namespace!="kube-system" or (.metadata.labels["k8s-app"]//""|test("calico|metrics")))
    | (.spec.containers+(.spec.initContainers//[]))[].image | select(test("@sha256:[0-9a-f]{64}$|^kyrn.local/")|not)')
  if [[ -n $bad ]]; then echo "$bad"; return 1; fi
  echo "all added workloads run by digest"
}
check A3 "exact topology and node readiness" topology
check A3 "one CNI, ready on every node" cni
check A3 "platform Pods use pinned digests" pinned_images

test_namespace net
mapfile -t workers < <(expected_workers)
W1=${workers[0]} W2=${workers[1]:-}
test_pod client "$W1" idle & p1=$!
test_pod near "$W1" server & p2=$!
test_pod far "${W2:-$W1}" server & p3=$!
wait_all $p1 $p2 $p3
kc -n "$TNS" create service clusterip far --tcp=80:8080 >/dev/null
check A3 "test Pods Ready" pods_ready client near far

ip_of() { kc -n "$TNS" get pod "$1" -o jsonpath='{.status.podIP}'; }
NEAR=$(ip_of near) FAR=$(ip_of far)
SVC=$(kc -n "$TNS" get service far -o jsonpath='{.spec.clusterIP}')
FQDN=far.$TNS.svc.cluster.local
answers_as() { equals "$(in_pod client curl -fsS -m 5 "$1/hostname")" "$2"; }
placement() { kc -n "$TNS" get pods -o jsonpath='{range .items[*]}{.metadata.name}={.spec.nodeName} {end}'; }
dns() { equals "$(in_pod client dig "$1" +short +tries=1 +time=3 "$FQDN" A)" "$SVC"; }

check A3 "same-node HTTP by Pod IP" answers_as "http://$NEAR:8080" near
if [[ -n $W2 ]]; then
  check A3 "Pods are on different workers" bash -c '[[ $1 == *"client='"$W1"' "* && $1 == *"far='"$W2"' "* ]] && echo "$1"' - "$(placement)"
  check A3 "cross-worker HTTP by Pod IP" answers_as "http://$FAR:8080" far
else skip A3 "cross-worker HTTP by Pod IP" "lite has one worker"; fi
check A3 "ClusterIP service through its DNS name" eventually 15 answers_as "http://$FQDN" far
check A3 "DNS over UDP" dns +notcp
check A3 "DNS over TCP" dns +tcp
check A3 "unknown name is NXDOMAIN, not an address" bash -c '[[ $1 == *NXDOMAIN* ]] && echo NXDOMAIN' - \
  "$(in_pod client dig +tries=1 +time=3 "missing.$TNS.svc.cluster.local" A | grep -o 'status: [A-Z]*')"

check A3 "control: target is open before the policy" http_is client "http://$FAR:8080/" OPEN
kc -n "$TNS" apply -f - >/dev/null <<Y
{apiVersion: networking.k8s.io/v1, kind: NetworkPolicy, metadata: {name: far-deny},
 spec: {podSelector: {matchLabels: {app: far}}, policyTypes: [Ingress]}}
Y
check A3 "policy denies ingress (packets dropped)" eventually 20 http_is client "http://$FAR:8080/" TIMEOUT
check A3 "control: closed port on an open Pod is refused, not dropped" http_is client "http://$NEAR:9/" REFUSED
check A3 "control: unselected Pod still reachable" http_is client "http://$NEAR:8080/" OPEN
check A3 "control: DNS unaffected by the denial" dns +notcp
kc -n "$TNS" apply -f - >/dev/null <<Y
{apiVersion: networking.k8s.io/v1, kind: NetworkPolicy, metadata: {name: far-allow-client},
 spec: {podSelector: {matchLabels: {app: far}}, policyTypes: [Ingress],
  ingress: [{from: [{podSelector: {matchLabels: {app: client}}}], ports: [{port: 8080}]}]}}
Y
check A3 "explicit allow restores the client" eventually 20 http_is client "http://$FAR:8080/" OPEN
check A3 "the allow is specific: another Pod stays denied" http_is near "http://$FAR:8080/" TIMEOUT
