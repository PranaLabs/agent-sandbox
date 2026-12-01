#!/usr/bin/env bash
# C1-C5: per-sandbox egress modes through label-selected NetworkPolicies,
# switched at runtime by relabelling the Pod.
#
#   ./c-netpol.sh [TRIES]     TRIES switches per direction for the timing (default 4)
#
# Sandboxes:
#   m0-c-none, m0-c-public, m0-c-allowlist  the mode label set from creation
#                                           (in podTemplate.metadata.labels)
#   m0-c-open                               no mode label, no policy
#   m0-c-pod                                mode label on the Pod only, switched
#   m0-c-runc                               a runc Pod on the same pool, switched,
#                                           for comparison
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run c-netpol
TEST=c-netpol
TRIES=${1:-4}
WINDOW_S=${WINDOW_S:-150}
client_pod >/dev/null
api_ip="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox \
  --format='value(privateClusterConfig.publicEndpoint)')"
apply_rendered c-netpol.yaml API_PUBLIC_IP="$api_ip" ALLOW_CIDR=1.1.1.1/32
for m in none public allowlist; do
  apply_rendered c-sandbox.yaml NAME="m0-c-$m" TEMPLATE_LABELS=", m0.pranalab.ai/net-mode: $m"
done
apply_rendered c-sandbox.yaml NAME=m0-c-open TEMPLATE_LABELS=''
apply_rendered c-sandbox.yaml NAME=m0-c-pod TEMPLATE_LABELS=''
apply_rendered c-runc-pod.yaml NAME=m0-c-runc
for n in none public allowlist open pod; do wait_ready "m0-c-$n" 900s; done
wait_pod_ready m0-c-runc

probe() { k -n "$NS" exec -i "$1" -c agent -- python3 - "${@:2}" <"$M0_DIR/c-probe.py"; }
setmode() { # setmode POD MODE ("" removes the label)
  if [ -n "$2" ]; then k -n "$NS" label pod "$1" --overwrite "m0.pranalab.ai/net-mode=$2" >/dev/null
  else k -n "$NS" label pod "$1" m0.pranalab.ai/net-mode- >/dev/null; fi
}
exec_router() { router_grpc "$1" 9090 '{"config":{"command":["sh","-c","echo exec-ok"]}}' process.v1.ProcessService/Execute 2>&1 | tr '\n' ' '; echo; }

log "C1/C5: each mode from creation, real connections, and exec through the router"
sleep 10
for m in open none public allowlist; do
  rec "c1-mode-$m" probe "m0-c-$m"
  rec "c5-router-exec-$m" exec_router "m0-c-$m"
done
for m in open none; do
  ip=$(k -n "$NS" get pod "m0-c-$m" -o jsonpath='{.status.podIP}')
  rec c1-ingress-from-other-pod k -n "$NS" exec m0-client -c curl -- curl -sS -m 3 -o /dev/null -w "m0-c-$m direct :8080 http=%{http_code}\n" "http://$ip:8080/v1/health"
done

log "C2: time from relabelling the Pod to the new policy taking effect"
# Each Pod logs the state of 1.1.1.1:443 every 200 ms with its own clock; the
# offset to this machine's clock comes from an exec round trip.
LOOP='import socket, time
while True:
    s = socket.socket(); s.settimeout(0.5)
    try: s.connect(("1.1.1.1", 443)); st = "open"
    except Exception: st = "blocked"
    s.close()
    print(int(time.time()*1000), st, flush=True); time.sleep(0.2)'
echo -e "pod\ttry\tfrom\tto\tms_to_effect" >"$RESULTS/c2-switch.tsv"
for P in m0-c-pod m0-c-runc; do
  c=agent
  k -n "$NS" exec -i $P -c $c -- sh -c 'cat >/tmp/loop.py; nohup python3 /tmp/loop.py >/tmp/loop.log 2>&1 &' <<<"$LOOP"
  a=$(date +%s%3N); r=$(k -n "$NS" exec $P -c $c -- date +%s%3N); b=$(date +%s%3N); off=$(( r - (a + b) / 2 ))
  echo "# $P clock offset ms: $off" >>"$RESULTS/c2-switch.tsv"
  setmode $P public
  # Wait until public is in force before timing.
  for _ in $(seq 1 $((WINDOW_S / 2))); do [ "$(k -n "$NS" exec $P -c $c -- tail -1 /tmp/loop.log | cut -d' ' -f2)" = open ] && break; sleep 2; done
  sleep 3
  for i in $(seq 1 "$TRIES"); do
    for pair in "public none blocked" "none public open"; do
      set -- $pair
      t=$(( $(date +%s%3N) + off ))
      setmode $P "$2"
      first=""
      for _ in $(seq 1 $((WINDOW_S / 3))); do
        sleep 3
        first=$(k -n "$NS" exec $P -c $c -- awk -v t="$t" -v want="$3" '$1 >= t && $2 == want {print $1; exit}' /tmp/loop.log)
        [ -n "$first" ] && break
      done
      ms=$([ -n "$first" ] && echo $(( first - t )) || echo ">${WINDOW_S}000")
      echo -e "$P\t$i\t$1\t$2\t$ms" | tee -a "$RESULTS/c2-switch.tsv" >&2
      sleep 3
    done
  done
