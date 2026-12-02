#!/usr/bin/env bash
# Put the PoC's images into the shared registry and record their digests.
#
#   pranalab/images.sh --yes                  copy, build and push
#   pranalab/images.sh --yes --copy-sandboxd  copy upstream's sandboxd instead of building it
#
# The script fills asia-southeast1-docker.pkg.dev/pranalab-infra/services with:
#   agent-sandbox-controller:v1.0.12  copied from registry.k8s.io, digest unchanged
#   sandbox-router-go:v1.0.12         copied from registry.k8s.io, digest unchanged
#   sandboxd:v1.0.12                  built for linux/amd64 from the v1.0.12 tag
#   agent-sandbox-stress:v1           built from images/stress/Dockerfile
#   redis:7.4.12-alpine               copied from mirror.gcr.io (Docker Hub's
#                                     library/redis), digest unchanged; the
#                                     gateway's PoC Redis (gateway-platform.md)
# It prints each image as <repository>:<tag>@<digest> and writes them to
# images.lock.yaml, which helmfile.yaml reads.
#
# It never overwrites a tag. A tag that already exists is kept: a copied image
# must already hold upstream's digest, and a built image is not rebuilt. So a
# rerun after a partial failure finishes the remaining images and rewrites the
# lock file from what the registry holds.
#
# Needs crane, docker with buildx, and git. crane and docker authenticate to
# Artifact Registry through the docker config, for example after
# `gcloud auth configure-docker asia-southeast1-docker.pkg.dev`. Push with the
# identity this registry's other services publish with; do not create a new
# writer.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"

VERSION=v1.0.12
# The commit the v1.0.12 tag pointed to when this deployment was written. The
# sandboxd build refuses a tag that has moved.
VERSION_COMMIT=4863a629bd6ea0c53a70c1712c46058f4b46f81b
UPSTREAM_GIT=https://github.com/kubernetes-sigs/agent-sandbox.git
UPSTREAM_REGISTRY=registry.k8s.io/agent-sandbox
REGISTRY=asia-southeast1-docker.pkg.dev/pranalab-infra/services
STRESS_TAG=v1
LOCK="$here/images.lock.yaml"

# Upstream's image index digests for v1.0.12, read from registry.k8s.io on
# 2026-12-01. A copy stops if upstream now serves something else.
# Public images the PoC runs, copied by their linux/amd64 digest (read from
# mirror.gcr.io on 2026-12-02) under the same tag.
REDIS_SRC=mirror.gcr.io/library/redis
REDIS_TAG=7.4.12-alpine
REDIS_DIGEST=sha256:e4ee3e03ce8f75471f40937a7c6b2b0e500390b6812fcdf5cb32c01295ded446

declare -A UPSTREAM_DIGEST=(
  [agent-sandbox-controller]=sha256:b0ee91a42129919179baf5f429979fee3ab1a3dac6855110b4648a6ff4b44103
  [sandbox-router-go]=sha256:d7e49efcb745dc8158b1e654d5acfb4f2bf252831a7b922f9c7ae4732977ff4b
  [sandboxd]=sha256:eebd3ae239396bff33cfc86a942d36d0939432530193a5587deeb76450479db0
)

usage() { sed -n '2,5p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { echo "images.sh: $*" >&2; exit 1; }

yes=0 copy_sandboxd=0
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) yes=1; shift ;;
    --copy-sandboxd) copy_sandboxd=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done
[ "$yes" = 1 ] || { usage >&2; die "this pushes to $REGISTRY; rerun with --yes to proceed"; }

for tool in crane docker git; do
  command -v "$tool" >/dev/null || die "$tool is not on PATH"
done
docker buildx version >/dev/null 2>&1 || die "docker buildx is not available"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Print the digest a tag points to, or "absent" when the registry says the tag
# or repository does not exist. Any other error stops the script, so a
# transient failure is never mistaken for a free tag.
tag_state() {
  local ref=$1 out
  if out="$(crane digest "$ref" 2>&1)"; then
    echo "$out"
  elif grep -qE 'MANIFEST_UNKNOWN|NAME_UNKNOWN|NOT_FOUND|404' <<<"$out"; then
    echo absent
  else
    die "cannot read $ref: $out"
  fi
}

declare -A LOCKED_REF LOCKED_DIGEST
record() {
  local key=$1 ref=$2 digest=$3
  LOCKED_REF[$key]=$ref
  LOCKED_DIGEST[$key]=$digest
  echo "$ref@$digest"
}

