#!/usr/bin/env bash
# Shared by the experiments: observation of the host and of its other users.
# shellcheck disable=SC2154
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../tests/lib.sh"
# shellcheck source=tests/evidence.sh
source "$KYRN_ROOT/tests/evidence.sh"
# Instances outside this experiment, for example a permanent one.
OBSERVED_HOME=${OBSERVED_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/kyrn}
SAMPLER=''

start_observation() {  # <cluster> <directory>
  OBSERVED_DIR=$2
  "$KYRN_ROOT/tests/snapshot.sh" save "$2/before"
  "$KYRN_ROOT/experiments/controllers.sh" list "$OBSERVED_HOME" > "$2/neighbours-before"
  "$KYRN_ROOT/experiments/sample.sh" "$1" "$2/resources.csv" 2> "$2/sampler.err" & SAMPLER=$!
}
stop_sampler() { [[ -z $SAMPLER ]] || { kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER"; } || true; SAMPLER=''; }
# The sampler must have run all the time, without a gap of more than 10 s.
sampler_alive() { kill -0 "$SAMPLER" 2>/dev/null || { cat "$OBSERVED_DIR/sampler.err"; return "$INCONCLUSIVE"; }; echo "running"; }
resources() {
  local s; s=$(awk -f "$KYRN_ROOT/experiments/summarize.awk" "$OBSERVED_DIR/resources.csv")
  printf '%s\n' "$s"
  jq -e '.samples > 1 and .longest_gap_ms <= 10000' <<<"$s" >/dev/null || return "$INCONCLUSIVE"
}
# Changes of neighbours are recorded, never judged: the cause is not observable here.
neighbours() {
  "$KYRN_ROOT/experiments/controllers.sh" list "$OBSERVED_HOME" > "$OBSERVED_DIR/neighbours-after"
  "$KYRN_ROOT/experiments/controllers.sh" changes "$OBSERVED_DIR/neighbours-before" "$OBSERVED_DIR/neighbours-after"
}
random_name() { printf '%s%04x%04x' "$1" $RANDOM $RANDOM; }
random_port() { echo $((20000 + RANDOM % 9000)); }
quietly() {  # <log> <command...>: complete output to the log, its last line as the observation
  local log=$1 rc=0; shift
  "$@" > "$log" 2>&1 || rc=$?
  ((rc == 0)) || { tail -20 "$log"; return "$rc"; }
  tail -1 "$log"
}
