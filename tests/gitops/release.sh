#!/usr/bin/env bash
# C7: the order of a release under Argo CD. The migration Job of the current release
# is removed, so that Argo CD must run it again: first against a lock, then against a
# database that it has to refuse. API and worker must not notice.
# Interrupts deployments on purpose and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts the workload; use: make resilience INSTANCE=$INSTANCE"
HELD='' CHECKSUM=''
restore() { [[ -z $CHECKSUM ]] || psql_admin "UPDATE schema_migrations SET checksum = '$CHECKSUM' WHERE version = 1" >/dev/null; }
cleanup() {
  local rc=$?
  [[ -z $HELD ]] || { kill "$HELD" 2>/dev/null; wait "$HELD"; } || true
  restore || rc=1
  exit "$rc"
}
trap cleanup EXIT
job=$(kc -n kyrn-data get jobs -l app.kubernetes.io/name=migrate -o json | jq -er '[.items[].metadata.name]|if length==1 then .[0] else error("not exactly one migration") end')
job_uid() { kc -n kyrn-data get job "$job" --ignore-not-found -o jsonpath='{.metadata.uid}'; }
condition() { equals "$(kc -n kyrn-data get job "$job" -o json | jq -r --arg t "$1" 'any(.status.conditions[]?; .type==$t and .status=="True")')" true; }
new_job() { local now; now=$(job_uid); [[ -n $now && $now != "$REMOVED" ]] && echo "$job is new"; }
# Argo CD repairs the same revision ever more slowly: 2 s after its last synchronization,
# then 6, 18, 54, 162 and at most 300 s. A new commit, as in a real release, starts anew.
again() {  # remove the Job and wait until Argo CD has created it anew
  REMOVED=$(job_uid)
  kc -n kyrn-data delete job "$job" --wait=true >/dev/null; refresh_applications reference
  eventually 330 new_job
}
health_is() { equals "$(applications | jq -r '.items[]|select(.metadata.name=="reference").status.health.status')" "$1"; }
history() { yields "$(expected_migrations)" applied_migrations; }

check C7 "baseline: the release works" works
check C7 "baseline: the schema is the one of this release" history
START=$(images)
kc -n kyrn-data exec postgres-0 -c postgres -- psql -X -At -U postgres -d kyrn -c "SET application_name = 'release-test'" \
  -c 'SELECT pg_advisory_lock(1803121262)' -c 'SELECT pg_sleep(600)' >/dev/null 2>&1 & HELD=$!
locks() { equals "$(psql_admin "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND $1 AND objid = 1803121262")" 1; }
check C7 "the migration lock is held by the test" eventually 20 locks granted
check C7 "Argo CD runs the migration again" again
check C7 "the migration waits for the lock" eventually 60 locks "NOT granted"
sleep 5
check C7 "API and worker are untouched while it runs" equals "$(images)" "$START"
check C7 "the release keeps working meanwhile" works
psql_admin "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'release-test'" >/dev/null
wait "$HELD" 2>/dev/null || true; HELD=''
check C7 "the migration completes" eventually 90 condition Complete
check C7 "the workload is healthy again" eventually 120 app_ready reference

CHECKSUM=$(psql_admin 'SELECT checksum FROM schema_migrations WHERE version = 1')
psql_admin "UPDATE schema_migrations SET checksum = 'altered by a test' WHERE version = 1" >/dev/null
check C7 "Argo CD runs the migration against an altered schema history" again
check C7 "the migration fails" eventually 180 condition Failed
check C7 "Argo CD reports the workload as degraded" eventually 60 health_is Degraded
check C7 "API and worker are untouched after the failure" equals "$(images)" "$START"
check C7 "the release still works" works
restore; CHECKSUM=''
check C7 "the same release succeeds once the cause is gone" again
check C7 "the workload is healthy at the end" eventually 180 app_ready reference
check C7 "the schema history is intact" history
