#!/usr/bin/env bash
# A (scale-up): a gVisor Sandbox that mounts the share did not make the
# autoscaler add a node to an empty pool. Find which volume form causes it:
# one Sandbox with the CSI PVC, one with an inline nfs volume, both on the
# gvisor-swap pool at zero nodes. Records the autoscaler's events.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run a-scaleup
TEST=a-scaleup
ip="$(filestore_ip)"
[ "$(k get nodes -l cloud.google.com/gke-nodepool=gvisor-swap -o name | wc -l)" -eq 0 ] || die "gvisor-swap must be at 0 nodes"
apply_rendered a-scaleup-sandbox.yaml NAME=m0-a-scaleup-pvc VOLUME_YAML='persistentVolumeClaim: {claimName: m0-filestore}'
apply_rendered a-scaleup-sandbox.yaml NAME=m0-a-scaleup-inline VOLUME_YAML="nfs: {server: \"$ip\", path: /$FILESTORE_SHARE}"
sleep 90
for n in m0-a-scaleup-pvc m0-a-scaleup-inline; do
  rec scaleup-events k -n "$NS" get events --field-selector "involvedObject.name=$n" -o custom-columns=TIME:.lastTimestamp,REASON:.reason,MSG:.message
done
rec scaleup-nodes k get nodes -L cloud.google.com/gke-nodepool
m0_cleanup_test a-scaleup
