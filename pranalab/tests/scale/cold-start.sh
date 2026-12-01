#!/usr/bin/env bash
# Test 3: one Sandbox's create-to-Ready time in three node states.
#   a  no sandbox node at all: the autoscaler must add one (pool gvisor)
#   b  a Ready node that has never pulled the sandboxd image (pool gvisor-swap)
#   c  the same node, now with the image cached
#
# For b, an idle load-generator Pod (a distroless image that shares no layer
# with sandboxd's debian base) brings up a gvisor-swap node first; the Sandbox
# is then pinned to that node by hostname.
#
#   ./cold-start.sh          needs both sandbox pools at 0 nodes
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_poc_context
[ -z "$(sandbox_nodes)" ] || die "sandbox nodes exist ($(sandbox_nodes | xargs)); wait for both pools to reach 0"
start_run cold
setup_loadgen
record_nodes before
start_monitors
trap 'stop_monitors' EXIT

# pod_events SANDBOX TAG: the Pod's events (scheduling, image pull, start).
pod_events() {
  k -n "$NS" get events --field-selector "involvedObject.name=$1" -o json \
    | jq -r '.items | sort_by(.firstTimestamp // .eventTime) | .[] | [(.firstTimestamp // .eventTime), .reason, .message] | @tsv' \
    >"$RESULTS/$2-events.tsv" || true
}

# a: from zero nodes.
loadgen_job a system create -kind=sandbox -n=1 -run="$RUN_ID-a" -template="$TEMPLATE" \
  -node-selector=cloud.google.com/gke-nodepool=gvisor -timeout=20m || true
pod_events "$RUN_ID-a-0" a
k -n "$NS" label sandbox "$RUN_ID-a-0" "$RUN_LABEL=$RUN_ID" --overwrite >/dev/null || true

# b: a fresh node without the image.
k apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $RUN_ID-anchor
  namespace: $NS
  labels: {$RUN_LABEL: $RUN_ID, app: scale-loadgen-anchor}
spec:
  backoffLimit: 0
  template:
    metadata:
      labels: {$RUN_LABEL: $RUN_ID, app: scale-loadgen-anchor}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      nodeSelector:
        cloud.google.com/gke-nodepool: gvisor-swap
      tolerations:
        - {key: sandbox.gke.io/runtime, operator: Equal, value: gvisor, effect: NoSchedule}
      securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: idle
          image: $LOADGEN_IMAGE
          args: [idle]
          resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {cpu: 100m, memory: 64Mi}}
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
YAML
log "waiting for the anchor Pod on a new gvisor-swap node"
k -n "$NS" wait --for=condition=Ready pod -l "job-name=$RUN_ID-anchor" --timeout=15m >/dev/null
node="$(k -n "$NS" get pod -l "job-name=$RUN_ID-anchor" -o jsonpath='{.items[0].spec.nodeName}')"
log "anchor on $node"
k get node "$node" -o json | jq '{labels: .metadata.labels, images: [.status.images[].names[0]]}' >"$RESULTS/b-node-before.json"
sleep 30  # let the new node's DaemonSets settle
loadgen_job b system create -kind=sandbox -n=1 -run="$RUN_ID-b" -template="$TEMPLATE" \
  -node-selector="kubernetes.io/hostname=$node" -timeout=10m || true
pod_events "$RUN_ID-b-0" b
k -n "$NS" label sandbox "$RUN_ID-b-0" "$RUN_LABEL=$RUN_ID" --overwrite >/dev/null || true

# c: the same node, image cached.
loadgen_job c system create -kind=sandbox -n=1 -run="$RUN_ID-c" -template="$TEMPLATE" \
  -node-selector="kubernetes.io/hostname=$node" -timeout=10m || true
pod_events "$RUN_ID-c-0" c
k -n "$NS" label sandbox "$RUN_ID-c-0" "$RUN_LABEL=$RUN_ID" --overwrite >/dev/null || true

record_nodes after
for s in a b c; do
  printf '%s ' "$s"; jq -c '{ready, ms: .createToReadyMs.p50, sched: .createToPodScheduledMs.p50, schedToPodReady: .podScheduledToPodReadyMs.p50}' "$RESULTS/$s.summary.json" || true
done | tee "$RESULTS/summary.txt" >&2
# The sub-runs' Sandboxes carry the parent run label now; delete them all.
for s in a b c; do k -n "$NS" delete jobs -l "$RUN_LABEL=$RUN_ID-$s" --wait=false >/dev/null 2>&1 || true; done
delete_run
