#!/usr/bin/env bash
# The three follow-up checks to REPORT.md ("三项补充验证"). Every object is
# labelled m0.pranalab.ai/test=compose2.
#
#   ./run2.sh [PHASE...]    default: setup api router pnr
#
#   setup   M0 egress policies, router client, NFS worker, volume directories
#   api     item 1: api_up.py, one trial from 0 sandbox nodes, then 5 warm
#           per-service and 5 warm multi-container trials alternating, then
#           10 per-service trials at once (requests lowered to fit one node)
#   router  item 2: the router's DNS fallback against a same-named ClusterIP
#   pnr     item 3: what a dependant sees through the ClusterIP, with
#           publishNotReadyAddresses false and true
#
# PYTHON=<venv python with the kubernetes client> (api_up.py needs it).
# RUN_DIR=<existing results dir> continues a run.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
if [ -n "${RUN_DIR:-}" ]; then RESULTS=$RUN_DIR; else start_run compose2; fi
TEST=compose2
export COMPOSE_TEST=compose2
FILESTORE_IP="$(filestore_ip)"
export FILESTORE_IP TASK_SERVER_PY
PYTHON=${PYTHON:-python3}
API_TRIALS_COLD=(k0)
API_TRIALS_WARM=(k1 k2 k3 k4 k5)
API_TRIALS_MULTI=(km1 km2 km3 km4 km5)
API_TRIALS_CONC=(kc01 kc02 kc03 kc04 kc05 kc06 kc07 kc08 kc09 kc10)

phase_setup() {
  log "setup"
  k -n agent-sandbox-system get secret pranalab-poc-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$RESULTS/router-ca.crt"
  k -n "$NS" create configmap m0-router-ca --from-file=ca.crt="$RESULTS/router-ca.crt" \
    --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=$TEST" -o yaml | k apply -f - >&2
  apply_rendered client.yaml
  local api_ip
  api_ip="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox \
    --format='value(privateClusterConfig.publicEndpoint)')"
  apply_rendered c-netpol.yaml API_PUBLIC_IP="$api_ip" ALLOW_CIDR=1.1.1.1/32
  capply nfs-worker.yaml
  wait_pod_ready mc-nfs-worker 300s
  wait_pod_ready m0-client 300s
  local t
  for t in "${API_TRIALS_COLD[@]}" "${API_TRIALS_WARM[@]}" "${API_TRIALS_MULTI[@]}" "${API_TRIALS_CONC[@]}"; do
    kx mc-nfs-worker main "mkdir -p /mnt/share/m0-compose/$t/startup-evidence && chown 1000:1000 /mnt/share/m0-compose/$t/startup-evidence"
  done
  k get nodes -L cloud.google.com/gke-nodepool >"$RESULTS/nodes-before.txt"
}

phase_api() {
  log "item 1: through the API"
  local out="$RESULTS/api.jsonl"
  k get nodes -l 'cloud.google.com/gke-nodepool in (gvisor,gvisor-swap)' -o name | tee "$RESULTS/api-sandbox-nodes-before-cold.txt" >&2
  "$PYTHON" "$COMPOSE_DIR/api_up.py" "$out" per-service "${API_TRIALS_COLD[@]}"
  local i
  for i in 0 1 2 3 4; do
    "$PYTHON" "$COMPOSE_DIR/api_up.py" "$out" per-service "${API_TRIALS_WARM[$i]}"
    "$PYTHON" "$COMPOSE_DIR/api_up.py" "$out" multi "${API_TRIALS_MULTI[$i]}"
  done
  SMALL_REQUESTS=1 "$PYTHON" "$COMPOSE_DIR/api_up.py" "$out" concurrent "${API_TRIALS_CONC[@]}"
  k get nodes -L cloud.google.com/gke-nodepool >"$RESULTS/api-nodes-after.txt"
}

# rswitch TRIAL SVC NET_MODE [START]: a ready-switch Sandbox.
rswitch() { capply ready-switch.yaml TRIAL="$1" SVC="$2" SVC_DNS="$2" NET_MODE="$3" START="${4:-}"; }

