# Scale tests (phase 2)

These tests measure how agent-sandbox v1.0.12 behaves at the scale of the Ray
sandbox gateway's load test:

- how fast Sandboxes reach Ready, cold and from a warm pool;
- how long one sandbox takes to start from zero nodes, on a fresh node, and on
  a node that already has the image;
- the exec data path through the router to sandboxd under the Ray load model.

[REPORT.md](REPORT.md) holds the results of the 2026-12-01 run and the
comparison with Ray.

## Pieces

| Path | What it is |
| --- | --- |
| [`loadgen/`](loadgen/) | The load generator, in Go. `create` makes Sandboxes or SandboxClaims at once and times each to Ready from informer events. `exec` drives Ready Sandboxes through the router with sandboxd's generated ProcessService client and plain HTTPS for the file API. `idle` only sleeps. |
| [`build-image.sh`](build-image.sh) | Builds the load generator and pushes it to `pranalab-infra/services/agent-sandbox-loadgen:<tag>`. It never overwrites a tag. |
| [`manifests/rbac.yaml`](manifests/rbac.yaml) | The load generator's ServiceAccount and Role in `sandbox-poc`. The scripts apply it and `cleanup.sh` deletes it. |
| [`lib.sh`](lib.sh) | Shared helpers. It sources [`../overcommit/lib.sh`](../overcommit/lib.sh) for the context guard: every `kubectl` call names the PoC context, and the scripts stop if it is missing. |
| `create.sh`, `warm-claim.sh`, `cold-start.sh`, `exec.sh` | One script per test, described below. |
| `cleanup.sh` | Deletes everything these tests create and shows what is left. |
| `top-summary.sh` | Summarizes a run's `top.log`: mean and peak CPU and peak memory per Pod. |

The tests use the `gvisor-tiny` SandboxTemplate and its empty warm pool from
[`../../manifests/platform`](../../manifests/platform/templates/sandbox-template-tiny.yaml),
which helmfile installs. The template runs sandboxd's own image as the
workload (topology A), so commands find a shell. It requests 50m CPU and
128Mi and is limited to 1 CPU and 512Mi, so 1000 sandboxes fit in the 10
sandbox nodes. Its only placement rule is the gVisor RuntimeClass, so
sandboxes land in either sandbox pool.

## How the load generator reaches the router

The `exec` Job sends every request to `sandbox-router-svc:8443` over TLS, with
the router's CA from Secret `pranalab-poc-ca`, which the scripts copy into
ConfigMap `scale-loadgen-ca`. It authenticates with its own projected
ServiceAccount token, which the router checks with TokenReview. It opens
`-conns` separate TLS connections (32 by default) so that the Service spreads
them over the router replicas; each carries both gRPC and HTTP/2 REST.

No NetworkPolicy changes: the router's policy admits port 8443 from every
namespace, and each sandbox's policy (the controller's per-template
`gvisor-tiny-network-policy`) admits only the router. The `create` command
copies that policy's `sandbox-template-ref-hash` label onto the Sandboxes it
makes, so directly created Sandboxes get the same policy as claimed ones.

## Where the load generator runs

- `create` runs on the `system` pool, with 200m CPU requested. It talks only
  to the API server, and starting it there does not make the autoscaler add a
  sandbox node.
- `exec` runs as a runc Pod (no RuntimeClass, but it tolerates the gVisor
  taint) on a `gvisor-swap` node, with 3 CPUs requested and a limit of 4. The
  router runs on the `system` nodes, so the two do not compete for CPU. The
  summary reports the generator's own CPU (`driverCPUCores`), and `top.log`
  samples it.

## Running

Have credentials for the PoC cluster (see [`../../README.md`](../../README.md)),
`kubectl` and `jq`. Run from this directory. Each script writes to
`results/<test>-<UTC time>/`, labels everything it creates with
`scale.pranalab.ai/run=<run ID>`, and deletes it at the end.

```sh
./cold-start.sh          # test 3; needs both sandbox pools at 0 nodes
./create.sh 75           # test 1, likewise 300 and 1000
./warm-claim.sh          # test 2: 50 warm, 50 claims
./exec.sh 200            # test 4: create 200, drive them for DURATION (5m)
KEEP=1 ./create.sh 1000  # or create once, print the run ID, keep the sandboxes,
./exec.sh 1000 <run ID>  #   and drive those (then ./cleanup.sh)
./cleanup.sh             # delete leftovers, then wait for the pools to reach 0
```

Every results directory holds:

| File | Content |
| --- | --- |
| `<job>.summary.json` | The load generator's summary. For `create`: create-to-Ready percentiles, the time until all are Ready, and the split into create-to-scheduled, scheduled-to-Pod-Ready and Pod-Ready-to-Sandbox-Ready. For `exec`: requests/s, errors, start, exec and read latencies, and the generator's CPU. |
| `<job>.objects.jsonl` | One timeline per Sandbox or claim, in ms after the first create call. |
| `<job>.samples.jsonl` | One line per exec or file read. |
| `<job>.progress.log` | The generator's progress lines. |
| `nodes-watch.log`, `*-nodes.txt` | Node events with timestamps, and the node list before and after. |
| `top.log` | `kubectl top` of the controller, the router and the generator every 15 s. |
| `apf-before.prom`, `apf-after.prom`, `apf-diff.txt` | The API server's APF counters for the agent-sandbox levels and the shared levels, and their change over the run. |

## Rebuilding the load generator

```sh
pranalab/tests/scale/build-image.sh v2     # from anywhere in the repository
LOADGEN_IMAGE=<printed reference> ./exec.sh 200
```

Then update the default `LOADGEN_IMAGE` in `lib.sh`.
