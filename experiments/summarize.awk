# Reduce sample.sh output to one JSON object. CPU counters reset when nodes are
# replaced, so only positive increments are added. Stall percentages are shares
# of wall time; the peak is the worst interval between two samples.
BEGIN { FS = "," }
function share(col, name) {
  if ($col != "" && prev[col] != "") { d = ($col - prev[col]) / 10 / dt; if (d > peak[name]) peak[name] = d }
  if (first[col] == "") first[col] = $col; prev[col] = $col; last[col] = $col
}
function mean(col) { return ms ? (last[col] - first[col]) / 10 / ms : 0 }
NR == 1 { next }
NR == 2 { t0 = $2; a0 = $3; amin = $3; d0 = $7; dmin = $7; r0 = $8; rmin = $8; o0 = $14; i0 = $15; u0 = $16 }
{
  n++; dt = $2 - pt; if (n > 1 && dt > gap) gap = dt; if (dt <= 0) dt = 1
  if ($3 < amin) amin = $3; if ($4 > smax) smax = $4; if ($5 > nmax) nmax = $5
  if ($7 < dmin) dmin = $7; if ($8 < rmin) rmin = $8
  if (n > 1 && $6 > pc) { cpu += $6 - pc; r = ($6 - pc) / 1e3 / dt; if (r > cmax) cmax = r }
  share(9, "cpu"); share(10, "mem"); share(11, "memfull"); share(12, "io"); share(13, "iofull")
  pc = $6; pt = $2; nlast = $5; o = $14; i = $15; u = $16; ms = $2 - t0
}
END {
  if (!n) { print "{\"samples\":0}"; exit }
  printf "{\"seconds\":%d,\"samples\":%d,\"longest_gap_ms\":%d,\"mem_available_start_mib\":%d,\"mem_available_min_mib\":%d,\"node_mem_peak_mib\":%d,\"node_mem_last_mib\":%d,\"swap_peak_mib\":%d,", \
    ms / 1000, n, gap, a0, amin, nmax, nlast, smax
  printf "\"node_cpu_seconds\":%.0f,\"node_cpu_peak_cores\":%.1f,\"docker_disk_growth_peak_mib\":%d,\"root_disk_growth_peak_mib\":%d,", cpu / 1e6, cmax, d0 - dmin, r0 - rmin
  printf "\"stall_mean_percent\":{\"cpu\":%.1f,\"memory\":%.1f,\"io\":%.1f},\"stall_peak_percent\":{\"cpu\":%.0f,\"memory\":%.0f,\"memory_full\":%.0f,\"io\":%.0f,\"io_full\":%.0f},", \
    mean(9), mean(10), mean(12), peak["cpu"], peak["mem"], peak["memfull"], peak["io"], peak["iofull"]
  printf "\"oom_kills\":%d,\"swap_in_pages\":%d,\"swap_out_pages\":%d}\n", o - o0, i - i0, u - u0
}
