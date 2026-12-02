#!/usr/bin/env bash
# 4.2: restart and delete the router while execs and file transfers are in
# flight.
#
# 10 gvisor-tiny Sandboxes. Throughout, the scale load generator's exec
# command runs `sleep 10; echo done` on every sandbox back to back (8 TLS
# connections, so both router replicas carry streams), and res-client probes
# /v1/health through the router every 0.2 s. Before each event the client
# also starts, through the router:
#   - two 300 MiB uploads and two 300 MiB downloads limited to 10 MB/s;
#   - a ProcessService.Start stream that prints a tick every second, and one
#     that writes /workspace/marker-<event> after 45 s, to see whether the
#     process outlives its stream.
# Events, 90 s apart:
#   e1  kubectl rollout restart deploy/sandbox-router
#   e2  delete one router Pod
#   e3  delete both router Pods at once
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard f-router
CASE=router
ACS=agent-sandbox-system
res_client
loadgen_rbac
timeline $CASE
for i in $(seq 1 10); do tiny_sandbox "res-router-$i" $CASE; echo ---; done | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=$CASE" 900s
k -n $ACS get pods -l app=sandbox-router -o wide >"$RESULTS/router-pods-before.txt"
log "seeding the download files"
for i in 1 2; do
  k -n "$NS" exec res-client -c curl -- sh /tmp/tools.sh put "seed-$i" "res-router-$i" 300
  k -n "$NS" exec res-client -c curl -- cat "/tmp/xfer-seed-$i.log" >"$RESULTS/xfer-seed-$i.log"
done
( set +e; while true; do echo "$(date -u +%FT%T.%3NZ) $(k -n $ACS get pods -l app=sandbox-router --no-headers -o wide 2>&1 | awk '{printf "%s:%s:%s ", $1, $2, $3}')"; sleep 1; done >"$RESULTS/router-pods-watch.log" ) &
BG_PIDS+=($!)
loadgen_job_start exec exec -run="$RUN_ID" -cmd="sleep 10; echo done" -think-min=0s -think-max=1s \
  -duration=8m -warmup=0s -conns=8 -read-every=1000000
probe_start router res-router-10 0.2
sleep 60

in_flight() { # in_flight EVENT
  local e=$1
  for i in 1 2; do
    k -n "$NS" exec res-client -c curl -- sh -c "RATE=10M nohup sh /tmp/tools.sh put $e-up-$i res-router-$((i + 2)) 300 >/dev/null 2>&1 &"
    k -n "$NS" exec res-client -c curl -- sh -c "RATE=10M nohup sh /tmp/tools.sh get $e-down-$i res-router-$i transfer/seed-$i.bin >/dev/null 2>&1 &"
  done
  grpc_bg "$e-tick" res-router-5 'i=0; while [ $i -lt 120 ]; do i=$((i+1)); echo tick $i; sleep 1; done'
  grpc_bg "$e-marker" res-router-6 "sleep 45; echo survived > /workspace/marker-$e; echo wrote marker"
  sleep 10
}
collect() { # collect EVENT: after the in-flight work has had time to finish
  local e=$1 f
  for f in "$e-up-1" "$e-up-2" "$e-down-1" "$e-down-2"; do
    k -n "$NS" exec res-client -c curl -- cat "/tmp/xfer-$f.log" >"$RESULTS/xfer-$f.log" 2>/dev/null || true
  done
  grpc_fetch "$e-tick"; grpc_fetch "$e-marker"
  rec "marker-$e" k -n "$NS" exec "$(pod_of res-router-6)" -c sandboxd -- sh -c "cat /workspace/marker-$e; ls -la /workspace"
  rec "procs-$e" k -n "$NS" exec "$(pod_of res-router-5)" -c sandboxd -- sh -c 'ps -eo pid,etime,args 2>/dev/null || for p in /proc/[0-9]*; do tr "\0" " " <$p/cmdline; echo; done'
}

log "e1: rollout restart"
in_flight e1
echo "e1_ms=$(now_ms)" >>"$RESULTS/events.txt"
k -n $ACS rollout restart deploy/sandbox-router >/dev/null
k -n $ACS rollout status deploy/sandbox-router --timeout=300s >"$RESULTS/e1-rollout.txt" 2>&1 || true
echo "e1_rolled_ms=$(now_ms)" >>"$RESULTS/events.txt"
sleep 50
collect e1

log "e2: delete one router Pod"
in_flight e2
victim="$(k -n $ACS get pods -l app=sandbox-router -o jsonpath='{.items[0].metadata.name}')"
echo "e2_ms=$(now_ms) pod=$victim" >>"$RESULTS/events.txt"
k -n $ACS delete pod "$victim" --wait=false >/dev/null
sleep 80
collect e2

log "e3: delete both router Pods"
in_flight e3
echo "e3_ms=$(now_ms) pods=$(k -n $ACS get pods -l app=sandbox-router -o jsonpath='{.items[*].metadata.name}')" >>"$RESULTS/events.txt"
k -n $ACS delete pods -l app=sandbox-router --wait=false >/dev/null
k -n $ACS rollout status deploy/sandbox-router --timeout=300s >/dev/null 2>&1 || true
echo "e3_available_ms=$(now_ms)" >>"$RESULTS/events.txt"
sleep 70
collect e3

probe_stop router
loadgen_job_wait exec
samples_by_second exec >"$RESULTS/exec-by-second.tsv"
jq -r 'select(.err != null and .err != "") | .err' "$RESULTS/exec.samples.jsonl" | sort | uniq -c | sort -rn >"$RESULTS/exec-errors.txt" || true
k -n $ACS get pods -l app=sandbox-router -o wide >"$RESULTS/router-pods-after.txt"
# Outage windows in the probe log per event.
while IFS= read -r line; do
  e=${line%%_ms=*}; t=${line#*_ms=}; t=${t%% *}
  case "$e" in e1|e2|e3) echo "== $e"; awk -v from="$t" -v to=$((t + 90000)) '$1 >= from && $1 < to' "$RESULTS/probe-router.log" >"$RESULTS/probe-$e.log"; probe_summary "$RESULTS/probe-$e.log" ;; esac
done <"$RESULTS/events.txt" | tee "$RESULTS/probe-summary.txt" >&2
delete_case $CASE
log "done; results in $RESULTS"