# rtime SANDBOX: GET sandboxd /v1/health through the router; print status and time.
rtime() {
  k -n "$NS" exec m0-client -c curl -- sh -c 'curl -sS -m 200 -o /dev/null --cacert /ca/ca.crt \
    -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
    -H "X-Sandbox-ID: '"$1"'" -H "X-Sandbox-Namespace: '"$NS"'" -H "X-Sandbox-Port: 8080" \
    -w "'"$1"' http=%{http_code} time=%{time_total}s\n" '"$ROUTER_URL"'/v1/health 2>&1' || true
}

router_logs() { # router_logs SINCE: upstream failures logged by both router Pods
  k -n agent-sandbox-system logs -l app.kubernetes.io/name=sandbox-router --since="$1" --prefix 2>&1 \
    | grep -E "upstream connect failure" | sed -E 's/"(caller|ts|trace_id|span_id)":"[^"]*",?//g' | cut -c1-400 || true
}

phase_router() {
  log "item 2: router fallback against a same-named ClusterIP"
  local T=r2
  capply project-netpol.yaml TRIAL=$T
  # same: Service r2-same lists 8080 (the placeholder port the pattern gives a
  #       service without ports), so the VIP could reach sandboxd.
  # port: Service r2-port lists only 9111 (a Compose port).
  # nosvc: no Service, as the pattern would be with differently named Services.
  create_service $T same 8080
  create_service $T port 9111
  local s
  for s in same port nosvc; do rswitch $T $s none 'touch /tmp/ready; '; done
  for s in same port nosvc; do wait_ready "$T-$s" 900s >/dev/null; done
  k -n "$NS" get sandboxes,pods,services,endpointslices -l compose-project=$T -o wide >"$RESULTS/r2-objects.txt"

  log "A: Ready, warm cache"
  for s in same port nosvc; do rec r2-a-ready rtime "$T-$s"; done

  log "B: cold cache, router Pods restarted"
  k -n agent-sandbox-system rollout restart deploy/sandbox-router >&2
  k -n agent-sandbox-system rollout status deploy/sandbox-router --timeout=300s >&2
  for s in same port nosvc; do rec r2-b-cold-cache rtime "$T-$s"; done

  log "B2: a new Sandbox, polled through the router from the moment it is created"
  create_service $T newsvc 8080
  local t0 mode
  for mode in newsvc newnosvc; do
    t0=$(ms)
    rswitch $T $mode none 'touch /tmp/ready; '
    ( for _ in $(seq 1 40); do
        r=$(k -n "$NS" exec m0-client -c curl -- sh -c 'curl -sS -m 5 -o /dev/null --cacert /ca/ca.crt \
          -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
          -H "X-Sandbox-ID: '"$T-$mode"'" -H "X-Sandbox-Namespace: '"$NS"'" -H "X-Sandbox-Port: 8080" \
          -w "http=%{http_code} time=%{time_total}s" '"$ROUTER_URL"'/v1/health 2>&1' || true)
        echo "t=$(( $(ms) - t0 ))ms $T-$mode $r"
        case "$r" in *http=200*) break ;; esac
      done ) | tee "$RESULTS/r2-b2-new-$mode.txt" >&2
  done

  log "C: Sandbox not Ready (readiness file removed)"
  local since
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  for s in same port nosvc; do kx "$T-$s" svc 'rm -f /tmp/ready'; done
  sleep 5
  rec r2-c-objects k -n "$NS" get sandboxes,endpointslices -l compose-project=$T
  for s in same port nosvc; do rtime "$T-$s" >"$RESULTS/r2-c-notready-$s.txt" & done
  wait
  cat "$RESULTS"/r2-c-notready-*.txt >&2
  log "C2: the same with publishNotReadyAddresses on r2-same's Service"
  k -n "$NS" patch service $T-same --type merge -p '{"spec":{"publishNotReadyAddresses":true}}' >&2
  sleep 5
  rec r2-c2-pnr rtime "$T-same"
  k -n "$NS" patch service $T-same --type merge -p '{"spec":{"publishNotReadyAddresses":false}}' >&2
  sleep 5
  for s in same port nosvc; do kx "$T-$s" svc 'touch /tmp/ready'; done

  log "D: Sandbox deleted, its Service kept (stop_service)"
  k -n "$NS" delete sandbox $T-same $T-port $T-nosvc --wait=true >&2
  while [ -n "$(k -n "$NS" get pods -l "compose-project=$T,compose-service in (same,port,nosvc)" -o name)" ]; do sleep 1; done
  for s in same port nosvc; do rtime "$T-$s" >"$RESULTS/r2-d-deleted-$s.txt" & done
  wait
  cat "$RESULTS"/r2-d-deleted-*.txt >&2
  router_logs "$(( $(date +%s) - $(date -d "$since" +%s) + 30 ))s" >"$RESULTS/r2-router-log.txt"
  k -n "$NS" delete sandboxes,services,networkpolicies -l compose-project=$T --wait=true >&2
}

