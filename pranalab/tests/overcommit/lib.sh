# Shared helpers for the overcommit test scripts. Source it; do not run it.
#
# Every script calls require_poc_context first, so no test can run against a
# cluster other than the PoC's. Results go to results/<test>-<UTC time>/,
# which RESULTS holds after start_run.
# shellcheck shell=bash

POC_CONTEXT=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
NS=sandbox-poc
RUN_LABEL=overcommit.pranalab.ai/run
TESTS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "$(basename "$0"): $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }

# kubectl pinned to the PoC context, whatever the current context is.
k() { kubectl --context "$POC_CONTEXT" "$@"; }

require_poc_context() {
  for tool in kubectl jq; do
    command -v "$tool" >/dev/null || die "$tool is not on PATH"
  done
  kubectl config get-contexts "$POC_CONTEXT" >/dev/null 2>&1 \
    || die "no kube context $POC_CONTEXT; run the get-credentials command in pranalab/README.md"
  k get namespace "$NS" >/dev/null || die "namespace $NS is missing; apply the helmfile first"
}

# start_run NAME: create the results directory and a run ID that labels every
# sandbox the test creates, so cleanup and queries select exactly this run.
start_run() {
  RUN_ID="$1-$(date -u +%Y%m%dt%H%M%S)"
  RESULTS="$TESTS_DIR/results/$RUN_ID"
  mkdir -p "$RESULTS"
  log "run $RUN_ID, results in $RESULTS"
}

# render_sandbox NAME TEMPLATE NODE CPU_REQ CPU_LIM MEM_REQ MEM_LIM
# Print a Sandbox built from the SandboxTemplate's pod template, with the
# workload container's resources replaced and the Pod pinned to NODE. The
# deployed template stays the one source of the pod spec. Tests that need
# per-sandbox resources or one node use this instead of a SandboxClaim, which
# can set neither.
render_sandbox() {
  local name=$1 template=$2 node=$3 cpu_req=$4 cpu_lim=$5 mem_req=$6 mem_lim=$7
  k -n "$NS" get sandboxtemplate "$template" -o json | jq \
    --arg name "$name" --arg ns "$NS" --arg run "$RUN_ID" --arg label "$RUN_LABEL" \
    --arg node "$node" --arg cpu_req "$cpu_req" --arg cpu_lim "$cpu_lim" \
    --arg mem_req "$mem_req" --arg mem_lim "$mem_lim" '
    {
      apiVersion: "agents.x-k8s.io/v1beta1",
      kind: "Sandbox",
      metadata: {name: $name, namespace: $ns, labels: {($label): $run}},
      spec: {
        podTemplate: (.spec.podTemplate
          | .metadata.labels[$label] = $run
          | .spec.containers |= map(
              if .name == "workload" then .resources = {
                requests: {cpu: $cpu_req, memory: $mem_req},
                limits: {cpu: $cpu_lim, memory: $mem_lim}
              } else . end)
          | if $node != "" then .spec.nodeSelector["kubernetes.io/hostname"] = $node else . end)
      }
    }'
}

# pod_of SANDBOX: the Pod's name. It is the Sandbox's name unless the Sandbox
# adopted a warm-pool Pod, which the controller records in an annotation.
pod_of() {
  local name
  name="$(k -n "$NS" get sandbox "$1" -o jsonpath='{.metadata.annotations.agents\.x-k8s\.io/pod-name}')"
  echo "${name:-$1}"
}

wait_ready() {
  k -n "$NS" wait --for=condition=Ready "sandbox/$1" --timeout="${2:-600s}"
}

# ensure_node TEMPLATE POOL: print the node that the run's sandboxes will
# share. Starts a small anchor sandbox from TEMPLATE without a node pin, so the
# autoscaler adds a node when the pool is at zero, and prints where it landed.
# The anchor stays until cleanup_run and keeps the node from scaling down.
ensure_node() {
  local template=$1 pool=$2 anchor="$RUN_ID-anchor" node
  render_sandbox "$anchor" "$template" "" 50m 100m 64Mi 128Mi | k apply -f - >/dev/null
  wait_ready "$anchor" 900s >/dev/null
  node="$(k -n "$NS" get pod "$(pod_of "$anchor")" -o jsonpath='{.spec.nodeName}')"
  [ "$(k get node "$node" -o jsonpath='{.metadata.labels.cloud\.google\.com/gke-nodepool}')" = "$pool" ] \
    || die "anchor sandbox landed on $node, which is not in pool $pool"
  echo "$node"
}

# node_allocatable NODE: allocatable memory in MiB.
node_allocatable_mib() {
  k get node "$1" -o json | jq -r '.status.allocatable.memory' | awk '
    /Ki$/ {print int($0 / 1024); next}
    /Mi$/ {print int($0); next}
    /Gi$/ {print int($0 * 1024); next}
    {print int($0 / 1048576)}'
}

