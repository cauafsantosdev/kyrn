#!/usr/bin/env bash
# Record how etcd copes with the disk of the host, every ten seconds until stopped.
# Usage: etcd.sh <cluster> <output.csv>         record
#        etcd.sh --summary <output.csv> [epoch] summarize, optionally from a time on
# The latency columns are the upper bounds of the histogram buckets that contain the
# 99th percentile of the syncs since the previous line. Counters are cumulative. A
# lost leader after the instance was ready invalidates a run.
set -Eeuo pipefail
if [[ $1 == --summary ]]; then
  awk -F, -v from="${3:-0}" 'NR==1 || $1<from {next} $2=="unreachable" {lost++; next}
    !n++ {l0=$2; f0=$3; r0=$8} {l=$2; f=$3; r=$8; if ($5+0>w) w=$5+0; if ($6+0>c) c=$6+0; if ($7+0>s) s=$7+0}
    END {if (!n) {print "no samples"; exit 1}
      printf "samples=%d unreachable=%d leader_changes=%d failed_proposals=%d control_plane_restarts=%d worst_p99_wal_fsync=%ss worst_p99_commit=%ss slow_syncs_over_0.5s=%d\n", n, lost, l-l0, f-f0, r-r0, w, c, s}' "$2"
  exit
fi
node=$1-control-plane out=$2 previous=''
echo "epoch,leader_changes,failed_proposals,wal_syncs,wal_fsync_p99_s,commit_p99_s,wal_syncs_over_512ms,control_plane_restarts,data_filesystem" > "$out"
filesystem=$(docker exec "$node" stat -f -c %T /var/lib/etcd)
trap 'exit 0' TERM INT
while :; do
  now=$(date +%s)
  if metrics=$(docker exec "$node" curl -fsS -m 5 http://127.0.0.1:2381/metrics 2>/dev/null) &&
    restarts=$(docker exec "$node" crictl ps -a -o json 2>/dev/null | jq '[.containers[]|select(.metadata.name|IN("etcd","kube-apiserver","kube-controller-manager","kube-scheduler"))|.metadata.attempt]|add'); then
    line=$({ printf '%s\n' "$previous" | sed 's/^/P /'; printf '%s\n' "$metrics" | sed 's/^/N /'; } | awk '
      function p99(h,   i, total, bound) { total=now[h,"+Inf"]-old[h,"+Inf"]; if (total<=0) return 0
        for (i=1; i<=count[h]; i++) { bound=order[h,i]; if (now[h,bound]-old[h,bound] >= total*0.99) return bound } return "+Inf" }
      $2 ~ /^etcd_disk_(wal_fsync|backend_commit)_duration_seconds_bucket/ { h=($2 ~ /wal/)?"wal":"commit"; match($2, /le="[^"]*"/); b=substr($2, RSTART+4, RLENGTH-5)
        if ($1=="N") { now[h,b]=$3; order[h,++count[h]]=b } else old[h,b]=$3; next }
      $1=="N" && $2=="etcd_server_leader_changes_seen_total" { leaders=$3 }
      $1=="N" && $2=="etcd_server_proposals_failed_total" { failed=$3 }
      END { printf "%d,%d,%d,%s,%s,%d", leaders, failed, now["wal","+Inf"], p99("wal"), p99("commit"), now["wal","+Inf"]-now["wal","0.512"] }')
    echo "$now,$line,$restarts,$filesystem" >> "$out"; previous=$(grep '_duration_seconds_bucket' <<<"$metrics" | grep '^etcd_disk')
  else echo "$now,unreachable" >> "$out"; fi
  sleep 10 & wait $!
done
