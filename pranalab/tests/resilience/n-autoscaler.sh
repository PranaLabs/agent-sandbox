#!/usr/bin/env bash
# 3.3: does the cluster autoscaler remove a node that holds a sandbox? And
# which cluster-autoscaler.kubernetes.io/safe-to-evict annotation does the
# controller put on warm-pool, claimed and directly created sandbox Pods?
#
# Run it while nothing else uses the gvisor-swap pool. Steps:
#   1. A small direct Sandbox (res-ca-filler) brings up node A. A big one
#      (res-ca-big), pinned to A, fills A's free CPU.
#   2. A SandboxTemplate and SandboxWarmPool (res-ca, replicas 1, gvisor-swap),
#      a SandboxClaim that adopts the warm Pod (the pool then refills), and a
#      direct Sandbox: three subject Pods, all on node B because A is full.
#   3. res-ca-big is deleted: A has room for B's Pods, so the only thing that
#      keeps B is whether its Pods may be evicted.
#   4. Remove the subjects one kind at a time (direct, then claimed) and read
#      the autoscaler's visibility log for B after each step; finally only the
#      warm Pod is left on B. Each window waits up to WINDOW_S (default 600)
#      for a scale-down or a fresh noScaleDown entry for B.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard n-autoscaler
CASE=ca
WINDOW_S=${WINDOW_S:-600}
PROJECT=pranalab-dev-agent-sandbox
node_watch
timeline $CASE
pin_swap="$(in_pool gvisor-swap)"

tiny_sandbox res-ca-filler $CASE "$pin_swap" | k apply -f - >/dev/null
wait_ready res-ca-filler 900s >/dev/null
A="$(node_of res-ca-filler)"
alloc=$(k get node "$A" -o json | jq -r '.status.allocatable.cpu | if endswith("m") then rtrimstr("m")|tonumber else tonumber*1000 end')
used=$(k get pods -A --field-selector spec.nodeName="$A",status.phase=Running -o json | jq '[.items[].spec.containers[].resources.requests.cpu // "0" | if endswith("m") then rtrimstr("m")|tonumber else tonumber*1000 end] | add')
big=$(( alloc - used - 20 ))
echo "A=$A alloc_m=$alloc used_m=$used big_m=$big" | tee "$RESULTS/node-a.txt" >&2
tiny_sandbox res-ca-big $CASE "$pin_swap | $(on_node "$A") | .spec.podTemplate.spec.containers[0].resources.requests.cpu = \"${big}m\" | .spec.podTemplate.spec.containers[0].resources.limits.cpu = \"${big}m\"" | k apply -f - >/dev/null
wait_ready res-ca-big 300s >/dev/null

log "subjects: warm pool, claim, direct"
tiny_sandbox x $CASE "$pin_swap" | jq '{apiVersion: "extensions.agents.x-k8s.io/v1beta1", kind: "SandboxTemplate",
  metadata: {name: "res-ca", namespace: .metadata.namespace, labels: {"m0.pranalab.ai/test": "resilience"}},
  spec: {podTemplate: (.spec.podTemplate | .metadata.labels |= with_entries(select(.key | startswith("agents.x-k8s.io") | not)))}}' >"$RESULTS/template.json"
