# Overcommit tests O1-O6

Scaffolding for the phase-1 CPU and memory overcommit tests (design section
6.1). The question they answer: on gVisor, can Kubernetes' own requests,
limits, eviction and swap replace what we built for Ray sandboxes (cgroup
limits, validation, the eviction daemon, OOM attribution)? Nothing has run
these scripts yet. Expect to fix them on the first run.

## Before you run

- Apply the helmfile (see [../../README.md](../../README.md)). The tests use
  the `gvisor-burstable` and `gvisor-swap-burstable` SandboxTemplates and the
  `sandbox-poc` namespace from `manifests/`.
- Have `kubectl` credentials for the PoC cluster. Every script runs kubectl
  with `--context gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox`
  and stops if that context is missing, whatever the current context is.
- `jq` is on `PATH`.

Each run writes to `results/<test>-<pool>-<UTC time>/` and labels every
sandbox it creates with `overcommit.pranalab.ai/run=<run ID>`. On exit the
script deletes that run's sandboxes; `--keep` leaves them for inspection.
Clean up a kept run with
`kubectl -n sandbox-poc delete sandboxes,sandboxclaims -l overcommit.pranalab.ai/run=<run ID>`.

The sandbox pools scale from zero. Each test first starts a small anchor
sandbox and waits for it, so the first run can take several minutes while
the autoscaler adds a node. Tests other than O1 then pin their sandboxes to
the anchor's node, through Sandboxes built from the template's pod spec,
because a SandboxClaim can set neither a node nor resources.

## Tests

| # | Scenario | Command | What to record | Pass criterion |
| --- | --- | --- | --- | --- |
| O1 | Memory limit and `MemTotal` | `./o1-memtotal.sh` (`TEMPLATE=gvisor-swap-burstable` for the swap pool) | `MemTotal` from `meminfo.txt`; the sandbox's and the bystander's termination reasons and restarts in `summary.txt`; `dmesg.txt` to confirm gVisor | `MemTotal` equals the 2Gi limit, not the host's memory; allocating 2.5GiB ends the workload `OOMKilled`; the bystander on the same node keeps running with no restart |
| O2 | Memory overcommit within physical memory | `./o2-mem-overcommit.sh` | Sandboxes per node against the count that fits by limit (`density_ratio`); restarts; node memory in `*-nodes.txt` | Every sandbox stays Running with no restart; `density_ratio` is at least 2 |
| O3 | Memory overcommit beyond physical memory, no swap | `./o3-mem-pressure.sh` | Which sandboxes were evicted or OOMKilled and in what order (`*-terminations.tsv`, `evictions.txt`, the events); node conditions over time (`node-conditions.log`); whether the kernel OOM killer picked a gVisor Sentry instead of the sandbox over its request | Only hot sandboxes (furthest over their request) are evicted or OOMKilled, each recorded against its own pod; `cold_sandboxes_hit=none`; `node_not_ready_samples=0` |
| O4 | Memory overcommit with swap | `./o4-swap.sh pressure`, then `UPSTREAM_DIR=<v1.0.12 checkout> ./o4-swap.sh density` | The O2 and O3 outputs on `gvisor-swap`; swap usage from `*-kubelet-resource.prom`; Sandbox Ready P99 from the density summary | At the same density, fewer evictions and OOM kills than O3 on `gvisor`; the density sweep reproduces upstream's 160 sandboxes per node with swap against 80 without (gVisor, Chrome load) |
| O5 | CPU overcommit | `./o5-cpu-overcommit.sh` | CPU per sandbox over time (`top.log`); the probe's mean CPU; idle sandboxes' exec latency p90 before and under load; CFS throttling from `o6-queries.promql` | The probe keeps at least its requested CPUs; the idle sandboxes' exec p90 under load stays within 1.5 times the baseline |
| O6 | Usage metrics and attribution | `./o6-attribution.sh results/<run>` after any of O1-O5, then the queries in `results/<run>/o6-queries.promql` | Per-sandbox CPU, memory, swap, OOM kills and evictions from Managed Prometheus, next to the kubelet's own numbers in `o6-local.tsv` | Every sandbox appears under its own pod name; working set within 10% of what the test made it hold; every OOM kill and eviction in the run shows up against the right pod |

Write the O1, O3 and O6 results next to the Ray sandboxes' current behaviour
(`.plans/sandbox-overcommit/v2/research-gvisor-platforms.md` in the Ray
repository), as evidence for the platform choice.

## Knobs

Every script reads its sizes from environment variables, listed in its
header comment. The defaults assume `c4-standard-8` nodes (about 27GiB and 7.9
CPUs allocatable).

## Known gaps

- O5 measures exec latency with `kubectl exec`, which goes through the API
  server and the kubelet. Measuring through sandboxd's ProcessService needs a
  client that can reach port 9090, which the templates' default NetworkPolicy
  blocks.
- O4's density mode runs upstream's `go test` driver, which needs Go and a
  `v1.0.12` checkout, and a Ready node in each pool. Start an anchor sandbox in
  each pool first if they are at zero.
- Which cAdvisor series GKE's managed collection keeps is not verified. O6's
  local capture exists to tell a missing series from a missing sandbox.
