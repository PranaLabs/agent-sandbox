# agent-sandbox PoC phase 2: scale, exec throughput and cold start

Run on 2026-12-01 (UTC 12:17–13:20) against upstream agent-sandbox v1.0.12 on
the isolated PoC cluster, and compared with the Ray sandbox gateway's load
test of 2026-11-19 (`harbor` repository,
`deploy/sandbox-gateway/README.md`, "Load test" and "Smoke run").

## Summary

- **Exec data path.** Under the Ray load model, the router and sandboxd add
  about 3 ms to a command. At 1000 sandboxes, starting a process takes 3.4 ms
  at p50 and 5.9 ms at p99; Ray's gateway took 1.25 s and 2.1 s. A full
  `echo; sleep 1` round takes 1.006 s; Ray's took 2.3 s. There were no
  errors. The router used about 0.2 CPU per replica.
- **Router ceiling.** In a closed loop with no think time, two router
  replicas served about 5,000 successful requests/s before their 2-CPU
  limits capped them, and four replicas about 7,800/s, at which point the two
  `system` nodes were at 110% CPU. Ray's single ingress stopped at about
  275 requests/s. Under that overload, the router's TokenReview cache turned
  saturation into a failure of every request for about 10 s at a time (see
  "Bottlenecks").
- **Cold start from zero nodes:** 73.5 s to a Ready sandbox, against Ray's
  94.7 s. On a Ready node: 2.9 s without the image cached, 1.0 s with it.
- **Burst creation** is bound by node startup and by the API server, not by
  the controller. 1000 Sandboxes created at once were all Ready after 191 s
  (p50 158 s), with no failures, while the autoscaler added 6 nodes.
- **The APF overlay hurts on this control plane.** The GKE control plane has
  about 60 APF seats in total, so the overlay's 20 and 10 shares give the
  controller only 5 and 3 seats. With them, a warm claim took 2.8 s at p50
  and 6.5 s at p99. Without them, in the shared `workload-low` level, it
  took 1.4 s and 2.9 s.

## Environment

| Item | Value |
| --- | --- |
| Cluster | `agent-sandbox` in `pranalab-dev-agent-sandbox`, zonal `asia-southeast1-b`, GKE 1.36.5, Dataplane V2 |
| Sandbox nodes | Pools `gvisor` (c4-standard-8) and `gvisor-swap` (c4-standard-8-lssd), 0–5 nodes each, autoscaling profile `OPTIMIZE_UTILIZATION`. Each node has 7.51 CPU allocatable, of which DaemonSets request about 1.5 |
| System nodes | 2 × e2-standard-4 (3.52 CPU allocatable each): the controller (1 replica) and the router (2 replicas, 250m request, 2 CPU limit) |
| agent-sandbox | v1.0.12 as deployed by `pranalab/` at `01d27a09`: controller with the sustained high-throughput profile (`docs/performance-tuning.md` config H), router with `--cache-enabled`, TLS and `tokenreview` authorization |
| Sandbox shape | SandboxTemplate `gvisor-tiny` ([`sandbox-template-tiny.yaml`](../../manifests/platform/templates/sandbox-template-tiny.yaml)): sandboxd v1.0.12 as the workload (topology A), gVisor, either pool, **50m CPU and 128Mi requested, 1 CPU and 512Mi limit**, readiness probe every 2 s on `/v1/health` |
| Load generator | `agent-sandbox-loadgen:v1` (`sha256:69f3c721…`), source in [`loadgen/`](loadgen/) |

**Difference from Ray's shape.** Ray's sandboxes requested 0.25 CPU and
512 MB. At that size 1000 sandboxes need 250 CPUs, beyond the PoC's 10-node
cap, so these sandboxes request a fifth of the CPU and a quarter of the
memory. CPU requests limit the packing to 120 sandboxes per node, so 1000
sandboxes took 9 nodes. The load (`echo; sleep 1`, a 1 KB file read) is too
light for the smaller request to matter to the exec numbers. It does matter
to node count and therefore to burst-creation time.

**Where the load generator ran.** The `create` command ran on a `system`
node with 200m requested; it only talks to the API server and peaked at
44m. The `exec` command ran as a runc Pod (no RuntimeClass) on a
`gvisor-swap` node, away from the router, with 3 CPUs requested. Its own use
was 0.016 CPU at 200 sandboxes, 0.085 at 1000, and 1.4–1.7 in the
closed-loop runs, far below its limit of 4, so the client was not the
bottleneck in any run.

