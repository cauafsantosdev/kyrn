#!/usr/bin/env bash
# Consecutive independent foundation lifecycles, each on a fresh identity.
# Usage: foundation-cycles.sh <profile> <count>
# Every cycle: preflight, create, verify, repeat setup, remove twice, and
# compare unrelated Docker objects. The first failure stops the run and leaves
# the instance for diagnosis.
# shellcheck source=experiments/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
profile=${1:-full} count=${2:-3}
profile_gate=A2; [[ $profile == full ]] || profile_gate=A7
require_local_docker
unset EVIDENCE_DIR
evidence_open "cycles-$profile" "experiments/foundation-cycles.sh $profile $count"
OUT=$EVIDENCE_DIR; unset EVIDENCE_DIR
RC=1
finish() { stop_sampler; EVIDENCE_DIR=$OUT evidence_close "$RC"; exit "$EVIDENCE_STATUS"; }
trap finish EXIT
cd "$KYRN_ROOT"
warm() { if [[ -d $KYRN_CACHE/images ]] && docker image inspect "$KIND_NODE_IMAGE" >/dev/null 2>&1; then echo warm; else echo cold; fi; }

for ((n = 1; n <= count; n++)); do
  INSTANCE=$(random_name "q$n-") HTTP_PORT=$(random_port)
  export INSTANCE PROFILE=$profile HTTP_PORT
  D=$OUT/$INSTANCE; mkdir -m 700 "$D"
  step() { local gate=$1 what=$2; shift 2; check "$gate" "cycle $n ($INSTANCE): $what" "$@"; }
  cache=$(warm) state=$KYRN_STATE_ROOT/instances/$INSTANCE t0=$(mono_ms)
  start_observation "kyrn-$INSTANCE" "$D"
  step "$profile_gate" "created from nothing ($cache image cache)" quietly "$D/up.log" bootstrap/up.sh
  id=$(sed -n 's/^INSTANCE_ID=//p' "$state/instance.env") t1=$(mono_ms)
  step A3 "network, storage and metrics verified" quietly "$D/verify.log" env EVIDENCE_DIR="$D/verify" tests/verify.sh
  t2=$(mono_ms)
  step A6 "repeated setup verified" quietly "$D/repeat.log" env EVIDENCE_DIR="$D/repeat" tests/verify.sh repeat
  t3=$(mono_ms)
  "$KYRN_ROOT/experiments/controllers.sh" list "$KYRN_STATE_ROOT" > "$D/own-controllers"
  own=$(awk '{s[$2] += $4} END {printf "{\"restarts\":%d,\"leader_changes\":%d}", s["restarts"], s["leader_changes"]}' "$D/own-controllers")
  step "$profile_gate" "sampler still running" sampler_alive
  step "$profile_gate" "removed" quietly "$D/down.log" bootstrap/down.sh
  again() { local o; o=$(bootstrap/down.sh 2>&1); echo "$o" >> "$D/down.log"; grep -o 'does not exist; nothing to remove' <<<"$o"; }
  step A6 "second removal finds nothing" again
  t4=$(mono_ms)
  stop_sampler
  step "$profile_gate" "unrelated objects preserved" tests/snapshot.sh compare "$D/before"
  gone() { [[ ! -e $state && ! -L $state ]] && echo "no private state left"; }
  step "$profile_gate" "private state removed" gone
  step "$profile_gate" "resource samples are complete" resources
  jq -cn --arg i "$INSTANCE" --arg id "$id" --arg p "$profile" --arg c "$cache" --argjson own "$own" --argjson neighbours "$(neighbours)" \
    --argjson up $((t1 - t0)) --argjson v $((t2 - t1)) --argjson r $((t3 - t2)) --argjson d $((t4 - t3)) \
    --slurpfile checks <(cat "$D"/{verify,repeat}/results.jsonl | jq -s 'group_by(.status)|map({(.[0].status):length})|add') --argjson res "$(resources)" \
    '{cycle:$i,instance_id:$id,profile:$p,cache:$c,ms:{up:$up,verify:$v,repeat:$r,down_twice:$d},checks:$checks[0],controllers:$own,neighbour_changes:$neighbours,resources:$res}' |
    tee -a "$OUT/cycles.jsonl"
done
distinct() { equals "$(jq -r .instance_id "$OUT/cycles.jsonl" | sort -u | wc -l)" "$count"; }
check "$profile_gate" "every cycle had an identity of its own" distinct
RC=0
log "$count consecutive $profile cycles passed; evidence in $OUT"
