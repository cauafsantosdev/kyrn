#!/usr/bin/env bash
# B6: Pod replacement, dependency outage and worker crash under observation.
# Interrupts the workload. Runs only with the argument --interrupt, which
# "make resilience" passes. Fault settings are removed on exit.
# shellcheck source=tests/workload/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts the workload; use: make resilience INSTANCE=$INSTANCE"
APP=kyrn-app
W=$(mktemp -d) PROBE='' BLOCKED=0
cleanup() {
  local rc=$?
  [[ -z $PROBE ]] || { kill "$PROBE" 2>/dev/null; wait "$PROBE"; } || true
  ((BLOCKED == 0)) || in_netns ip route del blackhole "$db_ip/32" || rc=1
  kc -n kyrn-data scale statefulset/postgres --replicas=1 >/dev/null || rc=1
  kc -n $APP set env deployment/worker KYRN_FAULT_PROCESS_DELAY- KYRN_WORKER_LEASE=15s >/dev/null || rc=1
  resume_gitops reference || rc=1
  rm -rf "$W"; exit "$rc"
}
trap cleanup EXIT
pause_gitops reference

# Continuous external probe, see prober.sh. Its samples are part of the evidence.
status_of() { curl -s --noproxy '*' --connect-timeout 2 -m 3 --resolve "$API_HOST:$HTTP_PORT:127.0.0.1" -o /dev/null -w '%{http_code}' "$1"; }
export -f status_of; export API_HOST HTTP_PORT
INTERVAL=100 SAMPLES=''
start_probe() {  # <name>
  SAMPLES=${EVIDENCE_DIR:-$W}/probe-$1.samples
  "$KYRN_ROOT/tests/workload/prober.sh" run "$SAMPLES" "$INTERVAL" bash -c 'status_of "$1"' - "$API/v1/jobs?limit=1" & PROBE=$!
  sleep 1
}
# An unfinished or patchy probe ends the group as inconclusive.
stop_probe() {  # <description>
  kill -TERM "$PROBE"; wait "$PROBE" || true; PROBE=''
  check B6 "$1" "$KYRN_ROOT/tests/workload/prober.sh" summary "$SAMPLES" "$INTERVAL"
}
ready_endpoints() { kc -n $APP get endpointslices -l kubernetes.io/service-name=api -o json | jq '[.items[].endpoints[]?|select(.conditions.ready)]|length'; }
# "<Pod UID> <restart count>" for every Pod. A replaced Pod has a new UID, so a
# plain sum could hide a restart behind a replacement.
restarts() { kc -n $APP get pods -o json | jq -r '[.items[]|select(.metadata.deletionTimestamp|not)|"\(.metadata.uid) \(.status.containerStatuses[0].restartCount)"]|sort|.[]'; }
no_restart() { local now; now=$(restarts); restarts_unchanged "$1" "$now"; }
replicas=$(kc -n $APP get deployment api -o jsonpath='{.spec.replicas}')
endpoints_are() { equals "$(ready_endpoints)" "$1"; }

check B6 "baseline: all API endpoints ready" eventually 30 endpoints_are "$replicas"

# --- API Pod replacement -------------------------------------------------------
start_probe replacement
before=$(restarts) victim=$(pod_of $APP app.kubernetes.io/name=api)
kc -n $APP get pods -l app.kubernetes.io/name=api -o name | sort > "$W/old"
kc -n $APP delete pod "$victim" --wait=false >/dev/null
new_ready() {
  local fresh; fresh=$(kc -n $APP get pods -l app.kubernetes.io/name=api -o name | sort | comm -13 "$W/old" -)
  [[ -n $fresh ]] && KC_TIMEOUT=5s kc -n $APP wait --for=condition=Ready "$fresh" --timeout=1s
}
check B6 "deleted API Pod is replaced and Ready within 60 s" eventually 60 new_ready
check B6 "endpoints restored" eventually 30 endpoints_are "$replicas"
check B6 "no container restarted during the replacement" no_restart "$before"
sleep 2; stop_probe "external requests during API Pod replacement"

