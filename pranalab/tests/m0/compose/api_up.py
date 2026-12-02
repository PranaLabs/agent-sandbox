"""Bring up cg1-shaped Compose trials through the Kubernetes API, as a gateway would.

One long-lived process: a single watch on Sandboxes tells it when each one is
Ready, and the objects of one dependency batch are created concurrently. The
objects are the hand-written manifests in manifests/, rendered the same way
lib.sh renders them, relabelled m0.pranalab.ai/test=compose2.

  api_up.py OUT.jsonl per-service TRIAL...        one trial after another
  api_up.py OUT.jsonl multi TRIAL...              the one-Sandbox form, one after another
  api_up.py OUT.jsonl concurrent TRIAL...         all trials at once

Every trial is torn down (by label compose-project=TRIAL) after it is Ready,
and the teardown is timed too; in concurrent mode all trials stay up until
the last one is Ready. SMALL_REQUESTS=1 lowers every container's
requests (not limits) so that many trials fit on one warm node.

Environment: KUBECONFIG (current context must be the PoC), FILESTORE_IP,
SANDBOXD_IMAGE, PYTHON_IMAGE, ALPINE_IMAGE, TASK_SERVER_PY.
"""
import json
import os
import re
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import yaml
from kubernetes import client, config, watch

POC_CONTEXT = "gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox"
NS = "sandbox-poc"
TEST_LABEL = "m0.pranalab.ai/test"
TEST = "compose2"
GROUP, VERSION, PLURAL = "agents.x-k8s.io", "v1beta1", "sandboxes"
HERE = os.path.dirname(os.path.abspath(__file__))

_, active = config.list_kube_config_contexts()
if active["name"] != POC_CONTEXT:
    sys.exit(f"current context is {active['name']}, not {POC_CONTEXT}")
config.load_kube_config()
api = client.ApiClient()
core = client.CoreV1Api(api)
net = client.NetworkingV1Api(api)
crd = client.CustomObjectsApi(api)


def render(name, **values):
    """Substitute ${VAR} like envsubst with the file's variable list: unset ones become empty."""
    text = open(os.path.join(HERE, "manifests", name)).read()
    env = {**os.environ, **values}
    text = re.sub(r"\$\{([A-Z_0-9]+)\}", lambda m: env.get(m[1], ""), text)
    text = re.sub(r"(m0\.pranalab\.ai/test: )compose\b", r"\g<1>" + TEST, text)
    return yaml.safe_load(text)


class Readiness:
    """One watch over this test's Sandboxes; waiters block on an Event per name."""

    def __init__(self):
        self.lock = threading.Lock()
        self.ready = {}
        self.events = {}
        self.ready_at = {}
        listing = crd.list_namespaced_custom_object(GROUP, VERSION, NS, PLURAL, label_selector=f"{TEST_LABEL}={TEST}")
        self.rv = listing["metadata"]["resourceVersion"]
        for item in listing["items"]:
            self._update(item)
        threading.Thread(target=self._run, daemon=True).start()

    def _update(self, obj, deleted=False):
        name = obj["metadata"]["name"]
        conds = obj.get("status", {}).get("conditions", [])
        ok = not deleted and any(c["type"] == "Ready" and c["status"] == "True" for c in conds)
        with self.lock:
            self.ready[name] = ok
            if ok:
                self.ready_at.setdefault(name, time.monotonic())
                self.events.setdefault(name, threading.Event()).set()
            else:
                self.ready_at.pop(name, None)
                ev = self.events.get(name)
                if ev and ev.is_set():
                    self.events[name] = threading.Event()

    def _run(self):
        while True:
            try:
                w = watch.Watch()
                for ev in w.stream(crd.list_namespaced_custom_object, GROUP, VERSION, NS, PLURAL,
                                   label_selector=f"{TEST_LABEL}={TEST}", resource_version=self.rv,
                                   timeout_seconds=300, allow_watch_bookmarks=True):
                    obj = ev["object"]
                    self.rv = obj["metadata"]["resourceVersion"]
                    if ev["type"] == "BOOKMARK":
                        continue
                    self._update(obj, deleted=ev["type"] == "DELETED")
            except client.ApiException as e:
                if e.status == 410:  # expired: relist
                    self.rv = crd.list_namespaced_custom_object(GROUP, VERSION, NS, PLURAL,
                                                                label_selector=f"{TEST_LABEL}={TEST}")["metadata"]["resourceVersion"]
            except Exception as e:  # noqa: BLE001 - reconnect on any stream error
                print(f"watch error: {e}", file=sys.stderr)
                time.sleep(0.5)

    def wait(self, name, timeout=900):
        with self.lock:
            ev = self.events.setdefault(name, threading.Event())
        if not ev.wait(timeout):
            raise TimeoutError(f"{name} not Ready in {timeout}s")
        return self.ready_at[name]