**NetworkPolicy.** No change was needed. The router's policy already admits
port 8443 from every namespace, and each sandbox admits only the router.
The `create` command puts the template's `sandbox-template-ref-hash` label on
its Sandboxes, so the controller's per-template NetworkPolicy applied to them
as it does to claimed sandboxes.

## 1. Burst creation, no warm pool

`create.sh N` creates N Sandboxes at once (100 parallel create calls) from
the `gvisor-tiny` pod template, and times each from the start of its create
call to the first watch event with `Ready=True`. The split columns are the
p50 of create to Pod scheduled, scheduled to Pod Ready, and Pod Ready to
Sandbox Ready. The node columns count sandbox nodes at the start and
added during the run.

Two series ran. In the first, the overlay's two PriorityLevelConfigurations
were missing (see "APF" below), so the controller's requests went to the
shared `workload-low` level. Before the second, `helmfile sync` restored
them.

| N | APF levels | Nodes at start / added | p50 | p90 | p99 | All Ready | Split (p50, s) | Failures |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 75 | missing | 2 / 0 | 14.9 s | 17.4 s | 19.2 s | 19.2 s | 4.8 / 9.6 / 0.05 | 0 |
| 75 | restored | 3 / 0 | 10.9 s | 17.6 s | 19.3 s | 19.4 s | 5.0 / 5.9 / 0.05 | 0 |
| 300 | missing | 1 / 2 | 72.4 s | 85.9 s | 88.5 s | 89.1 s | 49.5 / 22.6 / 0.08 | 0 |
| 300 | restored | 2 / 1 | 41.4 s | 114.9 s | 118.0 s | 119.7 s | 10.5 / 19.6 / 8.9 | 0 |
| 1000 | restored | 3 / 6 | 158.5 s | 178.2 s | 185.0 s | 191.5 s | 84.9 / 68.6 / 0.11 | 0 |

All creates succeeded. The create calls themselves finished in 0.5–2.8 s
for 75, 3.4–7.0 s for 300 and 14.3 s for 1000 (70 creates/s).

In both 300 runs the autoscaler had removed a node shortly before, so 60 to
180 sandboxes waited for a new one. In the second run one of the three nodes
that existed at the start was removed during the run.

**Autoscaling at 1000.** The run started at 12:52:15 with 3 sandbox nodes.
The autoscaler added 6 nodes, which registered 70–107 s after the start and
were Ready 85–122 s after it. The last sandbox was Ready at 191 s.
Afterwards the pools held 5 + 4 nodes with 120 sandboxes on each full node.

**What the time goes to.** At 1000, half the time is node provisioning and
half is starting 120 gVisor Pods at once on each new node: scheduled to Pod
Ready took 69 s at p50 and 108 s at p99. A single sandbox on a warm node
takes 0.9 s for the same step (test 3c). The controller is not the
bottleneck: Pod Ready to Sandbox Ready took 0.05–0.11 s, except in the
second 300 run, where the controller's status writes queued in APF (8.9 s at
p50, see below).

**Deletion.** Deleting the run's Sandboxes until no Pod was left took 23–25 s
for 75, 48 s for 200, 67–68 s for 300 and 201 s for 1000 (5 per second).

### APF

| Run | Controller levels | Rejected (429) | Total queue wait |
| --- | --- | --- | --- |
| 75, levels missing | `workload-low` | 3 | 691 s |
| 300, levels missing | `workload-low` | 88 | 3,475 s |
| 75, levels restored | critical / bulk | 0 / 0 | 0 s / 330 s |
| 300, levels restored | critical / bulk | 27 / 96 | 1,322 s / 1,809 s |
| 1000, levels restored | critical / bulk | 24 / 136 | 2,412 s / 7,095 s |
| warm claims, levels missing | `workload-low` | 0 | 205 s |
| warm claims, levels restored | critical / bulk | 2 / 0 | 625 s / 1 s |

The numbers are the change in `apiserver_flowcontrol_*` over each run, per
priority level, from `kubectl get --raw /metrics` (`apf-diff.txt` in each
results directory). `workload-low` also carries other ServiceAccounts'
requests, including the load generator's own, so its rows overstate the
controller's share.

