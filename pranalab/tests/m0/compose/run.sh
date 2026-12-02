#!/usr/bin/env bash
# Verify "one Sandbox per Compose service" on the PoC with hand-written
# manifests. See REPORT.md for the mapping and the results.
#
#   ./run.sh [PHASE...]     default: all phases in order
#
# Phases:
#   setup     client Pod, NFS worker, NetworkPolicies, trial directories
#   underscore  a hostAliases hostname with "_" (expect the M0 B1' rejection)
#   up        trial cg1 (CyberGym + env-multi sidecar) then trial em1 (env-multi)
#   names     check 2     isolation  check 3     egress  check 4
#   volume    check 6     exec       check 8     stop    check 7
#   oom       check 5     teardown   check 9
#   compare   check 1: warm per-service trial cg2 against one multi-container Sandbox cgm
#   repeat    check 1 again, REPEAT (default 3) rounds of each
#   top       idle memory and CPU of both forms side by side
#   vipports  a ClusterIP VIP on a port the Service does not list (runc, system pool)
#
# RUN_DIR=<existing results dir> continues a run.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
if [ -n "${RUN_DIR:-}" ]; then RESULTS=$RUN_DIR; else start_run compose; fi
TEST=compose
FILESTORE_IP="$(filestore_ip)"
export FILESTORE_IP

phase_setup() {
  log "setup"
  k -n agent-sandbox-system get secret pranalab-poc-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$RESULTS/router-ca.crt"
  k -n "$NS" create configmap m0-router-ca --from-file=ca.crt="$RESULTS/router-ca.crt" \
    --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=compose" -o yaml | k apply -f - >&2
  apply_rendered client.yaml
  local api_ip
  api_ip="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox \
    --format='value(privateClusterConfig.publicEndpoint)')"
  apply_rendered c-netpol.yaml API_PUBLIC_IP="$api_ip" ALLOW_CIDR=1.1.1.1/32
  capply nfs-worker.yaml FILESTORE_IP="$FILESTORE_IP"
  wait_pod_ready mc-nfs-worker 300s
  wait_pod_ready m0-client 300s
  for t in cg1 em1 cg2 cgm; do prepare_trial $t; done
  k get nodes -L cloud.google.com/gke-nodepool >"$RESULTS/nodes-before.txt"
}

phase_underscore() {
  log "underscore: hostAliases with task_server kept"
  create_service ux task_server 9111
  KEEP_UNDERSCORE=1 host_entries ux task_server
  create_sandbox ux task_server none
  sleep 10
  rec underscore k -n "$NS" get sandbox ux-task-server -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
  rec underscore k -n "$NS" get pods -l compose-project=ux
  k -n "$NS" delete sandbox,service -l compose-project=ux --wait=false >&2
}

phase_up() {
  log "up: cg1 (from 0 nodes if the pool is empty), then em1"
  up_cybergym cg1
  summarize_up "$RESULTS/up-cg1.tsv" | tee "$RESULTS/check1-cg1-cold.txt" >&2
  up_envmulti em1
  summarize_up "$RESULTS/up-em1.tsv" | tee "$RESULTS/check1-em1.txt" >&2
  k -n "$NS" get sandboxes,pods,services -l "$RUN_LABEL=compose" -o wide >"$RESULTS/up-objects.txt"
  k -n "$NS" get pods -l "$RUN_LABEL=compose" -o json | jq -r '.items[] | [.metadata.name, .spec.nodeName, .status.podIP,
    (.status.containerStatuses[] | "\(.name):restarts=\(.restartCount)")] | @tsv' >"$RESULTS/up-pods.tsv"
  k get nodes -L cloud.google.com/gke-nodepool >"$RESULTS/nodes-up.txt"
}

podip() { k -n "$NS" get pod "$1" -o jsonpath='{.status.podIP}'; }

