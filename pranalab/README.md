# PranaLabs agent-sandbox PoC deployment

This directory deploys upstream agent-sandbox **v1.0.12** onto the isolated
PoC cluster `agent-sandbox` in project `pranalab-dev-agent-sandbox`
(`asia-southeast1-b`). It is fork-only configuration: it changes no upstream
file, and the charts come from upstream git at the v1.0.12 commit
(`4863a629`), not from this branch's `helm/`.

`PranaLabs/infra` `envs/dev/agent-sandbox-gke` owns the cluster, the node
pools (`system`, `gvisor`, `gvisor-swap`), the snapshot bucket and Filestore.
This directory owns what runs inside the cluster.

> **Hard rule:** only ever target this cluster. Production runs in a different
> project. Every helm call that helmfile makes names the kube context
> `gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox`, and the
> test scripts do the same, but any `kubectl` you type yourself uses your
> current context. Check it with `kubectl config current-context` first.

## What gets installed

| Release | Namespace | What it is |
| --- | --- | --- |
| `cert-manager` | `cert-manager` | cert-manager v1.21.3 with its CRDs, images pinned by digest. It issues the router's certificate. |
| `pranalab-apf-levels` | `agent-sandbox-system` | [`manifests/apf-levels`](manifests/apf-levels): the two APF priority levels from `examples/apf-insulation`, at 20 and 10 shares instead of upstream's 40 and 25. GKE's `flowcontrol-guardrails` webhook allows custom levels only 30 shares in total here, and it rejects a FlowSchema whose level does not exist yet, so the levels go first in their own release. |
| `pranalab-base` | `agent-sandbox-system` | [`manifests/base`](manifests/base): the `sandbox-poc` namespace, the `agent-sandbox-config` ConfigMap and, with `apfOverlay: true`, the APF FlowSchemas from `examples/apf-insulation`. |
| `agent-sandbox` | `agent-sandbox-system` | The controller chart (`helm/`) with its CRDs, extensions on, the sustained high-throughput profile from `docs/performance-tuning.md`, tracing off, on the `system` pool. |
| `pranalab-platform` | `agent-sandbox-system` | [`manifests/platform`](manifests/platform): the router's CA and certificate, Managed Prometheus `PodMonitoring` and `Rules`, the router's internal load balancer, and the `gvisor-burstable`, `gvisor-swap-burstable` and `gvisor-tiny` SandboxTemplates with empty warm pools in `sandbox-poc`. |
| `sandbox-router` | `agent-sandbox-system` | The router chart (`sandbox-router/helm/`): 2 replicas, `tokenreview` authorization that rejects tokenless requests, TLS, PodDisruptionBudget and NetworkPolicy, on the `system` pool. |
| `pranalab-gateway-platform` | `sandbox-gateway-system` | [`manifests/gateway-platform`](manifests/gateway-platform): the sandbox gateway's namespaces `sandbox-gw` and `sandbox-router-scoped`, the baseline NetworkPolicies and ValidatingAdmissionPolicies of `sandbox-gw`, the gateway's RBAC and egress policy, Redis, and the scoped router's certificate, NetworkPolicy and verification keys. See [gateway-platform.md](gateway-platform.md). |
| `sandbox-router-scoped` | `sandbox-router-scoped` | A second router from the same chart and image: HTTPS and `scoped-token` v2 authorization for the gateway's sandboxes in `sandbox-gw`. |

The last two releases carry the label `group=gateway-platform` and depend on
no other release. Sync them alone with `helmfile -l group=gateway-platform
sync`, after `gateway-keys.sh` has made the keys
([gateway-platform.md](gateway-platform.md)).

The APF overlay (`pranalab-apf-levels` and the FlowSchemas in `pranalab-base`)
is **off** by default. On this cluster's control plane (about 60 APF seats) it
gave the controller only 5 and 3 seats and made claims slower; see
[tests/scale/REPORT.md](tests/scale/REPORT.md). Turn it on with
`helmfile sync --state-values-set apfOverlay=true`.

Turning it off again needs the FlowSchemas gone before the priority levels:
GKE's `flowcontrol-guardrails` webhook refuses even to delete a FlowSchema
whose level is missing, and helmfile uninstalls `pranalab-apf-levels` first.
Recreate the levels by hand, sync, then delete them:

```sh
helm template x manifests/apf-levels > /tmp/apf-levels.yaml
kubectl --context gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox apply -f /tmp/apf-levels.yaml
helmfile sync
kubectl --context gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox delete -f /tmp/apf-levels.yaml
```

`manifests/` holds two small local charts instead of loose YAML, because
helmfile then orders them with `needs` like the other releases, and because
the SandboxTemplates take their image digests from `images.lock.yaml`. Every
file in them except `sandbox-templates.yaml` is plain YAML.

The controller and router charts render the image as `<repository>:<tag>` and
also copy the tag into a label, so a digest cannot go into the tag value.
`helmfile.yaml.gotmpl` pins the digest with a `jsonPatches` entry on each
Deployment instead, which makes helmfile need `kustomize`.

## Prerequisites

- `gcloud` with `gke-gcloud-auth-plugin`, and `container.clusters.connect` in
  the project (for example through `roles/container.developer`).
- `helm` (v3.18 or v4), `helmfile` (v1), `kustomize` (v5), `kubectl`, and
  `git`, which helmfile uses to fetch the upstream charts.
- For `images.sh` only: `crane`, `docker` with buildx, and push access to
  `asia-southeast1-docker.pkg.dev/pranalab-infra/services` through the docker
  config (`gcloud auth configure-docker asia-southeast1-docker.pkg.dev`).
