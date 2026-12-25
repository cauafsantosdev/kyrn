#!/usr/bin/env bash
# B4: at least 100 jobs through the gateway, retries, uniqueness, persistence.
# With --replace-database the database Pod is replaced before the final read-back.
# That is a deliberate interruption and never follows from the environment.
# shellcheck source=tests/workload/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
case ${1:-} in '') REPLACE_DATABASE=0 ;; --replace-database) REPLACE_DATABASE=1 ;; *) die "unknown argument: $1" ;; esac
N=${JOBS:-120} PARALLEL=${PARALLEL:-12}
RUN=e2e-$(printf '%04x%04x' $RANDOM $RANDOM)
W=$(mktemp -d); trap 'rc=$?; rm -rf "$W"; exit "$rc"' EXIT
export API API_HOST HTTP_PORT RUN W
export -f api_curl submit payload expected fetch_result job_field

# bounded <function>: run it for 1..N with at most PARALLEL at a time.
bounded() { export -f "${1?}"; seq "${2:-$N}" | xargs -P "$PARALLEL" -I{} bash -c 'set -euo pipefail; '"$1"' {}'; }
one_submit() { submit "$RUN-$1" "$(payload "$1")" > "$W/$1.submit"; }
all_created() {
  bounded one_submit
  equals "$(cat "$W"/*.submit | cut -d' ' -f1 | sort | uniq -c | xargs)" "$N 201" >/dev/null || { cat "$W"/*.submit | cut -d' ' -f1 | sort | uniq -c; return 1; }
  equals "$(cat "$W"/*.submit | cut -d' ' -f2 | sort -u | wc -l)" "$N" >/dev/null && echo "$N distinct jobs, concurrency $PARALLEL"
}
one_result() {
  local id got; id=$(cut -d' ' -f2 "$W/$1.submit")
  for _ in $(seq 120); do
    [[ $(job_field "$id" status) == succeeded ]] && break; sleep 0.5
  done
  got=$(fetch_result "$id")
  [[ $got == "$(expected "$1")" ]] || { echo "job $1: got '$got', expected '$(expected "$1")'"; return 1; }
}
all_correct() { bounded one_result && echo "$N results match independently computed values"; }
one_retry() { [[ $(submit "$RUN-$1" "$(payload "$1")") == "200 $(cut -d' ' -f2 "$W/$1.submit")" ]]; }
retries() { bounded one_retry 30 && echo "30 retries returned the original jobs"; }
conflict() { equals "$(submit "$RUN-1" "$(payload 2)")" "409 idempotency_conflict"; }
invalid() { equals "$(submit "$RUN-x" '{"observations":["1"]}')" "400 invalid_payload"; }
unique() {
  equals "$(psql_admin "SELECT count(*), count(DISTINCT j.idempotency_key), count(r.job_id), count(*) FILTER (WHERE j.status = 'succeeded')
    FROM jobs j LEFT JOIN job_results r ON r.job_id = j.id WHERE j.idempotency_key LIKE '$RUN-%'")" "$N|$N|$N|$N"
}
check B4 "submit $N jobs under bounded concurrency" all_created
check B4 "every result is correct" all_correct
check B4 "retried submissions are idempotent" retries
check B4 "conflicting payload is rejected" conflict
check B4 "invalid payload is rejected" invalid
check B4 "one authoritative result per key" unique
detects_wrong() { local got; got=$(fetch_result "$(cut -d' ' -f2 "$W/1.submit")"); equals "$got" "$(expected 1)" >/dev/null && differs "$got" '^4 -?[0-9]+ [0-9]+ [0-9]+$' "$(expected 2)"; }
check B4 "control: comparison detects a wrong value" detects_wrong

if ((REPLACE_DATABASE)); then
  ids() { kc -n kyrn-data get pvc data-postgres-0 -o jsonpath='{.metadata.uid} {.spec.volumeName}'; }
  pod_uid() { kc -n kyrn-data get pod postgres-0 -o jsonpath='{.metadata.uid}'; }
  old=$(pod_uid) volume=$(ids) t0=$(mono_ms)
  kc -n kyrn-data delete pod postgres-0 --wait=false >/dev/null
  replaced() { [[ $(pod_uid) != "$old" ]] && kc -n kyrn-data wait --for=condition=Ready pod/postgres-0 --timeout=1s >/dev/null; }
  check B4 "database Pod replaced" eventually 120 replaced
  check B4 "same claim and volume" equals "$(ids)" "$volume"
  api_back() { [[ $(api_curl -o /dev/null -w '%{http_code}' "$API/v1/jobs?limit=1") == 200 ]]; }
  check B4 "API serves again" eventually 60 api_back
  measured B4 "$t0" "database replacement to API recovery"
  check B4 "all results intact after the replacement" all_correct
  check B4 "still one result per key" unique
fi