# pprobe POD CONTAINER TARGET...: probe.py with a 10 s timeout and timings.
pprobe() { k -n "$NS" exec -i "$1" -c "$2" -- env PROBE_TIMEOUT=10 python3 - "${@:3}" <"$COMPOSE_DIR/probe.py"; }

phase_pnr() {
  log "item 3: publishNotReadyAddresses"
  local T=p3
  capply project-netpol.yaml TRIAL=$T
  create_service $T dep 9111
  PNR=true create_service $T deppnr 9111
  # One Sandbox for both Services: dep and deppnr select different compose-service
  # labels, so the target carries one and a second Service selects it by name.
  rswitch $T dep none
  rswitch $T client none 'touch /tmp/ready; '
  capply runc-client.yaml TRIAL=$T
  k -n "$NS" patch service $T-deppnr --type merge -p '{"spec":{"selector":{"compose-project":"p3","compose-service":"dep"}}}' >&2
  wait_ready $T-client 900s >/dev/null
  wait_pod_ready $T-runc 300s
  for _ in $(seq 1 120); do [ "$(k -n "$NS" get pod $T-dep -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] && break; sleep 1; done
  local v vp ip
  v=$(vip $T dep); vp=$(vip $T deppnr); ip=$(podip $T-dep)
  echo "dep VIP=$v deppnr VIP=$vp pod=$ip" >"$RESULTS/p3-addresses.txt"
  pstate() { # pstate LABEL: probe from both clients and record the endpoints
    rec "p3-$1" k -n "$NS" get endpointslices -l "kubernetes.io/service-name in ($T-dep,$T-deppnr)" \
      -o custom-columns=NAME:.metadata.name,ADDR:.endpoints[*].addresses[0],READY:.endpoints[*].conditions.ready
    rec "p3-$1" pprobe $T-client svc "tcp:$v:9111" "tcp:$vp:9111" "tcp:$ip:9111"
    rec "p3-$1" pprobe $T-runc main "tcp:$v:9111" "tcp:$vp:9111" "tcp:$ip:9111"
  }
  log "S1: running, nothing listening on 9111, not Ready"
  pstate s1-not-listening
  log "S2: listening, not Ready (health failing)"
  kx $T-dep svc 'nohup python3 -m http.server 9111 >/tmp/http.log 2>&1 & sleep 1'
  pstate s2-listening-unhealthy
  log "S3: listening and Ready"
  kx $T-dep svc 'touch /tmp/ready'
  sleep 4
  pstate s3-ready
  log "S3b: Ready, then the listener stops (a crashed service process)"
  kx $T-dep svc 'pkill -f "http.server 9111"; sleep 1'
  pstate s3b-ready-not-listening
  log "S4: Sandbox deleted, Services kept (stop_service)"
  k -n "$NS" delete sandbox $T-dep --wait=true >&2
  while k -n "$NS" get pod $T-dep >/dev/null 2>&1; do sleep 1; done
  sleep 3
  pstate s4-deleted
  log "S5: Services deleted too; the name would still map to the old VIP"
  k -n "$NS" delete service $T-dep $T-deppnr --wait=true >&2
  sleep 5
  rec p3-s5-service-deleted pprobe $T-client svc "tcp:$v:9111" "tcp:$vp:9111"
  rec p3-s5-service-deleted pprobe $T-runc main "tcp:$v:9111" "tcp:$vp:9111"
  k -n "$NS" delete sandboxes,pods,services,networkpolicies -l compose-project=$T --wait=true >&2
}

podip() { k -n "$NS" get pod "$1" -o jsonpath='{.status.podIP}'; }

phases=("$@")
[ ${#phases[@]} -gt 0 ] || phases=(setup api router pnr)
for p in "${phases[@]}"; do "phase_$p"; done
log "done; results in $RESULTS"
