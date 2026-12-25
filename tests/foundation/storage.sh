#!/usr/bin/env bash
# A4: default class, delayed binding, local PV source, persistence and reclaim.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"
open_instance

one_default() {
  kc get storageclass -o json | jq -er '[.items[]|select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"]=="true")] as $d
    | if (.items|length)==1 and ($d|length)==1 and $d[0].metadata.name=="kyrn-local" and $d[0].volumeBindingMode=="WaitForFirstConsumer"
        and $d[0].reclaimPolicy=="Delete" then "kyrn-local, WaitForFirstConsumer, Delete" else error(.items|map(.metadata.name)|tostring) end'
}
check A4 "exactly one default storage class" one_default

test_namespace sto
kc -n "$TNS" apply -f - >/dev/null <<Y
{apiVersion: v1, kind: PersistentVolumeClaim, metadata: {name: data},
 spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 64Mi}}}}
Y
phase() { kc -n "$TNS" get pvc data -o jsonpath='{.status.phase}'; }
waiting_event() { [[ $(kc -n "$TNS" get events --field-selector involvedObject.name=data -o jsonpath='{.items[*].reason}') == *WaitForFirstConsumer* ]]; }
unbound() {
  eventually 15 waiting_event >/dev/null
  equals "$(phase)" Pending
}
check A4 "claim without a consumer stays Pending" unbound

NODE=$(expected_workers | tail -1)
VOL='{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"data"}}]}'
test_pod writer "$NODE" idle "$VOL"
check A4 "consumer triggers binding" pods_ready writer
PV=$(kc -n "$TNS" get pvc data -o jsonpath='{.spec.volumeName}')
HOST_PATH=$(kc get pv "$PV" -o jsonpath='{.spec.local.path}')
pv_shape() {
  kc get pv "$PV" -o json | jq -er --arg node "$NODE" '
    [.spec.nodeAffinity.required.nodeSelectorTerms[].matchExpressions[]|select(.key=="kubernetes.io/hostname")|.values[]] as $n
    | if .spec.local.path and (.spec|has("hostPath")|not) and $n==[$node] and .spec.persistentVolumeReclaimPolicy=="Delete"
      then "local source, affinity \($n[0])" else error(.spec|tostring) end'
}
check A4 "PV has a local source and matching node affinity" pv_shape

in_pod writer sh -c 'yes kyrn-storage-fixture | head -c 8388608 > /data/payload && sync'
WANT=$(yes kyrn-storage-fixture 2>/dev/null | head -c 8388608 | sha256sum | cut -d' ' -f1) || true
payload_sum() { in_pod "$1" sha256sum /data/payload | cut -d' ' -f1; }
sum_in() { equals "$(payload_sum "$1")" "$WANT"; }
check A4 "written payload matches the expected checksum" sum_in writer
UID1=$(kc -n "$TNS" get pod writer -o jsonpath='{.metadata.uid}')
kc -n "$TNS" delete pod writer --wait=true >/dev/null
test_pod reader "$NODE" idle "$VOL"
check A4 "replacement consumer Ready" pods_ready reader
check A4 "consumer is a different Pod" bash -c '[[ -n $1 && $1 != "$2" ]] && echo "$2"' - "$UID1" \
  "$(kc -n "$TNS" get pod reader -o jsonpath='{.metadata.uid}')"
check A4 "payload survived consumer replacement" sum_in reader
in_pod reader sh -c 'printf x >> /data/payload'
detects_change() { local s; s=$(payload_sum reader) && differs "$s" '^[0-9a-f]{64}$' "$WANT"; }
check A4 "control: an altered payload is detected" detects_change
check A4 "volume directory exists on the node" docker exec "$NODE" test -d "$HOST_PATH"
kc -n "$TNS" delete pod reader --wait=true >/dev/null
kc -n "$TNS" delete pvc data --wait=true >/dev/null
check A4 "reclaim policy deleted the PV" eventually 60 absent pv "$PV"
directory_gone() { equals "$(docker exec "$NODE" sh -c 'if test -d "$1" && ! test -e "$2"; then echo gone; else echo unexpected; fi' - "${HOST_PATH%/*}" "$HOST_PATH")" gone; }
check A4 "reclaim policy deleted the directory" directory_gone
