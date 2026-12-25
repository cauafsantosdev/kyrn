#!/usr/bin/env bash
# Sample host pressure and node resource use every two seconds until terminated.
# Usage: sample.sh <cluster> <output.csv>
# Node memory comes from each outer container's cgroup, so Pods are counted once.
# Pressure columns are the kernel's cumulative stall times (PSI) in microseconds.
# They cover the whole host: they show that something was slow, not who caused it.
# Exits with status 3 when MemAvailable stays below 4 GiB for 30 seconds.
set -Eeuo pipefail
cluster=$1 out=$2 low_since=''
docker_root=$(docker info -f '{{.DockerRootDir}}')
echo "epoch,mono_ms,mem_available_mib,swap_used_mib,node_mem_mib,node_cpu_usec,docker_free_mib,root_free_mib,cpu_some_us,mem_some_us,mem_full_us,io_some_us,io_full_us,oom_kills,swap_in_pages,swap_out_pages" > "$out"
mono() { local up _; read -r up _ < /proc/uptime; echo $((10#${up/./} * 10)); }
stall() { sed -n "s/^$2 .*total=\([0-9]*\)$/\1/p" "/proc/pressure/$1" 2>/dev/null || true; }
while :; do
  mem=0 cpu=0
  for id in $(docker ps -q --no-trunc --filter "label=io.x-k8s.kind.cluster=$cluster"); do
    cg=/sys/fs/cgroup/system.slice/docker-$id.scope
    [[ -r $cg/memory.current ]] || continue
    m=$(< "$cg/memory.current") || continue
    f=$(awk '$1=="inactive_file"{print $2}' "$cg/memory.stat") || continue
    c=$(awk '$1=="usage_usec"{print $2}' "$cg/cpu.stat") || continue
    mem=$((mem + (m - f) / 1048576)) cpu=$((cpu + c))
  done
  read -r avail swap < <(awk '/^MemAvailable/{a=$2}/^SwapTotal/{t=$2}/^SwapFree/{f=$2}END{print int(a/1024), int((t-f)/1024)}' /proc/meminfo)
  read -r oom pin pout < <(awk '$1=="oom_kill"{o=$2}$1=="pswpin"{i=$2}$1=="pswpout"{u=$2}END{print o+0, i+0, u+0}' /proc/vmstat)
  now=$(mono)
  echo "$(date +%s),$now,$avail,$swap,$mem,$cpu,$(df -BM --output=avail "$docker_root" | tail -1 | tr -dc 0-9),$(df -BM --output=avail / | tail -1 | tr -dc 0-9),$(stall cpu some),$(stall memory some),$(stall memory full),$(stall io some),$(stall io full),$oom,$pin,$pout" >> "$out"
  if ((avail >= 4096)); then low_since=''; else low_since=${low_since:-$now}; fi
  [[ -z $low_since ]] || ((now - low_since < 30000)) || { echo "MemAvailable below 4 GiB for 30 s" >&2; exit 3; }
  sleep 2
done
