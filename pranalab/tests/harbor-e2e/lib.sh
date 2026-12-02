# Shared settings for the Harbor end-to-end runs. Source it; do not run it.
#
# he_guard refuses to run unless KUBECONFIG's current context is the PoC's, so
# neither harbor (which uses the current context unless kube_context is set)
# nor a kubectl typed by hand can reach another cluster.
# shellcheck shell=bash

POC_CONTEXT=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
NS=harbor-poc
HE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="$HE_DIR/results"
# The venv with harbor and the integration (see REPORT.md "环境与版本").
HARBOR_VENV="${HARBOR_VENV:?set HARBOR_VENV to the venv with harbor and k8s-agent-sandbox-harbor}"
export HARBOR_TELEMETRY=0

die() { echo "$(basename "$0"): $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }
k() { kubectl --context "$POC_CONTEXT" "$@"; }

he_guard() {
  [ -n "${KUBECONFIG:-}" ] || die "set KUBECONFIG to the PoC kubeconfig"
  local cur
  cur="$(kubectl config current-context 2>/dev/null || true)"
  [ "$cur" = "$POC_CONTEXT" ] || die "current kube context is '$cur', not $POC_CONTEXT"
  mkdir -p "$RESULTS_DIR"
}
