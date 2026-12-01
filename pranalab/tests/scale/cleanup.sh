#!/usr/bin/env bash
# Delete everything the scale tests create in sandbox-poc, set the gvisor-tiny
# warm pool back to 0, and show what is left. The phase-1 templates and their
# empty warm pools stay. Then wait (WAIT_NODES=1, up to 20 minutes) until the
# autoscaler has removed every sandbox node.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_poc_context
k -n "$NS" patch sandboxwarmpool "$TEMPLATE" --type=merge -p '{"spec":{"replicas":0}}' >/dev/null 2>&1 || true
k -n "$NS" delete sandboxclaims,sandboxes,jobs -l "$RUN_LABEL" --wait=false >/dev/null 2>&1 || true
k -n "$NS" delete pods -l app=scale-loadgen --wait=false >/dev/null 2>&1 || true
log "waiting for the test objects and their Pods to go"
until [ -z "$(k -n "$NS" get sandboxclaims,sandboxes,jobs -l "$RUN_LABEL" -o name)" ] \
   && [ -z "$(k -n "$NS" get pods -l "$RUN_LABEL" -o name)" ]; do sleep 5; done
teardown_loadgen
if [ "${WAIT_NODES:-0}" = 1 ]; then
  log "waiting up to 20 minutes for the sandbox pools to reach 0 nodes"
  for _ in $(seq 1 240); do [ -z "$(sandbox_nodes)" ] && break; sleep 5; done
fi
k -n "$NS" get sandboxes,sandboxclaims,sandboxwarmpools,sandboxtemplates,jobs,pods
k get nodes -L cloud.google.com/gke-nodepool
