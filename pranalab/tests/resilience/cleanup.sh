#!/usr/bin/env bash
# Delete everything these tests created and check the deployment is as
# helmfile left it:
#   - every object labelled m0.pranalab.ai/test=resilience in sandbox-poc
#     (Sandboxes, claims, the warm pool and template of n-autoscaler.sh, Pods,
#     Jobs, PDBs, NetworkPolicies, ConfigMaps, ServiceAccounts, Roles);
#   - the temporary scoped-token router (helmfile destroy) and its namespace;
#   - uncordon any node a drain left cordoned;
# then wait (up to WAIT_S, default 900) for both sandbox pools to reach zero
# nodes and print the nodes and the agent-sandbox-system Pods.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard cleanup
SEL="$RUN_LABEL=$TEST"
log "deleting labelled objects"
k -n "$NS" delete sandboxclaims,sandboxwarmpools -l "$SEL" --ignore-not-found --wait=true >/dev/null
k -n "$NS" delete sandboxes -l "$SEL" --ignore-not-found --wait=true >/dev/null
k -n "$NS" delete sandboxtemplates -l "$SEL" --ignore-not-found --wait=true >/dev/null
k -n "$NS" delete jobs,pods,poddisruptionbudgets,networkpolicies,configmaps,serviceaccounts,roles,rolebindings -l "$SEL" \
  --ignore-not-found --wait=true >/dev/null
if k get namespace res-scoped-router >/dev/null 2>&1; then
  log "removing the temporary scoped-token router"
  ( cd "$RES_DIR/scoped-router" && helmfile destroy ) >"$RESULTS/scoped-destroy.txt" 2>&1 || true
  k delete namespace res-scoped-router --wait=true >/dev/null
fi
for n in $(k get nodes -o json | jq -r '.items[] | select(.spec.unschedulable == true) | .metadata.name'); do
  log "uncordoning $n"; k uncordon "$n" >/dev/null
done
log "left behind:"
{ k -n "$NS" get all,sandboxes,sandboxclaims,sandboxwarmpools,sandboxtemplates,pdb,networkpolicies,configmaps,serviceaccounts -l "$SEL" 2>&1 || true
  k get namespace res-scoped-router 2>&1 || true
  k -n "$NS" get pods 2>&1; } | tee "$RESULTS/left.txt" >&2
log "router and controller"
k -n agent-sandbox-system get deploy -o wide | tee "$RESULTS/deployments.txt" >&2
k -n agent-sandbox-system get pods -o custom-columns='NAME:.metadata.name,STATUS:.status.phase,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image' \
  | tee "$RESULTS/system-pods-images.txt" >&2
log "waiting for the sandbox pools to reach 0 nodes"
deadline=$(( $(date +%s) + ${WAIT_S:-900} ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  n=$(k get nodes -l 'cloud.google.com/gke-nodepool in (gvisor,gvisor-swap)' -o name | wc -l)
  [ "$n" -eq 0 ] && break
  sleep 30
done
k get nodes -L cloud.google.com/gke-nodepool | tee "$RESULTS/nodes-final.txt" >&2
k -n agent-sandbox-system get pods -o wide | tee "$RESULTS/system-pods-final.txt" >&2
gcloud compute instance-groups managed list --project pranalab-dev-agent-sandbox \
  --format='table(name,targetSize,zone.basename())' 2>&1 | tee "$RESULTS/migs-final.txt" >&2 || true
