#!/usr/bin/env bash
# O5: CPU overcommit.
#
#   tests/overcommit/o5-cpu-overcommit.sh [--keep]
#
# On one node of POOL (default gvisor) it starts three kinds of sandbox, all
# with a CPU limit of CPU_LIM (default 4):
#   HOT_COUNT (default 12) hot sandboxes, 250m request, each burning 4 CPUs;
#   one probe sandbox, PROBE_REQ (default 2) CPUs requested, burning that many;
#   IDLE_COUNT (default 4) idle sandboxes, 250m request.
# Requests fit the node, but the hot sandboxes want far more CPU than it has.
# It measures the idle sandboxes' kubectl exec latency before and during the
# load, and samples kubectl top every SAMPLE_S seconds for DURATION_S.
#
# Pass: the probe keeps at least its requested CPUs while the hot sandboxes
# share the rest by request, and the idle sandboxes' exec p90 under load stays
# within EXEC_P90_FACTOR (default 1.5) of the baseline. Cross-check throttling
# with container_cpu_cfs_throttled_periods_total (o6-queries.promql).
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

TEMPLATE=${TEMPLATE:-gvisor-burstable}
POOL=${POOL:-gvisor}
CPU_LIM=${CPU_LIM:-4}
HOT_COUNT=${HOT_COUNT:-12}
PROBE_REQ=${PROBE_REQ:-2}
IDLE_COUNT=${IDLE_COUNT:-4}
EXEC_SAMPLES=${EXEC_SAMPLES:-20}
SAMPLE_S=${SAMPLE_S:-15}
DURATION_S=${DURATION_S:-600}
keep=0
[ "${1:-}" = --keep ] && keep=1

require_poc_context
start_run "o5-$POOL"
[ "$keep" = 1 ] || trap cleanup_run EXIT

node="$(ensure_node "$TEMPLATE" "$POOL")"
{
  for i in $(seq 1 "$HOT_COUNT"); do
    render_sandbox "$RUN_ID-hot-$i" "$TEMPLATE" "$node" 250m "$CPU_LIM" 256Mi 512Mi; echo "---"
  done
  render_sandbox "$RUN_ID-probe" "$TEMPLATE" "$node" "$PROBE_REQ" "$CPU_LIM" 256Mi 512Mi; echo "---"
  for i in $(seq 1 "$IDLE_COUNT"); do
    render_sandbox "$RUN_ID-idle-$i" "$TEMPLATE" "$node" 250m "$CPU_LIM" 256Mi 512Mi; echo "---"
  done
} | k apply -f - >/dev/null
for name in $(k -n "$NS" get sandboxes -l "$RUN_LABEL=$RUN_ID" -o name); do
  wait_ready "${name#*/}" >/dev/null
done

# exec_latency TAG: time EXEC_SAMPLES no-op execs into each idle sandbox, in
# milliseconds, one per line in RESULTS/TAG-exec-ms.txt.
exec_latency() {
  local out="$RESULTS/$1-exec-ms.txt" i start
  : >"$out"
  for i in $(seq 1 "$IDLE_COUNT"); do
    for _ in $(seq 1 "$EXEC_SAMPLES"); do
      start=$(date +%s%N)
      k -n "$NS" exec "$(pod_of "$RUN_ID-idle-$i")" -c workload -- true
      echo $(( ($(date +%s%N) - start) / 1000000 )) >>"$out"
    done
  done
}
p90() { sort -n "$1" | awk '{a[NR] = $1} END {print a[int(NR * 0.9 + 0.5)]}'; }

exec_latency baseline
log "loading $HOT_COUNT hot sandboxes and the probe"
for i in $(seq 1 "$HOT_COUNT"); do burn_cpu "$RUN_ID-hot-$i" "$CPU_LIM"; done
burn_cpu "$RUN_ID-probe" "$PROBE_REQ"
sleep 60
end=$(( $(date +%s) + DURATION_S ))
while [ "$(date +%s)" -lt "$end" ]; do
  { date -u +%FT%TZ; k -n "$NS" top pods -l "$RUN_LABEL=$RUN_ID" --no-headers; } >>"$RESULTS/top.log"
  sleep "$SAMPLE_S"
done
exec_latency loaded
kubelet_metrics "$node" loaded
snapshot final

probe_mcpu="$(awk -v p="$RUN_ID-probe" '$1 == p {sub(/m$/, "", $2); s += $2; n++} END {print (n ? int(s / n) : 0)}' "$RESULTS/top.log")"
{
  echo "node=$node"
  echo "probe_request_mcpu=$(awk -v r="$PROBE_REQ" 'BEGIN {print r * 1000}') probe_mean_mcpu=$probe_mcpu"
  echo "exec_p90_ms baseline=$(p90 "$RESULTS/baseline-exec-ms.txt") loaded=$(p90 "$RESULTS/loaded-exec-ms.txt")"
} | tee "$RESULTS/summary.txt"
