#!/usr/bin/env bash
# Reconcile the evidence of several runs: every run.json below the given
# directories must have passed on the same sources, and every gate needs results.
# Usage: consolidate.sh <evidence directory>...
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
(($# > 0)) || die "usage: consolidate.sh <evidence directory>..."
mapfile -t runs < <(find "$@" -name run.json | LC_ALL=C sort)
((${#runs[@]} > 0)) || die "no runs found"
current=$(source_fingerprint) rc=0
for r in "${runs[@]}"; do
  # The summary in run.json is recomputed from the individual results.
  line=$(jq -r --arg file "${r%/run.json}" --arg now "$current" --slurpfile all "${r%/run.json}/results.jsonl" '
    . as $run | ($all|group_by(.status)|map("\(.[0].status)=\(length)")|join(" ")) as $sum
    | [ (if .exit_status!=0 then "exit status \(.exit_status)" else empty end),
        (if .source_fingerprint!=$now then "other sources" else empty end),
        (if .sources_unchanged!=true then "sources changed during the run" else empty end),
        (if .summary!=$sum then "summary differs from results" else empty end),
        (if any($all[]; .run!=$run.run) then "results of another run" else empty end),
        (if any($all[]; .status!="PASS" and .status!="SKIP" and .status!="INFO") then "failed checks" else empty end)] as $p
    | "\(if ($p|length)==0 then "ok  " else "BAD " end) \(.run)  \(.started)  \(.seconds)s  \($sum)  \($p|join(", "))"' "$r")
  echo "$line"; [[ $line == ok* ]] || rc=1
done
for r in "${runs[@]}"; do cat "${r%/run.json}/results.jsonl"; done | jq -rs --arg want "A1 A2 A3 A4 A5 A6 A7 B1 B2 B3 B4 B5 B6 B7" '
  . as $r | $want|split(" ")[] as $g | [$r[]|select(.gate==$g)] as $x
  | "\($g)  \(if ($x|length)==0 then "MISSING" else ($x|group_by(.status)|map("\(.[0].status)=\(length)")|join(" ")) end)"'
echo "sources  $current"
exit "$rc"
