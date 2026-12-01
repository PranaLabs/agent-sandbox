#!/usr/bin/env bash
# D5: snapshot, suspend and resume one gVisor Sandbox with GKE Pod Snapshots
# and the deployed controller (operatingMode Suspended/Running). Yes or no and
# the times; no tuning.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run d5-snapshot
TEST=d5-snapshot
SB=m0-d5-snap
TRY=${TRY:-1}
apply_rendered d5-snapshot.yaml NAME=$SB
wait_ready $SB 900s
sleep 20
counter() { k -n "$NS" logs "$SB" -c main --tail=1; }
rec d5-before counter
t0=$(date +%s)
k apply -f - >/dev/null <<YAML
apiVersion: podsnapshot.gke.io/v1
kind: PodSnapshotManualTrigger
metadata: {name: m0-d5-trigger-$TRY, namespace: $NS, labels: {$RUN_LABEL: $TEST}}
spec: {targetPod: $SB}
YAML
# The Triggered condition is True with reason Processing at once; wait for a
# final answer: a created snapshot that turns Ready, or a failure.
snap=""; state=""
for _ in $(seq 1 120); do
  st=$(k -n "$NS" get podsnapshotmanualtrigger "m0-d5-trigger-$TRY" -o json)
  snap=$(jq -r '.status.snapshotCreated.name // ""' <<<"$st")
  state=$(jq -r '[.status.conditions[]? | "\(.type)=\(.status)/\(.reason)"] | join(" ")' <<<"$st")
  case "$state" in *Failed*) break ;; esac
  if [ -n "$snap" ]; then
    r=$(k -n "$NS" get "podsnapshots.podsnapshot.gke.io/$snap" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    [ "$r" = True ] && break
  fi
  sleep 5
done
rec d5-trigger k -n "$NS" get podsnapshotmanualtrigger "m0-d5-trigger-$TRY" -o jsonpath='{.status}{"\n"}'
rec d5-snapshot k -n "$NS" get podsnapshots.podsnapshot.gke.io -o json
echo "trigger $state snapshot '$snap' after $(( $(date +%s) - t0 ))s" | tee "$RESULTS/d5-summary.txt" >&2
rec d5-at-snapshot counter

t0=$(date +%s)
k -n "$NS" patch sandbox $SB --type merge -p '{"spec":{"operatingMode":"Suspended"}}' >/dev/null
k -n "$NS" wait --for=delete pod/$SB --timeout=300s || true
echo "suspended (pod deleted) after $(( $(date +%s) - t0 ))s" | tee -a "$RESULTS/d5-summary.txt" >&2
sleep 15
t0=$(date +%s)
k -n "$NS" patch sandbox $SB --type merge -p '{"spec":{"operatingMode":"Running"}}' >/dev/null
k -n "$NS" wait --for=condition=Ready sandbox/$SB --timeout=900s
echo "resumed (Ready) after $(( $(date +%s) - t0 ))s" | tee -a "$RESULTS/d5-summary.txt" >&2
sleep 3
rec d5-after-resume k -n "$NS" logs $SB -c main --tail=3
rec d5-after-resume k -n "$NS" get pod $SB -o jsonpath='{.metadata.annotations}{"\n"}'
rec d5-after-resume k -n "$NS" get events --field-selector "involvedObject.name=$SB" --sort-by=.lastTimestamp -o custom-columns=TIME:.lastTimestamp,REASON:.reason,MSG:.message
grep -h boot= "$RESULTS"/d5-before.txt "$RESULTS"/d5-at-snapshot.txt "$RESULTS"/d5-after-resume.txt | tee -a "$RESULTS/d5-summary.txt" >&2
log "done; results in $RESULTS (cleanup.sh deletes the snapshots, the policy and the storage config)"
