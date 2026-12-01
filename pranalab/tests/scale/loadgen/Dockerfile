# The scale tests' load generator. Build from the repository root, because it
# imports sandboxd's generated ProcessService client from this module:
#   docker buildx build --platform linux/amd64 -f pranalab/tests/scale/loadgen/Dockerfile .
FROM --platform=$BUILDPLATFORM golang:1.27.4 AS builder
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY packages/sandboxd/spec/ ./packages/sandboxd/spec/
COPY pranalab/tests/scale/loadgen/ ./pranalab/tests/scale/loadgen/
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" \
    -o /loadgen ./pranalab/tests/scale/loadgen

# Distroless shares no layer with sandboxd's debian base, which the cold-start
# test relies on: an idle loadgen Pod holds a node up without caching any of
# the sandbox image's layers.
FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=builder /loadgen /loadgen
ENTRYPOINT ["/loadgen"]
