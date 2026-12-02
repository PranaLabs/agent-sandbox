#!/usr/bin/env bash
# 5.4: sandboxd client authentication. A gvisor-tiny Sandbox whose sandboxd
# runs with --auth-token-sha256=<digest of a random token>. Exec (gRPC
# Execute) and a file listing (REST) without a token, with a wrong token and
# with the right one:
#   - through the deployed router, which strips Authorization, so the sandboxd
#     token goes in X-Sandboxd-Token next to the router's own bearer token;
#   - straight to the Pod IP from res-client, which a test NetworkPolicy lets
#     in (the template's policy admits only the router).
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard s-sandboxd-auth
CASE=sbdauth
res_client
k -n "$NS" label pod res-client resilience.pranalab.ai/role=client --overwrite >/dev/null
TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
DIGEST="$(printf '%s' "$TOKEN" | sha256sum | cut -d' ' -f1)"
echo "digest=$DIGEST" >"$RESULTS/digest.txt"
tiny_sandbox res-sbdauth $CASE ".spec.podTemplate.spec.containers[0].args += [\"--auth-token-sha256=$DIGEST\"]" | k apply -f - >/dev/null
rapply direct-ingress.yaml
wait_ready res-sbdauth 600s >/dev/null
ip="$(k -n "$NS" get pod "$(pod_of res-sbdauth)" -o jsonpath='{.status.podIP}')"
sleep 10

rest() { # rest NAME BASE SANDBOXD_HEADER PATH
  local name=$1 base=$2 hdr=$3 path=$4
  { printf '%s\t' "$name"
    k -n "$NS" exec res-client -c curl -- sh -c 'curl -sS -m 10 --cacert /ca/ca.crt -o /tmp/sbdauth-body -w "%{http_code}" \
      -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
      -H "X-Sandbox-ID: res-sbdauth" -H "X-Sandbox-Namespace: sandbox-poc" -H "X-Sandbox-Port: 8080" \
      ${1:+-H "$1"} "$2$3"; printf "\t"; head -c 120 /tmp/sbdauth-body' _ "$hdr" "$base" "$path" 2>&1 | tr '\n' ' ' || true
    echo; } | tee -a "$RESULTS/rest.tsv" >&2
}
direct_rest() { # direct_rest NAME HEADER PATH: no router headers, no router token
  local name=$1 hdr=$2 path=$3
  { printf '%s\t' "$name"
    k -n "$NS" exec res-client -c curl -- sh -c 'curl -sS -m 10 -o /tmp/sbdauth-body -w "%{http_code}" ${1:+-H "$1"} "$2"; printf "\t"; head -c 120 /tmp/sbdauth-body' \
      _ "$hdr" "http://$ip:8080$path" 2>&1 | tr '\n' ' ' || true
    echo; } | tee -a "$RESULTS/rest.tsv" >&2
}
grpc() { # grpc NAME via(router|direct) HEADER
  local name=$1 via=$2 hdr=$3 json='{"config":{"command":["sh","-c","echo exec-ok; id -u"]}}'
  { printf '%s\t' "$name"
    if [ "$via" = router ]; then
      k -n "$NS" exec res-client -c grpcurl -- sh -c '/bin/grpcurl -cacert /ca/ca.crt -servername sandbox-router-svc.agent-sandbox-system.svc -max-time 20 \
        -H "authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
        -H "x-sandbox-id: res-sbdauth" -H "x-sandbox-namespace: sandbox-poc" -H "x-sandbox-port: 9090" \
        ${1:+-H "$1"} -d "$2" sandbox-router-svc.agent-sandbox-system.svc:8443 process.v1.ProcessService/Execute' _ "$hdr" "$json" 2>&1 | tr '\n' ' ' || true
    else
      k -n "$NS" exec res-client -c grpcurl -- sh -c '/bin/grpcurl -plaintext -max-time 20 ${1:+-H "$1"} -d "$2" "$3:9090" process.v1.ProcessService/Execute' \
        _ "$hdr" "$json" "$ip" 2>&1 | tr '\n' ' ' || true
    fi
    echo; } | tee -a "$RESULTS/grpc.tsv" >&2
}

log "through the router"
rest router-health-no-token "$ROUTER_URL" "" /v1/health
rest router-rest-no-token "$ROUTER_URL" "" /v1/files/
rest router-rest-wrong "$ROUTER_URL" "X-Sandboxd-Token: wrong-$TOKEN" /v1/files/
rest router-rest-right "$ROUTER_URL" "X-Sandboxd-Token: $TOKEN" /v1/files/
rest router-rest-right-in-authorization-only "$ROUTER_URL" "X-Res: Authorization is the router's" /v1/files/
grpc router-grpc-no-token router ""
grpc router-grpc-wrong router "x-sandboxd-token: wrong-$TOKEN"
grpc router-grpc-right router "x-sandboxd-token: $TOKEN"

log "straight to the Pod IP $ip"
direct_rest direct-health-no-token "" /v1/health
direct_rest direct-rest-no-token "" /v1/files/
direct_rest direct-rest-wrong "Authorization: Bearer wrong-$TOKEN" /v1/files/
direct_rest direct-rest-right-bearer "Authorization: Bearer $TOKEN" /v1/files/
direct_rest direct-rest-right-x-header "X-Sandboxd-Token: $TOKEN" /v1/files/
direct_rest direct-metadata-no-token "" /v1/metadata
grpc direct-grpc-no-token direct ""
grpc direct-grpc-wrong direct "authorization: Bearer wrong-$TOKEN"
grpc direct-grpc-right direct "authorization: Bearer $TOKEN"
grpc direct-grpc-right-x-header direct "x-sandboxd-token: $TOKEN"

log "what the sandbox itself can see"
rec in-sandbox k -n "$NS" exec "$(pod_of res-sbdauth)" -c sandboxd -- sh -c 'tr "\0" " " </proc/1/cmdline; echo; env | grep -i -c token || true'
k -n "$NS" get pod "$(pod_of res-sbdauth)" -o jsonpath='{.spec.containers[0].args}{"\n"}' >"$RESULTS/pod-args.txt"

delete_case $CASE
k -n "$NS" delete networkpolicy res-direct-ingress --ignore-not-found >/dev/null
k -n "$NS" label pod res-client resilience.pranalab.ai/role- >/dev/null 2>&1 || true
log "done; results in $RESULTS"
