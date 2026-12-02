#!/usr/bin/env bash
# 5.3: router authorization.
#
#   ./s-router-authz.sh          both parts
#   PART=2 ./s-router-authz.sh   only part 2
#
# Part 1, the deployed router (tokenreview, --authz-tokenreview-require-token):
# no token, a malformed token, a token of a ServiceAccount with no RBAC at
# all, a token for another audience, and a token whose ServiceAccount was
# deleted (before and after the router's 30 s decision cache expires).
#
# Part 2, scoped-token v2 on a temporary second router (scoped-router/, its
# own namespace res-scoped-router, plain HTTP, one replica): a throwaway
# Ed25519 key pair made by mint/ (built from the v1.0.12 source), tokens for
# sandbox A against A and B, exact tokens against another path and method,
# expired, tampered and unknown-key tokens, X-Sandbox-Pod-IP, and A's token
# after A is deleted and recreated under the same name. The router, its
# namespace, the key ConfigMap and the local keys are removed at the end.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard s-router-authz
CASE=authz
command -v helmfile >/dev/null || die "helmfile is not on PATH"
command -v go >/dev/null || die "go is not on PATH"
res_client
for s in a b; do tiny_sandbox "res-authz-$s" $CASE; echo ---; done | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=$CASE" 900s

# rcall NAME URL_BASE TOKEN SANDBOX PATH [METHOD] [EXTRA_HEADER]: one request
# from res-client; records the HTTP code and the start of the body.
rcall() {
  local name=$1 base=$2 tok=$3 sb=$4 path=$5 method=${6:-GET} extra=${7:-X-Res-Test: 1} auth=""
  [ -n "$tok" ] && auth="Authorization: Bearer $tok"
  { printf '%s\t' "$name"
    k -n "$NS" exec res-client -c curl -- curl -sS -m 10 --cacert /ca/ca.crt -X "$method" -o /tmp/authz-body -w '%{http_code}' \
      ${auth:+-H "$auth"} -H "$extra" -H "X-Sandbox-ID: $sb" -H "X-Sandbox-Namespace: $NS" -H "X-Sandbox-Port: 8080" "$base$path" 2>&1 || true
    printf '\t'; k -n "$NS" exec res-client -c curl -- head -c 150 /tmp/authz-body 2>/dev/null | tr '\n' ' ' || true
    echo; } | tee -a "$RESULTS/$CASE-results.tsv" >&2
}
client_tok="$(k -n "$NS" exec res-client -c curl -- cat /var/run/secrets/kubernetes.io/serviceaccount/token)"

if [ "${PART:-all}" != 2 ]; then
log "part 1: tokenreview on the deployed router"
k -n "$NS" create serviceaccount res-norights --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=$TEST" -o yaml | k apply -f - >/dev/null
k auth can-i --list --as=system:serviceaccount:$NS:res-norights -n "$NS" >"$RESULTS/norights-can-i.txt" 2>&1 || true
norights="$(k -n "$NS" create token res-norights --duration=10m)"
other_aud="$(k -n "$NS" create token res-norights --duration=10m --audience=not-the-apiserver)"
R=$ROUTER_URL
rcall tr-client-own-token "$R" "$client_tok" res-authz-a /v1/files/
rcall tr-no-token "$R" "" res-authz-a /v1/files/
rcall tr-malformed "$R" "not-a-jwt" res-authz-a /v1/files/
rcall tr-tampered-jwt "$R" "${norights%?}x" res-authz-a /v1/files/
rcall tr-norights-sa "$R" "$norights" res-authz-a /v1/files/
rcall tr-norights-sa-sandbox-b "$R" "$norights" res-authz-b /v1/files/
rcall tr-norights-sa-write "$R" "$norights" res-authz-b /v1/files/written-by-norights.txt PUT
rcall tr-other-audience "$R" "$other_aud" res-authz-a /v1/files/
k -n "$NS" delete serviceaccount res-norights >/dev/null
echo "sa_deleted_ms=$(now_ms)" >>"$RESULTS/$CASE-results.tsv"
rcall tr-deleted-sa-at-once "$R" "$norights" res-authz-a /v1/files/
sleep 35
rcall tr-deleted-sa-after-35s "$R" "$norights" res-authz-a /v1/files/
fresh="$(k -n "$NS" create token default --duration=10m)"
rcall tr-default-sa-fresh "$R" "$fresh" res-authz-a /v1/files/
fi

log "part 2: scoped-token v2 on a temporary router"
KEYS="$RESULTS/keys"; mkdir -p "$KEYS" "$KEYS/other"
SRC="$RESULTS/v1.0.12-src"; mkdir -p "$SRC"
git -C "$RES_DIR" archive 4863a629bd6ea0c53a70c1712c46058f4b46f81b | tar -x -C "$SRC"
mkdir -p "$SRC/pranalab-mint"; cp "$RES_DIR/mint/main.go" "$SRC/pranalab-mint/"
( cd "$SRC" && go build -o "$RESULTS/mint" ./pranalab-mint )
MINT="$RESULTS/mint"
"$MINT" keygen "$KEYS" res-test
"$MINT" keygen "$KEYS/other" res-other
k create namespace res-scoped-router --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=$TEST" -o yaml | k apply -f - >/dev/null
k -n res-scoped-router create configmap res-scoped-token-keys --from-file=verification-keys.json="$KEYS/verification-keys.json" \
  --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=$TEST" -o yaml | k apply -f - >/dev/null
