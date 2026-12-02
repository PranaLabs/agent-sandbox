"""Sample the gVisor pool and the pod exec path while a Harbor job runs.

Every INTERVAL seconds it appends one JSON line to OUT with the gvisor and
gvisor-swap node counts, the node metrics (metrics.k8s.io), the sum of pod
requests on gvisor nodes, the phase counts of pods in harbor-poc, and the
latency of an exec of `true` into up to three Running sandbox pods. The exec
goes through the same websocket pod exec API the integration uses, so its
latency and errors show how that path behaves at the run's concurrency.

    python monitor.py OUT [INTERVAL]
"""

import json
import random
import sys
import time

from kubernetes import client, config
from kubernetes.stream import stream

CONTEXT = "gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox"
NS = "harbor-poc"
POOLS = ("gvisor", "gvisor-swap")


def qty(v: str) -> float:
    """CPU in cores or memory in GiB from a Kubernetes quantity."""
    units = {"n": 1e-9, "u": 1e-6, "m": 1e-3, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30,
             "Ti": 2**40, "k": 1e3, "M": 1e6, "G": 1e9}
    for u in sorted(units, key=len, reverse=True):
        if v.endswith(u):
            return float(v[: -len(u)]) * units[u]
    return float(v)


def sample(core, exec_core, custom) -> dict:
    out: dict = {"t": time.time()}
    nodes = core.list_node().items
    pool = {n.metadata.name: (n.metadata.labels or {}).get("cloud.google.com/gke-nodepool") for n in nodes}
    for p in POOLS:
        ns = [n for n in nodes if pool[n.metadata.name] == p]
        out[f"{p}_nodes"] = len(ns)
        out[f"{p}_alloc_cpu"] = sum(qty(n.status.allocatable["cpu"]) for n in ns)
        out[f"{p}_alloc_mem_gib"] = round(sum(qty(n.status.allocatable["memory"]) for n in ns) / 2**30, 1)
    try:
        m = custom.list_cluster_custom_object("metrics.k8s.io", "v1beta1", "nodes")["items"]
        g = [x for x in m if pool.get(x["metadata"]["name"]) == "gvisor"]
        out["gvisor_used_cpu"] = round(sum(qty(x["usage"]["cpu"]) for x in g), 2)
        out["gvisor_used_mem_gib"] = round(sum(qty(x["usage"]["memory"]) for x in g) / 2**30, 1)
    except Exception as e:  # metrics can lag behind new nodes
        out["metrics_error"] = str(e)[:200]
    pods = core.list_pod_for_all_namespaces().items
    req_cpu = req_mem = 0.0
    for p in pods:
        if pool.get(p.spec.node_name) != "gvisor" or p.status.phase in ("Succeeded", "Failed"):
            continue
        for c in p.spec.containers:
            r = (c.resources.requests or {}) if c.resources else {}
            req_cpu += qty(r.get("cpu", "0"))
            req_mem += qty(r.get("memory", "0"))
    out["gvisor_req_cpu"] = round(req_cpu, 2)
    out["gvisor_req_mem_gib"] = round(req_mem / 2**30, 1)
    mine = [p for p in pods if p.metadata.namespace == NS]
    phases: dict = {}
    for p in mine:
        phases[p.status.phase] = phases.get(p.status.phase, 0) + 1
    out["pods"] = phases
    running = [p.metadata.name for p in mine if p.status.phase == "Running"
               and all(cs.ready for cs in (p.status.container_statuses or []))]
    probes = []
    for name in random.sample(running, min(3, len(running))):
        t0 = time.monotonic()
        try:
            stream(exec_core.connect_get_namespaced_pod_exec, name, NS, command=["true"],
                   stderr=True, stdin=False, stdout=True, tty=False, _request_timeout=30)
            probes.append({"pod": name, "s": round(time.monotonic() - t0, 3)})
        except Exception as e:
            probes.append({"pod": name, "s": round(time.monotonic() - t0, 3), "error": str(e)[:200]})
    out["exec_probes"] = probes
    return out


def main() -> None:
    path = sys.argv[1]
    interval = float(sys.argv[2]) if len(sys.argv) > 2 else 15
    config.load_kube_config(context=CONTEXT)
    core = client.CoreV1Api()
    # The exec probe needs its own client: stream() patches the API client.
    exec_core = client.CoreV1Api(client.ApiClient())
    custom = client.CustomObjectsApi()
    while True:
        try:
            s = sample(core, exec_core, custom)
        except Exception as e:
            s = {"t": time.time(), "error": str(e)[:300]}
        with open(path, "a") as f:
            f.write(json.dumps(s) + "\n")
        time.sleep(interval)


if __name__ == "__main__":
    main()
