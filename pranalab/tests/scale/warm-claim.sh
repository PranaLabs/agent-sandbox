#!/usr/bin/env bash
# Test 2: fill the gvisor-tiny SandboxWarmPool to 50, then create 50
# SandboxClaims at once and time each from its create call to Ready.
# Sets the pool back to 0 replicas at the end.
#
#   ./warm-claim.sh          WARM=50 by default
set -euo pipefail
source "$(dirname "$0")/lib.sh"
warm=${WARM:-50}
require_poc_context
start_run "warm-$warm"
setup_loadgen
record_nodes before
start_monitors
restore_pool() {
  stop_monitors
  k -n "$NS" patch sandboxwarmpool "$TEMPLATE" --type=merge -p '{"spec":{"replicas":0}}' >/dev/null || true
}
trap restore_pool EXIT
t0=$(date +%s)
k -n "$NS" patch sandboxwarmpool "$TEMPLATE" --type=merge -p "{\"spec\":{\"replicas\":$warm}}" >/dev/null
log "waiting for $warm warm sandboxes"
until [ "$(k -n "$NS" get sandboxwarmpool "$TEMPLATE" -o jsonpath='{.status.readyReplicas}')" = "$warm" ]; do sleep 5; done
echo "pool_fill_seconds=$(( $(date +%s) - t0 ))" >"$RESULTS/pool-fill.txt"
log "pool full after $(( $(date +%s) - t0 ))s"
sleep 20  # let the pool settle so the claims meet a quiet controller
apf_snapshot before
loadgen_job claim system create -kind=claim -n="$warm" -run="$RUN_ID" -warmpool="$TEMPLATE" -timeout=15m || true
apf_snapshot after
apf_diff
record_nodes after
jq -c '{ready, notReady, createErrors, p50: .createToReadyMs.p50, p90: .createToReadyMs.p90, p99: .createToReadyMs.p99, max: .createToReadyMs.max}' "$RESULTS/claim.summary.json" >&2 || true
# Drop the pool to zero first, so deleting the claims does not refill it.
k -n "$NS" patch sandboxwarmpool "$TEMPLATE" --type=merge -p '{"spec":{"replicas":0}}' >/dev/null
delete_run
