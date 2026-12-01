#!/usr/bin/env bash
# Test 4: the exec data path under the Ray load model. Each sandbox loops: run
# `echo; sleep 1` through the router to sandboxd's ProcessService.Start, on
# every fifth round read a file through sandboxd's REST API, then think for
# 3 to 7 seconds.
#
#   ./exec.sh N                          create N Sandboxes, drive them, delete them
#   ./exec.sh N <run ID>                 drive N of an existing run (create.sh with KEEP=1)
#   DURATION=5m CONNS=32 ./exec.sh N     the defaults
#   EXEC_ARGS="-cmd=echo -think-min=0 -think-max=0" ./exec.sh N RUN
#                                        a closed loop with no think time, to find the router's ceiling
#
# The load generator runs as a runc Pod with 3 CPUs requested on a sandbox
# pool node, away from the system nodes where the router runs. Its own CPU use
# is in exec.summary.json (driverCPUCores) and top.log.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
n=${1:?usage: exec.sh N [RUN_ID]}
existing=${2:-}
require_poc_context
start_run "exec-$n"
setup_loadgen
record_nodes before
start_monitors
trap 'stop_monitors' EXIT
target=$RUN_ID
if [ -n "$existing" ]; then
  target=$existing
else
  loadgen_job create system create -kind=sandbox -n="$n" -run="$RUN_ID" -template="$TEMPLATE" -timeout=40m || true
fi
k -n "$NS" get deploy -n agent-sandbox-system -o wide >"$RESULTS/deployments.txt" 2>/dev/null || true
k -n agent-sandbox-system get pods -o wide >"$RESULTS/system-pods.txt"
# shellcheck disable=SC2086 # EXEC_ARGS holds several flags
loadgen_job exec sandbox exec -run="$target" -limit="$n" -duration="${DURATION:-5m}" -conns="${CONNS:-32}" ${EXEC_ARGS:-} || true
record_nodes after
jq -c '{sandboxes, requestsPerS, roundsPerS, errors, startP50: .startToInitMs.p50, startP99: .startToInitMs.p99, execP50: .execCallMs.p50, execP99: .execCallMs.p99, readP50: .readMs.p50, readP99: .readMs.p99, driverCPUCores}' "$RESULTS/exec.summary.json" >&2 || true
if [ -n "$existing" ]; then
  k -n "$NS" delete jobs -l "$RUN_LABEL=$RUN_ID" --wait=false >/dev/null 2>&1 || true
  log "left the sandboxes of $existing in place"
else
  delete_run
fi
