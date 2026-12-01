# Workload image for the overcommit tests (O1-O6). It holds only a shell,
# stress-ng to generate CPU and memory load, and procps for ps and free.
# sandboxd is not baked in: the SandboxTemplates inject it with an
# initContainer (topology B of examples/sandboxd-sandbox).
#
# The base is pinned by digest so a rebuild starts from the same layers.
# images.sh builds this for linux/amd64 and pushes it as
# services/agent-sandbox-stress.
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update \
    && apt-get install -y --no-install-recommends stress-ng procps \
    && rm -rf /var/lib/apt/lists/*

# The sandbox templates run as UID 1000 and mount /workspace from an emptyDir.
RUN mkdir -p /workspace && chown 1000:1000 /workspace
WORKDIR /workspace
USER 1000
