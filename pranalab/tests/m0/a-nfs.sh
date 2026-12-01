#!/usr/bin/env bash
# A1-A4: the PoC Filestore share under gVisor.
#
#   ./a-nfs.sh            run A1-A4, keep the objects (A5 and cleanup.sh reuse the PV)
#
# Objects: PV/PVC m0-filestore (static Filestore CSI), Sandboxes m0-a-nfs1
# (root) and m0-a-nfs2 (uid 1000) on the gvisor pool, both mounting the share
# through the CSI PV (whole share, a subPath read-write, a subPath read-only)
# and as an inline nfs volume, and runc Pod m0-a-worker on the system pool,
# which stands in for a Harbor worker. Files go under m0/ on the share;
# cleanup.sh removes them.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run a-nfs
TEST=a-nfs
ip="$(filestore_ip)"

apply_rendered a-pv.yaml FILESTORE_IP="$ip"
apply_rendered a-runc-pod.yaml NAME=m0-a-worker POOL=system
apply_rendered a-nfs-sandbox.yaml NAME=m0-a-nfs1 SUBDIR=a POOL=gvisor RUN_AS=0 FILESTORE_IP="$ip"
apply_rendered a-nfs-sandbox.yaml NAME=m0-a-nfs2 SUBDIR=a POOL=gvisor RUN_AS=1000 FILESTORE_IP="$ip"
wait_pod_ready m0-a-worker
# Seed the read-only directory before the sandboxes start reading it.
kx m0-a-worker main 'mkdir -p /mnt/csi/m0/a/ro /mnt/csi/m0/a/rw && echo seed >/mnt/csi/m0/a/ro/seed.txt && echo secret >/mnt/csi/m0/a/secret.txt'
wait_ready m0-a-nfs1 900s; wait_ready m0-a-nfs2 900s
S1=m0-a-nfs1 S2=m0-a-nfs2 W=m0-a-worker
k -n "$NS" get pods -o wide -l "$RUN_LABEL=a-nfs" >"$RESULTS/pods.txt"

log "A1: mounts"
rec a1-mounts kx $S1 agent 'grep -E "/mnt/" /proc/mounts; df -h /mnt/csi /mnt/sub /mnt/ro /mnt/inline'
rec a1-rw kx $S1 agent 'echo csi >/mnt/csi/m0/a/csi.txt && echo sub >/mnt/sub/sub.txt && echo inline >/mnt/inline/m0/a/inline.txt && cat /mnt/csi/m0/a/csi.txt /mnt/sub/sub.txt /mnt/inline/m0/a/inline.txt /mnt/ro/seed.txt'
rec a1-ro-write kx $S1 agent 'touch /mnt/ro/new; echo "touch exit=$?"'
rec a1-view-worker kx $W main 'ls -ln /mnt/csi/m0/a /mnt/csi/m0/a/rw'

log "A2: ownership"
rec a2-write kx $S1 agent 'umask; echo root >/mnt/sub/by-root.txt; mkdir -p /mnt/sub/by-root.d;
  setpriv --reuid=1000 --regid=1000 --clear-groups sh -c "id; echo u1000 >/mnt/sub/by-setpriv-1000.txt; mkdir /mnt/sub/by-setpriv-1000.d; echo private >/mnt/sub/private-1000.txt; chmod 600 /mnt/sub/private-1000.txt"; echo "setpriv exit=$?"'
rec a2-write-uid1000-container kx $S2 agent 'id; echo c1000 >/mnt/sub/by-container-1000.txt; mkdir /mnt/sub/by-container-1000.d; echo "exit=$?"; touch /mnt/sub/by-root.txt; echo "touch root-owned exit=$?"'
rec a2-view-sandbox2 kx $S2 agent 'ls -ln /mnt/sub; cat /mnt/sub/private-1000.txt; echo "read private exit=$?"'
rec a2-view-worker kx $W main 'ls -ln /mnt/csi/m0/a/rw; stat -c "%n %u:%g %a" /mnt/csi/m0/a/rw/*;
  cat /mnt/csi/m0/a/rw/private-1000.txt; echo "root read private exit=$?";
  setpriv --reuid=1000 --regid=1000 --clear-groups cat /mnt/csi/m0/a/rw/private-1000.txt; echo "uid1000 read private exit=$?";
  setpriv --reuid=1001 --regid=1001 --clear-groups cat /mnt/csi/m0/a/rw/private-1000.txt; echo "uid1001 read private exit=$?";
  rm -rf /mnt/csi/m0/a/rw/by-setpriv-1000.d; echo "root rm exit=$?"'

