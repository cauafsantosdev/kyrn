#!/usr/bin/env bash
# G4 on one disposable instance of its own: deploy with bootstrap, store data, hand
# over to Argo CD under external requests, compare, synchronize again, remove.
# Usage: [GITOPS_REVISION=<revision>] handover.sh <profile>
# shellcheck source=experiments/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
for f in scripts/images.sh scripts/supply.sh bootstrap/workload.sh bootstrap/platform.sh; do
  # shellcheck disable=SC1090
  source "$KYRN_ROOT/$f"
done
profile=${1:-lite}
require_local_docker
unset EVIDENCE_DIR
evidence_open "handover-$profile" "experiments/handover.sh $profile"
OUT=$EVIDENCE_DIR RC=1 ETCD='' PROBE=''; unset EVIDENCE_DIR
end() { [[ -z $1 ]] || { kill "$1" 2>/dev/null; wait "$1"; } || true; }
finish() { end "$PROBE"; end "$ETCD"; stop_sampler; EVIDENCE_DIR=$OUT evidence_close "$RC"; exit "$EVIDENCE_STATUS"; }
trap finish EXIT
cd "$KYRN_ROOT" || exit
INSTANCE=$(random_name h) HTTP_PORT=$(random_port)
export INSTANCE PROFILE=$profile HTTP_PORT
inside() (view_instance; "$@")  # every step reads the state anew

identities() {
  local kinds
  for kinds in "kyrn-data pvc,statefulset,service,networkpolicy,serviceaccount" "kyrn-app service,deployment,networkpolicy,httproute,serviceaccount" \
    "kyrn-gateway gateway,envoyproxy,backendtrafficpolicy" "envoy-gateway-system service,deployment"; do
    kc -n "${kinds% *}" get "${kinds#* }" -o json | jq -r '.items[]|"\(.kind) \(.metadata.namespace)/\(.metadata.name) \(.metadata.uid)"'
  done
  kc get pv,gatewayclass,crd -o json | jq -r '.items[]|select(.kind!="CustomResourceDefinition" or (.metadata.name|test("gateway")))|"\(.kind) \(.metadata.name) \(.metadata.uid)"'
}
records() {
  kc -n kyrn-data exec postgres-0 -c postgres -- psql -X -At -U postgres -d kyrn -c 'SELECT * FROM jobs ORDER BY id' \
    -c 'SELECT * FROM job_attempts ORDER BY job_id, attempt' -c 'SELECT * FROM job_results ORDER BY job_id' | tee >(wc -l >&2) | sha256sum
}
# The four Secrets are not in Argo CD, so they are compared here. The values stay in
# this process: only names, or the number of equal Secrets, are printed or stored.
secret_state() {  # one line for each Secret: name, UID, type and a hash of its data
  local s; for s in "${SEALED_SECRETS[@]}"; do
    kc -n "${s%/*}" get secret "${s#*/}" -o json | jq -cS '[.metadata.uid,.type,.data]' | { read -r o; echo "$s $(sha256sum <<<"$o")"; }
  done
}
same_secrets() { local now; now=$(inside secret_state) || return 1; [[ $(wc -l <<<"$now") == 4 && $now == "$1" ]] && echo "4 Secrets, same identity and data"; }
sealed_owners() {
  local s; for s in "${SEALED_SECRETS[@]}"; do
    kc -n "${s%/*}" get secret "${s#*/}" -o json | jq -r --arg s "$s" 'select([.metadata.ownerReferences[]?|select(.controller and .kind=="SealedSecret")|.name]==[.metadata.name])|$s'
  done
}
FOUR=$(printf '%s\n' "${SEALED_SECRETS[@]}") OWNED=$(printf 'Secret %s\n' "${SEALED_SECRETS[@]}")
contents() { with_managers content; }
content() {
  local o; o=$(cat)
  echo "$1 $2/$3 $(jq -r '"\(.metadata.uid) \(.metadata.generation)"' <<<"$o") $(jq -cS '[.spec,.data,.rules,.webhooks,.metadata.labels,.metadata.annotations]' <<<"$o" | sha256sum | cut -c1-16)"
}
sync_all() {
  local a started; started=$(date -u +%FT%TZ)
  for a in "${GITOPS_APPS[@]}"; do
    kc -n argocd patch applications.argoproj.io "$a" --type=merge -p '{"operation":{"initiatedBy":{"username":"kyrn-test"},"sync":{"syncOptions":["ServerSideApply=true"]}}}' >/dev/null
  done
  for a in "${GITOPS_APPS[@]}"; do wait_for 180 "$a synchronized again" sync_finished_since "$a" "$started" >&2; done
}
status_of() { curl -s --noproxy '*' --connect-timeout 2 -m 3 --resolve "api.kyrn.localhost:$HTTP_PORT:127.0.0.1" -o /dev/null -w '%{http_code}' "http://api.kyrn.localhost:$HTTP_PORT/v1/jobs?limit=1"; }
export -f status_of
no_failure() {
  local s; s=$(tests/workload/prober.sh summary "$OUT/requests" 500) || { echo "$s"; return "$INCONCLUSIVE"; }
  echo "$s"; [[ $s == *", 0 failed "* ]]
}
steady() {
  local s; s=$(experiments/etcd.sh --summary "$OUT/etcd.csv" "$READY"); echo "$s"
  [[ $s == *" leader_changes=0 "*" control_plane_restarts=0 "* ]] || return "$INCONCLUSIVE"
}