# snapshot LABEL: record the run's pods, their containers' last termination
# reasons, the namespace's events, and node memory, under RESULTS/LABEL-*.
snapshot() {
  local tag=$1
  k -n "$NS" get pods -l "$RUN_LABEL=$RUN_ID" -o wide >"$RESULTS/$tag-pods.txt"
  k -n "$NS" get pods -l "$RUN_LABEL=$RUN_ID" -o json | jq -r '
    .items[] | [.metadata.name, .spec.nodeName, .status.phase, (.status.reason // ""),
      (.status.containerStatuses[]? | select(.name == "workload")
        | "\(.restartCount) \(.lastState.terminated.reason // "") \(.state.terminated.reason // "")")]
    | @tsv' >"$RESULTS/$tag-terminations.tsv"
  k -n "$NS" get events --sort-by=.lastTimestamp >"$RESULTS/$tag-events.txt"
  k top nodes >"$RESULTS/$tag-nodes.txt" 2>&1 || true
  k -n "$NS" top pods -l "$RUN_LABEL=$RUN_ID" >"$RESULTS/$tag-top.txt" 2>&1 || true
}

# fill_node TEMPLATE NODE CPU_REQ CPU_LIM MEM_REQ_MIB MEM_LIM_MIB HEADROOM_MIB
# Create as many sandboxes on NODE as its allocatable memory admits by
# request, keeping HEADROOM_MIB free for the anchor and system pods, and wait
# until they are Ready. Writes their names to RESULTS/sandboxes.txt and prints
# the count.
fill_node() {
  local template=$1 node=$2 cpu_req=$3 cpu_lim=$4 req=$5 lim=$6 headroom=$7
  local alloc count i
  alloc="$(node_allocatable_mib "$node")"
  count=$(( (alloc - headroom) / req ))
  [ "$count" -gt 0 ] || die "node $node has ${alloc}MiB allocatable, too little for one sandbox"
  log "node $node: ${alloc}MiB allocatable, $count sandboxes at ${req}Mi request and ${lim}Mi limit"
  : >"$RESULTS/sandboxes.txt"
  for i in $(seq 1 "$count"); do
    render_sandbox "$RUN_ID-$i" "$template" "$node" "$cpu_req" "$cpu_lim" "${req}Mi" "${lim}Mi"
    echo "---"
    echo "$RUN_ID-$i" >>"$RESULTS/sandboxes.txt"
  done | k apply -f - >/dev/null
  while read -r name; do wait_ready "$name" >/dev/null; done <"$RESULTS/sandboxes.txt"
  echo "alloc_mib=$alloc count=$count request_mib=$req limit_mib=$lim" >"$RESULTS/fill.txt"
  echo "$count"
}

# exec_bg SANDBOX COMMAND: start COMMAND in the sandbox's workload container
# and return at once. The command keeps running after kubectl exec exits.
exec_bg() {
  k -n "$NS" exec "$(pod_of "$1")" -c workload -- sh -c "nohup $2 >/dev/null 2>&1 &"
}

# hold_mem SANDBOX MIB: allocate MIB of anonymous memory and hold it without
# spending CPU.
hold_mem() {
  exec_bg "$1" "stress-ng --vm 1 --vm-bytes ${2}M --vm-keep --vm-hang 0 --timeout 0"
}

# ramp_mem SANDBOX TARGET_MIB STEP_MIB INTERVAL_S: grow held memory by STEP_MIB
# every INTERVAL_S seconds until TARGET_MIB, so the kubelet sees the pressure
# build instead of a single jump.
ramp_mem() {
  local steps=$(( $2 / $3 ))
  exec_bg "$1" "sh -c 'i=0; while [ \$i -lt $steps ]; do stress-ng --vm 1 --vm-bytes ${3}M --vm-keep --vm-hang 0 --timeout 0 & sleep $4; i=\$((i+1)); done; wait'"
}

# burn_cpu SANDBOX WORKERS: keep WORKERS CPUs busy.
burn_cpu() {
  exec_bg "$1" "stress-ng --cpu $2 --timeout 0"
}

# kubelet_metrics NODE TAG: save the node's kubelet resource and cAdvisor
# metrics, filtered to the test namespace, through the API server proxy. O6
# compares them with what Managed Prometheus stored.
kubelet_metrics() {
  local node=$1 tag=$2
  k get --raw "/api/v1/nodes/$node/proxy/metrics/resource" \
    | grep -E "^(node_|# )|namespace=\"$NS\"" >"$RESULTS/$tag-kubelet-resource.prom" || true
  k get --raw "/api/v1/nodes/$node/proxy/metrics/cadvisor" \
    | grep -E "namespace=\"$NS\"" >"$RESULTS/$tag-cadvisor.prom" || true
}

# node_conditions NODE: one line with the node's Ready, MemoryPressure and
# PIDPressure status.
node_conditions() {
  k get node "$1" -o json | jq -r '[.status.conditions[]
    | select(.type == "Ready" or .type == "MemoryPressure" or .type == "PIDPressure")
    | "\(.type)=\(.status)"] | join(" ")'
}

cleanup_run() {
  log "deleting the sandboxes of run $RUN_ID"
  k -n "$NS" delete sandboxes,sandboxclaims -l "$RUN_LABEL=$RUN_ID" --wait=false >/dev/null || true
}
