# Shared helpers for the M0 boundary tests. Source it; do not run it.
#
# It reuses the overcommit tests' helpers: every kubectl call goes through k(),
# which names the PoC context. M0 is stricter: m0_guard also refuses to run
# unless the kubeconfig's *current* context is the PoC's, so that a kubectl
# typed by hand next to these scripts cannot reach another cluster either
# (the default ~/.kube/config on the workstations points at production).
#
# Every object a test creates carries m0.pranalab.ai/test=<test name>, and
# cleanup.sh deletes everything with that label.
# shellcheck shell=bash

M0_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../overcommit/lib.sh
source "$M0_DIR/../overcommit/lib.sh"
# shellcheck disable=SC2034 # start_run in ../overcommit/lib.sh reads them
TESTS_DIR="$M0_DIR"
RUN_LABEL=m0.pranalab.ai/test

LOCK="$M0_DIR/../../images.lock.yaml"
lock_ref() { # lock_ref KEY: repository:tag@digest from images.lock.yaml
  awk -v key="  $1:" '
    $0 == key {f=1; next}
    f && /repository:/ {r=$2} f && /tag:/ {t=$2} f && /digest:/ {d=$2; print r ":" t "@" d; exit}' "$LOCK"
}
export SANDBOXD_IMAGE STRESS_IMAGE
SANDBOXD_IMAGE="$(lock_ref sandboxd)"
STRESS_IMAGE="$(lock_ref stress)"
# Public images, pulled through Cloud NAT from Google's Docker Hub mirror and
# pinned by their linux/amd64 digest (2026-12-02).
export POSTGRES_IMAGE=mirror.gcr.io/library/postgres:16-alpine@sha256:9d9e487c1bd6413c52ccb3c02f46c8e37fa1e1d1a32a84519eb4e68d0ad1da30
export REDIS_IMAGE=mirror.gcr.io/library/redis:7-alpine@sha256:e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446
export NGINX_IMAGE=mirror.gcr.io/library/nginx:1.27-alpine@sha256:62223d644fa234c3a1cc785ee14242ec47a77364226f1c811d2f669f96dc2ac8
export PYTHON_IMAGE=mirror.gcr.io/library/python:3.12-slim@sha256:4a68d3169325c47e1bafbb86425220f03fbdff6f079a419e8d39407183288217
export UBUNTU_IMAGE=mirror.gcr.io/library/ubuntu:24.04@sha256:9a04f13b3f80ef056361e30868593b1cfd2279fe19e4081cb93a90bf56819d6a
export CURL_IMAGE=mirror.gcr.io/curlimages/curl:8.11.1@sha256:ce8e655b562cf387752de7d2076ec3f81a4383c908f386b6724ec3571ce08b4a
export GRPCURL_IMAGE=mirror.gcr.io/fullstorydev/grpcurl:v1.9.2-alpine@sha256:7f495eb1ae1ae2d16e769f7834cc3e3e1efdfdb9961ecf81acdab8c932fc93cf
# About 3.3 GB compressed: the large-image cold-pull test (D3).
export BIG_IMAGE=mirror.gcr.io/pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime@sha256:c8268a92a69bd500f8be0e665b2630ee006dadaf7bfbc24249141b15ff622755

# The PoC Filestore instance. m0_guard reads its IP with a read-only gcloud call.
export FILESTORE_PROJECT=pranalab-dev-agent-sandbox FILESTORE_ZONE=asia-southeast1-b
export FILESTORE_INSTANCE=agent-sandbox FILESTORE_SHARE=sandbox FILESTORE_IP

m0_guard() {
  require_poc_context
  local cur
  cur="$(kubectl config current-context 2>/dev/null || true)"
  [ "$cur" = "$POC_CONTEXT" ] \
    || die "current kube context is '$cur', not $POC_CONTEXT; point KUBECONFIG at a kubeconfig whose current context is the PoC"
  command -v envsubst >/dev/null || die "envsubst is not on PATH"
}

