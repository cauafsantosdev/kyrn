#!/usr/bin/env bash
# B3: releases with a slow, a failing and a repeated migration, a rollback to
# this release, and loss of the local credentials, all on a live instance.
# Interrupts deployments on purpose and runs only with --interrupt. The extra
# migrations come from altered copies of the sources and are removed again.
# shellcheck source=tests/workload/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts the workload; use: make resilience INSTANCE=$INSTANCE"
ORIGINAL=$BUILD_ID W=$(mktemp -d) HELD='' KEPT=$STATE_DIR/credentials.test IMAGES=()
export KYRN_CACHE_DIR=$KYRN_CACHE
cleanup() {
  local rc=$? id
  [[ -z $HELD ]] || { kill "$HELD" 2>/dev/null; wait "$HELD"; } || true
  if [[ -d $KEPT ]]; then rm -rf -- "$STATE_DIR/credentials"; mv -T "$KEPT" "$STATE_DIR/credentials"; fi
  psql_admin "DROP TABLE IF EXISTS release_two, release_three; DELETE FROM schema_migrations WHERE version > 1" >/dev/null || rc=1
  for id in "${IMAGES[@]}"; do docker rmi "$id" >/dev/null 2>&1 || true; done
  rm -rf -- "$W"; exit "$rc"
}
trap cleanup EXIT

release() {  # <name> <migration> <sql>: a copy of the sources with one more migration
  local base=${4:-$KYRN_ROOT}
  mkdir "$W/$1"
  (cd "$base" && scripts/source-files.sh | tar -cf - -T -) | tar -xf - -C "$W/$1"
  printf '%s\n' "$3" > "$W/$1/apps/reference/migrations/$2"
}
build_of() { bash -c 'source "$1/scripts/lib.sh"; source "$1/bootstrap/workload.sh"; reference_image; echo "$BUILD_ID"' - "$1"; }
deploy() { "$1/bootstrap/deploy.sh" > "$W/deploy.log" 2>&1; }
deploys() { deploy "$1" || { tail -20 "$W/deploy.log"; return 1; }; tail -1 "$W/deploy.log"; }
deploy_fails() { if deploy "$1"; then echo "the deployment succeeded"; return 1; fi; grep -m1 -o "$2" "$W/deploy.log" || { tail -20 "$W/deploy.log"; return 1; }; }
serves() { equals "$(api_curl "$API/version" | jq -r .source)" "$1"; }
images() { kc -n kyrn-app get deployment api worker -o json | jq -r '[.items[]|"\(.metadata.name) \(.metadata.generation) \(.spec.template.spec.containers[0].image)"]|join(", ")'; }
versions() { equals "$(psql_admin 'SELECT string_agg(version::text, $$,$$ ORDER BY version) FROM schema_migrations')" "$1"; }
job_done() { equals "$(job_field "$1" status)" succeeded; }
works() {  # a job goes through API, database and worker
  local n=$((RANDOM % 900 + 10)) code id
  read -r code id < <(submit "release-$RANDOM$RANDOM" "$(payload "$n")")
  equals "$code" 201 >/dev/null || return 1
  eventually 30 job_done "$id" >/dev/null && equals "$(fetch_result "$id")" "$(expected "$n")"
}
check B3 "baseline: this release works" works
START=$(images)

# --- slow migration -----------------------------------------------------------------
release two 0002_release_two.sql 'CREATE TABLE release_two (x int);'
TWO=$(build_of "$W/two"); IMAGES+=("kyrn.local/reference:src-$TWO")
# The migration waits for this lock, as it would for a long running transaction.
kc -n kyrn-data exec postgres-0 -c postgres -- psql -X -At -U postgres -d kyrn -c "SET application_name = 'release-test'" \
  -c 'SELECT pg_advisory_lock(1803121262)' -c 'SELECT pg_sleep(600)' >/dev/null 2>&1 & HELD=$!