# Harbor's worker creates each output directory for the agent's uid before
# the trial. Do the same here, then retry the uid 1000 writes.
kx $W main 'mkdir -p /mnt/csi/m0/a/rw/out-1000 && chown 1000:1000 /mnt/csi/m0/a/rw/out-1000'
rec a2-write-owned-dir kx $S1 agent 'setpriv --reuid=1000 --regid=1000 --clear-groups sh -c "echo u1000 >/mnt/sub/out-1000/by-setpriv-1000.txt; mkdir /mnt/sub/out-1000/by-setpriv-1000.d; echo private >/mnt/sub/out-1000/private-1000.txt; chmod 600 /mnt/sub/out-1000/private-1000.txt"; echo "setpriv exit=$?"; echo root >/mnt/sub/out-1000/by-root.txt'
rec a2-write-owned-dir kx $S2 agent 'echo c1000 >/mnt/sub/out-1000/by-container-1000.txt; mkdir /mnt/sub/out-1000/by-container-1000.d; echo "exit=$?"; ls -ln /mnt/sub/out-1000; cat /mnt/sub/out-1000/private-1000.txt; echo "uid1000 container reads private exit=$?"'
rec a2-view-worker-owned kx $W main 'stat -c "%n %u:%g %a" /mnt/csi/m0/a/rw/out-1000/*;
  cat /mnt/csi/m0/a/rw/out-1000/private-1000.txt; echo "root read private exit=$?";
  setpriv --reuid=1000 --regid=1000 --clear-groups cat /mnt/csi/m0/a/rw/out-1000/private-1000.txt; echo "uid1000 read private exit=$?";
  setpriv --reuid=1001 --regid=1001 --clear-groups cat /mnt/csi/m0/a/rw/out-1000/private-1000.txt; echo "uid1001 read private exit=$?";
  rm -rf /mnt/csi/m0/a/rw/out-1000/by-container-1000.d; echo "root rm uid1000 dir exit=$?"'

log "A3: escape attempts"
rec a3-in-sandbox kx $S1 agent '
  ln -sfn / /mnt/sub/abs-root; ln -sfn ../../.. /mnt/sub/rel-up; ln -sfn ../secret.txt /mnt/sub/sibling;
  echo "-- ls /mnt/sub/rel-up (expect the container root, not the share)"; ls /mnt/sub/rel-up | head;
  echo "-- cat /mnt/sub/sibling"; cat /mnt/sub/sibling; echo "exit=$?";
  echo "-- cat /mnt/sub/../secret.txt"; cat /mnt/sub/../secret.txt; echo "exit=$?";
  echo "-- ro: remount"; mount -o remount,rw /mnt/ro; echo "exit=$?";
  echo "-- ro: chmod"; chmod 777 /mnt/ro/seed.txt; echo "exit=$?";
  echo "-- ro: symlink"; ln -s / /mnt/ro/x; echo "exit=$?";
  echo "-- ro: rm"; rm /mnt/ro/seed.txt; echo "exit=$?";
  echo "-- hard link from ro into rw"; ln /mnt/ro/seed.txt /mnt/sub/hl-from-ro; echo "exit=$?";
  echo "-- nfs mount syscall"; mkdir -p /tmp/m; mount -t nfs '"$ip"':/sandbox /tmp/m; echo "exit=$?"'
# The subPath symlink attack (CVE-2017-1002101): a later Pod that mounts a
# subPath the sandbox turned into a symlink. The kubelet must refuse it.
kx $S1 agent 'ln -sfn ../../../../../../../.. /mnt/sub/far-up'
for link in abs-root far-up; do
  name="m0-a-escape-$link"
  apply_rendered a-subpath-sandbox.yaml NAME="$name" SUBPATH="m0/a/rw/$link"
done
sleep 60
for link in abs-root far-up; do
  name="m0-a-escape-$link"
  rec "a3-subpath-symlink-$link" k -n "$NS" get pod "$name" -o jsonpath='{range .status.containerStatuses[*]}{.name} {.state}{"\n"}{end}'
  rec "a3-subpath-symlink-$link" k -n "$NS" get events --field-selector "involvedObject.name=$name" -o custom-columns=REASON:.reason,MSG:.message
  rec "a3-subpath-symlink-$link" k -n "$NS" get sandbox "$name" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
  k -n "$NS" exec "$name" -c agent -- ls /mnt/x 2>&1 | head -5 | tee -a "$RESULTS/a3-subpath-symlink-$link.txt" >&2 || true