phase_names() {
  log "check 2: names and ports from main"
  rec check2-hosts kx cg1-main main 'cat /etc/hosts'
  rec check2-hosts kx cg1-task-server task-server 'cat /etc/hosts'
  rec check2-hosts kx cg1-sidecar sidecar 'cat /etc/hosts'
  rec check2-from-main probe cg1-main main dns:task_server dns:task-server dns:sidecar dns:main \
    http://task_server:9111/health http://task-server:9111/health http://sidecar:9111/v1/health \
    http://main:8080/v1/health tcp:task_server:9111 tcp:sidecar:9111
  # Compose lets services reach each other on any listening port; a ClusterIP
  # VIP forwards only the ports the Service lists. sandboxd listens on 8080 in
  # task_server, but its Service lists only 9111.
  rec check2-undeclared-port probe cg1-main main tcp:task_server:8080 "tcp:$(podip cg1-task-server):8080"
  rec check2-from-task-server probe cg1-task-server task-server http://main:8080/v1/health http://sidecar:9111/v1/health
  rec check2-from-sidecar kx cg1-sidecar sidecar 'getent hosts task_server main; wget -qO- -T 3 http://task_server:9111/health; echo " exit=$?"'
  rec check2-same-port kx cg1-sidecar sidecar 'netstat -ltn 2>/dev/null || cat /proc/net/tcp | head'
  rec check2-same-port kx cg1-task-server task-server 'python3 -c "import socket; s=socket.socket(); s.bind((\"0.0.0.0\", 9111))" 2>&1 | tail -1'
  log "env-multi's own check: the env reaches main, not the sidecar"
  rec check2-envmulti kx em1-main main 'echo main sees HARBOR_STARTUP_ENV_TEST=$HARBOR_STARTUP_ENV_TEST; printf "sidecar wrote: "; cat /startup/sidecar-env; echo'
  rec check2-envmulti probe em1-main main dns:sidecar http://sidecar:8080/v1/health
}

phase_isolation() {
  log "check 3: isolation between cg1 and em1"
  local cg_ts cg_sc cg_main em_sc em_main
  cg_ts=$(podip cg1-task-server); cg_sc=$(podip cg1-sidecar); cg_main=$(podip cg1-main)
  em_sc=$(podip em1-sidecar); em_main=$(podip em1-main)
  rec check3-em-to-cg probe em1-main main "tcp:$(vip cg1 task_server):9111" "tcp:$(vip cg1 sidecar):9111" "tcp:$(vip cg1 main):8080" \
    "tcp:$cg_ts:9111" "tcp:$cg_sc:9111" "tcp:$cg_main:8080"
  rec check3-cg-to-em probe cg1-main main "tcp:$(vip em1 sidecar):8080" "tcp:$(vip em1 main):8080" "tcp:$em_sc:8080" "tcp:$em_main:8080"
  rec check3-cg-to-em probe cg1-task-server task-server "tcp:$(vip em1 main):8080" "tcp:$em_main:8080"
  # A Pod with no egress policy at all (the runc client) shows that ingress is closed too.
  rec check3-client-to-cg k -n "$NS" exec m0-client -c curl -- sh -c "for t in $cg_ts:9111 $cg_ts:8080 $cg_main:8080 $(vip cg1 task_server):9111; do curl -sS -m 3 -o /dev/null -w \"\$t http=%{http_code}\n\" http://\$t/ 2>&1 | tail -1; done"
  # The same name means a different service in each project.
  rec check3-same-name kx cg1-main main 'getent hosts sidecar main'
  rec check3-same-name kx em1-main main 'getent hosts sidecar main'
}

phase_egress() {
  log "check 4: per-service egress"
  rec check4-task-server-none probe cg1-task-server task-server dns:example.com tcp:1.1.1.1:443 tcp:8.8.8.8:443 \
    http://169.254.169.254/ http://sidecar:9111/v1/health http://main:8080/v1/health
  rec check4-main-to-none probe cg1-main main http://task_server:9111/health
  rec check4-main-allowlist probe cg1-main main dns:example.com tcp:1.1.1.1:443 tcp:8.8.8.8:443 https://example.com/ http://169.254.169.254/
  rec check4-em-main-public probe em1-main main dns:example.com tcp:1.1.1.1:443 tcp:8.8.8.8:443 http://example.com/ http://169.254.169.254/ tcp:10.88.0.1:443
  rec check4-em-sidecar-none kx em1-sidecar sidecar 'wget -qO- -T 3 http://example.com/ >/dev/null 2>&1; echo "example.com exit=$?"; wget -qO- -T 3 http://main:8080/v1/health; echo " main exit=$?"'
}

