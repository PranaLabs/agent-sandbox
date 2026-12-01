#!/usr/bin/env bash
# O6: can usage, OOM kills and evictions be attributed to single sandboxes?
#
#   tests/overcommit/o6-attribution.sh RESULTS_DIR
#
# Takes the results directory of an earlier O1-O5 run. Writes RESULTS_DIR/
# o6-queries.promql, the PromQL of o6-queries.promql scoped to that run, and
# RESULTS_DIR/o6-local.tsv, which lists per sandbox what the kubelet reported
# directly (working set, swap, restarts, last termination reason). Run the
# queries over the run's time window and put each answer next to the local
# numbers.
#
# Pass: every sandbox the run created appears in the CPU, memory and swap
# series under its own pod name, the working set matches what the test made
# the sandbox hold to within 10%, and every OOM kill or eviction in the run's
# terminations shows up against the right pod.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

results=${1:?usage: o6-attribution.sh RESULTS_DIR}
[ -d "$results" ] || { echo "o6-attribution.sh: $results is not a directory" >&2; exit 1; }
run_id="$(basename "$results")"

sed "s/RUN_ID/$run_id/g" "$here/o6-queries.promql" >"$results/o6-queries.promql"

# The last kubelet capture and the last terminations snapshot of the run.
resource="$(find "$results" -name '*-kubelet-resource.prom' | sort | tail -n1)"
terminations="$(find "$results" -name '*-terminations.tsv' | sort | tail -n1)"
[ -n "$resource" ] && [ -n "$terminations" ] \
  || { echo "o6-attribution.sh: $results holds no kubelet capture or terminations snapshot" >&2; exit 1; }

# container_memory_working_set_bytes and container_swap_usage_bytes come from
# the kubelet's /metrics/resource endpoint, one line per container.
metric_by_pod() {
  grep "^$1{" "$resource" | grep 'container="workload"' \
    | sed -E 's/.*pod="([^"]+)"[^}]*\} ([^ ]+).*/\1\t\2/' | sort
}
join -t $'\t' -a1 -e - -o 0,1.2,2.2 \
  <(metric_by_pod container_memory_working_set_bytes) \
  <(metric_by_pod container_swap_usage_bytes) \
  | join -t $'\t' -a1 -e - -o 0,1.2,1.3,2.2 - <(cut -f1,5 "$terminations" | sort) \
  | { printf 'pod\tworking_set_bytes\tswap_bytes\trestarts_last_current\n'; cat; } >"$results/o6-local.tsv"

echo "wrote $results/o6-queries.promql and $results/o6-local.tsv"