READY = None
POOL = ThreadPoolExecutor(max_workers=64)


def small(obj):
    if os.environ.get("SMALL_REQUESTS") == "1":
        for c in obj["spec"]["podTemplate"]["spec"]["containers"]:
            c["resources"]["requests"] = {"cpu": "100m", "memory": "256Mi"}
    return obj


def create_service(trial, svc, port):
    body = render("service.yaml", TRIAL=trial, SVC=svc, PNR="false", SVC_DNS=svc.replace("_", "-"),
                  PORTS=f"[{{name: p{port}, port: {port}, targetPort: {port}, protocol: TCP}}]")
    return svc, core.create_namespaced_service(NS, body).spec.cluster_ip


def configmap(trial, name, key, data):
    return core.create_namespaced_config_map(NS, {
        "metadata": {"name": name, "labels": {TEST_LABEL: TEST, "compose-project": trial}},
        "data": {key: data}})


def create_sandbox(obj):
    crd.create_namespaced_custom_object(GROUP, VERSION, NS, PLURAL, small(obj))
    return obj["metadata"]["name"]


def parallel(*calls):
    return [f.result() for f in [POOL.submit(fn, *args) for fn, *args in calls]]


def hosts_mount(trial):
    return ("\n            - {name: hosts, mountPath: /etc/hosts, subPath: hosts, readOnly: true}",
            f"\n        - {{name: hosts, configMap: {{name: {trial}-hosts}}}}")


def up_per_service(trial):
    t = {"trial": trial, "form": "per-service"}
    t0 = time.monotonic()
    code = open(os.environ["TASK_SERVER_PY"]).read()
    res = parallel((create_service, trial, "task_server", 9111), (create_service, trial, "sidecar", 9111),
                   (create_service, trial, "main", 8080),
                   (net.create_namespaced_network_policy, NS, render("project-netpol.yaml", TRIAL=trial)),
                   (configmap, trial, f"{trial}-task-server-code", "task_server.py", code))
    vips = dict(res[:3])
    t1 = time.monotonic()
    t["services_netpol_code_s"] = t1 - t0
    lines = ["127.0.0.1\tlocalhost", "::1\tlocalhost ip6-localhost ip6-loopback"]
    for svc, ip in vips.items():
        dns = svc.replace("_", "-")
        lines.append(f"{ip}\t{svc}" + (f" {dns}" if dns != svc else "") + f" {trial}-{dns}")
    configmap(trial, f"{trial}-hosts", "hosts", "\n".join(lines) + "\n")
    t2 = time.monotonic()
    t["hosts_configmap_s"] = t2 - t1
    mount, volume = hosts_mount(trial)
    common = dict(TRIAL=trial, HOST_ALIASES="[]", HOSTS_MOUNT=mount, HOSTS_VOLUME=volume)
    parallel((create_sandbox, render("task-server.yaml", NET_MODE="none", **common)),
             (create_sandbox, render("sidecar.yaml", NET_MODE="none", SAME_PORT="1", **common)))
    t3 = time.monotonic()
    t["batch1_create_s"] = t3 - t2
    r_ts = READY.wait(f"{trial}-task-server")
    r_sc = READY.wait(f"{trial}-sidecar")
    t4 = max(r_ts, r_sc)
    t["task_server_ready_s"] = r_ts - t2
    t["sidecar_ready_s"] = r_sc - t2
    t["batch1_ready_s"] = t4 - t2
    create_sandbox(render("main.yaml", NET_MODE="allowlist", CPU="2", MEM="4096Mi", **common))
    t5 = time.monotonic()
    t["main_create_s"] = t5 - t4
    r_main = READY.wait(f"{trial}-main")
    t["main_ready_s"] = r_main - t4
    t["total_s"] = r_main - t0
    return t