# --- readiness failure of one Pod --------------------------------------------------
# A blackhole route for the database Service inside the Pod's own network
# namespace cuts its path, including open connections. Address translation
# happens outside the Pod, so the Service address is the one to block. Budget:
# two probes 3 s apart, 2 s timeout, plus propagation.
start_probe readiness
victim=$(pod_of $APP app.kubernetes.io/name=api) victim_ip=$(pod_ip $APP "$victim") before=$(restarts)
read -r node pid < <(pod_process $APP "$victim")
db_ip=$(kc -n kyrn-data get service postgres -o jsonpath='{.spec.clusterIP}')
in_netns() { docker exec "$node" nsenter -t "$pid" -n "$@"; }
is_ready() { equals "$(kc -n $APP get endpointslices -l kubernetes.io/service-name=api -o json | jq --arg ip "$1" '[.items[].endpoints[]?|select(.addresses[0]==$ip)|.conditions.ready]|any')" "$2"; }
t0=$(mono_ms)
in_netns ip route add blackhole "$db_ip/32"; BLOCKED=1
check B6 "Pod without a database path leaves the ready endpoints within 20 s" eventually 20 is_ready "$victim_ip" false
measured B6 "$t0" "fault injection to endpoint removal"
check B6 "the other endpoints stay ready" endpoints_are $((replicas - 1))
sleep 2
only_healthy() {
  local i bad=0 seen
  for ((i = 0; i < 60; i++)); do
    seen=$(api_curl -w '\n%{http_code}' "$API/version" | jq -rs '"\(.[0].instance) \(.[1])"')
    [[ $seen == *" 200" && $seen != "$victim "* ]] || bad=$((bad + 1))
  done
  equals "$bad" 0 >/dev/null && echo "60 requests, all served by other Pods"
}
check B6 "gateway sends nothing to the unready Pod" only_healthy
t0=$(mono_ms)
in_netns ip route del blackhole "$db_ip/32"; BLOCKED=0
check B6 "Pod returns to the ready endpoints" eventually 30 is_ready "$victim_ip" true
measured B6 "$t0" "fault removal to endpoint return"
serves_again() { local i; for ((i = 0; i < 20; i++)); do [[ $(api_curl "$API/version" | jq -r .instance) != "$victim" ]] || { echo "receives traffic"; return 0; }; done; return 1; }
check B6 "recovered Pod receives traffic again" eventually 20 serves_again
check B6 "liveness did not restart it" no_restart "$before"
stop_probe "external requests during the single-Pod readiness failure"

# --- dependency outage -----------------------------------------------------------
before=$(restarts)
start_probe outage
kc -n kyrn-data scale statefulset/postgres --replicas=0 >/dev/null
check B6 "database outage removes every ready endpoint within 20 s" eventually 20 endpoints_are 0
outage() { local c; c=$(api_curl -m 1 -o /dev/null -w '%{http_code}' "$API/v1/jobs?limit=1"); [[ $c == 503 ]] && echo "503 in under 1 s"; }
check B6 "gateway fails fast with an explicit error" eventually 15 outage
sleep 40   # longer than the 30 s liveness threshold
check B6 "no container restarted during the outage" no_restart "$before"
kc -n kyrn-data scale statefulset/postgres --replicas=1 >/dev/null
check B6 "endpoints return after recovery" eventually 90 endpoints_are "$replicas"
ok() { equals "$(api_curl -o /dev/null -w '%{http_code}' "$API/v1/jobs?limit=1")" 200; }
check B6 "requests succeed again" eventually 30 ok
stop_probe "external requests during the database outage"
check B6 "no container restarted overall" no_restart "$before"

# --- worker crash during a known job ----------------------------------------------
kc -n $APP set env deployment/worker KYRN_FAULT_PROCESS_DELAY=8s KYRN_WORKER_LEASE=5s >/dev/null
rollout $APP deployment/worker 90s
one_worker() { equals "$(kc -n $APP get pods -l app.kubernetes.io/name=worker -o name | wc -l)" 1; }
check B6 "only the slowed worker remains" eventually 45 one_worker
key=crash-$(printf '%04x%04x' $RANDOM $RANDOM)
read -r code id < <(submit "$key" "$(payload 9)")
check B6 "known job accepted" equals "$code" 201
is_status() { equals "$(job_field "$id" status)" "$1"; }
check B6 "job is being processed" eventually 15 is_status running
pod=$(pod_of $APP app.kubernetes.io/name=worker)
read -r node pid < <(pod_process $APP "$pod")
t0=$(mono_ms)
docker exec "$node" kill -9 "$pid"
crashed() { equals "$(kc -n $APP get pod "$pod" -o jsonpath='{.status.containerStatuses[0].restartCount}')" 1; }
check B6 "worker process was killed and restarted" eventually 45 crashed
check B6 "job completes after lease recovery" eventually 90 is_status succeeded
measured B6 "$t0" "worker crash to durable result"
check B6 "result is correct" equals "$(fetch_result "$id")" "$(expected 9)"
check B6 "one result; first delivery expired, second succeeded" equals \
  "$(psql_admin "SELECT (SELECT count(*) FROM job_results WHERE job_id = '$id'), string_agg(outcome, ',' ORDER BY attempt) FROM job_attempts WHERE job_id = '$id'")" "1|expired,succeeded"
kc -n $APP set env deployment/worker KYRN_FAULT_PROCESS_DELAY- KYRN_WORKER_LEASE=15s >/dev/null
rollout $APP deployment/worker 90s
clean() { equals "$(kc -n $APP get deployment worker -o json | jq -c '[.spec.template.spec.containers[0].env[]|select(.name|test("FAULT"))]|length')" 0; }
check B6 "fault settings removed" clean
