#!/usr/bin/env bash
# Summarize a run's top.log: per Pod, the number of samples and the mean and
# peak CPU (millicores) and peak memory (MiB).
#   ./top-summary.sh results/<run>/top.log
awk '{
  pod = $3; cpu = $4; mem = $5; sub(/m$/, "", cpu); sub(/Mi$/, "", mem)
  n[pod]++; sum[pod] += cpu
  if (cpu + 0 > peak[pod]) peak[pod] = cpu + 0
  if (mem + 0 > mpeak[pod]) mpeak[pod] = mem + 0
} END {
  for (p in n) printf "%-50s samples=%-3d cpu_mean=%dm cpu_peak=%dm mem_peak=%dMi\n", p, n[p], sum[p] / n[p], peak[p], mpeak[p]
}' "${1:?usage: top-summary.sh TOP_LOG}" | sort
