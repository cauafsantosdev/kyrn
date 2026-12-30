#!/usr/bin/env bash
# Open-loop availability probe. A request starts at every interval, whether or
# not earlier ones have finished, so a slow answer cannot hide an outage.
#   prober.sh run <samples> <interval ms> <command...>   the command prints a status;
#                                    PROBE_N holds the number of the request
#   prober.sh summary <samples> <interval ms>
# Samples: "start <n> <monotonic ms> <UTC>", "result <n> <status> <duration ms>"
# and a final "end <number started>". The summary exits with 75 (inconclusive)
# if starts are missing or late, a result is missing, or the end is missing:
# an interrupted probe must never look like uninterrupted service.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../../scripts/lib.sh"

run() {
  local file=$1 interval=$2 n=0 begin now stop=0; shift 2
  [[ ! -s $file ]] || die "samples already exist: $file"
  trap 'stop=1' TERM INT
  one() {
    local t status; t=$(mono_ms)
    status=$(PROBE_N=$n "$@" 2>/dev/null) || status=${status:-error}
    echo "result $n ${status:-empty} $(($(mono_ms) - t))" >> "$file"
  }
  begin=$(mono_ms)
  while ((stop == 0)); do
    printf 'start %d %d %(%FT%TZ)T\n' "$n" "$(mono_ms)" -1 >> "$file"
    one "$@" &
    n=$((n + 1)) now=$(mono_ms)
    now=$((begin + n * interval - now))
    ((now <= 0)) || sleep "$(printf '%d.%03d' $((now / 1000)) $((now % 1000)))" || true
  done
  while [[ -n $(jobs -pr) ]]; do wait || true; done
  echo "end $n" >> "$file"
}

summary() {
  awk -v interval="$2" '
    $1 == "start"  { if (n && $3 - last > 5 * interval) gap = $3 - last; if ($2 != n) bad = "starts out of order"; at[$2] = $3; last = $3; n++ }
    $1 == "result" { if ($2 in status) bad = "two results for one request"; status[$2] = $3; if ($4 > slow) slow = $4 }
    $1 == "end"    { ended = 1; if ($2 != n) bad = "starts are missing" }
    END {
      for (i = 0; i < n; i++) {
        if (!(i in status)) { bad = "request " i " has no result"; break }
        if (status[i] == "200") { start = ""; continue }
        failed++; kinds[status[i]]++
        if (start == "") { start = at[i]; windows++ }
        if (at[i] - start + interval > longest) longest = at[i] - start + interval
      }
      if (!n) bad = "no samples"; else if (!ended) bad = "the probe did not end regularly"; else if (gap) bad = "no request was started for " gap " ms"
      if (bad) { print "inconclusive: " bad; exit 75 }
      printf "%d requests in %d ms, %d failed in %d window(s), longest %d ms, slowest answer %d ms", n, last - at[0], failed, windows, longest, slow
      for (k in kinds) printf ", status %s: %d", k, kinds[k]; print ""
    }' "$1"
}

case ${1:-} in
  run) run "${@:2}" ;;
  summary) summary "$2" "$3" || exit $? ;;
  *) die "usage: prober.sh run|summary <samples> <interval ms> [command...]" ;;
esac
