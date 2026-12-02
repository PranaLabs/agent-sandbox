# Shared helpers for the disruption, failure and security tests. Source it; do
# not run it.
#
# It reuses the M0 helpers (and through them the overcommit helpers): k()
# names the PoC context, and res_guard (m0_guard) also refuses to run unless
# the kubeconfig's current context is the PoC's.
#
# Every object these tests create carries m0.pranalab.ai/test=resilience, so
# cleanup.sh finds all of it with one selector. resilience.pranalab.ai/case
# tells the tests apart, and Sandboxes that the scale load generator drives
# also carry scale.pranalab.ai/run=<run ID>, which its exec command selects on.
# shellcheck shell=bash

RES_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../m0/lib.sh
source "$RES_DIR/../m0/lib.sh"
# shellcheck disable=SC2034 # start_run in ../overcommit/lib.sh reads it
TESTS_DIR="$RES_DIR"
export TEST=resilience
CASE_LABEL=resilience.pranalab.ai/case
SCALE_LABEL=scale.pranalab.ai/run
LOADGEN_IMAGE=${LOADGEN_IMAGE:-asia-southeast1-docker.pkg.dev/pranalab-infra/services/agent-sandbox-loadgen:v1@sha256:69f3c721490ba3fa5e27cd2197d3356f08f5939e6066f55432f27590174735c3}
TINY=gvisor-tiny
BG_PIDS=()

res_guard() {
  m0_guard
  start_run "$1"
  trap 'res_stop_bg' EXIT
}

now_ms() { date +%s%3N; }

# rrender FILE [VAR=VALUE ...]: like render in ../m0/lib.sh, from this
# directory's manifests/.
rrender() {
  local f=$1; shift
  ( for kv in "$@"; do export "${kv?}"; done
    vars="$(grep -o '\${[A-Z_0-9]*}' "$RES_DIR/manifests/$f" | sort -u | tr -d '\n')"
    envsubst "$vars" <"$RES_DIR/manifests/$f" )
}

rapply() {
  local f=$1 out
  out="$RESULTS/applied-$(basename "$f" .yaml)-$(date -u +%H%M%S%N | cut -c1-9).yaml"
  rrender "$@" >"$out"
  k apply -f "$out" >&2
}

# tiny_sandbox NAME CASE [JQ_FILTER]: print a Sandbox built from the deployed
# gvisor-tiny SandboxTemplate's pod template (sandboxd as the workload, uid
# 1000, no capabilities) with the test labels and the template's
# sandbox-template-ref-hash label, so the controller's per-template
# NetworkPolicy (ingress from the router only, no private egress) applies to
# it as it does to a claimed sandbox. The Pod goes to the gvisor pool, so
# gvisor-swap stays free for n-autoscaler.sh; JQ_FILTER edits the Sandbox
# further (in_pool gvisor-swap moves it).
tiny_sandbox() {
  local name=$1 case=$2 filter=${3:-.} hash
  hash="$(k -n "$NS" get networkpolicy "$TINY-network-policy" -o jsonpath='{.spec.podSelector.matchLabels.agents\.x-k8s\.io/sandbox-template-ref-hash}')"
  k -n "$NS" get sandboxtemplate "$TINY" -o json | jq \
    --arg name "$name" --arg ns "$NS" --arg case "$case" --arg run "${RUN_ID:?}" --arg hash "$hash" '
    {
      apiVersion: "agents.x-k8s.io/v1beta1",
      kind: "Sandbox",
      metadata: {name: $name, namespace: $ns, labels: {
        "m0.pranalab.ai/test": "resilience", "resilience.pranalab.ai/case": $case, "scale.pranalab.ai/run": $run}},
      spec: {podTemplate: (.spec.podTemplate
        | .metadata.labels += {"m0.pranalab.ai/test": "resilience", "resilience.pranalab.ai/case": $case,
            "scale.pranalab.ai/run": $run, "agents.x-k8s.io/sandbox-template-ref-hash": $hash}
        | .spec.nodeSelector["cloud.google.com/gke-nodepool"] = "gvisor")}
    }' | jq "$filter"
}

# on_node NODE: a jq filter that pins the Pod to NODE.
on_node() { echo ".spec.podTemplate.spec.nodeSelector[\"kubernetes.io/hostname\"] = \"$1\""; }
# in_pool POOL: a jq filter that keeps the Pod in POOL.
in_pool() { echo ".spec.podTemplate.spec.nodeSelector[\"cloud.google.com/gke-nodepool\"] = \"$1\""; }

# wait_all_ready SELECTOR [TIMEOUT]: wait until every Sandbox matching it is Ready.
wait_all_ready() {
  k -n "$NS" wait --for=condition=Ready sandboxes -l "$1" --timeout="${2:-900s}" >/dev/null
}

