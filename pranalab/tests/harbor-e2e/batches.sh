#!/usr/bin/env bash
# The full Terminal-Bench 2.0 run in three Harbor jobs, each started with a
# fresh plugin token (see run.sh): 20 tasks at -n 8, then two of about 35 at
# -n 20. Each batch file lists task names, one per line.
#   ./batches.sh BATCH_FILE JOB_NAME CONCURRENCY
set -euo pipefail
file=$1 job=$2 n=$3
args=()
while read -r t; do [ -n "$t" ] && args+=(-i "$t"); done < "$file"
exec "$(dirname "$0")/run.sh" "$job" "$n" "${args[@]}"
