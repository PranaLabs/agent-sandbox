#!/usr/bin/env bash
# Delete everything this test created: every object labelled
# m0.pranalab.ai/test=compose (or $COMPOSE_TEST) in sandbox-poc and m0-compose/ on the share.
# Then wait (up to WAIT_S, default 900) for both sandbox pools to reach 0 nodes.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run cleanup
FILESTORE_IP="$(filestore_ip)"
export FILESTORE_IP
log "deleting Sandboxes, Services, NetworkPolicies, ConfigMaps"
k -n "$NS" delete sandboxes,services,networkpolicies,configmaps -l "$RUN_LABEL=${COMPOSE_TEST:-compose}" --ignore-not-found --wait=true >&2
log "removing m0-compose/ from the share"
if ! k -n "$NS" get pod mc-nfs-worker >/dev/null 2>&1; then
  capply nfs-worker.yaml
fi
wait_pod_ready mc-nfs-worker 300s
kx mc-nfs-worker main 'rm -rf /mnt/share/m0-compose; ls -la /mnt/share' | tee "$RESULTS/share-after.txt" >&2
k -n "$NS" delete pods -l "$RUN_LABEL=${COMPOSE_TEST:-compose}" --ignore-not-found --wait=true >&2
log "left in sandbox-poc with the label:"
k -n "$NS" get all,sandboxes,networkpolicies,configmaps,endpointslices -l "$RUN_LABEL=${COMPOSE_TEST:-compose}" 2>&1 | tee "$RESULTS/left.txt" >&2
log "waiting for the sandbox pools to reach 0 nodes"
deadline=$(( $(date +%s) + ${WAIT_S:-900} ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  n=$(k get nodes -l 'cloud.google.com/gke-nodepool in (gvisor,gvisor-swap)' -o name | wc -l)
  [ "$n" -eq 0 ] && break
  sleep 30
done
k get nodes -L cloud.google.com/gke-nodepool | tee "$RESULTS/nodes-final.txt" >&2