rapply scoped-ingress.yaml
( cd "$RES_DIR/scoped-router" && helmfile sync ) >"$RESULTS/scoped-helmfile-sync.txt" 2>&1
# The router reads the key file only at startup: restart it so it has this
# run's keys even when the release already existed.
k -n res-scoped-router rollout restart deploy/sandbox-router >/dev/null
k -n res-scoped-router rollout status deploy/sandbox-router --timeout=300s >/dev/null
k -n res-scoped-router get pods -o wide >"$RESULTS/scoped-router-pods.txt"
k -n res-scoped-router get deploy sandbox-router -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}' >"$RESULTS/scoped-router-args.txt"
S=http://sandbox-router-svc.res-scoped-router.svc:8080
uid_of() { k -n "$NS" get sandbox "$1" -o jsonpath='{.metadata.uid}'; }
ua="$(uid_of res-authz-a)"; ub="$(uid_of res-authz-b)"
ta="$("$MINT" sandbox "$KEYS" res-test "$NS" res-authz-a "$ua" 10m)"
tb="$("$MINT" sandbox "$KEYS" res-test "$NS" res-authz-b "$ub" 10m)"
tx="$("$MINT" exact "$KEYS" res-test "$NS" res-authz-a "$ua" 8080 GET /v1/files/ 10m)"
tother="$("$MINT" sandbox "$KEYS/other" res-other "$NS" res-authz-a "$ua" 10m)"
tkid="$(echo "$tother" | sed 's/^v2\.res-other\./v2.res-test./')"
# Point the payload at sandbox B by editing its JSON and keep A's signature.
tforged="$(python3 -c '
import base64, sys
v, kid, p, sig = sys.argv[1].split(".")
claims = base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)).decode()
claims = claims.replace("res-authz-a", "res-authz-b").replace(sys.argv[2], sys.argv[3])
print(".".join([v, kid, base64.urlsafe_b64encode(claims.encode()).decode().rstrip("="), sig]))' "$ta" "$ua" "$ub")"
tsig="${ta%?}$( [ "${ta: -1}" = A ] && echo B || echo A )"
rcall st-no-token "$S" "" res-authz-a /v1/files/
rcall st-tokenreview-jwt "$S" "$client_tok" res-authz-a /v1/files/
rcall st-a-to-a "$S" "$ta" res-authz-a /v1/files/
rcall st-a-to-b "$S" "$ta" res-authz-b /v1/files/
rcall st-b-to-b "$S" "$tb" res-authz-b /v1/files/
rcall st-exact-same "$S" "$tx" res-authz-a /v1/files/
rcall st-exact-other-path "$S" "$tx" res-authz-a /v1/health
rcall st-exact-other-method "$S" "$tx" res-authz-a /v1/files/ PUT
rcall st-forged-payload-to-b "$S" "$tforged" res-authz-b /v1/files/
rcall st-flipped-signature "$S" "$tsig" res-authz-a /v1/files/
rcall st-unknown-kid "$S" "$tother" res-authz-a /v1/files/
rcall st-kid-swapped "$S" "$tkid" res-authz-a /v1/files/
rcall st-pod-ip-override "$S" "$ta" res-authz-a /v1/files/ GET "X-Sandbox-Pod-IP: $(k -n "$NS" get pod "$(pod_of res-authz-b)" -o jsonpath='{.status.podIP}')"
# Minted just before use: every rcall is two kubectl exec round trips.
tshort="$("$MINT" sandbox "$KEYS" res-test "$NS" res-authz-a "$ua" 12s)"
rcall st-short-fresh "$S" "$tshort" res-authz-a /v1/files/
sleep 15
rcall st-short-expired "$S" "$tshort" res-authz-a /v1/files/
log "A deleted and recreated under the same name"
k -n "$NS" delete sandbox res-authz-a --wait=true >/dev/null
k -n "$NS" wait --for=delete pod/res-authz-a --timeout=120s >/dev/null 2>&1 || true
tiny_sandbox res-authz-a $CASE | k apply -f - >/dev/null
wait_ready res-authz-a 300s >/dev/null
echo "a_old_uid=$ua a_new_uid=$(uid_of res-authz-a)" >>"$RESULTS/$CASE-results.tsv"
sleep 5
rcall st-old-a-token-to-new-a "$S" "$ta" res-authz-a /v1/files/
k -n res-scoped-router logs deploy/sandbox-router --tail=200 >"$RESULTS/scoped-router.log" 2>&1 || true

log "removing the temporary router, its namespace and the keys"
( cd "$RES_DIR/scoped-router" && helmfile destroy ) >"$RESULTS/scoped-helmfile-destroy.txt" 2>&1 || true
k delete namespace res-scoped-router --wait=true >/dev/null 2>&1 || true
k -n "$NS" delete networkpolicy res-scoped-ingress --ignore-not-found >/dev/null
rm -rf "$KEYS" "$SRC" "$MINT"
k get ns res-scoped-router 2>&1 | tee "$RESULTS/scoped-removed.txt" >&2 || true
k -n "$NS" get role,rolebinding sandbox-router 2>&1 | tee -a "$RESULTS/scoped-removed.txt" >&2 || true
delete_case $CASE
log "done; results in $RESULTS"