lock_held() { equals "$(psql_admin "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted AND objid = 1803121262")" 1; }
check B3 "M02: the migration lock is held by the test" eventually 20 lock_held
deploy "$W/two" & DEPLOY=$!
migration_waits() { equals "$(psql_admin "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND objid = 1803121262")" 1; }
check B3 "M02: the new migration is running and waits" eventually 180 migration_waits
sleep 10
check B3 "M02: API and worker are untouched while it runs" equals "$(images)" "$START"
check B3 "M02: the previous release keeps working meanwhile" works
check B3 "M02: the previous build answers" serves "$ORIGINAL"
psql_admin "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'release-test'" >/dev/null
wait "$HELD" 2>/dev/null || true; HELD=''
finished() { wait "$DEPLOY" || { tail -20 "$W/deploy.log"; return 1; }; }
rc=0; finished || rc=$?
check B3 "M02: the deployment completes after the migration" equals "$rc" 0
check B3 "M02: the new build answers" serves "$TWO"
check B3 "M02: the new schema is recorded" versions 1,2
check B3 "M02: the new release works" works

# --- failing migration, then a retry of the same release --------------------------------
AFTER_TWO=$(images)
release three 0003_release_three.sql 'CREATE TABLE release_three (x int);' "$W/two"
THREE=$(build_of "$W/three"); IMAGES+=("kyrn.local/reference:src-$THREE")
psql_admin 'CREATE TABLE release_three (conflict int)' >/dev/null
check B3 "M02: a failing migration stops the deployment" deploy_fails "$W/three" 'migration Job migrate-[0-9a-f]* is failed. The API and the worker were not changed'
check B3 "M02: API and worker are untouched after the failure" equals "$(images)" "$AFTER_TWO"
check B3 "M02: the failed migration left no trace in the schema history" versions 1,2
check B3 "M02: the previous release still works" works
psql_admin 'DROP TABLE release_three' >/dev/null
check B3 "M02: the same release succeeds once the cause is gone" deploys "$W/three"
check B3 "M02: the retried build answers" serves "$THREE"
check B3 "M02: the retried schema is recorded" versions 1,2,3

# --- rollback to this release on the newer schema -------------------------------------------
check B3 "L02: this release deploys onto the newer schema" deploys "$KYRN_ROOT"
check B3 "L02: this build answers again" serves "$ORIGINAL"
check B3 "L02: the newer schema stays" versions 1,2,3
check B3 "L02: this release works on the newer schema" works

# --- lost local credentials ---------------------------------------------------------------
C=$STATE_DIR/credentials
cp -a "$C" "$KEPT"
secret_sum() { kc -n kyrn-data get secret postgres-credentials -o json | jq -cS .data | sha256sum; }
jobs_sum() { psql_admin 'SELECT count(*), max(seq) FROM jobs'; }
SECRET=$(secret_sum) JOBS=$(jobs_sum) RUNNING=$(images)
lost() {  # <expected message> <damage command...>
  rm -rf -- "$C"; cp -a "$KEPT" "$C"; "${@:2}"
  deploy_fails "$KYRN_ROOT" "$1" >/dev/null || return 1
  equals "$(secret_sum) $(jobs_sum) $(images)" "$SECRET $JOBS $RUNNING" >/dev/null && works >/dev/null && serves "$ORIGINAL" >/dev/null && echo "$1; Secret, data and access unchanged"
}
JOBS_AFTER() { JOBS=$(jobs_sum); }
check B3 "M03: lost credential directory" lost "Run: make recover-credentials" rm -rf "$C"; JOBS_AFTER
check B3 "M03: one lost credential file" lost "owner-password is missing" rm "$C/owner-password"; JOBS_AFTER
check B3 "M03: one empty credential file" lost "api-password is empty" truncate -s 0 "$C/api-password"; JOBS_AFTER
recovers() { env "INSTANCE=$INSTANCE" "$KYRN_ROOT/scripts/recover-credentials.sh" 2>&1 | tail -1; }
rm -rf -- "$C"
check B3 "M03: the documented recovery succeeds" recovers
same_files() { local r; for r in postgres owner api worker; do cmp "$KEPT/$r-password" "$C/$r-password" || return 1; done; echo "4 files identical to the lost ones"; }
check B3 "M03: recovery restores the original credentials" same_files
check B3 "M03: recovery is repeatable" recovers
rm -rf -- "$KEPT"
check B3 "M03: deployment works after the recovery" deploys "$KYRN_ROOT"
check B3 "M03: data survived" equals "$(jobs_sum)" "$JOBS"
