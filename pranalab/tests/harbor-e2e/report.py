"""Summarize Harbor jobs from run.sh as one table per trial plus aggregates.

For each trial it reads Harbor's result.json and trial.log, and joins the
cluster records run.sh kept next to the job: the pod's node, its image pull
time (kubelet "Pulled" event), and any OOM kill, eviction or failed
scheduling. Prints markdown, or JSON with --json.

    python report.py results/JOB [results/JOB2 ...] [--json]
"""

import json
import re
import statistics
import sys
import tomllib
from datetime import datetime
from pathlib import Path

TASKS = Path(__file__).resolve().parent / "results" / "tasks"


def secs(t):
    if not t or not t.get("started_at") or not t.get("finished_at"):
        return None
    a = datetime.fromisoformat(t["started_at"])
    b = datetime.fromisoformat(t["finished_at"])
    return round((b - a).total_seconds(), 1)


def json_stream(path: Path):
    """Objects from `kubectl get --watch -o json`, which concatenates documents."""
    if not path.exists():
        return
    text, dec, i = path.read_text(), json.JSONDecoder(), 0
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            return
        try:
            obj, i = dec.raw_decode(text, i)
        except json.JSONDecodeError:
            return
        yield obj


def pod_facts(prefix: Path) -> dict:
    facts: dict = {}
    for ev in json_stream(Path(f"{prefix}.events.jsonl")):
        obj = ev.get("involvedObject", {})
        if obj.get("kind") != "Pod":
            continue
        f = facts.setdefault(obj["name"], {"events": []})
        reason, msg = ev.get("reason"), ev.get("message", "")
        f["events"].append(f"{reason}: {msg}"[:300])
        m = re.search(r"in ([\d.]+)(m?s) \(([\d.]+)(m?s) including waiting\)", msg)
        if reason == "Pulled" and m:
            f["pull_s"] = float(m.group(1)) / (1000 if m.group(2) == "ms" else 1)
            f["pull_wait_s"] = float(m.group(3)) / (1000 if m.group(4) == "ms" else 1)
        elif reason == "Pulled":
            f["pull_s"] = 0.0  # "already present on machine"
        if reason in ("TriggeredScaleUp",):
            f["scale_up"] = True
    for w in json_stream(Path(f"{prefix}.pods.jsonl")):
        pod = w.get("object", w)
        name = pod.get("metadata", {}).get("name")
        if not name:
            continue
        f = facts.setdefault(name, {"events": []})
        f["node"] = pod.get("spec", {}).get("nodeName") or f.get("node")
        st = pod.get("status", {})
        if st.get("reason"):
            f["pod_reason"] = st["reason"]
        for cs in st.get("containerStatuses") or []:
            for key in ("state", "lastState"):
                term = (cs.get(key) or {}).get("terminated")
                if term:
                    f["terminated"] = f"{term.get('reason')} exit {term.get('exitCode')}"
    return facts


def task_req(task: str) -> str:
    p = TASKS / task / "task.toml"
    if not p.exists():
        return ""
    env = tomllib.loads(p.read_text()).get("environment", {})
    return f"{env.get('cpus')}c/{env.get('memory')}"


def trial_rows(job_dir: Path) -> list[dict]:
    prefix = job_dir.parent.parent / job_dir.name
    facts = pod_facts(prefix)
    rows = []
    for rf in sorted(job_dir.glob("*/result.json")):
        r = json.loads(rf.read_text())
        log = (rf.parent / "trial.log").read_text(errors="replace") if (rf.parent / "trial.log").exists() else ""
        rewards = (r.get("verifier_result") or {}).get("rewards") or {}
        reward = rewards.get("reward", max(rewards.values()) if rewards else None)
        exc = r.get("exception_info") or {}
        m = re.search(r"sandbox (\S+) ready for .* \(claim ([\d.]+)s, exec ([\d.]+)s, pod (\S+)\)", log)
        claim = m.group(1) if m else None
        pod = m.group(4) if m else None
        if not pod:
            m2 = re.search(r"\b(hb-trial-[0-9a-f]+)\b", log)
            pod = m2.group(1) if m2 else None
        f = facts.get(pod or "", {})
        task = r.get("task_name")
        rows.append({
            "job": job_dir.name,
            "task": task,
            "trial": r.get("trial_name"),
            "req": task_req(task),
            "reward": reward,
            "outcome": ("error: " + exc.get("exception_type", "?")) if exc else ("pass" if reward == 1 else "fail"),
            "exception": (exc.get("exception_message") or "")[:300] if exc else "",
            "env_setup_s": secs(r.get("environment_setup")),
            "claim_ready_s": float(m.group(2)) if m else None,
            "exec_ready_s": float(m.group(3)) if m else None,
            "agent_s": secs(r.get("agent_execution")),
            "verifier_s": secs(r.get("verifier")),
            "total_s": secs(r),
            "pod": pod,
            "node": f.get("node"),
            "pull_s": f.get("pull_s"),
            "terminated": f.get("terminated"),
            "pod_reason": f.get("pod_reason"),
            "warnings": [e for e in f.get("events", []) if e.split(":")[0] in
                         ("FailedScheduling", "OOMKilling", "Evicted", "Failed", "BackOff",
                          "FailedCreatePodSandBox", "FailedMount", "Killing", "Unhealthy")],
        })
    return rows


def pct(vals, p):
    vals = sorted(v for v in vals if v is not None)
    if not vals:
        return None
    k = (len(vals) - 1) * p / 100
    lo, hi = int(k), min(int(k) + 1, len(vals) - 1)
    return round(vals[lo] + (vals[hi] - vals[lo]) * (k - lo), 1)


def main() -> None:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    rows = [row for a in args for row in trial_rows(Path(a))]
    if "--json" in sys.argv:
        print(json.dumps(rows, indent=1))
        return
    cols = ["task", "req", "reward", "outcome", "env_setup_s", "claim_ready_s", "pull_s",
            "agent_s", "verifier_s", "total_s", "node"]
    print("| " + " | ".join(cols) + " |")
    print("|" + "---|" * len(cols))
    for r in sorted(rows, key=lambda r: r["task"] or ""):
        print("| " + " | ".join("" if r[c] is None else str(r[c]) for c in cols) + " |")
    n = len(rows)
    passed = sum(1 for r in rows if r["outcome"] == "pass")
    errors = sum(1 for r in rows if r["outcome"].startswith("error"))
    print(f"\n{passed}/{n} passed, {n - passed - errors} reward<1, {errors} errors")
    for key in ("env_setup_s", "claim_ready_s", "pull_s", "total_s"):
        v = [r[key] for r in rows]
        print(f"{key}: p50 {pct(v, 50)} p90 {pct(v, 90)} max {pct(v, 100)}")
    for r in rows:
        if r["outcome"] != "pass":
            print(f"\n- {r['task']} ({r['trial']}, pod {r['pod']}): {r['outcome']} {r['exception']}"
                  f" terminated={r['terminated']} pod_reason={r['pod_reason']} warnings={r['warnings'][:5]}")


if __name__ == "__main__":
    main()
