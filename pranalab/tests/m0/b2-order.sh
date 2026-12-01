#!/usr/bin/env bash
# B2 (explicit): a native sidecar that turns healthy after 20 s, and one that
# never does (startupProbe failureThreshold 40). Records when each container
# started and when the Sandbox turned Ready.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run b2-order
TEST=b2-order
apply_rendered b-order.yaml NAME=m0-b2-slow DELAY=20 FAILURES=120
apply_rendered b-order.yaml NAME=m0-b2-never DELAY=never FAILURES=40
sleep 75
show() {
  k -n "$NS" get pod "$1" -o json | jq -r '"pod \(.metadata.name) created=\(.metadata.creationTimestamp) phase=\(.status.phase)",
    ((.status.initContainerStatuses + .status.containerStatuses)[] | "  \(.name) started=\(.state.running.startedAt // .state.terminated.startedAt // "-") ready=\(.ready) restarts=\(.restartCount) state=\(.state|keys[0]) \(.state.waiting.reason // .state.terminated.reason // "")")'
  k -n "$NS" get sandbox "$1" -o jsonpath='{range .status.conditions[*]}  sandbox {.type}={.status} {.reason} {.lastTransitionTime}: {.message}{"\n"}{end}'
}
rec b2-order show m0-b2-slow
rec b2-order show m0-b2-never
rec b2-order k -n "$NS" get events --field-selector involvedObject.name=m0-b2-never -o custom-columns=REASON:.reason,MSG:.message
m0_cleanup_test b2-order
log "done; results in $RESULTS"
