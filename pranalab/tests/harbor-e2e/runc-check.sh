#!/usr/bin/env bash
# Run one task's oracle and verifier in a plain runc Pod on the system pool,
# the way Harbor does it, to tell a gVisor incompatibility from a task problem.
#
#   ./runc-check.sh TASK
#
# The Pod uses the task's image, its memory as request and limit, and the same
# egress as the integration (DNS plus public internet). The CPU request is
# capped at 1 because the system pool's e2-standard-4 nodes have little room;
# the limit is the task's. Like Harbor's oracle it uploads solution/ to
# /solution and runs solve.sh, then tests/ to /tests and runs test.sh, and
# prints reward.txt. Output goes to results/runc-TASK-<time>/; the Pod and its
# NetworkPolicy are deleted at the end.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
he_guard
task=${1:?usage: $0 TASK}
dir="$RESULTS_DIR/tasks/$task"
[ -f "$dir/task.toml" ] || die "no task $task under $RESULTS_DIR/tasks (download it with harbor download)"
eval "$(python3 - "$dir/task.toml" <<'PY'
import sys, tomllib
e = tomllib.load(open(sys.argv[1], "rb"))
t, env = e, e.get("environment", {})
mem = str(env.get("memory", "2G")).replace("G", "Gi").replace("M", "Mi")
print(f'image={env["docker_image"]!r} cpus={env.get("cpus", 1)!r} mem={mem!r}')
print(f'agent_to={int(t.get("agent", {}).get("timeout_sec", 900))} verifier_to={int(t.get("verifier", {}).get("timeout_sec", 900))}')
PY
)"
pod="runc-check-$(echo "$task" | tr -c 'a-z0-9-\n' '-' | cut -c1-40)"
out="$RESULTS_DIR/runc-$task-$(date -u +%Y%m%dt%H%M%S)"
mkdir -p "$out"
cleanup() { k -n "$NS" delete "pod/$pod" "networkpolicy/$pod" --ignore-not-found --wait=false >/dev/null; }
trap cleanup EXIT
k apply -f - <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: $pod, namespace: $NS}
spec:
  podSelector: {matchLabels: {harbor-e2e.pranalab.ai/runc-check: "$pod"}}
  policyTypes: [Egress]
  egress:
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10]
---
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $NS
  labels: {harbor-e2e.pranalab.ai/runc-check: "$pod"}
spec:
  nodeSelector: {cloud.google.com/gke-nodepool: system}
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  restartPolicy: Never
  securityContext: {runAsUser: 0, runAsGroup: 0}
  containers:
    - name: main
      image: $image
      command: [sleep, infinity]
      resources:
        requests: {cpu: "1", memory: "$mem"}
        limits: {cpu: "$cpus", memory: "$mem"}
YAML
k -n "$NS" wait --for=condition=Ready "pod/$pod" --timeout=900s
x() { k -n "$NS" exec -i "$pod" -c main -- "$@"; }
# run_detached NAME TIMEOUT SCRIPT [ENV...]: run SCRIPT in the background in the
# Pod and poll for its exit code. A single long kubectl exec with no output
# was cut by an i/o timeout on the workstation's side after 662 s
# (fix-ocaml-gc, 2026-12-02), so nothing here holds a stream open for long.
run_detached() {
  local name=$1 to=$2 script=$3; shift 3
  printf '%s\n' "$script" | x bash -c "cat > /logs/$name.sh"
  x env "$@" bash -c "rm -f /logs/$name.rc; setsid nohup bash -c 'timeout $to bash /logs/$name.sh; echo \$? > /logs/$name.rc' </dev/null >/dev/null 2>&1 &"
  local start; start=$(date +%s)
  until x test -f "/logs/$name.rc" 2>/dev/null; do
    [ $(( $(date +%s) - start )) -lt $(( to + 120 )) ] || { echo 999; return; }
    sleep 20
  done
  x cat "/logs/$name.rc"
}
x bash -c 'mkdir -p /logs/agent /logs/verifier /logs/artifacts /solution /tests'
tar -C "$dir/solution" -cf - . | x tar -C /solution -xf -
start=$(date +%s)
set +e
rc=$(run_detached solve "$agent_to" 'chmod +x /solution/solve.sh; /solution/solve.sh > /logs/agent/oracle.txt 2>&1' DEBIAN_FRONTEND=noninteractive)
echo "solve exit $rc after $(( $(date +%s) - start ))s" | tee "$out/summary.txt"
tar -C "$dir/tests" -cf - . | x tar -C /tests -xf -
start=$(date +%s)
rc=$(run_detached test "$verifier_to" 'chmod +x /tests/test.sh; /tests/test.sh > /logs/verifier/test-stdout.txt 2>&1')
echo "test exit $rc after $(( $(date +%s) - start ))s" | tee -a "$out/summary.txt"
set -e
x cat /logs/agent/oracle.txt > "$out/oracle.txt" 2>&1 || true
x cat /logs/verifier/test-stdout.txt > "$out/test-stdout.txt" 2>&1 || true
echo "reward $(x cat /logs/verifier/reward.txt 2>/dev/null || echo none)" | tee -a "$out/summary.txt"
k -n "$NS" get pod "$pod" -o wide >> "$out/summary.txt"