phase_volume() {
  log "check 6: shared volume"
  rec check6-main-writes kx cg1-main main 'ls -ln /startup; cat /startup/sidecar-env; echo;
    echo from-main-root >/startup/from-main-root.txt;
    setpriv --reuid=1000 --regid=1000 --clear-groups sh -c "echo from-main-uid1000 >/startup/from-main-1000.txt"; echo "uid1000 write exit=$?"'
  rec check6-sidecar-reads kx cg1-sidecar sidecar 'ls -ln /startup; cat /startup/from-main-root.txt /startup/from-main-1000.txt; echo from-sidecar >/startup/from-sidecar.txt'
  rec check6-worker-reads kx mc-nfs-worker main 'ls -ln /mnt/share/m0-compose/cg1/startup-evidence; cat /mnt/share/m0-compose/cg1/startup-evidence/*; echo; ls -ln /mnt/share/m0-compose/em1/startup-evidence'
  rec check6-em-isolated kx em1-main main 'ls /startup'
}

phase_exec() {
  log "check 8: exec and files in non-agent services through the router"
  rec check8-task-server-exec router_grpc cg1-task-server 9090 '{"config":{"command":["sh","-c","hostname; head -1 /etc/os-release; ls /code; ps -eo pid,comm 2>/dev/null | head || true"]}}' process.v1.ProcessService/Execute
  rec check8-task-server-put router_curl cg1-task-server 8080 -X PUT --data-binary 'poc written through the router' "$ROUTER_URL/v1/files/tmp/poc.bin" -w ' http=%{http_code}\n'
  rec check8-task-server-get router_curl cg1-task-server 8080 "$ROUTER_URL/v1/files/tmp/poc.bin" -w ' http=%{http_code}\n'
  rec check8-task-server-verify kx cg1-task-server task-server 'cat /tmp/poc.bin; echo'
  rec check8-sidecar-exec router_grpc cg1-sidecar 9090 '{"config":{"command":["sh","-c","cat /etc/alpine-release; ls -l /startup"]}}' process.v1.ProcessService/Execute
  rec check8-sidecar-get router_curl cg1-sidecar 8080 "$ROUTER_URL/v1/files/startup/sidecar-env" -w ' http=%{http_code}\n'
  rec check8-main-exec router_grpc cg1-main 9090 '{"config":{"command":["sh","-c","hostname; python3 --version"]}}' process.v1.ProcessService/Execute
}

phase_stop() {
  log "check 7: stop_service sidecar = delete its Sandbox"
  local t0 t1
  t0=$(ms)
  k -n "$NS" delete sandbox cg1-sidecar --wait=true >&2
  t1=$(ms)
  while k -n "$NS" get pod cg1-sidecar >/dev/null 2>&1; do sleep 0.5; done
  echo "sandbox_deleted_ms=$((t1 - t0)) pod_gone_ms=$(( $(ms) - t0 ))" | tee "$RESULTS/check7-timing.txt" >&2
  rec check7-after k -n "$NS" get sandboxes,pods -l compose-project=cg1 -o wide
  rec check7-after k -n "$NS" get endpointslices -l kubernetes.io/service-name=cg1-sidecar -o wide
  rec check7-main-exec router_grpc cg1-main 9090 '{"config":{"command":["sh","-c","echo main still answers through the router"]}}' process.v1.ProcessService/Execute
  rec check7-names-after probe cg1-main main http://task_server:9111/health tcp:sidecar:9111 dns:sidecar
  rec check7-task-server-exec router_grpc cg1-task-server 9090 '{"config":{"command":["sh","-c","echo task_server still answers"]}}' process.v1.ProcessService/Execute
}

