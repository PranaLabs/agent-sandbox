#!/usr/bin/env bash
# B1-B8: one gVisor Sandbox with several containers, the substrate a Compose
# translation would use.
#
#   ./b-multi.sh
#
# Needs the client Pod (lib.sh client_pod) for the router paths in B6.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run b-multi
TEST=b-multi
client_pod >/dev/null
SB=m0-b-compose

# Kubernetes validates hostAliases hostnames as RFC 1123 names, but the
# Sandbox CRD does not validate its podTemplate that deeply. Create a Sandbox
# with a Compose-style service name (my_cache) and record what happens.
apply_rendered b-compose.yaml NAME=m0-b-underscore RESTART=Never ALIASES='db, web, my_cache'
sleep 10
rec b1-underscore-alias k -n "$NS" get sandbox m0-b-underscore -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
rec b1-underscore-alias k -n "$NS" get pod m0-b-underscore
k -n "$NS" delete sandbox m0-b-underscore --wait=false >/dev/null

t0=$(date +%s)
apply_rendered b-compose.yaml NAME=$SB RESTART=Never ALIASES='db, web, cache, my-cache'
k -n "$NS" wait --for=condition=Ready "sandbox/$SB" --timeout=900s
echo "create_to_ready_s=$(( $(date +%s) - t0 ))" >"$RESULTS/b2-ready.txt"
k -n "$NS" get pod $SB -o json >"$RESULTS/b-pod.json"