The controller retries rejected requests, so no Sandbox failed. The
rejections violate the upstream overlay's own target, which is zero.

**Why.** The API server's seat total on this control plane is about 60.
Upstream sized the overlay for a server with 600 to 4000 seats. The level
`workload-low` gets 22–25 nominal seats here. `agent-sandbox-critical` gets
5 and `agent-sandbox-bulk` gets 3, because GKE lets custom levels have only
30 shares together (phase-1 finding). Bulk can borrow, but borrowing
depends on other levels being idle.

**Missing levels.** When this work started, both
PriorityLevelConfigurations were gone although Helm release
`pranalab-apf-levels` (revision 1, 17:18 local time) still listed them, and
the FlowSchemas showed `MISSINGPL=True`. What deleted them is unknown. After
`helmfile -l name=pranalab-apf-levels sync` at 12:36:51, a watch saw no
deletion until the end of the run (13:20).

## 2. Warm claims

`warm-claim.sh` raises the `gvisor-tiny` SandboxWarmPool to 50, waits until
all 50 are Ready (17 s on warm nodes), waits 20 s, then creates 50
SandboxClaims at once. Each claim is timed from the start of its create call
to `Ready=True` on the claim.

| APF levels | p50 | p90 | p99 | max |
| --- | --- | --- | --- | --- |
| missing (`workload-low`) | 1.39 s | 2.08 s | **2.91 s** | 2.91 s |
| restored (5 / 3 seats) | 2.80 s | 5.55 s | **6.47 s** | 6.47 s |

Both are slow for warm adoption, which needs no Pod start. With the levels,
the 538 requests in `agent-sandbox-critical` waited 625 s in total, 1.2 s
each on average. That queue, not the controller, sets the latency.

## 3. Cold start

`cold-start.sh` times one Sandbox from its create call to Ready in three
node states. The breakdown comes from the Pod's events.

| Case | Create to Ready | Breakdown |
| --- | --- | --- |
| a. No sandbox node (pool `gvisor` at 0) | **73.5 s** | Scale-up triggered at 5 s; node registered at 52 s; Pod scheduled at 62 s; image pulled in 3.5 s (45 MB); Pod Ready at 73 s |
| b. Ready node, image not cached | **2.9 s** | Scheduled at 0.1 s; image pulled in about 2 s; Pod Ready at 2.8 s |
| c. Same node, image cached | **1.0 s** | Scheduled at 0.1 s; Pod Ready at 0.9 s |