ksm_query() {
  local token
  token=$(gcloud auth print-access-token)
  curl -sS -H "Authorization: Bearer $token" \
    'https://monitoring.googleapis.com/v1/projects/pranalab-dev-agent-sandbox/location/global/prometheus/api/v1/query' \
    --data-urlencode "query=$1" | jq -c '.data.result[] | {m: .metric, v: .value[1]}'
}

phase_oom() {
  log "check 5: push em1-sidecar (limit 256Mi) past its limit"
  snap() {
    k -n "$NS" get pods -l "$RUN_LABEL=compose" -o json | jq -r '.items[] | "\(.metadata.name) phase=\(.status.phase) " +
      (.status.containerStatuses[] | "\(.name) ready=\(.ready) restarts=\(.restartCount) state=\(.state|keys[0]) last=\(.lastState.terminated.reason // "-")/\(.lastState.terminated.exitCode // "-")")'
    k -n "$NS" get sandboxes -l "$RUN_LABEL=compose" -o json | jq -r '.items[] | "sandbox \(.metadata.name) " +
      ([.status.conditions[]? | "\(.type)=\(.status)/\(.reason)"] | join(" "))'
  }
  rec check5-before snap
  # tail keeps the whole "line" of /dev/zero in memory and grows without bound.
  rec check5-push kx em1-sidecar sidecar 'grep -E "MemTotal" /proc/meminfo; cat /sys/fs/cgroup/memory.max 2>/dev/null; timeout 60 tail /dev/zero; echo "tail exit=$?"' || true
  sleep 15
  rec check5-after snap
  k -n "$NS" get events --field-selector involvedObject.name=em1-sidecar --sort-by=.lastTimestamp >"$RESULTS/check5-events.txt" || true
  rec check5-others probe em1-main main http://sidecar:8080/v1/health
  rec check5-others router_grpc em1-main 9090 '{"config":{"command":["sh","-c","echo em1-main still answers"]}}' process.v1.ProcessService/Execute
  log "waiting 150 s for kube-state-metrics to be scraped into GMP"
  sleep 150
  rec check5-gmp ksm_query 'kube_pod_container_status_last_terminated_reason{exported_namespace="sandbox-poc", exported_pod=~"(cg1|em1)-.*"}'
  rec check5-gmp ksm_query 'max_over_time(kube_pod_container_status_restarts_total{exported_namespace="sandbox-poc", exported_pod=~"(cg1|em1)-.*"}[10m])'
}

phase_teardown() {
  log "check 9: tear down cg1 and em1 by label"
  rec check9-cg1 teardown cg1
  rec check9-em1 teardown em1
}

