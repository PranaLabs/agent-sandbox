#!/usr/bin/env bash
# 4.1: delete the controller Pod in steady state and during a burst of 100
# Sandbox creates.
#
# Steady state: 20 gvisor-tiny Sandboxes, the scale load generator's exec
# command on them (the Ray model: `echo; sleep 1`, 3-7 s think time) and a
# /v1/health probe through the router every 0.2 s; the controller Pod is
# deleted 60 s in.
# Burst: the load generator's create command makes 100 Sandboxes at once,
# first without disruption (baseline), then again with the controller Pod
# deleted as soon as the first Sandbox exists.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard f-controller
res_client
loadgen_rbac
node_watch
ACS=agent-sandbox-system
ctrl_pod() { k -n $ACS get pods -l app.kubernetes.io/name=agent-sandbox -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.deletionTimestamp}{"\n"}{end}' | awk '$2 == "" {print $1}' | head -1; }
lease_holder() { k -n $ACS get lease a3317529.agent-sandbox.x-k8s.io -o jsonpath='{.spec.holderIdentity} {.spec.renewTime} {.spec.leaseDurationSeconds}'; }

# kill_controller TAG: delete the controller Pod and time the replacement:
# Pod created, Ready, and lease taken by it.
kill_controller() {
  local tag=$1 old new t0 tready="" tlease=""
  old="$(ctrl_pod)"
  echo "before: pod=$old lease=$(lease_holder)" >"$RESULTS/$tag-controller.txt"
  t0=$(now_ms)
  k -n $ACS delete pod "$old" --wait=false >/dev/null
  echo "delete_ms=$t0" >>"$RESULTS/$tag-controller.txt"
  while :; do
    new="$(ctrl_pod)"; [ -n "$new" ] && [ "$new" != "$old" ] && break; sleep 0.5
  done
  echo "new_pod=$new seen_after_ms=$(( $(now_ms) - t0 ))" >>"$RESULTS/$tag-controller.txt"
  for _ in $(seq 1 600); do
    [ -z "$tready" ] && [ "$(k -n $ACS get pod "$new" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] && tready=$(( $(now_ms) - t0 ))
    [ -z "$tlease" ] && lease_holder | grep -q "^$new" && tlease=$(( $(now_ms) - t0 ))
    [ -n "$tready" ] && [ -n "$tlease" ] && break
    sleep 0.5
  done
  echo "pod_ready_after_ms=$tready lease_after_ms=$tlease lease=$(lease_holder)" >>"$RESULTS/$tag-controller.txt"
  cat "$RESULTS/$tag-controller.txt" >&2
  CTRL_NEW=$new
}

log "steady state: 20 sandboxes under exec load"
timeline ctrl-steady
for i in $(seq 1 20); do tiny_sandbox "res-ctrl-$i" ctrl-steady; echo ---; done | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=ctrl-steady" 900s
k -n "$NS" get pods -l "$CASE_LABEL=ctrl-steady" -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,NODE:.spec.nodeName,RESTARTS:.status.containerStatuses[0].restartCount >"$RESULTS/steady-pods-before.txt"
loadgen_job_start exec-steady exec -run="$RUN_ID" -duration=4m -warmup=0s -conns=8
probe_start ctrl-steady res-ctrl-1 0.2
sleep 75
kill_controller steady
sleep 30
# A Sandbox created while the new controller runs, to show it reconciles.
tiny_sandbox res-ctrl-new ctrl-steady | k apply -f - >/dev/null
t0=$(now_ms); wait_ready res-ctrl-new 300s >/dev/null; echo "new_sandbox_ready_ms=$(( $(now_ms) - t0 ))" >>"$RESULTS/steady-controller.txt"
loadgen_job_wait exec-steady
probe_stop ctrl-steady
k -n "$NS" get pods -l "$CASE_LABEL=ctrl-steady" -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,NODE:.spec.nodeName,RESTARTS:.status.containerStatuses[0].restartCount >"$RESULTS/steady-pods-after.txt"
diff "$RESULTS/steady-pods-before.txt" "$RESULTS/steady-pods-after.txt" >"$RESULTS/steady-pods-diff.txt" || true
samples_by_second exec-steady >"$RESULTS/steady-exec-by-second.tsv"
probe_summary "$RESULTS/probe-ctrl-steady.log" | tee "$RESULTS/steady-probe-summary.txt" >&2
k -n $ACS logs "$CTRL_NEW" --tail=-1 2>/dev/null | head -60 >"$RESULTS/steady-new-controller-head.log" || true
delete_case ctrl-steady

burst() { # burst TAG KILL: 100 creates through the load generator
  local tag=$1 kill=$2 run="$RUN_ID-$1"
  loadgen_job_start "create-$tag" create -kind=sandbox -n=100 -run="$run" -template="$TINY" -timeout=15m \
    -node-selector=cloud.google.com/gke-nodepool=gvisor
  if [ "$kill" = yes ]; then
    until [ "$(k -n "$NS" get sandboxes -l "$SCALE_LABEL=$run" -o name 2>/dev/null | wc -l)" -ge 1 ]; do sleep 0.2; done
    log "burst $tag: first Sandbox exists; deleting the controller"
    kill_controller "burst-$tag"
  fi
  loadgen_job_wait "create-$tag"
  k -n "$NS" label sandboxes -l "$SCALE_LABEL=$run" "$RUN_LABEL=$TEST" "$CASE_LABEL=ctrl-burst" --overwrite >/dev/null
  jq -c '{n, createErrors, ready, notReady, createCallsDoneMs, allReadyMs, p50: .createToReadyMs.p50, p90: .createToReadyMs.p90, p99: .createToReadyMs.p99, max: .createToReadyMs.max, podsPerNode}' \
    "$RESULTS/create-$tag.summary.json" | tee "$RESULTS/burst-$tag.txt" >&2
  k -n "$NS" get sandboxes -l "$SCALE_LABEL=$run" -o json | jq -r '[.items[] | (.status.conditions // [] | map(select(.type=="Ready")) | .[0] | "\(.status)/\(.reason)")] | group_by(.) | map("\(.[0])=\(length)") | join(" ")' >>"$RESULTS/burst-$tag.txt"
  k -n "$NS" delete sandboxes -l "$SCALE_LABEL=$run" --wait=false >/dev/null
  k -n "$NS" wait --for=delete pods -l "$SCALE_LABEL=$run" --timeout=600s >/dev/null 2>&1 || true
}
log "burst: baseline"
burst base no
log "burst: controller deleted during the burst"
burst kill yes
k -n $ACS logs "$CTRL_NEW" --tail=-1 2>/dev/null | grep -i -E 'lease|leader|error' | head -40 >"$RESULTS/burst-new-controller.log" || true
k -n $ACS get pods -o wide >"$RESULTS/system-pods-after.txt"
log "done; results in $RESULTS"
