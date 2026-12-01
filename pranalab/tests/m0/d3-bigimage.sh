#!/usr/bin/env bash
# D3: cold pull of a large image on a fresh node, then the same image on the
# now warm node. Needs the gvisor-swap pool at 0 nodes, so the first Sandbox
# makes the autoscaler add one. Records the node's creation, the Pod's
# events (the kubelet reports the pull time) and create-to-Ready.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run d3-bigimage
TEST=d3-bigimage
[ "$(k get nodes -l cloud.google.com/gke-nodepool=gvisor-swap -o name | wc -l)" -eq 0 ] || die "gvisor-swap must be at 0 nodes"
( k get nodes -w -l cloud.google.com/gke-nodepool=gvisor-swap --no-headers 2>&1 | while read -r l; do echo "$(date -u +%T) $l"; done >"$RESULTS/nodes-watch.log" ) &
watch=$!
trap 'pkill -P $watch 2>/dev/null; kill $watch 2>/dev/null || true' EXIT

timed() { # timed NAME NODE_SELECTOR: create, wait Ready, print seconds
  local t0; t0=$(date +%s)
  apply_rendered d3-image.yaml NAME="$1" IMAGE="$BIG_IMAGE" NODE_SELECTOR="$2"
  k -n "$NS" wait --for=condition=Ready "sandbox/$1" --timeout=1800s >/dev/null
  echo "$1 create_to_ready_s=$(( $(date +%s) - t0 ))" | tee -a "$RESULTS/d3-summary.txt" >&2
  k -n "$NS" get events --field-selector "involvedObject.name=$1" --sort-by=.firstTimestamp \
    -o custom-columns=FIRST:.firstTimestamp,LAST:.lastTimestamp,REASON:.reason,MSG:.message >"$RESULTS/$1-events.txt"
  grep -E 'Pulled|TriggeredScaleUp|Scheduled' "$RESULTS/$1-events.txt" | tee -a "$RESULTS/d3-summary.txt" >&2
}
timed m0-d3-cold 'cloud.google.com/gke-nodepool: gvisor-swap'
node=$(k -n "$NS" get pod m0-d3-cold -o jsonpath='{.spec.nodeName}')
k get node "$node" -o jsonpath='{.metadata.creationTimestamp} {.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"\n"}' \
  | sed 's/^/node created, Ready since: /' | tee -a "$RESULTS/d3-summary.txt" >&2
timed m0-d3-warm "kubernetes.io/hostname: $node"
k get node "$node" -o json | jq -r '.status.images[] | select(any(.names[]; contains("pytorch"))) | "\(.sizeBytes) bytes \(.names[0])"' | tee -a "$RESULTS/d3-summary.txt" >&2
m0_cleanup_test d3-bigimage
log "done; results in $RESULTS"