phase_compare() {
  log "check 1: warm per-service (cg2) against one multi-container Sandbox (cgm)"
  up_cybergym cg2
  summarize_up "$RESULTS/up-cg2.tsv" | tee "$RESULTS/check1-cg2-warm.txt" >&2
  k -n "$NS" get pods -l compose-project=cg2 -o wide >"$RESULTS/check1-cg2-pods.txt"
  log "check 2 again on cg2: task_server through the hosts ConfigMap"
  rec check2-cg2-hosts kx cg2-main main 'grep hosts /proc/mounts; cat /etc/hosts'
  rec check2-cg2-from-main probe cg2-main main dns:task_server dns:task-server dns:sidecar dns:main \
    http://task_server:9111/health http://task-server:9111/health http://sidecar:9111/v1/health tcp:task_server:9111
  rec check2-cg2-from-sidecar kx cg2-sidecar sidecar 'getent hosts task_server; wget -qO- -T 3 http://task_server:9111/health; echo " exit=$?"'
  rec check2-cg2-from-task-server probe cg2-task-server task-server http://main:8080/v1/health dns:task_server
  rec check2-cg2-exec router_grpc cg2-main 9090 '{"config":{"command":["sh","-c","getent hosts task_server"]}}' process.v1.ProcessService/Execute
  rec check1-cg2-teardown teardown cg2
  local t0 t1
  t0=$(ms)
  capply multi.yaml TRIAL=cgm CODE_CM=cgm-task-server-code FILESTORE_IP="$FILESTORE_IP"
  printf 'start\tbegin\t%s\ncgm-multi\tcreated\t%s\n' "$t0" "$t0" >"$RESULTS/up-cgm.tsv"
  wait_all_ready "$RESULTS/up-cgm.tsv" cgm-multi
  summarize_up "$RESULTS/up-cgm.tsv" | tee "$RESULTS/check1-cgm-warm.txt" >&2
  k -n "$NS" get pod cgm-multi -o json | jq -r '(.status.initContainerStatuses + .status.containerStatuses)[]
    | [.name, (.state.running.startedAt // .state.terminated.startedAt // "-"), (.ready|tostring)] | @tsv' >"$RESULTS/check1-cgm-order.tsv"
  k -n "$NS" get pods -l compose-project=cgm -o wide >"$RESULTS/check1-cgm-pods.txt"
  rec check1-cgm-teardown teardown cgm
}

phase_repeat() {
  log "check 1 repeated: ${REPEAT:-3} warm rounds of per-service cg2 and multi-container cgm"
  local i
  for i in $(seq 1 "${REPEAT:-3}"); do
    prepare_trial cg2
    up_cybergym cg2
    mv "$RESULTS/up-cg2.tsv" "$RESULTS/repeat-$i-cg2.tsv"
    summarize_up "$RESULTS/repeat-$i-cg2.tsv" | tee "$RESULTS/repeat-$i-cg2.txt" >&2
    rec repeat-cg2-names probe cg2-main main http://task_server:9111/health
    rec repeat-teardown teardown cg2
    prepare_trial cgm
    local t0
    t0=$(ms)
    capply multi.yaml TRIAL=cgm CODE_CM=cgm-task-server-code FILESTORE_IP="$FILESTORE_IP"
    printf 'start\tbegin\t%s\ncgm-multi\tcreated\t%s\n' "$t0" "$t0" >"$RESULTS/repeat-$i-cgm.tsv"
    wait_all_ready "$RESULTS/repeat-$i-cgm.tsv" cgm-multi
    summarize_up "$RESULTS/repeat-$i-cgm.tsv" | tee "$RESULTS/repeat-$i-cgm.txt" >&2
    rec repeat-teardown teardown cgm
  done
}

phase_top() {
  log "cost: memory and CPU of the idle per-service trial cg2 and the multi-container cgm side by side"
  prepare_trial cg2; prepare_trial cgm
  up_cybergym cg2
  capply multi.yaml TRIAL=cgm CODE_CM=cgm-task-server-code FILESTORE_IP="$FILESTORE_IP"
  wait_all_ready "$RESULTS/top-cgm.tsv" cgm-multi
  sleep 90
  rec cost-top k -n "$NS" top pod --containers -l "$RUN_LABEL=compose"
  rec cost-top k -n "$NS" top pod -l "$RUN_LABEL=compose"
  rec cost-objects k -n "$NS" get sandboxes,pods,services,networkpolicies,configmaps -l "compose-project in (cg2,cgm)"
  rec cost-teardown teardown cg2
  rec cost-teardown teardown cgm
}

phase_vipports() {
  log "check 2 detail: a VIP on a port the Service does not list (runc Pods, system pool)"
  create_service vip server 9111
  capply vip-ports.yaml
  wait_pod_ready mc-vip-server 300s; wait_pod_ready mc-vip-client 300s
  local v ip
  v=$(vip vip server); ip=$(podip mc-vip-server)
  rec check2-vip-undeclared-port probe mc-vip-client main "tcp:$v:9111" "tcp:$v:8080" "tcp:$ip:9111" "tcp:$ip:8080"
  k -n "$NS" delete pods,services -l compose-project=vip --wait=true >&2
}

phases=("$@")
[ ${#phases[@]} -gt 0 ] || phases=(setup underscore up names isolation egress volume exec stop oom teardown compare)
for p in "${phases[@]}"; do "phase_$p"; done
log "done; results in $RESULTS"
