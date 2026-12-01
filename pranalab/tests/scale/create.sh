#!/usr/bin/env bash
# Test 1: create N Sandboxes at once with no warm pool and time each one from
# its create call to Ready.
#
#   ./create.sh N            N = 75, 300 or 1000
#   KEEP=1 ./create.sh N     leave the sandboxes (then run ./exec.sh --run <run ID>)
#
# The load generator runs on the system pool and talks only to the API server.
# Results: results/create-N-<time>/ with create.summary.json (latencies),
# create.objects.jsonl (one timeline per sandbox), apf-diff.txt (the APF
# counters' change over the run), nodes-watch.log (when the autoscaler added
# nodes) and top.log (controller and router CPU and memory).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
n=${1:?usage: create.sh N}
require_poc_context
start_run "create-$n"
setup_loadgen
record_nodes before
apf_snapshot before
start_monitors
trap 'stop_monitors' EXIT
loadgen_job create system create -kind=sandbox -n="$n" -run="$RUN_ID" -template="$TEMPLATE" -timeout=40m || true
apf_snapshot after
apf_diff
record_nodes after
k -n "$NS" get pods -l "$RUN_LABEL=$RUN_ID" -o wide >"$RESULTS/pods.txt"
jq -c '{ready, notReady, createErrors, createCallsDoneMs, allReadyMs, p50: .createToReadyMs.p50, p90: .createToReadyMs.p90, p99: .createToReadyMs.p99}' "$RESULTS/create.summary.json" >&2 || true
if [ "${KEEP:-0}" = 1 ]; then
  log "keeping run $RUN_ID"
  echo "$RUN_ID"
else
  delete_run
fi
