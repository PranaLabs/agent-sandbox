#!/usr/bin/env bash
# Delete everything the M0 tests created: every object labelled
# m0.pranalab.ai/test in sandbox-poc, the static PV, the Pod Snapshot objects,
# and the m0/ directory on the Filestore share. Then wait (up to WAIT_S,
# default 900) for both sandbox pools to return to zero nodes.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run cleanup
TEST=cleanup
ip="$(filestore_ip)"
log "deleting labelled objects"
k -n "$NS" delete podsnapshotmanualtriggers.podsnapshot.gke.io -l "$RUN_LABEL" --ignore-not-found >/dev/null 2>&1 || true
k -n "$NS" delete podsnapshots.podsnapshot.gke.io --all --ignore-not-found --wait=true >/dev/null 2>&1 || true
k -n "$NS" delete podsnapshotpolicies.podsnapshot.gke.io -l "$RUN_LABEL" --ignore-not-found >/dev/null 2>&1 || true
k delete podsnapshotstorageconfigs.podsnapshot.gke.io -l "$RUN_LABEL" --ignore-not-found >/dev/null 2>&1 || true
k -n "$NS" delete sandboxes,jobs,pods,networkpolicies,services,configmaps -l "$RUN_LABEL" --ignore-not-found --wait=true >/dev/null
log "removing m0/ from the share"
apply_rendered cleanup-pod.yaml FILESTORE_IP="$ip"
k -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/m0-cleanup --timeout=600s >/dev/null
k -n "$NS" logs m0-cleanup | tee "$RESULTS/share-after.txt" >&2
k -n "$NS" delete pod m0-cleanup --wait=true >/dev/null
k -n "$NS" delete pvc -l "$RUN_LABEL" --ignore-not-found --wait=true >/dev/null
k delete pv -l "$RUN_LABEL" --ignore-not-found --wait=true >/dev/null
log "left in sandbox-poc with the label:"
k -n "$NS" get all,sandboxes,networkpolicies,configmaps,pvc -l "$RUN_LABEL" 2>&1 | tee "$RESULTS/left.txt" >&2
k get pv -l "$RUN_LABEL" 2>&1 | tee -a "$RESULTS/left.txt" >&2
log "waiting for the sandbox pools to reach 0 nodes"
deadline=$(( $(date +%s) + ${WAIT_S:-900} ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  n=$(k get nodes -l 'cloud.google.com/gke-nodepool in (gvisor,gvisor-swap)' -o name | wc -l)
  [ "$n" -eq 0 ] && break
  sleep 30
done
k get nodes -L cloud.google.com/gke-nodepool | tee "$RESULTS/nodes-final.txt" >&2