# node_of SANDBOX
node_of() { k -n "$NS" get pod "$(pod_of "$1")" -o jsonpath='{.spec.nodeName}'; }

# res_client: the test client Pod res-client (manifests/client.yaml), with the
# router's CA and the scripts from client/ copied in.
res_client() {
  k -n agent-sandbox-system get secret pranalab-poc-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$RESULTS/router-ca.crt"
  k -n "$NS" create configmap res-router-ca --from-file=ca.crt="$RESULTS/router-ca.crt" \
    --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=$TEST" -o yaml | k apply -f - >/dev/null
  k -n "$NS" get pod res-client >/dev/null 2>&1 || rapply client.yaml CURL_IMAGE="$CURL_IMAGE" GRPCURL_IMAGE="$GRPCURL_IMAGE" PYTHON_IMAGE="$PYTHON_IMAGE" TEST="$TEST"
  wait_pod_ready res-client 300s
  # As arguments, not on stdin: kubectl exec -i can close the session before a
  # short `cat >file` has read its input.
  k -n "$NS" exec res-client -c curl -- sh -c 'printf "%s\n" "$1" >/tmp/tools.sh' _ "$(cat "$RES_DIR/client/tools.sh")"
  k -n "$NS" exec res-client -c curl -- sh -c 'printf "%s\n" "$1" >/tmp/probe.py' _ "$(cat "$RES_DIR/client/probe.py")"
}