def up_multi(trial):
    t = {"trial": trial, "form": "multi"}
    t0 = time.monotonic()
    code = open(os.environ["TASK_SERVER_PY"]).read()
    parallel((net.create_namespaced_network_policy, NS, render("project-netpol.yaml", TRIAL=trial)),
             (configmap, trial, f"{trial}-task-server-code", "task_server.py", code))
    t1 = time.monotonic()
    t["netpol_code_s"] = t1 - t0
    create_sandbox(render("multi.yaml", TRIAL=trial, CODE_CM=f"{trial}-task-server-code"))
    r = READY.wait(f"{trial}-multi")
    t["sandbox_ready_s"] = r - t1
    t["total_s"] = r - t0
    return t


def teardown(trial):
    t0 = time.monotonic()
    sel = f"compose-project={trial}"
    names = [i["metadata"]["name"] for i in
             crd.list_namespaced_custom_object(GROUP, VERSION, NS, PLURAL, label_selector=sel)["items"]]
    calls = [(crd.delete_namespaced_custom_object, GROUP, VERSION, NS, PLURAL, n) for n in names]
    calls += [(core.delete_namespaced_service, s.metadata.name, NS)
              for s in core.list_namespaced_service(NS, label_selector=sel).items]
    futures = [POOL.submit(fn, *args) for fn, *args in calls]
    futures.append(POOL.submit(net.delete_collection_namespaced_network_policy, NS, label_selector=sel))
    futures.append(POOL.submit(core.delete_collection_namespaced_config_map, NS, label_selector=sel))
    for f in futures:
        f.result()
    t1 = time.monotonic()
    while core.list_namespaced_pod(NS, label_selector=sel).items:
        time.sleep(0.2)
    return {"teardown_requests_s": t1 - t0, "teardown_pods_gone_s": time.monotonic() - t0}


def run_one(form, trial, keep=False):
    started = time.time()
    r = (up_per_service if form == "per-service" else up_multi)(trial)
    r["started_epoch"] = started
    if not keep:
        r.update(teardown(trial))
    return r


def main():
    global READY
    out, mode, trials = sys.argv[1], sys.argv[2], sys.argv[3:]
    READY = Readiness()
    with open(out, "a") as f:
        def emit(r):
            r["mode"] = mode
            r["small_requests"] = os.environ.get("SMALL_REQUESTS") == "1"
            line = json.dumps({k: round(v, 3) if isinstance(v, float) else v for k, v in r.items()})
            print(line, flush=True)
            f.write(line + "\n")
            f.flush()
        if mode == "concurrent":
            # All trials start together and stay up until the last is Ready.
            results = [fut.result() for fut in [POOL.submit(run_one, "per-service", t, True) for t in trials]]
            downs = [POOL.submit(teardown, t) for t in trials]
            for r, d in zip(results, downs):
                r.update(d.result())
                emit(r)
        else:
            for t in trials:
                emit(run_one("multi" if mode == "multi" else "per-service", t))


if __name__ == "__main__":
    main()