k apply -f "$RESULTS/template.json" >/dev/null
rapply ca-pool.yaml
k -n "$NS" wait --for=jsonpath='{.status.readyReplicas}'=1 sandboxwarmpool/res-ca --timeout=900s >/dev/null
rapply ca-claim.yaml
k -n "$NS" wait --for=condition=Ready sandboxclaim/res-ca-claim --timeout=300s >/dev/null
tiny_sandbox res-ca-direct $CASE "$pin_swap" | k apply -f - >/dev/null
wait_ready res-ca-direct 300s >/dev/null
k -n "$NS" wait --for=jsonpath='{.status.readyReplicas}'=1 sandboxwarmpool/res-ca --timeout=900s >/dev/null
sleep 5
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o json | jq -r '.items[] | [.metadata.name, .spec.nodeName,
  (if .metadata.labels["agents.x-k8s.io/claim-uid"] then "claimed" elif .metadata.labels["agents.x-k8s.io/warm-pool-sandbox"] then "warm" else "direct" end),
  "safe-to-evict=" + (.metadata.annotations["cluster-autoscaler.kubernetes.io/safe-to-evict"] // "<unset>"),
  "owner=" + ((.metadata.ownerReferences // []) | map("\(.kind)/\(.controller)") | join(","))] | @tsv' | tee "$RESULTS/subject-pods.tsv" >&2
k -n "$NS" get sandbox -l "$CASE_LABEL=$CASE" -o json | jq -r '.items[] | [.metadata.name,
  ((.metadata.ownerReferences // []) | map(.kind) | join(",")),
  "podTemplate safe-to-evict=" + (.spec.podTemplate.metadata.annotations["cluster-autoscaler.kubernetes.io/safe-to-evict"] // "<unset>")] | @tsv' >"$RESULTS/subject-sandboxes.tsv"
B="$(node_of res-ca-direct)"
echo "B=$B" >>"$RESULTS/node-a.txt"
awk -v b="$B" '$2 != b && $1 !~ /res-ca-(filler|big)/ {print "WARNING: " $1 " is not on B"}' "$RESULTS/subject-pods.tsv" >&2

log "freeing node A"
k -n "$NS" delete sandbox res-ca-big --wait=false >/dev/null
k -n "$NS" wait --for=delete pod/res-ca-big --timeout=120s >/dev/null 2>&1 || true

# window TAG: wait for B to go away or for a noScaleDown entry about B newer
# than the window's start; record what the autoscaler logged.
window() {
  local tag=$1 t0 since deadline
  t0=$(date +%s); since="$(date -u +%FT%TZ)"
  deadline=$(( t0 + WINDOW_S ))
  echo "$tag start=$since" >>"$RESULTS/windows.txt"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 60
    if ! k get node "$B" >/dev/null 2>&1 || [ -n "$(k get node "$B" -o jsonpath='{.spec.taints[?(@.key=="ToBeDeletedByClusterAutoscaler")].key}')" ]; then
      echo "$tag: node B is being removed after $(( $(date +%s) - t0 ))s" | tee -a "$RESULTS/windows.txt" >&2; break
    fi
    gcloud logging read "logName=\"projects/$PROJECT/logs/container.googleapis.com%2Fcluster-autoscaler-visibility\" AND timestamp>=\"$since\" AND (jsonPayload.noDecisionStatus.noScaleDown:* OR jsonPayload.decision.scaleDown:*)" \
      --project $PROJECT --format=json >"$RESULTS/ca-log-$tag.json" 2>/dev/null || true
    if jq -e --arg b "$B" '[.[] | .jsonPayload | (.noDecisionStatus.noScaleDown.nodes[]?.node.name, .decision.scaleDown.nodesToBeRemoved[]?.node.name)] | index($b)' "$RESULTS/ca-log-$tag.json" >/dev/null; then
      echo "$tag: autoscaler logged node B after $(( $(date +%s) - t0 ))s" | tee -a "$RESULTS/windows.txt" >&2; break
    fi
  done
  jq -r --arg b "$B" '.[] | .timestamp as $t | .jsonPayload |
    ((.noDecisionStatus.noScaleDown.nodes[]? | select(.node.name == $b) | "\($t) noScaleDown \(.reason.messageId) \(.reason.parameters // [] | join(","))"),
     (.decision.scaleDown.nodesToBeRemoved[]? | select(.node.name == $b) | "\($t) scaleDown evicting \(.evictedPods // [] | map(.name) | join(","))"))' \
    "$RESULTS/ca-log-$tag.json" 2>/dev/null | sort -u | tee -a "$RESULTS/windows.txt" >&2 || true
  k get pods -A --field-selector spec.nodeName="$B" -o wide >"$RESULTS/node-b-pods-$tag.txt" 2>&1 || true
}

window all-three
log "removing the direct subject"
k -n "$NS" delete sandbox res-ca-direct --wait=true >/dev/null
window claimed-and-warm
log "removing the claim"
k -n "$NS" delete sandboxclaim res-ca-claim --wait=true >/dev/null
k -n "$NS" wait --for=delete pod -l "agents.x-k8s.io/claim-uid" --timeout=120s >/dev/null 2>&1 || true
window warm-only
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/pods-end.txt"

k -n "$NS" delete sandboxwarmpool res-ca --wait=true >/dev/null
k -n "$NS" delete sandboxtemplate res-ca --wait=true >/dev/null
delete_case $CASE
log "done; results in $RESULTS"
