#!/usr/bin/env bash
# 4.3: node loss. Delete the Compute Engine VM of a gvisor node that runs
# sandboxes, without draining it, and watch what the Node, the Pods and the
# Sandboxes report until every Sandbox is Ready again.
#
# 6 gvisor-tiny Sandboxes in the gvisor pool; res-loss-6 sets
# failedPodPolicy: Recreate, the others keep the default Retain. A probe runs
# through the router on res-loss-1 every 0.5 s.
#
# Only the PoC project and zone are ever touched; the VM name is the Node's
# name, read from the cluster.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard f-nodeloss
CASE=loss
PROJECT=pranalab-dev-agent-sandbox ZONE=asia-southeast1-b
res_client
node_watch
timeline $CASE
for i in $(seq 1 5); do tiny_sandbox "res-loss-$i" $CASE "$(in_pool gvisor)"; echo ---; done | k apply -f - >/dev/null
tiny_sandbox res-loss-6 $CASE "$(in_pool gvisor) | .spec.failedPodPolicy = \"Recreate\"" | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=$CASE" 900s
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/pods-before.txt"
node="$(node_of res-loss-1)"
# Every sandbox must share the node, or the test says nothing about the others.
for i in $(seq 2 6); do
  n="$(node_of "res-loss-$i")"
  [ "$n" = "$node" ] || log "res-loss-$i is on $n, not $node; it is a control"
done
gcloud compute instances describe "$node" --zone $ZONE --project $PROJECT --format='value(name,status,zone)' >"$RESULTS/vm-before.txt"
gcloud compute instance-groups managed list --project $PROJECT --format='table(name,targetSize,zone.basename())' >"$RESULTS/migs-before.txt" 2>&1 || true
probe_start loss res-loss-1 0.5
sleep 20

log "deleting VM $node"
t0=$(now_ms); echo "delete_start_ms=$t0 vm=$node" >"$RESULTS/events.txt"
gcloud compute instances delete "$node" --zone $ZONE --project $PROJECT --quiet >"$RESULTS/vm-delete.txt" 2>&1 || echo "delete_rc=$?" >>"$RESULTS/events.txt"
echo "delete_returned_ms=$(now_ms)" >>"$RESULTS/events.txt"

# Node conditions and existence every 5 s until every Sandbox is Ready again
# (or 20 minutes).
deadline=$(( $(date +%s) + 1200 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  ts=$(now_ms)
  st="$(k get node "$node" -o json 2>/dev/null | jq -r '[(.status.conditions[] | select(.type=="Ready") | "\(.status)/\(.reason)"), ((.spec.taints // []) | map(.key) | join(","))] | join(" ")' || true)"
  echo "$ts node=${st:-<gone>}" >>"$RESULTS/node-status.log"
  notready=$(k -n "$NS" get sandboxes -l "$CASE_LABEL=$CASE" -o json | jq '[.items[] | select((.status.conditions // []) | map(select(.type=="Ready" and .status=="True")) | length == 0)] | length')
  if [ "$notready" -eq 0 ] && [ "$ts" -gt $((t0 + 60000)) ]; then
    echo "all_ready_ms=$ts after_s=$(( (ts - t0) / 1000 ))" >>"$RESULTS/events.txt"; break
  fi
  sleep 5
done
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/pods-after.txt"
k -n "$NS" get sandboxes -l "$CASE_LABEL=$CASE" -o json >"$RESULTS/sandboxes-after.json"
k -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | grep -E "res-loss|$node" | tail -60 >"$RESULTS/events-k8s.txt" || true
k get events -A --field-selector involvedObject.kind=Node,involvedObject.name="$node" --sort-by=.lastTimestamp >"$RESULTS/node-events.txt" 2>&1 || true
gcloud compute instances describe "$node" --zone $ZONE --project $PROJECT --format='value(name,status,creationTimestamp)' >"$RESULTS/vm-after.txt" 2>&1 || true
gcloud compute operations list --project $PROJECT --filter="targetLink~$node" --format='table(operationType,status,insertTime,endTime,user)' >"$RESULTS/vm-operations.txt" 2>&1 || true
probe_stop loss
probe_summary "$RESULTS/probe-loss.log" "$t0" | tee "$RESULTS/probe-summary.txt" >&2
cat "$RESULTS/events.txt" >&2
delete_case $CASE
log "done; results in $RESULTS"
