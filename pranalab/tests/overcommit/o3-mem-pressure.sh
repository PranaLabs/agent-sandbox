#!/usr/bin/env bash
# O3: memory overcommit that exceeds physical memory, without swap.
#
#   tests/overcommit/o3-mem-pressure.sh [--keep]
#
# Fills one node of POOL as O2 does, with every sandbox holding COLD_MIB
# (default 512, below its request). Then HOT_EVERY (default 2, so every second
# sandbox) sandboxes ramp up to HOT_MIB (default 2816, near the 3Gi limit) in
# STEP_MIB steps every STEP_S seconds. That pushes real usage past the node's
# memory. Every SAMPLE_S seconds for DURATION_S it records the pods' states,
# the events and the node's conditions.
#
# Pass: only hot sandboxes, the ones furthest over their request, are evicted
# or OOMKilled, and each is recorded as Evicted or OOMKilled against its own
# pod; no cold sandbox restarts or is evicted; the node stays Ready.
#
# The same script with TEMPLATE=gvisor-swap-burstable POOL=gvisor-swap is O4's
# pressure half (o4-swap.sh runs it that way).
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

TEMPLATE=${TEMPLATE:-gvisor-burstable}
POOL=${POOL:-gvisor}
MEM_REQ_MIB=${MEM_REQ_MIB:-1024}
MEM_LIM_MIB=${MEM_LIM_MIB:-3072}
COLD_MIB=${COLD_MIB:-512}
HOT_MIB=${HOT_MIB:-2816}
HOT_EVERY=${HOT_EVERY:-2}
STEP_MIB=${STEP_MIB:-256}
STEP_S=${STEP_S:-15}
HEADROOM_MIB=${HEADROOM_MIB:-1024}
SAMPLE_S=${SAMPLE_S:-15}
DURATION_S=${DURATION_S:-900}
keep=0
[ "${1:-}" = --keep ] && keep=1

require_poc_context
start_run "o3-$POOL"
[ "$keep" = 1 ] || trap cleanup_run EXIT

node="$(ensure_node "$TEMPLATE" "$POOL")"
fill_node "$TEMPLATE" "$node" 100m 2 "$MEM_REQ_MIB" "$MEM_LIM_MIB" "$HEADROOM_MIB" >/dev/null

i=0
: >"$RESULTS/hot.txt"
while read -r name; do
  i=$((i + 1))
  if [ $((i % HOT_EVERY)) -eq 0 ]; then
    echo "$name" >>"$RESULTS/hot.txt"
  else
    hold_mem "$name" "$COLD_MIB"
  fi
done <"$RESULTS/sandboxes.txt"
sleep 60
snapshot baseline
kubelet_metrics "$node" baseline

log "ramping $(wc -l <"$RESULTS/hot.txt") hot sandboxes to ${HOT_MIB}MiB"
while read -r name; do ramp_mem "$name" "$HOT_MIB" "$STEP_MIB" "$STEP_S"; done <"$RESULTS/hot.txt"

end=$(( $(date +%s) + DURATION_S ))
n=0
while [ "$(date +%s)" -lt "$end" ]; do
  n=$((n + 1))
  echo "$(date -u +%FT%TZ) $(node_conditions "$node")" >>"$RESULTS/node-conditions.log"
  snapshot "$(printf 'sample-%03d' "$n")"
  sleep "$SAMPLE_S"
done
snapshot final
kubelet_metrics "$node" final
k -n "$NS" get events --field-selector reason=Evicted -o wide >"$RESULTS/evictions.txt" || true

# A sandbox is "hit" when any sample saw its pod evicted or its workload
# restarted. All samples count, because the controller may replace an evicted
# pod before the final snapshot.
cat "$RESULTS"/*-terminations.tsv \
  | awk -F'\t' '$4 == "Evicted" || $5 !~ /^0 / {print $1}' | sort -u >"$RESULTS/hit.txt"
sort "$RESULTS/hot.txt" >"$RESULTS/hot.sorted"
cold_hit="$(comm -23 "$RESULTS/hit.txt" "$RESULTS/hot.sorted" | tr '\n' ' ')"
{
  echo "node=$node"
  echo "hot=$(wc -l <"$RESULTS/hot.txt") hit=$(wc -l <"$RESULTS/hit.txt")"
  echo "cold_sandboxes_hit=${cold_hit:-none}"
  echo "node_not_ready_samples=$(grep -c 'Ready=False\|Ready=Unknown' "$RESULTS/node-conditions.log" || true)"
} | tee "$RESULTS/summary.txt"
