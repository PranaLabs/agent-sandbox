#!/usr/bin/env bash
# A4 (locks): do flock and fcntl locks on the share reach other sandboxes and
# runc Pods? Needs the objects a-nfs.sh creates (m0-a-nfs1, m0-a-nfs2,
# m0-a-worker). One side holds both locks for 25 s, the others try to take
# them without waiting.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
[ -n "${RESULTS:-}" ] || start_run a-locks
S1=m0-a-nfs1 S2=m0-a-nfs2 W=m0-a-worker

LOCKPY='import fcntl, sys, time, subprocess
d, action = sys.argv[1], sys.argv[2]
if action == "hold":
    f = open(d + "/lock.flock", "a"); fcntl.flock(f, fcntl.LOCK_EX)
    g = open(d + "/lock.fcntl", "r+"); fcntl.lockf(g, fcntl.LOCK_EX)
    print("holding", flush=True); time.sleep(25)
else:
    f = open(d + "/lock.flock", "a")
    try: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB); print("flock: ACQUIRED (holder not seen)")
    except OSError as e: print("flock: refused", e.strerror)
    g = open(d + "/lock.fcntl", "r+")
    try: fcntl.lockf(g, fcntl.LOCK_EX | fcntl.LOCK_NB); print("fcntl: ACQUIRED (holder not seen)")
    except OSError as e: print("fcntl: refused", e.strerror)'
put() { k -n "$NS" exec -i "$1" -c "$2" -- sh -c 'cat >/tmp/lock.py' <<<"$LOCKPY"; }
for p in "$S1 agent" "$S2 agent" "$W main"; do put $p; done
kx $S1 agent 'touch /mnt/sub/lock.flock /mnt/sub/lock.fcntl; chmod 666 /mnt/sub/lock.flock /mnt/sub/lock.fcntl'

hold() { kx "$1" "$2" "nohup python3 /tmp/lock.py $3 hold >/tmp/hold.log 2>&1 &"; sleep 3; }
try() { echo "== $4: $1"; kx "$1" "$2" "python3 /tmp/lock.py $3 try"; }

hold $S1 agent /mnt/sub
rec a4-locks try $S1 agent /mnt/sub "holder sandbox nfs1, same sandbox second process"
rec a4-locks try $S2 agent /mnt/sub "holder sandbox nfs1, other sandbox"
rec a4-locks try $W main /mnt/csi/m0/a/rw "holder sandbox nfs1, runc worker"
sleep 25
hold $W main /mnt/csi/m0/a/rw
rec a4-locks try $S1 agent /mnt/sub "holder runc worker, sandbox"
sleep 25
