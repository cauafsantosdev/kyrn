#!/usr/bin/env bash
# B3: order of a deployment and handling of database credentials. The real
# bootstrap/workload.sh runs against recorded calls; tests/workload/release.sh
# repeats the important cases on a cluster.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
"$KYRN_ROOT/bootstrap/tools.sh"
W=$(mktemp -d); trap 'rc=$?; rm -rf -- "$W"; exit "$rc"' EXIT
# shellcheck disable=SC2034  # read by the functions under test
INSTANCE=fx PROFILE=lite CLUSTER=kyrn-fx STATE_DIR=$W/state HTTP_PORT=18080 STACK='' MIGRATION_TIMEOUT=4
C=$W/state/credentials
reference_image; JOB=''

# --- simulated cluster ------------------------------------------------------------
# job: the sequence of states that successive lookups see; the last one stays.
# schema: what the database reports. claim, secret: whether the object exists.
reset() { rm -rf "$W/state" "$W/w"; mkdir -m 700 "$W/state" "$W/w"; : > "$W/w/events"; echo absent > "$W/w/job"; : > "$W/w/schema"; STACK=''; }
event() { echo "$*" >> "$W/w/events"; }
next_job() { local s; s=$(sed -n 1p "$W/w/job"); (($(wc -l < "$W/w/job") == 1)) || sed -i 1d "$W/w/job"; echo "$s"; }
job_json() {  # <state> [image]
  jq -n --arg s "$1" --arg i "${2:-$IMAGE_REFERENCE}" '{spec:{template:{spec:{containers:[{image:$i}]}}},
    status:(if $s=="complete" then {conditions:[{type:"Complete",status:"True"}]} elif $s=="failed" then {conditions:[{type:"Failed",status:"True"}]} else {active:1} end)}'
}
kc() {
  local s
  [[ ! -e $W/w/fail ]] || ! grep -qE "$(cat "$W/w/fail")" <<<"$*" || return 1
  case "$*" in
    *"get persistentvolumeclaim data-postgres-0"*) [[ ! -e $W/w/claim ]] || echo persistentvolumeclaim/data-postgres-0 ;;
    *"get secret postgres-credentials --ignore-not-found"*) [[ ! -e $W/w/secret ]] || echo secret/postgres-credentials ;;
    *"get secret postgres-credentials -o json"*) cat "$W/w/secret" ;;
    *"get job"*) s=$(next_job)
      case $s in absent) ;; error) return 1 ;; foreign) job_json complete kyrn.local/reference:old ;;
        complete+schema) expected_migrations > "$W/w/schema"; job_json complete ;; *) job_json "$s" ;; esac ;;
    *"delete job"*) event "delete job"; sed -i 1d "$W/w/job.after" 2>/dev/null || true; [[ ! -e $W/w/job.after ]] || cat "$W/w/job.after" > "$W/w/job" ;;
    *"exec postgres-0"*) cat "$W/w/schema" ;;
    *" logs "*) echo "migration log" ;;
    *wait*) ;;
    *) echo "unexpected kc $*" >&2; return 97 ;;
  esac
}
kapply() { local f; for f in "$@"; do event "apply $(basename "$f")"; done; }
rollout() { event "rollout $2"; [[ ! -e $W/w/no-$(basename "$2") ]]; }
apply_secret() { event "secret $1"; }
build_reference_image() { :; }; load_images() { :; }; load_reference_image() { :; }
ensure_gateway_certificates() { :; }; gateway_programmed() { :; }; route_accepted() { :; }; api_answers() { :; }
deploy() ( set -e; install_workload )
events() { grep -vE 'apply (50|60|61|70|80)-|secret |rollout deployment/envoy-gateway' "$W/w/events" | paste -sd'|'; }
FULL="apply 90-backend-policies.yaml|apply 91-postgres.yaml|rollout statefulset/postgres|apply 92-migrate.yaml|apply 93-worker.yaml|apply 94-api.yaml|rollout deployment/api|rollout deployment/worker"
BEFORE="apply 90-backend-policies.yaml|apply 91-postgres.yaml|rollout statefulset/postgres"
# Runs in a process of its own, so that errexit works as in the real command.
run_deploy() { (deploy) > "$W/out" 2>&1; }
scenario() {  # <expected status> <expected events> <job states...>: files in $W/w prepared before
  local rc; printf '%s\n' "${@:3}" > "$W/w/job"
  set +e; run_deploy; rc=$?; set -e
  equals "$rc" "$1" >/dev/null || { cat "$W/out"; return 1; }
  equals "$(events)" "$2" >/dev/null || { echo "events: $(events)"; tail -3 "$W/out"; return 1; }
  if ((rc)); then grep -m1 -oE 'ERROR .*' "$W/out" || echo "stopped with status $rc"; else echo "${2//apply /}"; fi
}

