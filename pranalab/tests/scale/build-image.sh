#!/usr/bin/env bash
# Build the load generator for linux/amd64 and push it to
# asia-southeast1-docker.pkg.dev/pranalab-infra/services/agent-sandbox-loadgen:TAG.
# An existing tag is never overwritten. Prints the pushed reference with its
# digest; put it in LOADGEN_IMAGE (or loadgen.image) for the run scripts.
#
#   pranalab/tests/scale/build-image.sh v2
set -euo pipefail
tag=${1:?usage: build-image.sh TAG}
dst=asia-southeast1-docker.pkg.dev/pranalab-infra/services/agent-sandbox-loadgen:$tag
repo="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
if out="$(crane digest "$dst" 2>&1)"; then
  echo "$dst already exists ($out); pick a new tag" >&2; exit 1
elif ! grep -qE 'MANIFEST_UNKNOWN|NAME_UNKNOWN|NOT_FOUND|404' <<<"$out"; then
  echo "cannot read $dst: $out" >&2; exit 1
fi
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
docker buildx build --platform linux/amd64 --provenance=false --sbom=false \
  --file "$repo/pranalab/tests/scale/loadgen/Dockerfile" \
  --output "type=oci,dest=$work/oci,tar=false" "$repo" >&2
crane digest "$dst" >/dev/null 2>&1 && { echo "$dst appeared during the build; not overwriting it" >&2; exit 1; }
crane push "$work/oci" "$dst"
