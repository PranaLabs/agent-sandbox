#!/usr/bin/env bash
# D4: what happens when a gVisor sandbox writes past its ephemeral-storage
# limit, to its root file system and to an emptyDir.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run d4-ephemeral
TEST=d4-ephemeral
status() {
  k -n "$NS" get pod "$1" -o json 2>/dev/null | jq -r '"pod phase=\(.status.phase) reason=\(.status.reason // "") msg=\(.status.message // "")",
    (.status.containerStatuses[]? | "  \(.name) state=\(.state|keys[0]) \(.state.terminated.reason // "") exit=\(.state.terminated.exitCode // "")")' || echo "pod $1 gone"
  k -n "$NS" get sandbox "$1" -o jsonpath='{range .status.conditions[*]}sandbox {.type}={.status} {.reason}: {.message}{"\n"}{end}'
}
for where in rootfs emptydir; do
  SB=m0-d4-$where
  path=/tmp/fill; [ $where = emptydir ] && path=/scratch/fill
  apply_rendered d4-ephemeral.yaml NAME=$SB
  wait_ready $SB 900s
  rec "d4-$where" kx $SB main "df -h / /scratch /tmp; grep -E 'MemTotal|MemFree' /proc/meminfo"
  rec "d4-$where" kx $SB main "dd if=/dev/urandom of=$path bs=1M count=2048 2>&1 | tail -1; df -h / /scratch | tail -2; grep -E 'MemFree' /proc/meminfo"
  t0=$(date +%s)
  for _ in $(seq 1 40); do
    phase=$(k -n "$NS" get pod $SB -o jsonpath='{.status.phase}' 2>/dev/null || echo gone)
    [ "$phase" != Running ] && break; sleep 6
  done
  echo "after $(( $(date +%s) - t0 ))s:" | tee -a "$RESULTS/d4-$where.txt" >&2
  rec "d4-$where" status $SB
  rec "d4-$where" k -n "$NS" get events --field-selector "involvedObject.name=$SB" -o custom-columns=REASON:.reason,MSG:.message
  rec "d4-$where" k top pod $SB -n "$NS" --containers
done
m0_cleanup_test d4-ephemeral
log "done; results in $RESULTS"