# Copy upstream's image by digest, so the tag cannot move between reading the
# digest and copying. --no-clobber makes crane refuse an existing tag even if
# one appears after the check.
copy_upstream() {
  local key=$1 name=$2
  local src="$UPSTREAM_REGISTRY/$name:$VERSION" dst="$REGISTRY/$name:$VERSION"
  local want=${UPSTREAM_DIGEST[$name]} src_digest state
  src_digest="$(crane digest "$src")"
  [ "$src_digest" = "$want" ] || die "$src is $src_digest, expected $want; check upstream before copying"
  state="$(tag_state "$dst")"
  if [ "$state" = absent ]; then
    echo "copying $src to $dst" >&2
    crane copy --no-clobber "$UPSTREAM_REGISTRY/$name@$want" "$dst" >&2
    state="$(tag_state "$dst")"
  else
    echo "$dst already exists; keeping it" >&2
  fi
  [ "$state" = "$want" ] || die "$dst is $state, not upstream's $want"
  record "$key" "$dst" "$state"
}

# copy_public KEY SRC_REPO NAME TAG DIGEST: copy a public image by digest to
# REGISTRY/NAME:TAG. A tag that already exists must hold the same digest.
copy_public() {
  local key=$1 src=$2 name=$3 tag=$4 want=$5
  local dst="$REGISTRY/$name:$tag" state
  state="$(tag_state "$dst")"
  if [ "$state" = absent ]; then
    echo "copying $src@$want to $dst" >&2
    crane copy --no-clobber "$src@$want" "$dst" >&2
    state="$(tag_state "$dst")"
  else
    echo "$dst already exists; keeping it" >&2
  fi
  [ "$state" = "$want" ] || die "$dst is $state, not $want"
  record "$key" "$dst" "$state"
}

# Build a linux/amd64 image into an OCI layout and push it with crane. A tag
# that already exists is kept and not rebuilt.
build_and_push() {
  local key=$1 dst=$2 context=$3 dockerfile=$4
  shift 4
  local state layout pushed
  state="$(tag_state "$dst")"
  if [ "$state" != absent ]; then
    echo "$dst already exists; keeping it and not rebuilding" >&2
    record "$key" "$dst" "$state"
    return
  fi
  layout="$work/oci-$key"
  echo "building $dst" >&2
  docker buildx build --platform linux/amd64 --provenance=false --sbom=false \
    --file "$dockerfile" "$@" --output "type=oci,dest=$layout,tar=false" "$context" >&2
  # Check again just before pushing, to keep the window for a concurrent push short.
  [ "$(tag_state "$dst")" = absent ] || die "$dst appeared during the build; not overwriting it"
  pushed="$(crane push "$layout" "$dst")"
  record "$key" "$dst" "${pushed#*@}"
}

build_sandboxd() {
  if ! git -C "$repo" rev-parse -q --verify "refs/tags/$VERSION" >/dev/null; then
    git -C "$repo" fetch "$UPSTREAM_GIT" tag "$VERSION" --no-tags >&2
  fi
  local commit
  commit="$(git -C "$repo" rev-parse "$VERSION^{commit}")"
  [ "$commit" = "$VERSION_COMMIT" ] || die "tag $VERSION is $commit, expected $VERSION_COMMIT"
  mkdir "$work/src"
  git -C "$repo" archive "$commit" | tar -x -C "$work/src"
  build_and_push sandboxd "$REGISTRY/sandboxd:$VERSION" "$work/src" \
    "$work/src/packages/sandboxd/Dockerfile" \
    --build-arg "GIT_VERSION=$VERSION" \
    --build-arg "GIT_SHA=$commit" \
    --build-arg "BUILD_DATE=$(git -C "$repo" log -1 --format=%cI "$commit")"
}

copy_upstream controller agent-sandbox-controller
copy_upstream router sandbox-router-go
if [ "$copy_sandboxd" = 1 ]; then
  copy_upstream sandboxd sandboxd
else
  build_sandboxd
fi
build_and_push stress "$REGISTRY/agent-sandbox-stress:$STRESS_TAG" "$here/images/stress" \
  "$here/images/stress/Dockerfile"
copy_public redis "$REDIS_SRC" redis "$REDIS_TAG" "$REDIS_DIGEST"

{
  echo "# Generated by pranalab/images.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ). Do not edit; rerun the script."
  echo "images:"
  for key in controller router sandboxd stress redis; do
    ref=${LOCKED_REF[$key]}
    echo "  $key:"
    echo "    repository: ${ref%:*}"
    echo "    tag: ${ref##*:}"
    echo "    digest: ${LOCKED_DIGEST[$key]}"
  done
} >"$LOCK"
echo "wrote $LOCK" >&2
