#!/usr/bin/env bash
# Create namespace harbor-poc with the integration's Role and bind it to
# ServiceAccount harbor-runner, then check with impersonation that the Role
# grants every verb the integration uses.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
he_guard
k apply -f "$HE_DIR/manifests/namespace-rbac.yaml" -f "$HE_DIR/manifests/dns-node-local.yaml"
# The control plane is reached through its DNS endpoint, which accepts only
# Google identities, not ServiceAccount tokens (first try on 2026-12-02:
# "the server has asked for the client to provide credentials"). Enabling
# token auth there is a GKE change, out of scope. Harbor therefore runs as the
# operator, and this checks that the Role alone grants every verb the
# integration uses, by impersonating the ServiceAccount.
sa=system:serviceaccount:$NS:harbor-runner
fail=0
while read -r verb res; do
  if k -n "$NS" auth can-i "$verb" $res --as="$sa" >/dev/null; then r=yes; else r=no; fail=1; fi
  printf '%s\t%s\t%s\n' "$verb" "$res" "$r"
done <<VERBS | tee "$RESULTS_DIR/rbac-can-i.tsv"
create sandboxclaims.extensions.agents.x-k8s.io
watch sandboxclaims.extensions.agents.x-k8s.io
delete sandboxclaims.extensions.agents.x-k8s.io
create sandboxtemplates.extensions.agents.x-k8s.io
delete sandboxtemplates.extensions.agents.x-k8s.io
create sandboxwarmpools.extensions.agents.x-k8s.io
list sandboxwarmpools.extensions.agents.x-k8s.io
get sandboxes.agents.x-k8s.io
watch sandboxes.agents.x-k8s.io
list pods
get pods --subresource=exec
create pods --subresource=exec
create networkpolicies.networking.k8s.io
VERBS
[ "$fail" = 0 ] || log "the Role misses some verbs (see above); networkpolicies is expected to be no: the controller creates them"