filestore_ip() {
  [ -n "${FILESTORE_IP:-}" ] || FILESTORE_IP="$(gcloud filestore instances describe "$FILESTORE_INSTANCE" \
    --zone "$FILESTORE_ZONE" --project "$FILESTORE_PROJECT" --format='value(networks[0].ipAddresses[0])')"
  [ -n "$FILESTORE_IP" ] || die "could not read the Filestore IP"
  echo "$FILESTORE_IP"
}

# render FILE [VAR=VALUE ...]: print a manifest from manifests/ with ${VARS}
# substituted. Only variables that are set are substituted. TEST is the label
# value every manifest puts on what it creates.
render() {
  local f=$1; shift
  ( for kv in "$@"; do export "${kv?}"; done
    export TEST="${TEST:?TEST is not set}"
    vars="$(grep -o '\${[A-Z_0-9]*}' "$M0_DIR/manifests/$f" | sort -u | tr -d '\n')"
    envsubst "$vars" <"$M0_DIR/manifests/$f" )
}

# apply_rendered FILE [VAR=VALUE ...]: render, keep a copy under RESULTS, apply.
apply_rendered() {
  local f=$1 out
  out="$RESULTS/applied-$(basename "$f" .yaml)-$(date -u +%H%M%S%N | cut -c1-9).yaml"
  render "$@" >"$out"
  k apply -f "$out" >&2
}

# wait_pod_ready POD [TIMEOUT]
wait_pod_ready() {
  k -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="${2:-600s}" >/dev/null
}

# kx POD CONTAINER CMD...: exec a shell command in a container.
kx() {
  local pod=$1 c=$2; shift 2
  k -n "$NS" exec "$pod" -c "$c" -- sh -c "$*"
}

# rec NAME CMD...: run a command, tee its output to RESULTS/NAME.txt with the
# exit code, and never fail the script.
rec() {
  local name=$1; shift
  { echo "\$ $*"; "$@" 2>&1; echo "exit=$?"; } | tee -a "$RESULTS/$name.txt" >&2 || true
}

# client_pod: a runc Pod on the system pool with curl and grpcurl containers.
# It authenticates to the router with its own projected ServiceAccount token
# (the router only runs a TokenReview) and trusts the router's CA, copied as
# ConfigMap m0-router-ca. Prints the Pod's name.
client_pod() {
  k -n agent-sandbox-system get secret pranalab-poc-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$RESULTS/router-ca.crt"
  k -n "$NS" create configmap m0-router-ca --from-file=ca.crt="$RESULTS/router-ca.crt" \
    --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=client" -o yaml | k apply -f - >/dev/null
  TEST=client apply_rendered client.yaml
  wait_pod_ready m0-client 300s
  echo m0-client
}

# router_curl SANDBOX PORT CURL_ARGS...: curl through the router's TLS port
# from the client Pod.
router_curl() {
  local sb=$1 port=$2; shift 2
  k -n "$NS" exec m0-client -c curl -- sh -c 'curl -sS --cacert /ca/ca.crt \
    -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
    -H "X-Sandbox-ID: '"$sb"'" -H "X-Sandbox-Namespace: '"$NS"'" -H "X-Sandbox-Port: '"$port"'" "$@"' _ "$@"
}

# router_grpc SANDBOX PORT JSON METHOD: grpcurl through the router.
router_grpc() {
  local sb=$1 port=$2 json=$3 method=$4
  k -n "$NS" exec m0-client -c grpcurl -- sh -c '/bin/grpcurl -cacert /ca/ca.crt \
    -servername sandbox-router-svc.agent-sandbox-system.svc -max-time 120 \
    -H "authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
    -H "x-sandbox-id: '"$sb"'" -H "x-sandbox-namespace: '"$NS"'" \
    -H "x-sandbox-port: '"$port"'" -d "$1" sandbox-router-svc.agent-sandbox-system.svc:8443 "$2"' _ "$json" "$method"
}

# m0_cleanup_test NAME: delete everything labelled with this test name.
m0_cleanup_test() {
  k -n "$NS" delete sandboxes,pods,jobs,networkpolicies,services,configmaps,persistentvolumeclaims \
    -l "$RUN_LABEL=$1" --wait=false >/dev/null 2>&1 || true
}
ROUTER_URL=https://sandbox-router-svc.agent-sandbox-system.svc:8443
