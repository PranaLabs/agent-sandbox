#!/usr/bin/env bash
# O4: memory overcommit with swap, on the gvisor-swap pool.
#
#   tests/overcommit/o4-swap.sh pressure   O2 and O3 on gvisor-swap, for a
#                                          side-by-side comparison with O3
#   tests/overcommit/o4-swap.sh density    upstream's Chrome density sweep on
#                                          gvisor and gvisor-swap
#
# pressure reruns o2-mem-overcommit.sh and o3-mem-pressure.sh with
# TEMPLATE=gvisor-swap-burstable POOL=gvisor-swap. Their kubelet resource
# metrics include node and container swap usage.
#
# density runs examples/gke-swap/run_chromesandbox_density_test.sh from an
# upstream v1.0.12 checkout (UPSTREAM_DIR, required). That script uses
# KUBECONFIG, so this wrapper hands it a kubeconfig that holds only the PoC
# context. DENSITIES defaults to "80 120 160", the range upstream reports for
# gVisor on c4-standard-8.
#
# Pass: at the same density, gvisor-swap has fewer evictions and OOM kills
# than O3 on gvisor, and the density sweep reproduces upstream's 160 sandboxes
# per node with swap against 80 without.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
source "$here/lib.sh"

require_poc_context
case "${1:-}" in
  pressure)
    export TEMPLATE=gvisor-swap-burstable POOL=gvisor-swap
    "$here/o2-mem-overcommit.sh"
    "$here/o3-mem-pressure.sh"
    ;;
  density)
    [ -n "${UPSTREAM_DIR:-}" ] || die "set UPSTREAM_DIR to a checkout of upstream tag v1.0.12"
    [ "$(git -C "$UPSTREAM_DIR" rev-parse HEAD)" = 4863a629bd6ea0c53a70c1712c46058f4b46f81b ] \
      || die "$UPSTREAM_DIR is not at v1.0.12"
    start_run o4-density
    kubeconfig="$RESULTS/kubeconfig"
    kubectl config view --minify --flatten --context "$POC_CONTEXT" >"$kubeconfig"
    chmod 600 "$kubeconfig"
    KUBECONFIG="$kubeconfig" SCENARIOS="gvisor gvisor-swap" RUNTIME_CLASS=gvisor \
      DENSITIES="${DENSITIES:-80 120 160}" \
      "$UPSTREAM_DIR/examples/gke-swap/run_chromesandbox_density_test.sh" | tee "$RESULTS/density.txt"
    rm -f "$kubeconfig"
    ;;
  *)
    sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
    ;;
esac
