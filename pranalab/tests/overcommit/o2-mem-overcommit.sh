#!/usr/bin/env bash
# O2: memory overcommit that stays within physical memory.
#
#   tests/overcommit/o2-mem-overcommit.sh [--keep]
#
# Fills one node of POOL (default gvisor) with as many sandboxes as their
# memory requests admit. Each has a MEM_REQ_MIB request (default 1024) and a
# MEM_LIM_MIB limit (default 3072), so the limits add up to about three times
# the node's memory. Each sandbox then holds USE_MIB (default 512), below its
# request, so real usage stays inside physical memory. Records the count and
# node memory, waits SETTLE_S (default 300) and records again.
#
# Pass: every sandbox stays Running with no restarts, and the count is at
# least twice the number that would fit if the scheduler packed by limit.
#
# --keep leaves the sandboxes in place; o3-mem-pressure.sh does not need it,
# because it runs this fill itself.
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

TEMPLATE=${TEMPLATE:-gvisor-burstable}
POOL=${POOL:-gvisor}
MEM_REQ_MIB=${MEM_REQ_MIB:-1024}
MEM_LIM_MIB=${MEM_LIM_MIB:-3072}
USE_MIB=${USE_MIB:-512}
HEADROOM_MIB=${HEADROOM_MIB:-1024}
SETTLE_S=${SETTLE_S:-300}
keep=0
[ "${1:-}" = --keep ] && keep=1

require_poc_context
start_run "o2-$POOL"
[ "$keep" = 1 ] || trap cleanup_run EXIT

node="$(ensure_node "$TEMPLATE" "$POOL")"
count="$(fill_node "$TEMPLATE" "$node" 100m 2 "$MEM_REQ_MIB" "$MEM_LIM_MIB" "$HEADROOM_MIB")"
by_limit=$(( ($(node_allocatable_mib "$node") - HEADROOM_MIB) / MEM_LIM_MIB ))

log "each sandbox holds ${USE_MIB}MiB"
while read -r name; do hold_mem "$name" "$USE_MIB"; done <"$RESULTS/sandboxes.txt"
sleep 60
snapshot loaded
kubelet_metrics "$node" loaded
sleep "$SETTLE_S"
snapshot settled
kubelet_metrics "$node" settled

restarts="$(awk -F'\t' '{split($5, a, " "); s += a[1]} END {print s + 0}' "$RESULTS/settled-terminations.tsv")"
not_running="$(awk -F'\t' '$3 != "Running"' "$RESULTS/settled-terminations.tsv" | wc -l)"
{
  echo "node=$node"
  echo "sandboxes=$count by_limit=$by_limit density_ratio=$(awk -v a="$count" -v b="$by_limit" 'BEGIN {printf "%.2f", (b ? a / b : 0)}')"
  echo "restarts=$restarts not_running=$not_running"
  echo "node_conditions=$(node_conditions "$node")"
} | tee "$RESULTS/summary.txt"
