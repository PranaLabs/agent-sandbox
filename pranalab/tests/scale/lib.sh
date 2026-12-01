# Shared helpers for the phase-2 scale tests. Source it; do not run it.
#
# It reuses the overcommit tests' context guard: every kubectl call goes
# through k(), which names the PoC context, and require_poc_context stops a
# script when that context or the sandbox-poc namespace is missing.
# shellcheck shell=bash

SCALE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../overcommit/lib.sh
source "$SCALE_DIR/../overcommit/lib.sh"
# shellcheck disable=SC2034 # start_run in ../overcommit/lib.sh reads it
TESTS_DIR="$SCALE_DIR"
RUN_LABEL=scale.pranalab.ai/run
LOADGEN_IMAGE=${LOADGEN_IMAGE:-asia-southeast1-docker.pkg.dev/pranalab-infra/services/agent-sandbox-loadgen:v1@sha256:69f3c721490ba3fa5e27cd2197d3356f08f5939e6066f55432f27590174735c3}
TEMPLATE=${TEMPLATE:-gvisor-tiny}
SANDBOX_POOLS="gvisor gvisor-swap"
BG_PIDS=()

# setup_loadgen: the Job's ServiceAccount and Role, and the router's CA
# certificate as a ConfigMap the Job can mount. Only the public certificate
# leaves agent-sandbox-system.
setup_loadgen() {
  k apply -f "$SCALE_DIR/manifests/rbac.yaml" >/dev/null
  k -n agent-sandbox-system get secret pranalab-poc-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$RESULTS/router-ca.crt"
  k -n "$NS" create configmap scale-loadgen-ca --from-file=ca.crt="$RESULTS/router-ca.crt" \
    --dry-run=client -o yaml | k apply -f - >/dev/null
}

teardown_loadgen() {
  k delete -f "$SCALE_DIR/manifests/rbac.yaml" --ignore-not-found >/dev/null
  k -n "$NS" delete configmap scale-loadgen-ca --ignore-not-found >/dev/null
}

# sandbox_nodes: the nodes of both sandbox pools, one per line.
sandbox_nodes() {
  k get nodes -l 'cloud.google.com/gke-nodepool in (gvisor,gvisor-swap)' -o name | sed 's|node/||'
}

# record_nodes TAG: the node list with pools and creation times.
record_nodes() {
  k get nodes -L cloud.google.com/gke-nodepool \
    -o custom-columns='NAME:.metadata.name,POOL:.metadata.labels.cloud\.google\.com/gke-nodepool,CREATED:.metadata.creationTimestamp,READY:.status.conditions[?(@.type=="Ready")].status' \
    >"$RESULTS/$1-nodes.txt"
}

# start_monitors: in the background, log every node event with a timestamp,
# and sample kubectl top for the controller, the router and the load
# generator every 15 seconds. stop_monitors ends them.
start_monitors() {
  ( k get nodes -w -L cloud.google.com/gke-nodepool --no-headers 2>&1 \
      | while read -r line; do echo "$(date -u +%FT%T.%3NZ) $line"; done >"$RESULTS/nodes-watch.log" ) &
  BG_PIDS+=($!)
  # set +e: kubectl top fails while metrics are missing (a new Pod), and
  # that must not end the loop.
  ( set +e +o pipefail
    while true; do
      ts="$(date -u +%FT%TZ)"
      k -n agent-sandbox-system top pods --no-headers 2>/dev/null | sed "s/^/$ts agent-sandbox-system /"
      k -n "$NS" top pods -l app=scale-loadgen --no-headers 2>/dev/null | sed "s/^/$ts $NS /"
      sleep 15
    done >"$RESULTS/top.log" ) &
  BG_PIDS+=($!)
}

stop_monitors() {
  local pid
  for pid in "${BG_PIDS[@]}"; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
  BG_PIDS=()
}

# apf_snapshot TAG: the API server's APF counters for the controller's two
# priority levels and the shared levels its traffic can fall into.
apf_snapshot() {
  k get --raw /metrics 2>/dev/null | grep -E '^apiserver_flowcontrol_(rejected_requests_total|request_wait_duration_seconds_(count|sum)|current_inqueue_requests|current_executing_seats|dispatched_requests_total|nominal_limit_seats)\{' \
    | grep -E 'priority_level="(agent-sandbox-critical|agent-sandbox-bulk|workload-low|workload-high|global-default)"' \
    >"$RESULTS/apf-$1.prom" || true
}

