#!/usr/bin/env bash
# A5: N readers each read a Robot-RL-sized input tree (2,400 files, ~100 MB:
# 2,390 files of 20 KiB in 40 directories and 10 files of 5 MiB) from the
# share at the same moment, as gVisor Sandboxes and as runc Pods.
#
#   ./a5-nfs-concurrency.sh N [gvisor|runc|both]    (default: both)
#
# Each run reads its own freshly written tree, so the first reader on each
# node starts with a cold page cache; later readers on the same node share
# the host's cache. Needs m0-a-worker (a-nfs.sh) to write the trees.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
N=${1:?usage: a5-nfs-concurrency.sh N [gvisor|runc|both]}
WHICH=${2:-both}
start_run "a5-n$N"
TEST=a5-nfs
ip="$(filestore_ip)"
W=m0-a-worker
READER='while [ ! -e /mnt/s/m0/a5/GO-$RUN ]; do sleep 0.2; done; s=$(date +%s%N); n=$(find /mnt/s/m0/a5/$TREE -type f | tee /tmp/l | wc -l); xargs -a /tmp/l cat >/dev/null; e=$(date +%s%N); echo $(hostname) $s $e $n >/mnt/s/m0/a5/out-$RUN/$(hostname); [ -n \"$EXIT_AFTER\" ] && exit 0; exec sleep infinity'

make_tree() { # make_tree NAME
  kx $W main "python3 - <<PY
import os
root = '/mnt/csi/m0/a5/$1'
for d in range(40):
    os.makedirs(f'{root}/d{d:02d}', exist_ok=True)
    for i in range(60):
        if d * 60 + i >= 2390: break
        open(f'{root}/d{d:02d}/f{i:02d}.py', 'wb').write(os.urandom(20 * 1024))
os.makedirs(f'{root}/assets', exist_ok=True)
for i in range(10):
    open(f'{root}/assets/mesh{i}.bin', 'wb').write(os.urandom(5 << 20))
PY
du -sh /mnt/csi/m0/a5/$1; find /mnt/csi/m0/a5/$1 -type f | wc -l"
}

collect() { # collect RUNTAG: per-reader seconds and the makespan
  kx $W main "cat /mnt/csi/m0/a5/out-$1/*" >"$RESULTS/$1.raw"
  python3 - "$RESULTS/$1.raw" "$2" <<'PY' | tee "$RESULTS/$1.summary" >&2
import sys, statistics
rows = [l.split() for l in open(sys.argv[1]) if l.strip()]
d = sorted((int(e) - int(s)) / 1e9 for _, s, e, _ in rows)
starts = [int(s) for _, s, _, _ in rows]; ends = [int(e) for _, _, e, _ in rows]
q = lambda p: d[min(len(d) - 1, int(p * len(d)))]
print(f"{sys.argv[2]} readers={len(d)} files/reader={rows[0][3]} p50={q(.5):.2f}s p95={q(.95):.2f}s max={d[-1]:.2f}s min={d[0]:.2f}s makespan={(max(ends)-min(starts))/1e9:.2f}s")
PY
}

run_one() { # run_one gvisor|runc
  local rt=$1 tag="$1-n$N-$(date +%H%M%S)" tree t0
  tree="tree-$tag"
  log "$rt: writing $tree"
  make_tree "$tree" | tee -a "$RESULTS/trees.txt" >&2
  kx $W main "mkdir -p /mnt/csi/m0/a5/out-$tag"
  t0=$(date +%s)
  if [ "$rt" = gvisor ]; then
    for i in $(seq 1 "$N"); do
      render a5-reader-sandbox.yaml NAME="m0-a5-$i" TREE="$tree" RUNTAG="$tag" FILESTORE_IP="$ip" READER_SCRIPT="$READER"; echo ---
    done | k apply -f - >/dev/null
    for i in $(seq 1 "$N"); do wait_ready "m0-a5-$i" 900s >/dev/null; done
  else
    render a5-reader-job.yaml NAME="m0-a5-runc" N="$N" TREE="$tree" RUNTAG="$tag" FILESTORE_IP="$ip" READER_SCRIPT="$READER" | k apply -f - >/dev/null
    until [ "$(k -n "$NS" get pods -l job-name=m0-a5-runc --field-selector=status.phase=Running -o name | wc -l)" -ge "$N" ]; do sleep 3; done
  fi
  log "$rt: $N readers up after $(( $(date +%s) - t0 ))s; GO"
  k -n "$NS" get pods -l "$RUN_LABEL=$TEST" -o wide >"$RESULTS/$tag-pods.txt"
  kx $W main "touch /mnt/csi/m0/a5/GO-$tag"
  until [ "$(kx $W main "ls /mnt/csi/m0/a5/out-$tag | wc -l")" -ge "$N" ]; do sleep 3; done
  collect "$tag" "$rt"
  # Warm re-read: the same tree again, from one reader.
  if [ "$rt" = gvisor ]; then
    rec "$tag-warm" kx m0-a5-1 reader 's=$(date +%s%N); find /mnt/s/m0/a5/'"$tree"' -type f | xargs cat >/dev/null; echo warm_s=$(( ($(date +%s%N)-s)/1000000 ))ms'
    k -n "$NS" delete sandboxes -l "$RUN_LABEL=$TEST" --wait=false >/dev/null
  else
    k -n "$NS" delete job m0-a5-runc --wait=false >/dev/null
  fi
  until [ "$(k -n "$NS" get pods -l "$RUN_LABEL=$TEST" -o name | wc -l)" -eq 0 ]; do sleep 3; done
}

[ "$WHICH" = runc ] || run_one gvisor
[ "$WHICH" = gvisor ] || run_one runc
log "done; results in $RESULTS"