- Credentials for the cluster, through its DNS endpoint (the control plane has
  no public IP endpoint):

  ```sh
  gcloud container clusters get-credentials agent-sandbox \
    --zone asia-southeast1-b --project pranalab-dev-agent-sandbox --dns-endpoint
  ```

## Images

`images.sh` copies the controller and router images from `registry.k8s.io`
with their digests unchanged, builds `sandboxd` for linux/amd64 from the
v1.0.12 tag, builds the overcommit tests' workload image from
[`images/stress/Dockerfile`](images/stress/Dockerfile), and copies the
gateway's Redis image from `mirror.gcr.io` by digest. It pushes them to
`pranalab-infra/services` and writes every digest to `images.lock.yaml`:

```sh
pranalab/images.sh --yes
```

It refuses to run without `--yes` and never overwrites an existing tag. Commit
the `images.lock.yaml` it writes. Upstream also serves
`registry.k8s.io/agent-sandbox/sandboxd:v1.0.12`, so `--copy-sandboxd` copies
that image instead of building one.

The five image paths it creates are `agent-sandbox-controller`,
`sandbox-router-go`, `sandboxd`, `agent-sandbox-stress` and `redis`.

## Apply

Run from this directory:

```sh
cd pranalab
helmfile diff     # needs the helm-diff plugin; optional
helmfile apply
```

helmfile installs in this order: `pranalab-apf-levels`, then `cert-manager` and `pranalab-base`, then
`agent-sandbox`, then `pranalab-platform`, then `sandbox-router`. The base
release goes before the controller because the controller reads
`agent-sandbox-config` only when it starts. After changing the ConfigMap,
restart the controller:

```sh
kubectl --context gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox \
  -n agent-sandbox-system rollout restart deploy/agent-sandbox-controller
```

Helm installs CRDs from a chart's `crds/` directory only on first install.
When the controller version changes, apply the new version's CRDs before
`helmfile apply`, as upstream's `helm/README.md` describes.

To render without a cluster or before `images.sh` has run, use the offline
environment. Its placeholder digests do not exist:

```sh
helmfile -e offline template --include-crds
```

### After the first apply

- Read the internal load balancer's address from `sandbox-router-ilb`. It is
  reachable only from inside the PoC's VPC. Clients connect to it on port 443,
  send `sandbox-router-ilb.agent-sandbox-system.svc` as the TLS server name,
  and trust the CA in Secret `pranalab-poc-ca`.
- The router reads its certificate at startup. Restart it after cert-manager
  renews `sandbox-router-tls` (every 75 days).
- The `Rules` alerts reach no one until a Managed Prometheus Alertmanager
  receiver is configured. Until then they show in the `ALERTS` metric.
- infra's README asks for the Workload Identity grant on the snapshot bucket
  once the sandbox namespace and KSA are fixed. The namespace is
  `sandbox-poc`; the phase-1 templates use no KSA and no snapshots yet.

## Overcommit tests

[`tests/overcommit/`](tests/overcommit/README.md) holds the scaffolding for
tests O1-O6.

## Scale tests

[`tests/scale/`](tests/scale/README.md) holds the phase-2 load generator and
scripts (burst creation, warm claims, cold start, exec throughput through the
router), and [`tests/scale/REPORT.md`](tests/scale/REPORT.md) their results.
They use the `gvisor-tiny` SandboxTemplate from `manifests/platform`.
`values/sandbox-router.yaml.gotmpl` reads the router's replica count from
`ROUTER_REPLICAS` (default 2) so a test can change it through helmfile.

## M0 boundary tests

[`tests/m0/`](tests/m0/) holds hand-written manifests and scripts that probe
what the deployed stack supports before gateway work: NFS under gVisor,
multi-container Sandboxes, per-sandbox NetworkPolicies, and other limits.
[`tests/m0/REPORT.md`](tests/m0/REPORT.md) (in Chinese) has the results.

## Disruption, failure and security tests

[`tests/resilience/`](tests/resilience/) holds the scripts that check how the
stack behaves under node drains, autoscaling, node loss, controller, router
and sandboxd failures, and where its network, credential, authorization and
gVisor boundaries are. [`tests/resilience/REPORT.md`](tests/resilience/REPORT.md)
(in Chinese) has the results.

## Teardown

Reverse order, while the cluster still exists. Every command names the PoC
context; stop first if the current context is another cluster:

```sh
CTX=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
[ "$(kubectl config current-context)" = "$CTX" ] || { echo "not the PoC context" >&2; exit 1; }
```

1. Delete the test sandboxes:
   `kubectl --context "$CTX" -n sandbox-poc delete sandboxclaims,sandboxes --all`, and the
   gateway's: `kubectl --context "$CTX" -n sandbox-gw delete sandboxes --all`.
2. `helmfile destroy`. It uninstalls the releases in reverse dependency
   order: `sandbox-router`, `pranalab-platform`, `agent-sandbox`, then
   `pranalab-base`, `cert-manager` and `pranalab-apf-levels`.
3. Helm keeps CRDs. Delete the agent-sandbox CRDs
   (`kubectl --context "$CTX" delete crd sandboxes.agents.x-k8s.io sandboxclaims.extensions.agents.x-k8s.io sandboxtemplates.extensions.agents.x-k8s.io sandboxwarmpools.extensions.agents.x-k8s.io`)
   and the cert-manager CRDs (`kubectl --context "$CTX" delete crd -l app.kubernetes.io/instance=cert-manager`),
   then the `agent-sandbox-system` and `cert-manager` namespaces, which
   helmfile created outside the releases.
4. Continue with the infra teardown in `envs/dev/agent-sandbox-gke/README.md`,
   which includes deleting the five image paths above from
   `pranalab-infra/services` by hand.

To pause spending without a teardown, delete the sandboxes; the sandbox pools
scale back to zero on their own.