log "B2: start order (startedAt of each container, and Sandbox Ready transition)"
jq -r '(.status.initContainerStatuses + .status.containerStatuses)[]
  | [.name, (.state.running.startedAt // .state.terminated.startedAt // "-"), (.state.terminated.finishedAt // "-"), (.started|tostring), (.ready|tostring)] | @tsv' \
  "$RESULTS/b-pod.json" | tee "$RESULTS/b2-order.tsv" >&2
k -n "$NS" get sandbox $SB -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason} {.lastTransitionTime}{"\n"}{end}' \
  | tee -a "$RESULTS/b2-order.tsv" >&2
k -n "$NS" get events --field-selector "involvedObject.name=$SB" --sort-by=.firstTimestamp \
  -o custom-columns=FIRST:.firstTimestamp,REASON:.reason,MSG:.message >"$RESULTS/b2-events.txt"

log "B1: reachability from the agent"
rec b1-reach kx $SB agent 'cat /etc/hosts; python3 - <<EOF
import socket, urllib.request
for host in ["localhost", "db", "web", "cache", "my-cache"]:
    for port in [5432, 80, 6379]:
        s = socket.socket(); s.settimeout(2)
        try:
            s.connect((host, port)); r = "open"
        except Exception as e:
            r = type(e).__name__
        s.close()
        print(f"{host}:{port} {r}")
print(urllib.request.urlopen("http://web/").read()[:60])
EOF'
rec b1-psql kx $SB db 'psql -U postgres -h db -c "select version()" -tA'

log "B5: shared /dev/shm and workspace"
rec b5-shm kx $SB agent 'df -h /dev/shm; python3 -c "
from multiprocessing import shared_memory
s = shared_memory.SharedMemory(name=\"m0shm\", create=True, size=1<<20); s.buf[:5] = b\"hello\"; print(\"created /dev/shm/m0shm\")
" ; ls -l /dev/shm; echo from-agent >/shared/hello.txt'
rec b5-shm-db kx $SB db 'ls -l /dev/shm; head -c5 /dev/shm/m0shm; echo; cat /shared/hello.txt; df -h /dev/shm'
rec b5-shared-web kx $SB web 'cat /shared/hello.txt'
rec b5-postgres-shm kx $SB db 'psql -U postgres -h 127.0.0.1 -tA -c "show dynamic_shared_memory_type" -c "set max_parallel_workers_per_gather=2" -c "select count(*) from generate_series(1,2000000)"'

log "B6: exec and files per container"
rec b6-kubectl-exec kx $SB web 'cat /etc/os-release | head -2; nginx -v'
rec b6-router-agent-exec router_grpc $SB 9090 '{"config":{"command":["sh","-c","hostname; cat /etc/os-release | head -1; which python3"]}}' process.v1.ProcessService/Execute
rec b6-router-web-exec router_grpc $SB 29091 '{"config":{"command":["sh","-c","cat /etc/os-release | head -1; nginx -v 2>&1; ls /usr/share/nginx/html"]}}' process.v1.ProcessService/Execute
rec b6-router-web-put router_curl $SB 29081 -X PUT --data-binary 'written through sandboxd in web' "$ROUTER_URL/v1/files/usr/share/nginx/html/m0.txt" -w ' http=%{http_code}\n'
rec b6-web-serves-it kx $SB agent 'python3 -c "import urllib.request; print(urllib.request.urlopen(\"http://web/m0.txt\").read())"'
rec b6-router-db-port router_curl $SB 5432 "$ROUTER_URL/" -m 5 -w ' http=%{http_code}\n'
rec b6-agent-sees-db-fs kx $SB agent 'ls /var/lib/postgresql 2>&1; ls /proc/1/root 2>&1 | head -3; ps -eo pid,user,comm 2>/dev/null | head -20 || ls /proc | head'

log "B7: stopping one service"
# cache is a regular container. Pod restartPolicy Never: once its process
# exits it stays down, while db, web and agent keep running.
rec b7-stop-cache kx $SB cache 'redis-cli shutdown nosave; echo exit=$?'
sleep 10
snap_status() {
  k -n "$NS" get pod $SB -o json | jq -r '"pod phase=\(.status.phase) Ready=\(.status.conditions[]|select(.type=="Ready")|.status)",
    ((.status.initContainerStatuses + .status.containerStatuses)[] | "  \(.name) ready=\(.ready) restarts=\(.restartCount) state=\(.state|keys[0]) \(.state.terminated.reason // "") \(.state.terminated.exitCode // "")")'
  k -n "$NS" get sandbox $SB -o jsonpath='{range .status.conditions[*]}sandbox {.type}={.status} {.reason}{"\n"}{end}'
}
rec b7-after-stop-cache snap_status
rec b7-router-exec-after-stop router_grpc $SB 9090 '{"config":{"command":["sh","-c","echo agent still answers"]}}' process.v1.ProcessService/Execute
# The router's Pod-IP cache holds only Ready Pods. A caller that knows the
# Pod's IP can still name it with X-Sandbox-Pod-IP (not allowed with
# scoped-token v2).
podip=$(k -n "$NS" get pod $SB -o jsonpath='{.status.podIP}')
rec b7-router-podip-override router_curl $SB 8080 -H "X-Sandbox-Pod-IP: $podip" "$ROUTER_URL/v1/files/etc/hostname" -w ' http=%{http_code}\n'
# web is a native sidecar: its restartPolicy Always restarts it whatever the
# Pod's policy is, so it cannot be stopped by killing its process.
rec b7-kill-web kx $SB web 'kill 1; echo exit=$?'
sleep 8
rec b7-after-kill-web snap_status
# A service process that is not the container's main process can be stopped
# and started again while the container (and the Pod's readiness) stays up:
# start a second nginx on :8081 by exec, then stop it with a signal.
rec b7-exec-managed-start kx $SB web 'sed "s/listen  *80;/listen 8081;/; s/listen  *\[::\]:80;//" /etc/nginx/conf.d/default.conf >/tmp/d8081.conf
  printf "pid /tmp/n2.pid;\nevents {}\nhttp { include /tmp/d8081.conf; }\n" >/tmp/n2.conf
  nginx -c /tmp/n2.conf >/dev/null 2>&1 </dev/null && sleep 1 && wget -qO- http://127.0.0.1:8081/ | head -c 40; echo; echo started pid $(cat /tmp/n2.pid)'
rec b7-exec-managed-stop kx $SB web 'kill $(cat /tmp/n2.pid); sleep 1; wget -qO- -T 2 http://127.0.0.1:8081/ >/dev/null 2>&1 && echo still serving || echo stopped; wget -qO- http://127.0.0.1:80/ | head -c 20; echo " <- main nginx on :80 still up"'
rec b7-after-managed-stop snap_status

log "B3: two containers on one port"
apply_rendered b-ports.yaml NAME=m0-b-ports-never RESTART=Never
apply_rendered b-ports.yaml NAME=m0-b-ports-always RESTART=Always
sleep 75
for n in m0-b-ports-never m0-b-ports-always; do
  ports_status() { k -n "$NS" get pod "$1" -o json | jq -r '"\(.metadata.name) phase=\(.status.phase)", (.status.containerStatuses[] | "  \(.name) ready=\(.ready) restarts=\(.restartCount) state=\(.state|tostring) last=\(.lastState.terminated.reason // "")")'; }
  rec b3-ports ports_status $n
  rec b3-ports k -n "$NS" get sandbox $n -o jsonpath='{range .status.conditions[*]}sandbox {.type}={.status} {.reason}: {.message}{"\n"}{end}'
  rec b3-ports k -n "$NS" logs $n -c second --tail=5
  rec b3-ports k -n "$NS" logs $n -c second --previous --tail=3
done

log "B4: per-container memory limits"
SBM=m0-b-mem
apply_rendered b-mem.yaml NAME=$SBM RESTART=Never
k -n "$NS" wait --for=condition=Ready "sandbox/$SBM" --timeout=900s
for c in agent svc-a svc-b; do
  rec b4-meminfo kx $SBM $c "echo == $c; grep -E 'MemTotal|MemAvailable' /proc/meminfo; cat /sys/fs/cgroup/memory.max 2>/dev/null; cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null; nproc"
done
snap_mem() {
  k -n "$NS" get pod $SBM -o json | jq -r '"pod phase=\(.status.phase) reason=\(.status.reason // "") Ready=\(.status.conditions[]|select(.type=="Ready")|.status)",
    (.status.containerStatuses[] | "  \(.name) ready=\(.ready) restarts=\(.restartCount) state=\(.state|keys[0]) \(.state.terminated.reason // "") exit=\(.state.terminated.exitCode // "")")'
  k -n "$NS" get sandbox $SBM -o jsonpath='{range .status.conditions[*]}sandbox {.type}={.status} {.reason}: {.message}{"\n"}{end}'
}
# svc-a (limit 256Mi) allocates 400 MiB; agent and svc-b hold 200 MiB each.
kx $SBM agent 'nohup stress-ng --vm 1 --vm-bytes 200M --vm-keep --vm-hang 0 --timeout 0 >/dev/null 2>&1 &'
kx $SBM svc-b 'nohup stress-ng --vm 1 --vm-bytes 200M --vm-keep --vm-hang 0 --timeout 0 >/dev/null 2>&1 &'
sleep 5
rec b4-svc-a-over kx $SBM svc-a 'stress-ng --vm 1 --vm-bytes 400M --vm-keep --timeout 40s --metrics-brief 2>&1 | tail -4; echo exit=$?'
sleep 10
rec b4-after-svc-a snap_mem
rec b4-after-svc-a k top pod $SBM -n "$NS" --containers
rec b4-dmesg kx $SBM agent 'dmesg 2>/dev/null | tail -5'
# Then the whole Pod past the sum of the limits (1.75 GiB): svc-b allocates
# 1.6 GiB on top of what the others hold.
rec b4-svc-b-over kx $SBM svc-b 'stress-ng --vm 1 --vm-bytes 1600M --vm-keep --timeout 40s 2>&1 | tail -3; echo exit=$?'
sleep 15
rec b4-after-svc-b snap_mem
k -n "$NS" get events --field-selector "involvedObject.name=$SBM" -o custom-columns=REASON:.reason,MSG:.message >"$RESULTS/b4-events.txt" || true

log "B8: controller view of a multi-container Pod"
rec b8-podtemplate-labels k -n "$NS" get pod $SB -o jsonpath='{.metadata.labels}{"\n"}{.metadata.annotations}{"\n"}'
rec b8-sandbox-status k -n "$NS" get sandbox $SB -o jsonpath='{.status}{"\n"}'
log "done; results in $RESULTS"
