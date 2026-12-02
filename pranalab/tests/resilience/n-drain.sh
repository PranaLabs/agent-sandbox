#!/usr/bin/env bash
# 3.1 and 3.2: drain a node that runs several busy sandboxes with execs in
# flight through the router, first without and then with a PodDisruptionBudget
# from examples/manual-pdb.
#
#   ./n-drain.sh [N]       N sandboxes (default 8) in the gvisor pool
#
# Phase A: N directly created Sandboxes from the gvisor-tiny pod template, the
# first N-2 burning one CPU each. In flight during the drain:
#   - the scale load generator's exec command, looping `sleep 20; echo done`
#     through the router on every sandbox;
#   - two ProcessService.Start streams that print a tick every second for
#     10 minutes (grpc-long-1, grpc-long-2);
#   - a /v1/health probe through the router every 0.5 s.
# kubectl drain runs with --delete-emptydir-data (the sandboxes have emptyDir
# volumes) and the timeline records the Sandboxes and Pods every 2 s.
#
# Phase B: the direct-sandboxes PDB from examples/manual-pdb/README.md is
# applied and the node the sandboxes now run on is drained with a 120 s
# timeout. Then the PDB is deleted and the node uncordoned.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard n-drain
CASE=drain
N=${1:-8}
res_client
loadgen_rbac
node_watch
timeline $CASE

for i in $(seq 1 "$N"); do
  tiny_sandbox "res-drain-$i" $CASE "$(in_pool gvisor)"
  echo ---
done | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=$CASE" 900s
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/a-pods-before.txt"
node="$(node_of res-drain-1)"
log "sandboxes on: $(awk 'NR>1 {print $7}' "$RESULTS/a-pods-before.txt" | sort | uniq -c | tr '\n' ' ')"
k get pods -A --field-selector spec.nodeName="$node" -o wide >"$RESULTS/a-node-pods-before.txt"
k get pods -n "$NS" -l "$CASE_LABEL=$CASE" -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations // {} | to_entries | map(select(.key|test("safe-to-evict"))) | from_entries | tostring), (.metadata.labels | to_entries | map(select(.key|startswith("agents.x-k8s.io"))) | from_entries | tostring)] | @tsv' >"$RESULTS/a-pod-labels.tsv"

for i in $(seq 1 $((N - 2))); do
  k -n "$NS" exec "$(pod_of "res-drain-$i")" -c sandboxd -- sh -c 'nohup sh -c "while :; do :; done" >/dev/null 2>&1 &'
done
loadgen_job_start exec-a exec -run="$RUN_ID" -cmd="sleep 20; echo done" -think-min=1s -think-max=2s \
  -duration=7m -warmup=0s -ramp=5s -conns=4 -read-every=1000000
grpc_bg long-1 res-drain-1 'i=0; while [ $i -lt 600 ]; do i=$((i+1)); echo tick $i; sleep 1; done'
grpc_bg long-2 res-drain-2 'i=0; while [ $i -lt 600 ]; do i=$((i+1)); echo tick $i; sleep 1; done'
probe_start drain-a res-drain-"$N" 0.5
sleep 60
k top pods -n "$NS" -l "$CASE_LABEL=$CASE" >"$RESULTS/a-top.txt" 2>&1 || true

log "phase A: draining $node"
t0=$(now_ms); echo "drain_start_ms=$t0 node=$node" >"$RESULTS/a-drain.txt"
k drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=600s >"$RESULTS/a-drain-output.txt" 2>&1 || echo "drain_rc=$?" >>"$RESULTS/a-drain.txt"
t1=$(now_ms); echo "drain_end_ms=$t1 drain_s=$(( (t1 - t0) / 1000 ))" >>"$RESULTS/a-drain.txt"
log "drain returned after $(( (t1 - t0) / 1000 ))s; waiting for the sandboxes to be Ready again"
k -n "$NS" get sandboxes -l "$CASE_LABEL=$CASE" -o json >"$RESULTS/a-sandboxes-after-drain.json"
if wait_all_ready "$CASE_LABEL=$CASE" 900s; then
  echo "all_ready_again_ms=$(now_ms) after_drain_start_s=$(( ($(now_ms) - t0) / 1000 ))" >>"$RESULTS/a-drain.txt"
fi
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/a-pods-after.txt"
log "phase A: did the busy loops survive? (a new Pod starts clean)"
for i in 1 $((N - 2)); do
  rec a-busy-after k -n "$NS" exec "$(pod_of "res-drain-$i")" -c sandboxd -- sh -c 'ps -eo pid,etime,args | grep -v ps'
done
rec a-workspace-after k -n "$NS" exec "$(pod_of res-drain-1)" -c sandboxd -- ls -la /workspace /workspace/loadgen
sleep 30
probe_stop drain-a
grpc_fetch long-1; grpc_fetch long-2
loadgen_job_wait exec-a
samples_by_second exec-a >"$RESULTS/a-exec-by-second.tsv"
probe_summary "$RESULTS/probe-drain-a.log" "$t0" | tee "$RESULTS/a-probe-summary.txt" >&2
# The autoscaler may already have removed the empty node.
k uncordon "$node" >/dev/null 2>&1 || echo "node $node is gone: $(date -u +%T)" >>"$RESULTS/a-drain.txt"

log "phase B: the manual-pdb PDB, then drain the sandboxes' new node"
rapply pdb-direct.yaml
sleep 10
k -n "$NS" get pdb -o wide >"$RESULTS/b-pdb.txt"
k -n "$NS" get pdb res-direct-sandboxes -o yaml >"$RESULTS/b-pdb.yaml"
node2="$(node_of res-drain-1)"
probe_start drain-b res-drain-"$N" 0.5
t0=$(now_ms); echo "drain_start_ms=$t0 node=$node2" >"$RESULTS/b-drain.txt"
k drain "$node2" --ignore-daemonsets --delete-emptydir-data --timeout=120s >"$RESULTS/b-drain-output.txt" 2>&1 || echo "drain_rc=$?" >>"$RESULTS/b-drain.txt"
t1=$(now_ms); echo "drain_end_ms=$t1 drain_s=$(( (t1 - t0) / 1000 ))" >>"$RESULTS/b-drain.txt"
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/b-pods-after.txt"
k -n "$NS" get events --field-selector involvedObject.kind=Pod --sort-by=.lastTimestamp | tail -40 >"$RESULTS/b-events.txt" || true
k uncordon "$node2" >/dev/null 2>&1 || true
probe_stop drain-b
probe_summary "$RESULTS/probe-drain-b.log" "$t0" | tee "$RESULTS/b-probe-summary.txt" >&2
k -n "$NS" delete pdb res-direct-sandboxes >/dev/null

delete_case $CASE
log "done; results in $RESULTS"
