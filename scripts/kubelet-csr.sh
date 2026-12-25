#!/usr/bin/env bash
# Bounded approval of kubelet serving certificates.
# A request is approved only when requester, signer, usages, subject and SANs
# match one expected Kyrn node and the address Docker assigned to it.

# csr_problem <csr-json> <node> <ip>: print the first mismatch, nothing if valid.
csr_problem() {
  local json=$1 node=$2 ip=$3 text subject sans
  [[ $(jq -r .spec.signerName <<<"$json") == kubernetes.io/kubelet-serving ]] || { echo "unexpected signer"; return; }
  [[ $(jq -r .spec.username <<<"$json") == "system:node:$node" ]] || { echo "unexpected requester"; return; }
  jq -e '.spec.groups | index("system:nodes")' <<<"$json" >/dev/null || { echo "requester is not in system:nodes"; return; }
  jq -e '.spec.usages | index("server auth") and (. - ["digital signature","key encipherment","server auth"] == [])' \
    <<<"$json" >/dev/null || { echo "unexpected key usages"; return; }
  text=$(jq -r .spec.request <<<"$json" | base64 -d 2>/dev/null | openssl req -noout -text -verify 2>/dev/null) ||
    { echo "request is not a valid PKCS#10 document"; return; }
  subject=$(jq -r .spec.request <<<"$json" | base64 -d | openssl req -noout -subject -nameopt RFC2253)
  [[ $subject == "subject=CN=system:node:$node,O=system:nodes" ]] || { echo "unexpected subject"; return; }
  sans=$(sed -n '/Subject Alternative Name/{n;p;}' <<<"$text" | tr ',' '\n' | tr -d ' ' | sort | paste -sd,)
  [[ $sans == "DNS:$node,IPAddress:$ip" ]] || { echo "unexpected SANs: $sans"; return; }
}

node_ip() { docker inspect "$1" | jq -er --arg n "$NETWORK" '.[0].NetworkSettings.Networks[$n].IPAddress | select(length>0)'; }

# Wait until every expected node holds an issued serving certificate.
approve_kubelet_csrs() {
  local start=$SECONDS list rows node ip row name json problem serving
  while :; do
    list=$(kc get csr -o json)
    rows=$(jq -r '.items[] | select(.spec.signerName=="kubernetes.io/kubelet-serving")
        | select((.status.conditions // []) | length == 0) | @base64' <<<"$list")
    for row in $rows; do
      json=$(base64 -d <<<"$row"); name=$(jq -r .metadata.name <<<"$json")
      node=$(jq -r '.spec.username | sub("^system:node:";"")' <<<"$json")
      is_expected_node "$node" || die "CSR $name comes from an unknown node: $node"
      ip=$(node_ip "$node")
      problem=$(csr_problem "$json" "$node" "$ip")
      [[ -z $problem ]] || die "CSR $name was not approved: $problem"
      kc certificate approve "$name" >/dev/null
      log "approved serving certificate for $node ($ip)"
    done
    serving=0
    for node in $(expected_nodes); do
      docker exec "$node" test -s /var/lib/kubelet/pki/kubelet-server-current.pem && serving=$((serving + 1))
    done
    ((serving == $(expected_nodes | wc -l))) && return 0
    ((SECONDS - start < 120)) || die "timed out waiting for kubelet serving certificates"
    sleep 1
  done
}