# timeline CASE: in the background, every 2 s, one line per Sandbox and per
# Pod of the case: the Sandbox's Ready and Finished conditions, and the Pod's
# phase, node, IP, readiness and restarts. Writes RESULTS/timeline-CASE.tsv.
timeline() {
  local case=$1
  ( set +e +o pipefail
    while true; do
      ts="$(date -u +%FT%T.%3NZ)"
      k -n "$NS" get sandboxes -l "$CASE_LABEL=$case" -o json 2>/dev/null | jq -r --arg ts "$ts" '.items[] |
        [$ts, "sandbox", .metadata.name,
         ((.status.conditions // []) | map(select(.type=="Ready" or .type=="Finished") | "\(.type)=\(.status)/\(.reason)") | join(",")),
         (.metadata.annotations["agents.x-k8s.io/pod-name"] // ""), (.metadata.deletionTimestamp // "")] | @tsv'
      k -n "$NS" get pods -l "$CASE_LABEL=$case" -o json 2>/dev/null | jq -r --arg ts "$ts" '.items[] |
        [$ts, "pod", .metadata.name, .status.phase, (.spec.nodeName // ""), (.status.podIP // ""),
         ((.status.conditions // []) | map(select(.type=="Ready") | "Ready=\(.status)") | join("")),
         ([.status.containerStatuses[]?.restartCount] | add // 0 | tostring), (.metadata.deletionTimestamp // ""),
         .metadata.uid[0:8]] | @tsv'
      sleep 2
    done >>"$RESULTS/timeline-$case.tsv" ) &
  BG_PIDS+=($!)
}

# node_watch: node events with timestamps, into RESULTS/nodes-watch.log.
node_watch() {
  ( k get nodes -w -L cloud.google.com/gke-nodepool --no-headers 2>&1 \
      | while read -r line; do echo "$(date -u +%FT%T.%3NZ) $line"; done >"$RESULTS/nodes-watch.log" ) &
  BG_PIDS+=($!)
}

res_stop_bg() {
  local pid
  for pid in "${BG_PIDS[@]}"; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
  BG_PIDS=()
}

# probe_start NAME SANDBOX [INTERVAL]: in res-client, GET /v1/health on
# SANDBOX through the router every INTERVAL seconds (default 0.2) and log
# "<epoch ms> <http code> <seconds>" (client/probe.py). probe_stop NAME ends it
# and copies the log to RESULTS.
probe_start() {
  k -n "$NS" exec res-client -c py -- sh -c "nohup python3 /tmp/probe.py '$1' '$2' '${3:-0.2}' >/tmp/probe-$1.err 2>&1 &"
}

probe_stop() {
  k -n "$NS" exec res-client -c py -- sh -c "touch /tmp/probe-$1.stop" || true
  sleep 4
  k -n "$NS" exec res-client -c py -- cat "/tmp/probe-$1.log" >"$RESULTS/probe-$1.log" 2>/dev/null || true
}

# probe_summary FILE [FROM_MS]: the outage window in a probe log: first non-200
# after FROM_MS, the last non-200, the first 200 after it, and the count of
# each code.
probe_summary() {
  awk -v from="${2:-0}" '
    $1 < from {next}
    {n[$2]++}
    $2 != "200" && !bad {bad=$1}
    $2 != "200" {lastbad=$1}
    END {
      printf "codes:"; for (c in n) printf " %s=%d", c, n[c]; printf "\n"
      if (bad) printf "first_non200_ms=%d last_non200_ms=%d outage_ms=%d\n", bad, lastbad, lastbad - bad
      else print "no non-200 responses"
    }' "$1"
}

# grpc_bg NAME SANDBOX CMD: in res-client, call ProcessService.Start through the
# router with CMD (a shell command) and log the stream, with epoch ms at the
# start and the end, to /tmp/grpc-NAME.log. grpc_fetch NAME copies it out.
grpc_bg() {
  k -n "$NS" exec res-client -c grpcurl -- sh -c "nohup sh /tmp/tools.sh grpc '$1' '$2' '$3' >/dev/null 2>&1 &"
}

grpc_fetch() { k -n "$NS" exec res-client -c grpcurl -- cat "/tmp/grpc-$1.log" >"$RESULTS/grpc-$1.log" 2>/dev/null || true; }

# loadgen_exec NAME RUN ARGS...: run the scale load generator's exec command
# as a Job on the system pool (500m CPU) against the Ready Sandboxes labelled
# scale.pranalab.ai/run=RUN, in the background. loadgen_wait NAME waits for it
# and splits its log like ../scale/lib.sh does.
loadgen_rbac() {
  rapply loadgen-rbac.yaml
  k -n agent-sandbox-system get secret pranalab-poc-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$RESULTS/router-ca.crt"
  k -n "$NS" create configmap res-loadgen-ca --from-file=ca.crt="$RESULTS/router-ca.crt" \
    --dry-run=client -o yaml | k label --local -f - "$RUN_LABEL=$TEST" -o yaml | k apply -f - >/dev/null
}

loadgen_job_start() {
  local name=$1 cmd=$2; shift 2
  local job="res-$name-$(date -u +%H%M%S)" argsyaml="" a
  for a in "$cmd" "$@"; do argsyaml+="            - \"$a\""$'\n'; done
  k apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $NS
  labels: {$RUN_LABEL: $TEST, $CASE_LABEL: loadgen}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels: {$RUN_LABEL: $TEST, $CASE_LABEL: loadgen}
    spec:
      serviceAccountName: res-loadgen
      restartPolicy: Never
      nodeSelector: {cloud.google.com/gke-nodepool: system}
      securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: loadgen
          image: $LOADGEN_IMAGE
          args:
$argsyaml          resources:
            requests: {cpu: 500m, memory: 256Mi}
            limits: {cpu: "2", memory: 1Gi}
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
          volumeMounts:
            - {name: ca, mountPath: /etc/loadgen/ca, readOnly: true}
      volumes:
        - name: ca
          configMap: {name: res-loadgen-ca}
EOF
  echo "$job" >"$RESULTS/job-$name.name"
  log "job $job started"
}

loadgen_job_wait() {
  local name=$1 job state
  job="$(cat "$RESULTS/job-$name.name")"
  while :; do
    state="$(k -n "$NS" get job "$job" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {end}')"
    case "$state" in *Complete*|*Failed*) break ;; esac
    sleep 5
  done
  k -n "$NS" logs "job/$job" >"$RESULTS/$name.log" 2>&1 || true
  grep '^OBJECT ' "$RESULTS/$name.log" | cut -d' ' -f2- >"$RESULTS/$name.objects.jsonl" || true
  grep '^SAMPLE ' "$RESULTS/$name.log" | cut -d' ' -f2- >"$RESULTS/$name.samples.jsonl" || true
  grep '^SUMMARY ' "$RESULTS/$name.log" | cut -d' ' -f2- | jq . >"$RESULTS/$name.summary.json" || true
  grep -v -E '^(OBJECT|SAMPLE) ' "$RESULTS/$name.log" >"$RESULTS/$name.progress.log" || true
  log "job $job: $state"
}

# samples_by_second NAME: per second of the exec phase, ok and error counts and
# the error classes, from RESULTS/NAME.samples.jsonl.
samples_by_second() {
  jq -r '[(.t|floor), (if .err == null or .err == "" then "ok" else .err end)] | @tsv' "$RESULTS/$1.samples.jsonl" \
    | awk -F'\t' '{k=$1; c[k]++; if ($2=="ok") ok[k]++; else {e[k]=e[k] " " $2}} END {for (k in c) printf "%d\tok=%d\tall=%d\t%s\n", k, ok[k], c[k], e[k]}' \
    | sort -n
}

# delete_case CASE: delete the case's Sandboxes and wait until their Pods are gone.
delete_case() {
  k -n "$NS" delete sandboxes,sandboxclaims -l "$CASE_LABEL=$1" --wait=false >/dev/null 2>&1 || true
  k -n "$NS" wait --for=delete pods -l "$CASE_LABEL=$1" --timeout=300s >/dev/null 2>&1 || true
}
