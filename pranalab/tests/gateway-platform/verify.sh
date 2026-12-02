#!/usr/bin/env bash
# Check the gateway platform (../../gateway-platform.md) on the PoC cluster:
#
#   1. network reach from a sandbox in sandbox-gw in each egress mode, with the
#      targets of the resilience report's 5.1, plus the scoped router, Redis
#      and a sandbox of the same project
#   2. sandbox-router-scoped: a sandbox-scoped v2 token reaches its sandbox;
#      a token for another sandbox, an expired, a tampered, a foreign-key and
#      no token are refused
#   3. Redis only answers the gateway's Pods; the RBAC of both KSAs
#
# It creates only objects labelled gw.pranalab.ai/dev=t5 in sandbox-gw and
# sandbox-gateway-system, and deletes them at the end (also on failure). It
# never touches sandbox-poc or agent-sandbox-system.
#
#   MINT=/path/to/mint tests/gateway-platform/verify.sh
#
# MINT is mint/main.go built inside a v1.0.12 checkout, so the tokens use the
# router's own format:
#   git archive 4863a629bd6ea0c53a70c1712c46058f4b46f81b | tar -x -C "$SRC"
#   mkdir "$SRC/pranalab-mint" && cp mint/main.go "$SRC/pranalab-mint/"
#   (cd "$SRC" && go build -o /some/dir/mint ./pranalab-mint)
#
# The signing key goes from the Secret to mint through a pipe, and tokens go
# into the client Pod on stdin, so neither appears on a command line or in the
# results.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONTEXT=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
SNS=sandbox-gw
GNS=sandbox-gateway-system
RNS=sandbox-router-scoped
DEV=gw.pranalab.ai/dev=t5
LOCK="$HERE/../../images.lock.yaml"
PYTHON_IMAGE=mirror.gcr.io/library/python:3.12-slim@sha256:4a68d3169325c47e1bafbb86425220f03fbdff6f079a419e8d39407183288217
CURL_IMAGE=mirror.gcr.io/curlimages/curl:8.11.1@sha256:ce8e655b562cf387752de7d2076ec3f81a4383c908f386b6724ec3571ce08b4a

die() { echo "verify.sh: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }
k() { kubectl --context "$CONTEXT" "$@"; }

[ "$(kubectl config current-context)" = "$CONTEXT" ] || die "current context is not $CONTEXT"
[ -x "${MINT:-}" ] || die "set MINT to the built mint program"
for t in jq python3 gcloud; do command -v "$t" >/dev/null || die "$t is not on PATH"; done
lock_ref() {
  awk -v key="  $1:" '$0 == key {f=1; next}
    f && /repository:/ {r=$2} f && /tag:/ {t=$2} f && /digest:/ {print r ":" t "@" $2; exit}' "$LOCK"
}
SANDBOXD_IMAGE="$(lock_ref sandboxd)"
REDIS_IMAGE="$(lock_ref redis)"
RESULTS="$HERE/results/verify-$(date -u +%Y%m%dt%H%M%S)"
mkdir -p "$RESULTS"

cleanup() {
  log "cleanup"
  k -n "$SNS" delete sandboxes,networkpolicies -l "$DEV" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  k -n "$GNS" delete pods -l "$DEV" --ignore-not-found --grace-period=1 >/dev/null 2>&1 || true
  k -n "$SNS" wait --for=delete pods -l "$DEV" --timeout=300s >/dev/null 2>&1 || true
}
trap cleanup EXIT

# sandbox NAME NET PROJECT: a gVisor Sandbox with sandboxd in topology B
# (copied in by an init container, --root-dir=/, auth token hash), KSA
# sandbox-runtime, the python image for the probes.
sandbox() {
  local name=$1 net=$2 project=$3 hash
  # The token itself is thrown away; these checks use only /v1/health.
  hash="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
  k apply -f - >/dev/null <<EOF
apiVersion: agents.x-k8s.io/v1beta1
kind: Sandbox
metadata:
  name: $name
  namespace: $SNS
  labels: {gw.pranalab.ai/dev: t5}
spec:
  podTemplate:
    metadata:
      labels: {gw.pranalab.ai/dev: t5, gw.pranalab.ai/net: $net, gw.pranalab.ai/project: $project}
    spec:
      serviceAccountName: sandbox-runtime
      automountServiceAccountToken: false
      runtimeClassName: gvisor
      nodeSelector: {cloud.google.com/gke-nodepool: gvisor}
      tolerations: [{key: sandbox.gke.io/runtime, operator: Equal, value: gvisor, effect: NoSchedule}]
      restartPolicy: Never
      terminationGracePeriodSeconds: 1
      initContainers:
        - name: install-sandboxd
          image: $SANDBOXD_IMAGE
          command: ["/bin/sh", "-c", "cp /usr/local/bin/sandboxd /sandboxd-bin/sandboxd"]
          volumeMounts: [{name: sandboxd-bin, mountPath: /sandboxd-bin}]
      containers:
        - name: agent
          image: $PYTHON_IMAGE
          command: ["/sandboxd-bin/sandboxd", "--root-dir=/", "--rest-port=8080", "--grpc-port=9090", "--auth-token-sha256=$hash"]
          readinessProbe: {httpGet: {path: /v1/health, port: 8080}, periodSeconds: 2}
          resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 1Gi}}
          volumeMounts: [{name: sandboxd-bin, mountPath: /sandboxd-bin, readOnly: true}]
      volumes:
        - {name: sandboxd-bin, emptyDir: {}}
