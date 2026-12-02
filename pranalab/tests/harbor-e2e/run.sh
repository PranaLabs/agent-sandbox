#!/usr/bin/env bash
# Run one Harbor job with the oracle agent on Terminal-Bench 2.0 through the
# upstream integration, under gVisor on pool gvisor, and record the cluster
# alongside it.
#
#   ./run.sh JOB_NAME CONCURRENCY [extra harbor run args, e.g. -i regex-log]
#
# Writes results/jobs/JOB_NAME/ (Harbor's job directory) and next to it
# results/JOB_NAME.{log,monitor.jsonl,events.jsonl,pods.jsonl}.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
he_guard
[ $# -ge 2 ] || die "usage: $0 JOB_NAME CONCURRENCY [harbor args]"
job=$1 n=$2; shift 2
out="$RESULTS_DIR/$job"
[ ! -e "$RESULTS_DIR/jobs/$job" ] || die "job $job exists"
# shellcheck source=/dev/null
source "$HARBOR_VENV/bin/activate"

# The integration's asyncio Kubernetes client reads the gke-gcloud-auth-plugin
# token once and does not refresh it, so every claim call after the token
# expires gets 401 and the claim stays behind. The plugin hands out gcloud's
# cached access token with whatever lifetime it has left (batch b2 started at
# 02:58 with a token that expired at 03:15). Empty both caches so gcloud mints
# a new one-hour token, check it, and keep each job shorter than that. Both
# files are caches: other gcloud users just mint a token on their next call.
sqlite3 "$HOME/.config/gcloud/access_tokens.db" 'DELETE FROM access_tokens' \
  || die "could not empty gcloud's access token cache"
cache="$(dirname "$KUBECONFIG")/gke_gcloud_auth_plugin_cache"  # next to the kubeconfig
rm -f "$cache"
k get ns "$NS" >/dev/null
left=$(CACHE="$cache" python3 -c 'import json,os,datetime as d
e=json.load(open(os.environ["CACHE"]))["token_expiry"]
print(int((d.datetime.fromisoformat(e.replace("Z","+00:00"))-d.datetime.now(d.timezone.utc)).total_seconds()//60))')
[ "$left" -ge 55 ] || die "the plugin token has only $left minutes left"
echo "plugin token valid for $left more minutes at start" | tee "$out.token"

# kubectl, not the k() wrapper: $! must be kubectl itself so the trap stops it.
# Pods and events of the namespace for the whole run: image pulls, scheduling,
# OOM kills and evictions show up here and nowhere in Harbor's output.
kubectl --context "$POC_CONTEXT" -n "$NS" get pods --watch -o json --output-watch-events > "$out.pods.jsonl" 2>/dev/null &
w1=$!
kubectl --context "$POC_CONTEXT" -n "$NS" get events --watch -o json > "$out.events.jsonl" 2>/dev/null &
w2=$!
python "$HE_DIR/monitor.py" "$out.monitor.jsonl" 15 &
w3=$!
trap 'kill $w1 $w2 $w3 2>/dev/null || true' EXIT

tol='[{"key":"sandbox.gke.io/runtime","operator":"Equal","value":"gvisor","effect":"NoSchedule"}]'
log "job $job, -n $n, $*"
set +e
harbor run -y \
  -d terminal-bench@2.0 -a oracle -n "$n" -k 1 \
  -o "$RESULTS_DIR/jobs" --job-name "$job" \
  -e k8s_agent_sandbox_harbor:AgentSandboxEnvironment \
  --ek namespace="$NS" \
  --ek kube_context="$POC_CONTEXT" \
  --ek runtime_class=gvisor \
  --ek node_selector=cloud.google.com/gke-nodepool=gvisor \
  --ek tolerations="$tol" \
  --ek network=dns-public \
  --ek warm_replicas=0 \
  --ek ready_timeout_s=900 \
  "$@" 2>&1 | tee "$out.log"
rc=${PIPESTATUS[0]}
set -e
log "harbor exited $rc; leftover claims:"
k -n "$NS" get sandboxclaims 2>&1 | tee -a "$out.log"
exit "$rc"