For b, an idle load-generator Pod (distroless, sharing no layer with
sandboxd's debian base) brought a `gvisor-swap` node up first, so the node
was Ready and had never pulled the sandboxd image.

**Against Ray.** Ray's smoke run took 94.7 s from create to `running` on a
new node (`n4-highcpu-80`). Of that, 64.6 s passed before the image pull
began, and the pull took 30 s for a much larger image. Here the node takes
about 60 s and the 45 MB image adds only 3.5 s, so the 21 s difference
comes mostly from the image size. A Harbor task image would add its own pull
time in case a and case b.

## 4. Exec data path

`exec.sh N` creates N Sandboxes and drives each with the Ray load model for
5 minutes after a 7-second ramp. Each sandbox loops:
1. run `/bin/sh -c "echo; sleep 1"` with one `ProcessService.Start` call
   through the router;
2. on every fifth round, `GET` a 1 KB file through sandboxd's REST API;
3. think for 3 to 7 s.

The first 30 s of each run are left out of the summary. The load generator
opens 32 TLS connections to `sandbox-router-svc:8443`, which carry both gRPC
and HTTP/2, and authenticates with its projected ServiceAccount token.

### Side by side with Ray

| Sandboxes | System | Requests/s | Rounds/s | Errors | Start p50 / p99 | Round p50 | Router CPU / memory | Controller CPU / memory |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 200 | Ray (1 worker) | 73 | ~33 | 0 | 9 ms / 29 ms | 1.04 s | head 0.9 / 1.6 GiB | — |
| 200 | agent-sandbox | 39.8 | 33.2 | 0 | **2.7 ms / 5.1 ms** | **1.005 s** | 24m + 32m mean, 52m peak; 37 MiB | 15m mean, 99m peak; 37 MiB |
| 1000 | Ray (5 workers) | 273 | ~124 | 0 | 1.25 s / 2.1 s | 2.3 s | head 3.3 / 2.4 GiB | — |
| 1000 | agent-sandbox | 198.9 | 165.8 | 0 | **3.4 ms / 5.9 ms** | **1.006 s** | 152m + 206m mean, 250m peak; 99 MiB | 12m mean, 70m peak; 80 MiB |

How to read the columns:
- **Start** is the time from sending `Start` to receiving its `InitEvent`,
  that is, until the process has started in the sandbox. It corresponds to
  Ray's "start exec".
- **Round** is the whole `Start` stream, to the `ExitEvent`, and includes the
  1 s sleep. Ray's round was a start call plus a long poll.
- **Requests/s** counts calls, and the two systems make different calls.
  Ray needs a start and at least one poll per round (about 2.2 calls per
  round with the read), while agent-sandbox needs one streaming call. Compare
  load with **rounds/s**. Ray's rounds/s is derived as requests/s ÷ 2.2.
- At 1000, agent-sandbox completed the full offered load (1000 sandboxes ÷
  about 6 s per cycle ≈ 166 rounds/s). Ray's longer rounds lowered its rate.
- **Router CPU** is the mean of `kubectl top` per replica, sampled every
  15 s; the two values are the two replicas. Memory is the higher replica's
  peak. Ray's column is its head node, where the ingress ran.

File reads took 1.9 ms at p50 and 3.4 ms at p99 at 200, and 2.6 ms and
4.7 ms at 1000. The 200 run ran twice, once in each APF state, with the same
results (39.8 req/s, start p99 5.0 and 5.1 ms, 0 errors). The router CPU
figures come from the second run, because `top.log` sampling failed in the
first.

### Router ceiling and one change

The Ray load model left the router at about 10% of its CPU limit, so two
more runs drove the same 1000 sandboxes in a closed loop: `echo` with no
sleep and no think time, for 2 minutes.

| Router replicas | Successful requests/s before the cascade | Start p50 / p99 | Router CPU | System nodes |
| --- | --- | --- | --- | --- |
| 2 (as deployed) | 4,800–5,600 | 196 ms / 345 ms | both at their 2-CPU limit (peaks 1.97) | — |
| 4 (one change) | 7,600–8,100 | 115 ms / 335 ms | 1.6–1.7 CPU each | 110–112% CPU |

The rates are from the first 30 s of each run, before the failure cascade
below. Ray's single Serve proxy stopped at about 275 requests/s at 3000
sandboxes.

**What moved.** Doubling the replicas raised throughput by about 50% and
cut the start p50 from 196 to 115 ms. It did not double the throughput,
because the two e2-standard-4 `system` nodes ran out of CPU. They also host
the controller. The next limit is therefore the system pool's size, and
adding replicas without adding nodes does not raise it. The deployment was
returned to 2 replicas afterwards (see "Changes").

## Bottlenecks

1. **API server capacity, and the APF overlay on top of it.** The GKE
   control plane has about 60 APF seats. With the overlay, the controller
   gets 5 critical and 3 bulk seats. Requests were rejected in every run of
   300 or more, and warm-claim latency doubled. Without the overlay, the
   controller competes with every other ServiceAccount in `workload-low`.
   Neither is a good place for production. GKE sizes the control plane with
   the cluster, so a larger production cluster will have more seats; measure
   them there before choosing shares.
2. **Starting many gVisor Pods on one node.** A node that receives 120
   sandboxes at once takes 69 s at p50 and 108 s at p99 to make them Ready.
   One sandbox takes 0.9 s. This, with node provisioning, sets the burst
   time.
3. **Node provisioning:** 52–60 s to a new node, then about 10 s until it is
   Ready. `OPTIMIZE_UTILIZATION` removes empty nodes within a few minutes,
   so consecutive bursts often met fewer nodes than the previous one left.
4. **The router's CPU, and then the system pool's CPU.** About 1,200
   requests/s per CPU at saturation, with TLS, a TokenReview cache lookup
   and an access log line per request. Under
   the Ray load model, 1000 sandboxes used about 0.36 CPU across both
   replicas.
5. **TokenReview error caching amplifies overload.** The router caches a
   positive TokenReview for 30 s and an error for 10 s (a third of the TTL).
   In both closed-loop runs, the first refresh after 30 s timed out
   (`tokenreview (cached): ... context deadline exceeded`) because the router
   was saturated. The cached error then failed every request with that token
   (HTTP 500, gRPC `Internal`) at once. Those failures are cheap, so the
   closed loop spun faster, the router stayed saturated, and the next
   refresh failed too. 1.9 million requests failed this way in 2 minutes.
   All 1000 sandboxes share one token here; a production gateway that
   presents one token for all its traffic would behave the same. Nothing in
   the Ray load model came near this, and it produced 0 errors.

## Changes made for these tests

- `manifests/platform`: SandboxTemplate `gvisor-tiny` and its warm pool at
  0 replicas, applied with `helmfile -l name=pranalab-platform sync` at
  12:11 UTC. They stay.
- `pranalab-apf-levels`: re-synced at 12:36:51 UTC to restore the two missing
  PriorityLevelConfigurations. No file changed.
- `values/sandbox-router.yaml.gotmpl`: `replicaCount` now reads
  `ROUTER_REPLICAS` and defaults to 2. `ROUTER_REPLICAS=4 helmfile -l
  name=sandbox-router sync` at 13:04 UTC raised it to 4 for one run, and a
  plain sync at 13:07 UTC returned it to 2.
- During the tests only: the load generator's ServiceAccount, Role and CA
  ConfigMap in `sandbox-poc`, and the warm pool at 50 replicas for test 2.
  `cleanup.sh` removed them.

## Caveats

- Each create size ran once per APF state, and node state at the start
  varied (1 to 3 nodes, some removed during the run). Treat the burst
  numbers as indicative to within tens of seconds.
- The 1000 run happened only with the APF levels restored, which this report
  argues are the worse setting here.
- Latencies come from informer watch events in the load generator, so they
  include watch delivery delay, which is small (milliseconds) next to the
  measured times.
- The exec load generator ran on a sandbox node, in the same VPC and zone as
  the router. Ray's clients ran on a compute node. Neither includes an
  internet hop.
- `kubectl top` samples every 15 s, over a 15–30 s metrics-server window. The
  peaks are window averages, not instantaneous peaks.
- The sandboxes did nothing but answer the test. Real tasks use CPU and
  memory that change node packing, and therefore burst time.
- Test 5 (3000 sandboxes) did not run: at 120 sandboxes per node, 10 nodes
  hold 1200.

## Raw results

All under `pranalab/tests/scale/results/` (git-ignored). Each directory's
contents are described in [README.md](README.md).

| Test | Directory |
| --- | --- |
| 3. Cold start a, b, c | `cold-20261201t121742` |
| Exec smoke test, 10 sandboxes | `exec-10-20261201t122118` |
| 1. 75, levels missing / restored | `create-75-20261201t122301`, `create-75-20261201t123721` |
| 1. 300, levels missing / restored | `create-300-20261201t122401`, `create-300-20261201t123819` |
| 1. 1000 (kept for test 4) | `create-1000-20261201t125210` |
| 2. Warm claims, levels missing / restored | `warm-50-20261201t122655`, `warm-50-20261201t124145` |
| 4. Exec 200 (twice) | `exec-200-20261201t122827`, `exec-200-20261201t124322` |
| 4. Exec 1000, Ray model | `exec-1000-20261201t125547` |
| 4. Router ceiling, 2 and 4 replicas | `exec-1000-20261201t130128`, `exec-1000-20261201t130452` |

## Cleanup

The last sandboxes were gone at 13:11:06 UTC. `cleanup.sh` then removed the
load generator's ServiceAccount, Role, RoleBinding and CA ConfigMap. By
13:13:56 UTC the autoscaler had removed every sandbox node:

```text
$ kubectl get nodes -L cloud.google.com/gke-nodepool
NAME                                     STATUS   ROLES    AGE    VERSION               GKE-NODEPOOL
gke-agent-sandbox-system-2fd285a7-6hf0   Ready    <none>   5h6m   v1.36.5-gke.2370000   system
gke-agent-sandbox-system-2fd285a7-j1rr   Ready    <none>   5h6m   v1.36.5-gke.2370000   system
```

`sandbox-poc` holds no Sandbox, SandboxClaim or Job. It keeps the three
SandboxTemplates (`gvisor-burstable`, `gvisor-swap-burstable`, `gvisor-tiny`)
and their warm pools, all at 0 replicas. The router runs 2 replicas, and both
APF PriorityLevelConfigurations exist.
