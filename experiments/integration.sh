#!/usr/bin/env bash
# B3 to B6 on one disposable instance of its own, created from this checkout:
# deploy, verify, interrupt, repeat, remove.
# Usage: integration.sh <profile>
# shellcheck source=experiments/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
profile=${1:-full}
require_local_docker
unset EVIDENCE_DIR
evidence_open "integration-$profile" "experiments/integration.sh $profile"
OUT=$EVIDENCE_DIR RC=1; unset EVIDENCE_DIR
finish() { stop_sampler; EVIDENCE_DIR=$OUT evidence_close "$RC"; exit "$EVIDENCE_STATUS"; }
trap finish EXIT
cd "$KYRN_ROOT" || exit
INSTANCE=$(random_name i) HTTP_PORT=$(random_port)
export INSTANCE PROFILE=$profile HTTP_PORT
start_observation "kyrn-$INSTANCE" "$OUT"
check B3 "$INSTANCE: created" quietly "$OUT/up.log" bootstrap/up.sh
sed -n 's/^INSTANCE_ID=//p' "$KYRN_STATE_ROOT/instances/$INSTANCE/instance.env" > "$OUT/instance-id"
check B3 "$INSTANCE: workload deployed" quietly "$OUT/deploy.log" bootstrap/deploy.sh
check B5 "$INSTANCE: undisturbed groups" quietly "$OUT/verify.log" env EVIDENCE_DIR="$OUT/verify" tests/verify.sh
check B6 "$INSTANCE: interrupting groups" quietly "$OUT/disruptive.log" env EVIDENCE_DIR="$OUT/disruptive" tests/verify.sh disruptive
check B4 "$INSTANCE: undisturbed groups after the interruptions" quietly "$OUT/verify-again.log" env EVIDENCE_DIR="$OUT/verify-again" tests/verify.sh
check A6 "$INSTANCE: repeated setup and deployment" quietly "$OUT/repeat.log" env EVIDENCE_DIR="$OUT/repeat" tests/verify.sh repeat
"$KYRN_ROOT/experiments/controllers.sh" list "$KYRN_STATE_ROOT" > "$OUT/own-controllers"
check B7 "$INSTANCE: sampler still running" sampler_alive
kept() { refuses "nothing was removed" bootstrap/down.sh; }
check B7 "$INSTANCE: removal needs confirmation" kept
check B7 "$INSTANCE: removed after confirmation" quietly "$OUT/down.log" env CONFIRM="$INSTANCE" bootstrap/down.sh
stop_sampler
check B7 "unrelated objects preserved" tests/snapshot.sh compare "$OUT/before"
check B7 "resource samples are complete" resources
RC=0
jq -cn --arg i "$INSTANCE" --arg id "$(< "$OUT/instance-id")" --arg p "$profile" --argjson r "$(resources)" --argjson n "$(neighbours)" \
  '{instance:$i,instance_id:$id,profile:$p,neighbour_changes:$n,resources:$r}' | tee "$OUT/summary.json"
