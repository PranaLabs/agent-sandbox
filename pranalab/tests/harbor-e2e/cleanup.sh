#!/usr/bin/env bash
# Remove everything the Harbor runs created: the integration's own cleanup
# (claims, warm pools, templates), any runc-check Pods, then the namespace.
# Then wait up to 15 minutes for both sandbox pools to scale back to 0 nodes,
# and print the nodes.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
he_guard
# shellcheck source=/dev/null
source "$HARBOR_VENV/bin/activate"
python -m k8s_agent_sandbox_harbor cleanup --namespace "$NS" --kube-context "$POC_CONTEXT" --all
k -n "$NS" get sandboxclaims,sandboxwarmpools,sandboxtemplates,sandboxes,pods,networkpolicies
k delete -f "$HE_DIR/manifests/dns-node-local.yaml" -f "$HE_DIR/manifests/namespace-rbac.yaml" --ignore-not-found --wait=true
left=$(k get sandboxclaims,sandboxwarmpools,sandboxtemplates -A -l harbor.io/managed-by=k8s-agent-sandbox-harbor -o name)
[ -z "$left" ] || die "objects of the integration remain: $left"
log "waiting for pools gvisor and gvisor-swap to reach 0 nodes"
deadline=$(( $(date +%s) + 900 ))
while :; do
  n=$(k get nodes -l 'cloud.google.com/gke-nodepool in (gvisor,gvisor-swap)' -o name | wc -l)
  [ "$n" -eq 0 ] && break
  [ "$(date +%s)" -lt "$deadline" ] || { log "$n sandbox nodes left after 15 minutes"; break; }
  sleep 30
done
k get nodes -L cloud.google.com/gke-nodepool | tee "$RESULTS_DIR/cleanup-nodes.txt"
