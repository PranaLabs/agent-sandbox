#!/usr/bin/env bash
# 3.4: read (only read) the cluster's maintenance window and exclusions,
# release channel, node auto-upgrade and auto-repair, surge settings and the
# autoscaler profile, so the report can say what production must set.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard n-settings
PROJECT=pranalab-dev-agent-sandbox ZONE=asia-southeast1-b
gcloud container clusters describe agent-sandbox --zone $ZONE --project $PROJECT --format=json >"$RESULTS/cluster.json"
jq '{releaseChannel, maintenancePolicy, autoscalingProfile: .autoscaling.autoscalingProfile,
     currentMasterVersion, currentNodeVersion, notificationConfig,
     nodePools: [.nodePools[] | {name, version, management, upgradeSettings,
       autoscaling, machineType: .config.machineType, maxPodsPerNode: .maxPodsConstraint.maxPodsPerNode}]}' \
  "$RESULTS/cluster.json" | tee "$RESULTS/settings.json" >&2
gcloud container get-server-config --zone $ZONE --project $PROJECT \
  --format='yaml(channels)' >"$RESULTS/server-config-channels.yaml" 2>&1 || true
gcloud container operations list --zone $ZONE --project $PROJECT --sort-by=~startTime --limit=30 \
  --format='table(name,operationType,status,startTime,targetLink.basename())' >"$RESULTS/operations.txt" 2>&1 || true
k get nodes -L cloud.google.com/gke-nodepool -o wide >"$RESULTS/nodes.txt"
log "done; results in $RESULTS"