# --- M02 ------------------------------------------------------------------------
reset; check B3 "M02 control: database, then schema, then worker and API" scenario 0 "$FULL" absent running complete+schema
reset; check B3 "M02: a slow migration holds everything back" scenario 0 "$FULL" absent running running running complete+schema
reset; check B3 "M02: an unfinished migration stops the deployment" scenario 1 "$BEFORE|apply 92-migrate.yaml" absent running
reset; check B3 "M02: a failing migration stops the deployment" scenario 1 "$BEFORE|apply 92-migrate.yaml" absent running failed
reset; printf 'x\nrunning\ncomplete+schema\n' > "$W/w/job.after"
check B3 "M02: a retry replaces the failed Job" scenario 0 "${FULL/|apply 92/|delete job|apply 92}" failed
reset; printf 'x\ncomplete+schema\n' > "$W/w/job.after"
check B3 "M02: a completed Job without its schema is not trusted" scenario 0 "${FULL/|apply 92/|delete job|apply 92}" complete
reset; printf 'x\ncomplete+schema\n' > "$W/w/job.after"
check B3 "M02: a Job of another image is not trusted" scenario 0 "${FULL/|apply 92/|delete job|apply 92}" foreign
reset; check B3 "M02: completion without the schema stops the deployment" scenario 1 "$BEFORE|apply 92-migrate.yaml" absent complete
reset; expected_migrations > "$W/w/schema"; check B3 "M02 control: a completed Job with its schema is kept" scenario 0 "$FULL" complete
reset; check B3 "M02: an unreadable Job stops the deployment" scenario 1 "$BEFORE" error
reset; check B3 "M02: a Job that vanishes stops the deployment" scenario 1 "$BEFORE|apply 92-migrate.yaml" absent absent
reset; touch "$W/w/no-postgres"; check B3 "M02: an unready database stops the deployment" scenario 1 "$BEFORE" absent
schema() { printf '%b' "$1" > "$W/w/schema"; if schema_is_current; then echo current; else echo outdated; fi; }
FIRST=$(expected_migrations)
check B3 "M02 control: this release's schema" equals "$(schema "$FIRST\n")" current
check B3 "M02: a newer schema with the same beginning is accepted" equals "$(schema "$FIRST\n9|abc\n")" current
check B3 "M02: an empty history is outdated" equals "$(schema '')" outdated
check B3 "M02: a changed checksum is outdated" equals "$(schema "${FIRST%?}\n")" outdated
check B3 "M02: a longer checksum is not a match" equals "$(schema "${FIRST}0\n")" outdated
JOB=$(render_backend -s templates/migrate.yaml | sed -n 's/^  name: \(migrate-[0-9a-f]*\)$/\1/p')
other_job() { local o; o=$(IMAGE_REFERENCE=kyrn.local/reference:src-$(printf 'b%.0s' {1..40}) render_backend -s templates/migrate.yaml | sed -n 's/^  name: \(migrate-[0-9a-f]*\)$/\1/p'); differs "$o" '^migrate-[0-9a-f]{12}$' "$JOB"; }
check B3 "M02: every image has a migration Job of its own" other_job

# --- M03 ------------------------------------------------------------------------
sums() { (cd "$W/state" && find . -name '.manifests*' -prune -o -printf '%p %m %y\n' -type f -exec sha256sum {} + | sort) | sha256sum; }
secret_from() { jq -n --arg p "$(base64 -w0 < "$1/postgres-password")" --arg o "$(base64 -w0 < "$1/owner-password")" --arg a "$(base64 -w0 < "$1/api-password")" --arg w "$(base64 -w0 < "$1/worker-password")" \
  '{data:{"postgres-password":$p,"owner-password":$o,"api-password":$a,"worker-password":$w}}' > "$W/w/secret"; }
