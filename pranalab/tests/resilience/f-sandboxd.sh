#!/usr/bin/env bash
# 4.4: sandboxd crashes or hangs inside a sandbox. sandboxd is the gvisor-tiny
# workload container's main process (PID 1 in the container), so these
# signals come from inside the sandbox, as code the agent runs could send them.
#
#   res-sbd-kill      SIGKILL to PID 1 (init: expected to be ignored)
#   res-sbd-quit      SIGQUIT: the Go runtime exits with status 2; restartPolicy
#                     OnFailure (the template's) restarts the container
#   res-sbd-term      SIGTERM: sandboxd shuts down cleanly (exit 0?)
#   res-sbd-never     SIGQUIT with restartPolicy Never and failedPodPolicy Retain
#   res-sbd-recreate  SIGQUIT with restartPolicy Never and failedPodPolicy Recreate
#   res-sbd-stop      SIGSTOP (a hung sandboxd), SIGCONT after 40 s
# Each sandbox has its own /v1/health probe through the router every 0.2 s,
# and res-sbd-quit also a ProcessService.Start stream in flight.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard f-sandboxd
CASE=sbd
res_client
timeline $CASE
NAMES="kill quit term never recreate stop"
for n in kill quit term stop; do tiny_sandbox "res-sbd-$n" $CASE; echo ---; done | k apply -f - >/dev/null
tiny_sandbox res-sbd-never $CASE '.spec.podTemplate.spec.restartPolicy = "Never"' | k apply -f - >/dev/null
tiny_sandbox res-sbd-recreate $CASE '.spec.podTemplate.spec.restartPolicy = "Never" | .spec.failedPodPolicy = "Recreate"' | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=$CASE" 900s
rec pid1 k -n "$NS" exec "$(pod_of res-sbd-quit)" -c sandboxd -- sh -c 'cat /proc/1/cmdline | tr "\0" " "; echo; id'
for n in $NAMES; do probe_start "sbd-$n" "res-sbd-$n" 0.2; done
grpc_bg sbd-quit-stream res-sbd-quit 'i=0; while [ $i -lt 120 ]; do i=$((i+1)); echo tick $i; sleep 1; done'
sleep 15

sig() { # sig NAME SIGNAL
  echo "$1 $2 $(now_ms)" >>"$RESULTS/signals.txt"
  k -n "$NS" exec "$(pod_of "res-sbd-$1")" -c sandboxd -- kill "-$2" 1 >>"$RESULTS/signals.txt" 2>&1 || echo "kill rc=$?" >>"$RESULTS/signals.txt"
}
sig kill KILL
sig quit QUIT
sig term TERM
sig never QUIT
sig recreate QUIT
sig stop STOP
sleep 40
sig stop CONT
sleep 60
for n in $NAMES; do probe_stop "sbd-$n"; done
grpc_fetch sbd-quit-stream
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/pods-after.txt"
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o json | jq -r '.items[] | [.metadata.name, .status.phase,
  (.status.containerStatuses[0] | "restarts=\(.restartCount) last=\(.lastState.terminated // {} | "\(.reason)/\(.exitCode)") now=\(.state | keys[0])")] | @tsv' >"$RESULTS/containers-after.tsv"
k -n "$NS" get sandboxes -l "$CASE_LABEL=$CASE" -o json | jq -r '.items[] | [.metadata.name,
  ((.status.conditions // []) | map("\(.type)=\(.status)/\(.reason)") | join(" "))] | @tsv' >"$RESULTS/sandboxes-after.tsv"
cat "$RESULTS/containers-after.tsv" "$RESULTS/sandboxes-after.tsv" >&2
while read -r n s t; do
  case "$s" in KILL|QUIT|TERM|STOP) ;; *) continue ;; esac
  [ "$n" = stop ] && [ "$s" = CONT ] && continue
  echo "== $n $s"; probe_summary "$RESULTS/probe-sbd-$n.log" "$t"
  # The first failing responses: how long each took (fail fast or hang).
  awk -v from="$t" '$1 >= from && $2 != "200" {print "  first errors (ms, code, seconds):", $1 - from, $2, $3; if (++c == 5) exit}' "$RESULTS/probe-sbd-$n.log"
done <"$RESULTS/signals.txt" | tee "$RESULTS/probe-summary.txt" >&2
delete_case $CASE
log "done; results in $RESULTS"