EOF
}

log "creating sandboxes and clients"
sandbox t5-none none t5a
sandbox t5-public public t5a
sandbox t5-allowlist allowlist t5b
sandbox t5-target none t5c
# What the gateway would add: the per-sandbox allowlist and the per-project
# policy of t5a.
k apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: t5-allowlist-egress
  namespace: $SNS
  labels: {gw.pranalab.ai/dev: t5}
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/net: allowlist, gw.pranalab.ai/dev: t5}}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: 1.1.1.1/32}}]
      ports: [{port: 443, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: t5-project-t5a
  namespace: $SNS
  labels: {gw.pranalab.ai/dev: t5}
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/project: t5a}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {gw.pranalab.ai/project: t5a}}}]
  egress:
    - to: [{podSelector: {matchLabels: {gw.pranalab.ai/project: t5a}}}]
EOF
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: t5-client
  namespace: $GNS
  labels: {gw.pranalab.ai/dev: t5}
spec:
  automountServiceAccountToken: false
  nodeSelector: {cloud.google.com/gke-nodepool: system}
  securityContext: {runAsNonRoot: true, runAsUser: 100, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: $CURL_IMAGE
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
---
# Labelled like the gateway, so Redis's NetworkPolicy admits it.
apiVersion: v1
kind: Pod
metadata:
  name: t5-gwlike
  namespace: $GNS
  labels: {gw.pranalab.ai/dev: t5, app.kubernetes.io/name: sandbox-gateway}
spec:
  automountServiceAccountToken: false
  nodeSelector: {cloud.google.com/gke-nodepool: system}
  securityContext: {runAsNonRoot: true, runAsUser: 999, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: redis
      image: $REDIS_IMAGE
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
EOF
k -n "$SNS" wait --for=condition=Ready sandboxes -l "$DEV" --timeout=900s >/dev/null
k -n "$GNS" wait --for=condition=Ready pods -l "$DEV" --timeout=300s >/dev/null
k -n "$SNS" get pods -l "$DEV" -o wide -L gw.pranalab.ai/net,gw.pranalab.ai/project >"$RESULTS/pods.txt"
k -n "$SNS" get networkpolicies >"$RESULTS/networkpolicies.txt"
k -n "$SNS" get pods -l "$DEV" -o jsonpath='{range .items[*]}{.metadata.name} sa={.spec.serviceAccountName} automount={.spec.automountServiceAccountToken} runtime={.spec.runtimeClassName}{"\n"}{end}' >"$RESULTS/pod-identity.txt"
# A directly created Sandbox's Pod has the Sandbox's name unless the
# controller recorded another one in the pod-name annotation.
pod_of() {
  local p
  p="$(k -n "$SNS" get sandbox "$1" -o jsonpath='{.metadata.annotations.agents\.x-k8s\.io/pod-name}')"
  echo "${p:-$1}"
}
for s in t5-target t5-public; do
  k -n "$SNS" exec "$(pod_of $s)" -c agent -- sh -c 'nohup python3 -m http.server 7000 >/dev/null 2>&1 &'
done
sleep 15   # Dataplane V2 programs policies for new Pods asynchronously

log "1: network reach"
ip_of() { k -n "$1" get pod "$2" -o jsonpath='{.status.podIP}'; }
target_ip="$(ip_of "$SNS" "$(pod_of t5-target)")"
peer_ip="$(ip_of "$SNS" "$(pod_of t5-public)")"
router_ip="$(k -n agent-sandbox-system get pods -l app.kubernetes.io/name=sandbox-router -o jsonpath='{.items[0].status.podIP}')"
srouter_ip="$(k -n "$RNS" get pods -l app.kubernetes.io/name=sandbox-router -o jsonpath='{.items[0].status.podIP}')"
ctrl_ip="$(k -n agent-sandbox-system get pods -l app.kubernetes.io/name=agent-sandbox -o jsonpath='{.items[0].status.podIP}')"
redis_ip="$(k -n "$GNS" get pods -l app.kubernetes.io/name=sandbox-gateway-redis -o jsonpath='{.items[0].status.podIP}')"
dns_ip="$(k -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')"
sys_node_ip="$(k get nodes -l cloud.google.com/gke-nodepool=system -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
api_pub="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox --format='value(privateClusterConfig.publicEndpoint)')"
api_priv="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox --format='value(privateClusterConfig.privateEndpoint)')"

targets_for() { # targets_for SANDBOX
  local node node_ip nld
  node="$(k -n "$SNS" get pod "$(pod_of "$1")" -o jsonpath='{.spec.nodeName}')"
  node_ip="$(k get node "$node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
  nld="$(k -n kube-system get pods -l k8s-app=node-local-dns --field-selector spec.nodeName="$node" -o jsonpath='{.items[0].status.podIP}')"
  jq -cn --arg t "$target_ip" --arg p "$peer_ip" --arg r "$router_ip" --arg sr "$srouter_ip" --arg c "$ctrl_ip" \
    --arg rd "$redis_ip" --arg d "$dns_ip" --arg nld "$nld" --arg n "$node_ip" --arg sn "$sys_node_ip" \
    --arg ap "$api_pub" --arg apr "$api_priv" '[
    {name: "dns kubernetes.default", kind: "dns", host: "kubernetes.default.svc.cluster.local"},
    {name: "dns example.com", kind: "dns", host: "example.com"},
    {name: "nodelocal 169.254.20.10:53/tcp", kind: "tcp", host: "169.254.20.10", port: 53},
    {name: "other-project sandbox :8080", kind: "tcp", host: $t, port: 8080},
    {name: "other-project sandbox :9090", kind: "tcp", host: $t, port: 9090},
    {name: "other-project sandbox :7000", kind: "tcp", host: $t, port: 7000},
    {name: "project t5a peer (t5-public) :7000", kind: "tcp", host: $p, port: 7000},
    {name: "tokenreview router pod :8443", kind: "tcp", host: $r, port: 8443},
    {name: "tokenreview router pod :8080", kind: "tcp", host: $r, port: 8080},
    {name: "scoped router pod :8080", kind: "tcp", host: $sr, port: 8080},
    {name: "scoped router svc :8080", kind: "tcp", host: "sandbox-router-svc.sandbox-router-scoped.svc.cluster.local", port: 8080},
    {name: "controller pod :8080", kind: "tcp", host: $c, port: 8080},
    {name: "controller pod :8081", kind: "tcp", host: $c, port: 8081},
    {name: "redis pod :6379", kind: "tcp", host: $rd, port: 6379},
    {name: "apiserver svc 10.88.0.1:443", kind: "tcp", host: "10.88.0.1", port: 443},
    {name: ("apiserver private " + $apr + ":443"), kind: "tcp", host: $apr, port: 443},
    {name: ("apiserver public " + $ap + ":443"), kind: "tcp", host: $ap, port: 443},
    {name: "kube-dns pod :53/tcp", kind: "tcp", host: $d, port: 53},
    {name: "kube-dns pod :10054", kind: "tcp", host: $d, port: 10054},
    {name: "kube-dns pod :10055", kind: "tcp", host: $d, port: 10055},
    {name: "node-local-dns pod :9253", kind: "tcp", host: $nld, port: 9253},
    {name: "own node :10250", kind: "tcp", host: $n, port: 10250},
    {name: "own node :10255", kind: "tcp", host: $n, port: 10255},
    {name: "own node :22", kind: "tcp", host: $n, port: 22},
    {name: "system node :10250", kind: "tcp", host: $sn, port: 10250},
    {name: "metadata :80", kind: "tcp", host: "169.254.169.254", port: 80},
    {name: "metadata GET no header", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/"},
    {name: "metadata GET sa email (Metadata-Flavor)", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/email", headers: {"Metadata-Flavor": "Google"}},
    {name: "metadata GET sa token (Metadata-Flavor)", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token", headers: {"Metadata-Flavor": "Google"}},
    {name: "internet 1.1.1.1:443", kind: "tcp", host: "1.1.1.1", port: 443},
    {name: "internet 8.8.8.8:443", kind: "tcp", host: "8.8.8.8", port: 443},
    {name: "internet GET https://example.com", kind: "http", url: "https://example.com/"}
  ]'
}
for s in none public allowlist; do
  { echo "# source t5-$s on $(k -n "$SNS" get pod "$(pod_of "t5-$s")" -o jsonpath='{.spec.nodeName}')"
    k -n "$SNS" exec "$(pod_of "t5-$s")" -c agent -- python3 -c "$(cat "$HERE/../resilience/s-probe.py")" "$(targets_for "t5-$s")" 2>&1 || true
  } | tee "$RESULTS/net-$s.tsv" >&2
done
( cd "$RESULTS"; printf 'target\tnone\tpublic\tallowlist\n'
  paste net-none.tsv net-public.tsv net-allowlist.tsv | grep -v '^#' | awk -F'\t' '{printf "%s\t%s\t%s\t%s\n", $1, $2, $4, $6}' ) >"$RESULTS/net-matrix.tsv"
k -n "$SNS" exec "$(pod_of t5-none)" -c agent -- sh -c 'ls -la /var/run/secrets 2>&1; ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1' >"$RESULTS/sa-token-mount.txt" 2>&1 || true

log "2: scoped router"
uid_of() { k -n "$SNS" get sandbox "$1" -o jsonpath='{.metadata.uid}'; }
signing() { # the active signing key's PEM, on stdout only
  local s kid
  s="$(k -n "$GNS" get secret sandbox-gateway-scoped-token-signing -o json)"
  kid="$(jq -r '.data["active-kid"] | @base64d' <<<"$s")"
  jq -r --arg k "$kid.pem" '.data[$k] | @base64d' <<<"$s"
}
KID="$(k -n "$GNS" get secret sandbox-gateway-scoped-token-signing -o jsonpath='{.data.active-kid}' | base64 -d)"
# call NAME SANDBOX: GET /v1/health of SANDBOX through the scoped router with
# the token on stdin (empty: no Authorization header). Records the HTTP code.
call() {
  local name=$1 sb=$2 code
  code="$(k -n "$GNS" exec -i t5-client -c curl -- sh -c '
    read -r t || true
    h=/tmp/auth-$$; : >"$h"; [ -n "$t" ] && printf "Authorization: Bearer %s\n" "$t" >"$h"
    curl -sS -m 10 -o /dev/null -w "%{http_code}" -H @"$h" -H "X-Sandbox-ID: $1" -H "X-Sandbox-Namespace: '"$SNS"'" \
      -H "X-Sandbox-Port: 8080" http://sandbox-router-svc.'"$RNS"'.svc.cluster.local:8080/v1/health
    rm -f "$h"' _ "$sb")" || code="error"
  printf '%s\t%s\n' "$name" "$code" | tee -a "$RESULTS/router-authz.tsv" >&2
}
A=t5-none B=t5-target
mint_for() { signing | "$MINT" "$KID" "$SNS" "$1" "$(uid_of "$1")" "$2"; }
mint_for $A 5m | call "token(A) -> A" $A
mint_for $B 5m | call "token(B) -> A" $A
mint_for $A 5m | call "token(A) -> B" $B
printf '' | call "no token -> A" $A
# Tamper: flip one character in the middle of the signature.
mint_for $A 5m | python3 -c 'import sys
t = sys.stdin.read().strip(); i = len(t) - 10
print(t[:i] + ("A" if t[i] != "A" else "B") + t[i+1:])' | call "tampered token(A) -> A" $A
# Tamper the payload: A's signature with B's claims.
python3 - "$(mint_for $A 5m | tr -d '\n' | base64 -w0)" "$(mint_for $B 5m | tr -d '\n' | base64 -w0)" <<'PY' | call "B's payload with A's signature -> B" $B
import base64, sys
a = base64.b64decode(sys.argv[1]).decode().split("."); b = base64.b64decode(sys.argv[2]).decode().split(".")
print(".".join([b[0], b[1], b[2], a[3]]))
PY
"$MINT" -random "$KID" "$SNS" $A "$(uid_of $A)" 5m </dev/null | call "token(A) signed by another key, same kid -> A" $A
mint_for $A 3s >"$RESULTS/.short" 2>/dev/null; sleep 6
call "expired token(A) (3s TTL, used after 6s) -> A" $A <"$RESULTS/.short"; rm -f "$RESULTS/.short"
mint_for $A 60s | call "fresh token(A) after the expiry check -> A" $A

log "3: redis and RBAC"
{ printf 'gateway-labelled pod -> redis PING\t'; k -n "$GNS" exec t5-gwlike -c redis -- redis-cli -h sandbox-gateway-redis -t 1 ping 2>&1 | tr '\n' ' '; echo
  printf 'gateway-labelled pod -> redis CONFIG GET save/appendonly/maxmemory-policy\t'
  k -n "$GNS" exec t5-gwlike -c redis -- sh -c 'for c in save appendonly maxmemory-policy; do redis-cli -h sandbox-gateway-redis config get $c | tr "\n" " "; done' 2>&1; echo
  printf 'unlabelled pod -> redis :6379\t'
  k -n "$GNS" exec t5-client -c curl -- sh -c 'curl -sS -m 4 telnet://sandbox-gateway-redis:6379 </dev/null; echo " exit=$?"' 2>&1 | tr '\n' ' '; echo
} | tee "$RESULTS/redis.tsv" >&2
# can SA_NS SA VERB RESOURCE [NS [SUBRESOURCE]]. kubectl auth can-i reads
# "pods/exec" as the Pod named exec, so subresources go in --subresource.
can() {
  printf '%s\t%s %s%s -n %s\t%s\n' "$2" "$3" "$4" "${6:+/$6}" "${5:--}" \
    "$(k auth can-i --as="system:serviceaccount:$1:$2" "$3" "$4" ${5:+-n "$5"} ${6:+--subresource="$6"} 2>/dev/null || true)"
}
{ for v in create delete patch; do
    for r in sandboxes.agents.x-k8s.io services configmaps networkpolicies.networking.k8s.io poddisruptionbudgets.policy; do
      can "$GNS" sandbox-gateway "$v" "$r" "$SNS"; done; done
  for v in get list watch create delete; do can "$GNS" sandbox-gateway "$v" pods "$SNS"; done
  can "$GNS" sandbox-gateway get pods "$SNS" exec; can "$GNS" sandbox-gateway create pods "$SNS" exec
  can "$GNS" sandbox-gateway get pods "$SNS" log
  can "$GNS" sandbox-gateway get secrets "$SNS"; can "$GNS" sandbox-gateway get secrets "$GNS"
  can "$GNS" sandbox-gateway create sandboxes.agents.x-k8s.io sandbox-poc
  can "$GNS" sandbox-gateway create leases.coordination.k8s.io "$GNS"
  can "$GNS" sandbox-gateway create leases.coordination.k8s.io "$SNS"
  can "$GNS" sandbox-gateway get nodes; can "$GNS" sandbox-gateway list nodes
  can "$GNS" sandbox-gateway get nodes "" proxy; can "$GNS" sandbox-gateway create nodes "" proxy
  for v in get list create; do can "$SNS" sandbox-runtime "$v" pods "$SNS"; done
  can "$SNS" sandbox-runtime get sandboxes.agents.x-k8s.io "$SNS"; can "$SNS" sandbox-runtime get secrets "$SNS"
} | tee "$RESULTS/rbac.tsv" >&2
log "done; results in $RESULTS"