# apf_diff: per priority level, the rejected requests and the dispatched and
# waited-for requests between the before and after snapshots.
apf_diff() {
  awk '
    function key(line,   m) { match(line, /priority_level="[^"]+"/); return substr(line, RSTART+16, RLENGTH-17) }
    FNR == NR { before[$1] = $2; next }
    {
      m = $1; sub(/\{.*/, "", m); d = $2 - before[$1]
      if (m ~ /rejected_requests_total|dispatched_requests_total|wait_duration_seconds_count|wait_duration_seconds_sum/) sum[key($1) " " m] += d
      if (m ~ /nominal_limit_seats/) seats[key($1)] = $2
    }
    END {
      for (k in sum) { split(k, a, " "); printf "%-24s %-55s %s\n", a[1], a[2], sum[k] }
      for (s in seats) printf "%-24s %-55s %s\n", s, "nominal_limit_seats", seats[s]
    }' "$RESULTS/apf-before.prom" "$RESULTS/apf-after.prom" | sort >"$RESULTS/apf-diff.txt"
}

# loadgen_job NAME PLACEMENT ARGS...: run the load generator as a Job, wait for
# it to finish, and split its log into RESULTS/NAME.{log,objects.jsonl,
# samples.jsonl,summary.json}. PLACEMENT is "system" (the system pool, for the
# create command, which only talks to the API server) or "sandbox" (a runc Pod
# on a sandbox pool node, for the exec command, so it does not compete with
# the router for the system nodes' CPU).
loadgen_job() {
  local name=$1 placement=$2 job
  shift 2
  job="$RUN_ID-$name"
  local cpu=200m mem=256Mi cpu_lim=1 placement_yaml
  if [ "$placement" = system ]; then
    placement_yaml='      nodeSelector:
        cloud.google.com/gke-nodepool: system'
  else
    cpu=3; mem=2Gi; cpu_lim=4
    # A runc Pod on a gVisor node: it tolerates the gVisor taint but sets no
    # RuntimeClass, so its network stack is the host's, not gVisor's.
    placement_yaml="      nodeSelector:
        cloud.google.com/gke-nodepool: ${LOADGEN_POOL:-gvisor-swap}
      tolerations:
        - key: sandbox.gke.io/runtime
          operator: Equal
          value: gvisor
          effect: NoSchedule"
  fi
  local argsyaml="" a
  for a in "$@"; do argsyaml+="            - \"$a\""$'\n'; done
  k apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $NS
  labels: {$RUN_LABEL: $RUN_ID, app: scale-loadgen}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels: {$RUN_LABEL: $RUN_ID, app: scale-loadgen}
    spec:
      serviceAccountName: scale-loadgen
      restartPolicy: Never
$placement_yaml
      securityContext:
        runAsNonRoot: true
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: loadgen
          image: $LOADGEN_IMAGE
          args:
$argsyaml          resources:
            requests: {cpu: "$cpu", memory: $mem}
            limits: {cpu: "$cpu_lim", memory: $mem}
          securityContext:
            allowPrivilegeEscalation: false
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: ca, mountPath: /etc/loadgen/ca, readOnly: true}
      volumes:
        - name: ca
          configMap: {name: scale-loadgen-ca}
EOF
  log "job $job started ($placement)"
  local state=""
  while :; do
    state="$(k -n "$NS" get job "$job" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {end}')"
    case "$state" in *Complete*|*Failed*) break ;; esac
    sleep 5
  done
  k -n "$NS" get pod -l "job-name=$job" -o wide >"$RESULTS/$name-pod.txt"
  k -n "$NS" logs "job/$job" >"$RESULTS/$name.log" 2>&1 || true
  grep '^OBJECT ' "$RESULTS/$name.log" | cut -d' ' -f2- >"$RESULTS/$name.objects.jsonl" || true
  grep '^SAMPLE ' "$RESULTS/$name.log" | cut -d' ' -f2- >"$RESULTS/$name.samples.jsonl" || true
  grep '^SUMMARY ' "$RESULTS/$name.log" | cut -d' ' -f2- | jq . >"$RESULTS/$name.summary.json" || true
  grep -v -E '^(OBJECT|SAMPLE) ' "$RESULTS/$name.log" >"$RESULTS/$name.progress.log" || true
  log "job $job: $state"
  case "$state" in *Complete*) return 0 ;; *) return 1 ;; esac
}

# delete_run: delete the run's Sandboxes, SandboxClaims and Jobs and wait
# until their Pods are gone. Records how long the deletion took.
delete_run() {
  local t0 n
  t0=$(date +%s)
  log "deleting run $RUN_ID"
  k -n "$NS" delete sandboxclaims,sandboxes -l "$RUN_LABEL=$RUN_ID" --wait=false >/dev/null 2>&1 || true
  k -n "$NS" delete jobs -l "$RUN_LABEL=$RUN_ID" --cascade=foreground --wait=false >/dev/null 2>&1 || true
  while :; do
    n=$(( $(k -n "$NS" get sandboxes,sandboxclaims -l "$RUN_LABEL=$RUN_ID" -o name 2>/dev/null | wc -l)
        + $(k -n "$NS" get pods -l "$RUN_LABEL=$RUN_ID" -o name 2>/dev/null | wc -l) ))
    [ "$n" -eq 0 ] && break
    sleep 5
  done
  echo "delete_seconds=$(( $(date +%s) - t0 ))" >>"$RESULTS/delete.txt"
  log "run $RUN_ID deleted in $(( $(date +%s) - t0 ))s"
}