start_observation "kyrn-$INSTANCE" "$OUT"
check G4 "$INSTANCE: created" quietly "$OUT/up.log" bootstrap/up.sh
READY=$(date +%s)
experiments/etcd.sh "kyrn-$INSTANCE" "$OUT/etcd.csv" & ETCD=$!
check G4 "deployed by bootstrap" quietly "$OUT/deploy.log" bootstrap/deploy.sh
check G4 "jobs are stored" quietly "$OUT/e2e.log" env EVIDENCE_DIR="$OUT/e2e" tests/verify.sh workload/e2e
check G4 "control: bootstrap owns fields of the four Secrets" yields "$OWNED" inside secret_leftovers
SECRETS=$(inside secret_state)
inside identities > "$OUT/identities-before"; inside records > "$OUT/records-before"
tests/workload/prober.sh run "$OUT/requests" 500 bash -c status_of & PROBE=$!
check G4 "one run of make gitops hands the instance over" quietly "$OUT/gitops.log" bootstrap/gitops.sh
sleep 3; kill -TERM "$PROBE"; wait "$PROBE" || true; PROBE=''
check G4 "no external request failed meanwhile" no_failure
inside identities > "$OUT/identities-after"; inside records > "$OUT/records-after"
check G4 "volume, database, services, gateway and CRDs are the same objects" cmp "$OUT/identities-before" "$OUT/identities-after"
check G4 "the database records are the same" cmp "$OUT/records-before" "$OUT/records-after"
check G4 "bootstrap owns no field of the managed objects any more" yields "" inside bootstrap_leftovers
check G4 "bootstrap owns no field of the four Secrets any more" yields "" inside secret_leftovers
check G4 "each Secret belongs to its sealed form" yields "$FOUR" inside sealed_owners
check G4 "the four Secrets are the same objects with the same data" same_secrets "$SECRETS"
inside contents > "$OUT/contents-1"
check G4 "a second full synchronization succeeds" quietly "$OUT/sync.log" inside sync_all
inside contents > "$OUT/contents-2"
check G4 "it changed no object" cmp "$OUT/contents-1" "$OUT/contents-2"
check G4 "the four Secrets are still the same and free of the old owner" same_secrets "$SECRETS"
check G4 "bootstrap has not come back to them" yields "" inside secret_leftovers
# The old owner writes one Secret again, with equal data. Only this check can see it.
relapse() { inside apply_secret kyrn-app/worker-database; yields "Secret kyrn-app/worker-database" inside secret_leftovers; }
check G4 "control: a Secret that bootstrap writes again is noticed" relapse
repaired() { inside release_secret_fields && yields "" inside secret_leftovers && same_secrets "$SECRETS"; }
check G4 "and released again without a change of its data" repaired
check G4 "make deploy is refused" refuses "Argo CD manages the workload" bootstrap/deploy.sh
check G4 "etcd kept its leader and the control plane did not restart" steady
end "$ETCD"; ETCD=''
check B7 "$INSTANCE: removed after confirmation" quietly "$OUT/down.log" env CONFIRM="$INSTANCE" bootstrap/down.sh
stop_sampler
check B7 "resource samples are complete" resources
RC=0
wc -l < "$OUT/identities-before" | sed 's/$/ identities compared/'; wc -l < "$OUT/contents-1" | sed 's/$/ objects compared/'
