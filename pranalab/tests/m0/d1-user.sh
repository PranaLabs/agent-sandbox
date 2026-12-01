#!/usr/bin/env bash
# D1: can a gateway run a command as another user without patching sandboxd
# (whose ProcessConfig has no user field)? Tries su, setpriv and runuser in
# the sandboxd image, a Debian image and Ubuntu, under gVisor, by kubectl exec
# and through the router to sandboxd.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run d1-user
TEST=d1-user
client_pod >/dev/null
SB=m0-d1-users
apply_rendered d1-users.yaml NAME=$SB
wait_ready $SB 900s
TRY='echo "== $(. /etc/os-release 2>/dev/null; echo $PRETTY_NAME) as $(id -u)";
  for t in su setpriv runuser; do printf "%-8s %s\n" $t "$(command -v $t || echo missing)"; done
  grep -E "^(nobody|daemon|www-data|ubuntu):" /etc/passwd | cut -d: -f1,3 | tr "\n" " "; echo
  echo "-- su -s /bin/sh nobody -c id"; su -s /bin/sh nobody -c id 2>&1; echo "exit=$?"
  echo "-- setpriv --reuid=1000 --regid=1000 --clear-groups id"; setpriv --reuid=1000 --regid=1000 --clear-groups id 2>&1; echo "exit=$?"
  echo "-- setpriv to uid 1000 then write /tmp/u1000"; setpriv --reuid=1000 --regid=1000 --clear-groups sh -c "echo x >/tmp/u1000 && ls -ln /tmp/u1000" 2>&1; echo "exit=$?"
  echo "-- runuser -u nobody -- id"; runuser -u nobody -- id 2>&1; echo "exit=$?"
  echo "-- capabilities"; grep Cap /proc/self/status'
for c in sbd py ub; do rec "d1-$c" kx $SB $c "$TRY"; done
rec d1-nonroot kx $SB nonroot 'id; su -s /bin/sh root -c id </dev/null 2>&1; echo "su to root exit=$?"; setpriv --reuid=0 id 2>&1; echo "setpriv to root exit=$?"'
# Through the router to sandboxd, as the gateway would call it.
rec d1-router-setpriv router_grpc $SB 9090 '{"config":{"command":["su","-s","/bin/sh","nobody","-c","id; echo HOME=$HOME"]}}' process.v1.ProcessService/Execute
rec d1-router-env router_grpc $SB 9090 '{"config":{"command":["sh","-c","id; echo HOME=$HOME USER=$USER PATH=$PATH"]}}' process.v1.ProcessService/Execute
log "done; results in $RESULTS"
