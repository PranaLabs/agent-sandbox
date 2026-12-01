#!/usr/bin/env bash
# O1: what a gVisor sandbox reports as MemTotal, and what happens when it
# allocates past its memory limit.
#
#   tests/overcommit/o1-memtotal.sh [--keep]
#
# Claims one sandbox through the gvisor-burstable warm pool (1Gi request, 2Gi
# limit, from manifests/platform) and starts a bystander sandbox on the same
# node. Records /proc/meminfo inside the sandbox, then allocates
# OVER_MIB (default 2560) and records how the sandbox ends. TEMPLATE selects
# the gvisor-swap-burstable pool instead.
#
# Pass: MemTotal equals the 2Gi limit rather than the host's memory, the
# sandbox's workload container ends OOMKilled, and the bystander keeps running
# with no restarts.
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

TEMPLATE=${TEMPLATE:-gvisor-burstable}
OVER_MIB=${OVER_MIB:-2560}
keep=0
[ "${1:-}" = --keep ] && keep=1

require_poc_context
start_run o1
[ "$keep" = 1 ] || trap cleanup_run EXIT

log "claiming a sandbox from warm pool $TEMPLATE"
k apply -f - <<EOF
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxClaim
metadata:
  name: $RUN_ID
  namespace: $NS
  labels:
    $RUN_LABEL: $RUN_ID
spec:
  warmPoolRef:
    name: $TEMPLATE
  additionalPodMetadata:
    labels:
      $RUN_LABEL: $RUN_ID
EOF
k -n "$NS" wait --for=condition=Ready "sandboxclaim/$RUN_ID" --timeout=900s
sandbox="$(k -n "$NS" get sandboxclaim "$RUN_ID" -o jsonpath='{.status.sandbox.name}')"
pod="$(pod_of "$sandbox")"
node="$(k -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')"
log "sandbox $sandbox runs as pod $pod on $node"

log "starting a bystander sandbox on $node"
render_sandbox "$RUN_ID-bystander" "$TEMPLATE" "$node" 250m 2 1Gi 2Gi | k apply -f -
wait_ready "$RUN_ID-bystander"

k -n "$NS" exec "$pod" -c workload -- cat /proc/meminfo >"$RESULTS/meminfo.txt"
k -n "$NS" exec "$pod" -c workload -- dmesg >"$RESULTS/dmesg.txt" 2>&1 || true
k -n "$NS" get pod "$pod" -o json | jq '.spec.containers[] | select(.name == "workload") | .resources' \
  >"$RESULTS/resources.json"
memtotal_kib="$(awk '/^MemTotal:/ {print $2}' "$RESULTS/meminfo.txt")"
log "MemTotal is $memtotal_kib KiB; the limit is $((2 * 1024 * 1024)) KiB"

log "allocating ${OVER_MIB}MiB, past the 2Gi limit"
k -n "$NS" exec "$pod" -c workload -- \
  stress-ng --vm 1 --vm-bytes "${OVER_MIB}M" --vm-keep --timeout 120s >"$RESULTS/stress.txt" 2>&1 || true
sleep 30
snapshot after
kubelet_metrics "$node" after

{
  echo "memtotal_kib=$memtotal_kib"
  echo "limit_kib=$((2 * 1024 * 1024))"
  echo "node=$node"
  echo "terminations (pod node phase reason restarts last-reason current-reason):"
  cat "$RESULTS/after-terminations.tsv"
} | tee "$RESULTS/summary.txt"
log "check summary.txt against the pass criterion in README.md"
