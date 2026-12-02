#!/usr/bin/env bash
# Make the sandbox gateway's keys on the PoC cluster. See gateway-platform.md.
#
#   pranalab/gateway-keys.sh signing-key KID           add an Ed25519 scoped-token signing key
#   pranalab/gateway-keys.sh sandboxd-key KID          add an HMAC master key for sandboxd tokens
#   pranalab/gateway-keys.sh activate-signing-key KID  make KID the key the gateway signs with
#   pranalab/gateway-keys.sh activate-sandboxd-key KID make KID the key for new sandboxes
#   pranalab/gateway-keys.sh self-test                 check the Secret patch encoding offline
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
# The activate commands check that the key decodes (an Ed25519 private key,
# or exactly 32 bytes) before they point active-kid at it.
#
# Every change to an existing Secret is a merge patch that carries the
# resourceVersion the script read, so a concurrent change makes it fail with a
# conflict instead of overwriting the other writer.
#
# The private material only exists in a mode-600 file in a private temporary
# directory, which the script deletes. It never goes on a command line, and
# the script prints only public keys. The script refuses to run unless the
# kubeconfig's current context is the PoC's.
set -euo pipefail
set +x
CONTEXT=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
NS=sandbox-gateway-system
SIGNING_SECRET=sandbox-gateway-scoped-token-signing
SANDBOXD_SECRET=sandbox-gateway-sandboxd-token
ACTIVE=active-kid

usage() { sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { echo "gateway-keys.sh: $*" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# patch_file SECRET_JSON DATA_KEY FILE OUT: a merge patch that adds FILE's
# bytes as DATA_KEY and carries the Secret's resourceVersion. base64 encodes
# the bytes before jq sees them, because jq reads files as UTF-8 text.
patch_file() {
  base64 -w0 "$3" >"$work/value.b64"
  jq --arg k "$2" --rawfile v "$work/value.b64" \
    '{metadata: {resourceVersion: .metadata.resourceVersion}, data: {($k): $v}}' <(printf '%s' "$1") >"$4"
}

if [ "${1:-}" = self-test ]; then
  # Every byte value, so a text decoder would change the result.
  python3 -c 'import sys; sys.stdout.buffer.write(bytes(range(256)))' >"$work/fixture"
  patch_file '{"metadata": {"resourceVersion": "1"}}' fixture "$work/fixture" "$work/patch.json"
  jq -r '.data.fixture' "$work/patch.json" | base64 -d >"$work/decoded"
  cmp -s "$work/fixture" "$work/decoded" || die "self-test: the patch does not carry the bytes unchanged"
  [ "$(jq -r '.metadata.resourceVersion' "$work/patch.json")" = 1 ] || die "self-test: resourceVersion missing"
  echo "self-test: 256 bytes round-trip unchanged" >&2
  exit 0
fi

[ $# -eq 2 ] || { usage >&2; exit 2; }
cmd=$1 kid=$2
[[ "$kid" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || die "KID may contain only ASCII letters, digits, hyphens and underscores"
[ "$kid" != "$ACTIVE" ] || die "$ACTIVE is reserved"
for tool in kubectl openssl jq base64; do command -v "$tool" >/dev/null || die "$tool is not on PATH"; done
current="$(kubectl config current-context 2>/dev/null || true)"
[ "$current" = "$CONTEXT" ] || die "current context is '$current', not $CONTEXT"
# The keys come before the first sync, which needs the public key. helm
# --create-namespace accepts a namespace that already exists.
k get namespace "$NS" >/dev/null 2>&1 || k create namespace "$NS" >/dev/null

# add_key SECRET DATA_KEY FILE: add FILE as DATA_KEY to SECRET, or create the
# Secret with active-kid=KID. Never through kubectl apply, which would copy
# the data into the last-applied-configuration annotation.
add_key() {
  local secret=$1 key=$2 file=$3 json
  if json="$(k -n "$NS" get secret "$secret" -o json 2>/dev/null)"; then
    printf '%s' "$json" | jq -e --arg k "$key" '.data | has($k) | not' >/dev/null \
      || die "$secret already holds $key; pick a new KID"
    patch_file "$json" "$key" "$file" "$work/patch.json"
    k -n "$NS" patch secret "$secret" --type merge --patch-file "$work/patch.json" >/dev/null \
      || die "patching $secret failed; if it was a conflict, rerun"
    echo "added $key to $secret; $ACTIVE is unchanged" >&2
  else
    printf '%s' "$kid" >"$work/active-kid"
    k -n "$NS" create secret generic "$secret" --from-file="$key=$file" --from-file="$ACTIVE=$work/active-kid" >/dev/null
    k -n "$NS" label secret "$secret" app.kubernetes.io/part-of=sandbox-gateway >/dev/null
    echo "created $secret with $key; $ACTIVE=$kid" >&2
  fi
}

check_pem() { openssl pkey -text -noout 2>/dev/null | grep -q '^ED25519 Private-Key'; }
check_32() { [ "$(wc -c)" -eq 32 ]; }

# activate SECRET DATA_KEY CHECK: point active-kid at KID after CHECK accepts
# the decoded key on stdin.
activate() {
  local secret=$1 key=$2 check=$3 json
  json="$(k -n "$NS" get secret "$secret" -o json)"
  printf '%s' "$json" | jq -e --arg k "$key" '.data | has($k)' >/dev/null || die "$secret has no $key"
  printf '%s' "$json" | jq -r --arg k "$key" '.data[$k]' | base64 -d | "$check" || die "$key in $secret is not a valid key"
  printf '%s' "$json" | jq --arg v "$(printf '%s' "$kid" | base64 -w0)" \
    '{metadata: {resourceVersion: .metadata.resourceVersion}, data: {"active-kid": $v}}' >"$work/patch.json"
  k -n "$NS" patch secret "$secret" --type merge --patch-file "$work/patch.json" >/dev/null \
    || die "patching $secret failed; if it was a conflict, rerun"
  echo "$ACTIVE of $secret is now $kid" >&2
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
  activate-signing-key) activate "$SIGNING_SECRET" "$kid.pem" check_pem ;;
  activate-sandboxd-key) activate "$SANDBOXD_SECRET" "$kid" check_32 ;;
  *) usage >&2; die "unknown command: $cmd" ;;
esac