done
k -n "$NS" delete sandbox m0-a-escape-abs-root m0-a-escape-far-up --wait=false >/dev/null

log "A4: POSIX behaviour"
# Rename atomicity: S1 replaces f.txt 300 times (write temp, rename); S2 reads
# it in a loop and counts reads that are not one whole 64 KiB version.
kx $S1 agent 'python3 -c "open(\"/mnt/sub/f.txt\",\"wb\").write(b\"0\"*65536)"'
kx $S1 agent 'nohup python3 -c "
import os
for i in range(300):
    b = str(i % 10).encode() * 65536
    with open(\"/mnt/sub/.f.tmp\", \"wb\") as f: f.write(b)
    os.rename(\"/mnt/sub/.f.tmp\", \"/mnt/sub/f.txt\")
open(\"/mnt/sub/writer.done\",\"w\").close()
" >/tmp/w.log 2>&1 &'
rec a4-rename kx $S2 agent 'python3 -c "
import os, time
ok = bad = missing = 0
while not os.path.exists(\"/mnt/sub/writer.done\"):
    try:
        b = open(\"/mnt/sub/f.txt\",\"rb\").read()
    except FileNotFoundError:
        missing += 1; continue
    if len(b) == 65536 and b == b[:1] * 65536: ok += 1
    else: bad += 1
print(f\"whole={ok} torn={bad} enoent={missing}\")
"'
rm_f() { kx $S1 agent "rm -f /mnt/sub/writer.done"; }; rm_f
# flock and fcntl locks across sandboxes: a-locks.sh.
"$M0_DIR/a-locks.sh"
rec a4-fsync kx $S1 agent 'python3 -c "
import os, time
f = open(\"/mnt/sub/fsync.dat\", \"wb\"); t = time.time()
for i in range(200):
    f.write(b\"x\" * 4096); f.flush(); os.fsync(f.fileno())
print(f\"200 x (4 KiB write + fsync): {(time.time()-t)*1000/200:.2f} ms each\")
"'
rec a4-fsync-runc kx $W main 'python3 -c "
import os, time
f = open(\"/mnt/csi/m0/a/rw/fsync-runc.dat\", \"wb\"); t = time.time()
for i in range(200):
    f.write(b\"x\" * 4096); f.flush(); os.fsync(f.fileno())
print(f\"runc: 200 x (4 KiB write + fsync): {(time.time()-t)*1000/200:.2f} ms each\")
"'
rec a4-hardlink kx $S1 agent 'echo h >/mnt/sub/h1 && ln /mnt/sub/h1 /mnt/sub/h2 && stat -c "%n inode=%i links=%h" /mnt/sub/h1 /mnt/sub/h2'
rec a4-hardlink-view-worker kx $W main 'stat -c "%n inode=%i links=%h" /mnt/csi/m0/a/rw/h1 /mnt/csi/m0/a/rw/h2'
rec a4-bigfile-write kx $S1 agent 'dd if=/dev/zero of=/mnt/sub/big.bin bs=1M count=1024 conv=fsync 2>&1 | tail -1'
rec a4-bigfile-read-other-sandbox kx $S2 agent 'dd if=/mnt/sub/big.bin of=/dev/null bs=1M 2>&1 | tail -1'
rec a4-bigfile-reread-same kx $S1 agent 'dd if=/mnt/sub/big.bin of=/dev/null bs=1M 2>&1 | tail -1'
rec a4-bigfile-write-runc kx $W main 'dd if=/dev/zero of=/mnt/csi/m0/a/rw/big-runc.bin bs=1M count=1024 conv=fsync 2>&1 | tail -1'
rec a4-bigfile-read-runc kx $W main 'dd if=/mnt/csi/m0/a/rw/big.bin of=/dev/null bs=1M 2>&1 | tail -1'
rec a4-df kx $S1 agent 'df -h /mnt/sub /mnt/csi; df -i /mnt/sub'
kx $W main 'rm -f /mnt/csi/m0/a/rw/big.bin /mnt/csi/m0/a/rw/big-runc.bin'
log "done; results in $RESULTS"