done

log "C3: an established connection when the mode switches to none"
P=m0-c-pod
setmode $P public
for _ in $(seq 1 $((WINDOW_S / 2))); do [ "$(k -n "$NS" exec $P -c agent -- tail -1 /tmp/loop.log | cut -d' ' -f2)" = open ] && break; sleep 2; done
KEEP='import socket, ssl, time
ctx = ssl.create_default_context()
s = ctx.wrap_socket(socket.create_connection(("1.1.1.1", 443), timeout=5), server_hostname="one.one.one.one")
s.settimeout(5)
for i in range(240):
    try:
        s.sendall(b"HEAD / HTTP/1.1\r\nHost: one.one.one.one\r\nConnection: keep-alive\r\n\r\n")
        d = s.recv(4096); print(int(time.time()*1000), i, "ok" if d else "closed", flush=True)
        if not d: break
    except Exception as e:
        print(int(time.time()*1000), i, type(e).__name__, flush=True); break
    time.sleep(1)'
k -n "$NS" exec -i $P -c agent -- sh -c 'cat >/tmp/keep.py; nohup python3 /tmp/keep.py >/tmp/keep.log 2>&1 &' <<<"$KEEP"
sleep 8
k -n "$NS" exec $P -c agent -- date +%s%3N >"$RESULTS/c3-switch-time.txt"
setmode $P none
for _ in $(seq 1 $((WINDOW_S / 3))); do sleep 3; [ "$(k -n "$NS" exec $P -c agent -- tail -1 /tmp/loop.log | cut -d' ' -f2)" = blocked ] && break; done
k -n "$NS" exec $P -c agent -- date +%s%3N >>"$RESULTS/c3-switch-time.txt"
sleep 30
k -n "$NS" exec $P -c agent -- cat /tmp/keep.log >"$RESULTS/c3-keep.log"
k -n "$NS" exec $P -c agent -- tail -c 30000 /tmp/loop.log >"$RESULTS/c3-loop.log"
{ echo "switch requested at (sandbox ms), new connections blocked by:"; cat "$RESULTS/c3-switch-time.txt"
  echo "established connection, last lines:"; tail -5 "$RESULTS/c3-keep.log"; } | tee "$RESULTS/c3-summary.txt" >&2

log "C2: does the controller keep a Pod-only label, and does it revert a template-owned one?"
rec c2-controller-pod-only k -n "$NS" get pod m0-c-pod -o jsonpath='{.metadata.labels.m0\.pranalab\.ai/net-mode}{"\n"}'
T=m0-c-public
setmode $T none; t0=$(date +%s%3N)
for _ in $(seq 1 30); do
  v=$(k -n "$NS" get pod $T -o jsonpath='{.metadata.labels.m0\.pranalab\.ai/net-mode}')
  [ "$v" = public ] && break; sleep 0.3
done
echo "pod label patched to none; it read '$v' after $(( $(date +%s%3N) - t0 )) ms" | tee "$RESULTS/c2-controller-revert.txt" >&2
t0=$(date +%s%3N)
k -n "$NS" patch sandbox $T --type merge -p '{"spec":{"podTemplate":{"metadata":{"labels":{"m0.pranalab.ai/net-mode":"none"}}}}}' >/dev/null
for _ in $(seq 1 60); do
  v=$(k -n "$NS" get pod $T -o jsonpath='{.metadata.labels.m0\.pranalab\.ai/net-mode}')
  [ "$v" = none ] && break; sleep 0.3
done
echo "sandbox podTemplate patched to none; the Pod read '$v' after $(( $(date +%s%3N) - t0 )) ms" | tee -a "$RESULTS/c2-controller-revert.txt" >&2
rec c2-tmpl-pod-uid k -n "$NS" get pod $T -o jsonpath='{.metadata.uid} restarts={.status.containerStatuses[0].restartCount}{"\n"}'
k -n "$NS" label sandbox $T m0.pranalab.ai/net-mode=allowlist --overwrite >/dev/null; sleep 10
rec c2-sandbox-metadata-label k -n "$NS" get pod $T -o jsonpath='{.metadata.labels.m0\.pranalab\.ai/net-mode}{"\n"}'

log "C4: FQDN policies"
rec c4-fqdn-crd sh -c "kubectl --context $POC_CONTEXT get crd | grep -i -E 'fqdn|cilium' || echo 'no FQDNNetworkPolicy CRD'"
rec c4-fqdn-cluster gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox \
  --format='value(networkConfig.datapathProvider,networkConfig.enableFqdnNetworkPolicy,networkConfig.enableCiliumClusterwideNetworkPolicy)'
log "done; results in $RESULTS"