initialized() { reset; (ensure_credentials) 2>/dev/null; touch "$W/w/claim"; secret_from "$C"; }
first() {
  reset; (ensure_credentials) 2>/dev/null
  equals "$(credential_problem "$C")" "" >/dev/null && equals "$(sort -u "$C"/* | wc -c) $(stat -c %a "$C" "$C"/* | sort | uniq -c | xargs)" "196 4 600 1 700" && [[ -z $(find "$W/state" -name '.credentials*') ]]
}
check B3 "M03 control: first initialization creates four distinct private passwords" first
unchanged() { initialized; local s; s=$(sums); (ensure_credentials) 2>&1 || return 1; equals "$(sums)" "$s" >/dev/null && echo "files unchanged"; }
check B3 "M03 control: reconciliation keeps valid credentials" unchanged
kept() {  # <expected message> <damage command...>: the whole deployment must stop before any change
  initialized; "${@:2}"; local s rc; s=$(sums)
  set +e; run_deploy; rc=$?; set -e
  ((rc != 0)) && [[ ! -s $W/w/events ]] || { echo "status $rc, events: $(cat "$W/w/events")"; return 1; }
  equals "$(sums)" "$s" >/dev/null || { echo "credential files changed"; return 1; }
  [[ -n $1 ]] || { echo "stopped with status $rc; nothing changed"; return 0; }
  grep -m1 -oF -- "$1" "$W/out" || { cat "$W/out"; return 1; }
}
only_claim() { rm "$W/w/secret"; "$@"; }
only_secret() { rm "$W/w/claim"; "$@"; }
no_objects() { rm "$W/w/claim" "$W/w/secret"; "$@"; }
lookup_fails() { rm -rf "$C"; echo "$1" > "$W/w/fail"; }
swap() { cat "$C/api-password" > "$C/worker-password"; }
truncate_one() { printf 'abc' > "$C/api-password"; }
replace_all() { local r; for r in postgres owner api worker; do openssl rand -hex 24 | tr -d '\n' > "$C/$r-password"; done; }
linked() { mv "$C" "$W/w/c"; ln -s "$W/w/c" "$C"; }
R="Run: make recover-credentials"
check B3 "M03: missing directory" kept "$R" rm -rf "$C"
check B3 "M03: one missing file" kept "worker-password is missing" rm "$C/worker-password"
check B3 "M03: one empty file" kept "api-password is empty" truncate -s 0 "$C/api-password"
check B3 "M03: truncated password" kept "api-password is damaged" truncate_one
check B3 "M03: repeated password" kept "repeats another password" swap
check B3 "M03: file open to others" kept "is not a private regular file" chmod 644 "$C/api-password"
check B3 "M03: linked directory" kept "the directory is missing or unsafe" linked
check B3 "M03: valid files that differ from the cluster" kept "differ from those of the existing database" replace_all
check B3 "M03: the volume alone proves an existing database" kept "$R" only_claim rm -rf "$C"
check B3 "M03: the Secret alone proves an existing database" kept "$R" only_secret rm -rf "$C"
STACKED() { STACK=reference; rm -rf "$C"; }
check B3 "M03: a recorded deployment proves an existing database" kept "$R" no_objects STACKED
check B3 "M03: a failed volume lookup is not a first initialization" kept "" lookup_fails persistentvolumeclaim
check B3 "M03: a failed Secret lookup is not a first initialization" kept "" lookup_fails 'get secret'
check B3 "M03: damaged files without any database are not replaced silently" kept "No database exists yet" no_objects truncate_one

# --- new resource definitions -------------------------------------------------------
# kubectl gives up at once on a definition without conditions, as it is right after apply.
new_definition() (  # <failures before it is established>
  echo "$1" > "$W/left"
  # shellcheck disable=SC2329  # called by crds_established
  kc() { local n; n=$(< "$W/left"); ((n == 0)) || { echo $((n - 1)) > "$W/left"; echo "error: .status.conditions accessor error" >&2; return 1; }; }
  # shellcheck disable=SC2329  # called by wait_for
  sleep() { SECONDS=$((SECONDS + 1)); }
  crds_established crd/x 2>&1
)
check B3 "a definition without conditions is waited for" new_definition 2
check B3 "a definition that is never established stops the installation" refuses "timed out after 60s" new_definition 999
