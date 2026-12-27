#!/usr/bin/env bash
# C9: a new sealing key opens every secret, the old one opens nothing any more, and
# the passwords and the workload stay the same.
# Changes the key of the instance and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group replaces the sealing key; use: make resilience INSTANCE=$INSTANCE"
SEALING=$STATE_DIR/sealing
W=$(mktemp -d); trap 'rc=$?; kc -n kyrn-data delete sealedsecrets.bitnami.com "probe-$RUN" --ignore-not-found >/dev/null; rm -rf -- "$W"; exit "$rc"' EXIT
probe() { offline_kubectl create secret generic "probe-$RUN" -n kyrn-data --from-literal=value="$RUN" --dry-run=client -o json | seal "$SEALING"; }
opened() { yields "$RUN" probe_value; }
probe_value() { kc -n kyrn-data get secret "probe-$RUN" -o json | jq -er '.data.value|@base64d'; }
forget() { kc -n kyrn-data delete sealedsecrets.bitnami.com "probe-$RUN" >/dev/null; eventually 30 absent -n kyrn-data secret "probe-$RUN"; }
sums() { local s; for s in "${SEALED_SECRETS[@]}"; do kc -n "${s%/*}" get secret "${s#*/}" -o json | jq -cS .data; done | sha256sum; }
keys() { kc -n sealed-secrets get secrets -l sealedsecrets.bitnami.com/sealed-secrets-key -o json | jq -r '[.items[].metadata.name]|sort|join(",")'; }

old=$(sealing_key_id "$SEALING")
check C9 "baseline: the cluster has exactly the local key" yields "sealing-key-$old" keys
probe > "$W/old.json"; kapply "$W/old.json"
check C9 "control: a secret sealed for the current key opens" eventually 60 opened
check C9 "it is removed with its sealed form" forget
BEFORE=$(sums) PODS=$(kc -n kyrn-app get pods -o json | jq -c '[.items[].metadata.uid]|sort')
rekey() { local out; out=$("$KYRN_ROOT/scripts/rekey.sh" 2>&1) || { echo "$out"; return 1; }; grep -m1 'is the only one' <<<"$out"; }
check C9 "make rekey succeeds" rekey
new=$(sealing_key_id "$SEALING")
check C9 "the key is a different one" differs "$new" '^[0-9a-f]{16}$' "$old"
check C9 "the cluster has only the new key" yields "sealing-key-$new" keys
kapply "$W/old.json"
unreadable() {
  local m; m=$(kc -n kyrn-data get sealedsecrets.bitnami.com "probe-$RUN" -o json | jq -er '.status.conditions[]|select(.type=="Synced" and .status=="False").message')
  [[ $m == *"no key could decrypt secret"* ]] && echo "$m"
}
check C9 "the secret sealed for the old key no longer opens" eventually 60 unreadable
check C9 "and creates no Secret" absent -n kyrn-data secret "probe-$RUN"
probe > "$W/new.json"; kapply "$W/new.json"
check C9 "control: the same secret sealed for the new key opens" eventually 60 opened
check C9 "the four database Secrets hold the same data" yields "$BEFORE" sums
kc -n kyrn-app delete secret api-database >/dev/null
check C9 "a deleted Secret comes back from its sealed form" eventually 90 yields "$BEFORE" sums
check C9 "no Pod of the workload was replaced" equals "$(kc -n kyrn-app get pods -o json | jq -c '[.items[].metadata.uid]|sort')" "$PODS"
check C9 "the workload works" works
check C9 "the recovery copy opens everything" yields "" sealing_problem "$(recovery_dir)"
check C9 "the recovery copy is the new key" yields "$new" sealing_key_id "$(recovery_dir)"
mkdir -m 700 "$SEALING.next"
unfinished() { refuses "a key change was interrupted" "$KYRN_ROOT/bootstrap/gitops.sh"; }
check C9 "make gitops waits for an unfinished key change" unfinished
rmdir "$SEALING.next"
