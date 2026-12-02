"""Aggregate the full run (several run.sh jobs) for REPORT.md.

Prints the pass rate, outcome counts, start-time percentiles, and per job the
gVisor pool's size and use and the pod exec probe latency from monitor.py.

    python aggregate.py results/jobs/JOB1 results/jobs/JOB2 ...
"""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from report import pct, trial_rows  # noqa: E402


def main() -> None:
    jobs = [Path(a) for a in sys.argv[1:]]
    rows = [r for j in jobs for r in trial_rows(j)]
    n = len(rows)
    passed = sum(r["outcome"] == "pass" for r in rows)
    print(f"trials {n}, passed {passed} ({100 * passed / n:.1f}%)")
    outcomes: dict = {}
    for r in rows:
        outcomes[r["outcome"]] = outcomes.get(r["outcome"], 0) + 1
    print("outcomes", outcomes)
    for key in ("env_setup_s", "claim_ready_s", "exec_ready_s", "pull_s", "agent_s", "verifier_s", "total_s"):
        v = [r[key] for r in rows]
        print(f"{key}: p50 {pct(v, 50)} p90 {pct(v, 90)} p99 {pct(v, 99)} max {pct(v, 100)}")
    for j in jobs:
        jr = [r for r in rows if r["job"] == j.name]
        mon = Path(f"{j.parent.parent / j.name}.monitor.jsonl")
        samples = [json.loads(line) for line in mon.read_text().splitlines()] if mon.exists() else []
        probes = [p for s in samples for p in s.get("exec_probes", [])]
        lat = [p["s"] for p in probes if "error" not in p]
        errs = [p for p in probes if "error" in p]
        mx = lambda k: max((s.get(k, 0) or 0) for s in samples) if samples else None  # noqa: E731
        running = max((s.get("pods", {}).get("Running", 0) for s in samples), default=0)
        print(f"\n{j.name}: {len(jr)} trials, {sum(r['outcome'] == 'pass' for r in jr)} passed, "
              f"env_setup p50 {pct([r['env_setup_s'] for r in jr], 50)} p90 {pct([r['env_setup_s'] for r in jr], 90)}")
        print(f"  gvisor nodes max {mx('gvisor_nodes')}, gvisor-swap nodes max {mx('gvisor-swap_nodes')}, "
              f"running pods max {running}")
        print(f"  requested cpu max {mx('gvisor_req_cpu')} of alloc {mx('gvisor_alloc_cpu')}, "
              f"requested mem max {mx('gvisor_req_mem_gib')} GiB of {mx('gvisor_alloc_mem_gib')} GiB")
        print(f"  used cpu max {mx('gvisor_used_cpu')}, used mem max {mx('gvisor_used_mem_gib')} GiB "
              f"({len(samples)} samples, 15 s apart)")
        print(f"  exec probes {len(probes)}, errors {len(errs)}, latency p50 {pct(lat, 50)} "
              f"p90 {pct(lat, 90)} p99 {pct(lat, 99)} max {pct(lat, 100)} s")
        for e in errs[:3]:
            print("   ", e)


if __name__ == "__main__":
    main()
