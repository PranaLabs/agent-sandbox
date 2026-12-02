#!/usr/bin/env bash
# Make the sandbox gateway's keys on the PoC cluster. See gateway-platform.md.
#
#   pranalab/gateway-keys.sh signing-key KID   add an Ed25519 scoped-token signing key
#   pranalab/gateway-keys.sh sandboxd-key KID  add an HMAC master key for sandboxd tokens
#   pranalab/gateway-keys.sh activate-signing-key KID
#   pranalab/gateway-keys.sh activate-sandboxd-key KID
#
# signing-key generates an Ed25519 key pair locally, adds the private key as
# <KID>.pem (PKCS#8 PEM) to Secret sandbox-gateway-scoped-token-signing in
# sandbox-gateway-system, and prints the public key's entry for the router's
# verification key set in values/scoped-token-keys.yaml. The first key also
# becomes the active one (data key active-kid); later keys do not, so the
# routers can learn a new public key before the gateway signs with it.
#
# sandboxd-key adds 32 random bytes as <KID> to Secret
# sandbox-gateway-sandboxd-token (ADR 0005 in sandbox-gateway: token =
# HMAC-SHA256(key[kid], nonce)). The first key also becomes active-kid.
#
# activate-signing-key and activate-sandboxd-key point the Secret's active-kid
# at KID, which the Secret must already hold.
#
# The private material only ever exists in a mode-600 file in a private
# temporary directory, which the script deletes. It never goes on a command
# line, and the script prints only public keys.
set -euo pipefail
CONTEXT=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
NS=sandbox-gateway-system
SIGNING_SECRET=sandbox-gateway-scoped-token-signing
SANDBOXD_SECRET=sandbox-gateway-sandboxd-token

usage() { sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { echo "gateway-keys.sh: $*" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }

[ $# -eq 2 ] || { usage >&2; exit 2; }
cmd=$1 kid=$2
[[ "$kid" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || die "KID may contain only ASCII letters, digits, hyphens and underscores"
for tool in kubectl openssl jq base64; do command -v "$tool" >/dev/null || die "$tool is not on PATH"; done
# The keys come before the first sync, which needs the public key. helm
# --create-namespace accepts a namespace that already exists.
k get namespace "$NS" >/dev/null 2>&1 || k create namespace "$NS" >/dev/null

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# add_key SECRET DATA_KEY FILE: add FILE as DATA_KEY to SECRET, creating the
# Secret with active-kid=KID if it does not exist. The data travels in a patch
# file, not on the command line, and never through kubectl apply, which would
# copy it into the last-applied-configuration annotation.
add_key() {
  local secret=$1 key=$2 file=$3
  if k -n "$NS" get secret "$secret" >/dev/null 2>&1; then
    k -n "$NS" get secret "$secret" -o json | jq -e --arg k "$key" '.data | has($k) | not' >/dev/null \
      || die "$secret already holds $key; pick a new KID"
    jq -n --arg k "$key" --rawfile v "$file" '{data: {($k): ($v | @base64)}}' >"$work/patch.json"
    k -n "$NS" patch secret "$secret" --type merge --patch-file "$work/patch.json" >/dev/null
    echo "added $key to $secret; active-kid is unchanged" >&2
  else
    printf '%s' "$kid" >"$work/active-kid"
    k -n "$NS" create secret generic "$secret" --from-file="$key=$file" --from-file="active-kid=$work/active-kid" >/dev/null
    k -n "$NS" label secret "$secret" app.kubernetes.io/part-of=sandbox-gateway >/dev/null
    echo "created $secret with $key; active-kid=$kid" >&2
  fi
}

case "$cmd" in
  signing-key)
    openssl genpkey -algorithm ed25519 -out "$work/key.pem" 2>/dev/null
    # The raw public key is the last 32 bytes of the DER SubjectPublicKeyInfo;
    # the router wants it in unpadded base64url.
    pub="$(openssl pkey -in "$work/key.pem" -pubout -outform DER | tail -c 32 | base64 | tr '+/' '-_' | tr -d '=\n')"
    add_key "$SIGNING_SECRET" "$kid.pem" "$work/key.pem"
    echo "public key for values/scoped-token-keys.yaml:" >&2
    jq -cn --arg kid "$kid" --arg pub "$pub" '{kid: $kid, publicKey: $pub}'
    ;;
  sandboxd-key)
    head -c 32 /dev/urandom >"$work/key"
    add_key "$SANDBOXD_SECRET" "$kid" "$work/key"
    ;;
  activate-signing-key|activate-sandboxd-key)
    if [ "$cmd" = activate-signing-key ]; then secret=$SIGNING_SECRET key="$kid.pem"; else secret=$SANDBOXD_SECRET key=$kid; fi
    k -n "$NS" get secret "$secret" -o json | jq -e --arg k "$key" '.data | has($k)' >/dev/null \
      || die "$secret has no $key"
    jq -n --arg v "$kid" '{data: {"active-kid": ($v | @base64)}}' >"$work/patch.json"
    k -n "$NS" patch secret "$secret" --type merge --patch-file "$work/patch.json" >/dev/null
    echo "active-kid of $secret is now $kid" >&2
    ;;
  *) usage >&2; die "unknown command: $cmd" ;;
esac
