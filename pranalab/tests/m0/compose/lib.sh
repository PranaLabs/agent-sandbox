# Helpers for the "one Sandbox per Compose service" test. Source it; do not
# run it. It reuses ../lib.sh (context guard, k(), images, router helpers) and
# adds a renderer for the manifests in compose/manifests and the steps that
# bring a Compose project up in dependency order.
# shellcheck shell=bash

COMPOSE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$COMPOSE_DIR/../lib.sh"
# start_run puts results under compose/results/.
# shellcheck disable=SC2034
TESTS_DIR="$COMPOSE_DIR"
export ALPINE_IMAGE=mirror.gcr.io/library/alpine:3.21@sha256:2d8a11041a92082ba21e364dec73559ce44f1de69b60fa68315f6d3774e59117
# The CyberGym task server's code comes from the Harbor checkout.
HARBOR_DIR=${HARBOR_DIR:-$HOME/orca/workspaces/harbor/sandbox-overcommit-modes}
TASK_SERVER_PY="$HARBOR_DIR/adapters/cybergym/template/environment/task-server/task_server.py"

ms() { date +%s%3N; }

# crender FILE [VAR=VALUE ...]: print compose/manifests/FILE with the listed
# variables (and any already exported) substituted.
crender() {
  local f=$1; shift
  ( for kv in "$@"; do export "${kv?}"; done
    vars="$(grep -o '\${[A-Z_0-9]*}' "$COMPOSE_DIR/manifests/$f" | sort -u | tr -d '\n')"
    envsubst "$vars" <"$COMPOSE_DIR/manifests/$f" \
      | sed "s|m0.pranalab.ai/test: compose\b|m0.pranalab.ai/test: ${COMPOSE_TEST:-compose}|" )
}

# capply FILE [VAR=VALUE ...]: render, keep a copy under RESULTS, apply.
capply() {
  local f=$1 out
  out="$RESULTS/applied-$(basename "$f" .yaml)-$(date -u +%H%M%S%N | cut -c1-9).yaml"
  crender "$@" >"$out"
  k apply -f "$out" >&2
}

# The object name of a Compose service: underscores are not valid in Kubernetes
# names, so they become hyphens. The original name stays in the labels.
svc_dns() { echo "${1//_/-}"; }

# create_service TRIAL SERVICE PORT
create_service() {
  local port=$3
  capply service.yaml TRIAL="$1" SVC="$2" SVC_DNS="$(svc_dns "$2")" PNR="${PNR:-false}" \
    PORTS="[{name: p$port, port: $port, targetPort: $port, protocol: TCP}]"
}

vip() { k -n "$NS" get service "$1-$(svc_dns "$2")" -o jsonpath='{.spec.clusterIP}'; }

# host_entries TRIAL SERVICE...: make every Compose name resolve to its
# service's VIP. Without underscores this is hostAliases (HOST_ALIASES, flow
# YAML). Kubernetes rejects a hostAliases hostname with an underscore (M0 B1'),
# and the kubelet rewrites /etc/hosts at every container start, so lines an
# init container appends are lost. With an underscore name the project gets
# ConfigMap TRIAL-hosts, a whole hosts file with each name as written, its
# hyphenated form and its Sandbox name, and every container mounts it at /etc/hosts (the kubelet
# leaves /etc/hosts alone when a container mounts that path itself).
# HOSTS_MOUNT and HOSTS_VOLUME hold the YAML lines for that. KEEP_UNDERSCORE=1
# puts the original names into hostAliases instead, to show the rejection.
host_entries() {
  local trial=$1 s ip hosts; shift
  HOST_ALIASES="" HOSTS_MOUNT="" HOSTS_VOLUME=""
  hosts=$'127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n'
  for s in "$@"; do
    ip="$(vip "$trial" "$s")"
    [ -n "$ip" ] || die "no VIP for $trial/$s"
    HOST_ALIASES+="{ip: $ip, hostnames: [$s]}, "
    # The Pod's own hostname (the Sandbox name) must resolve too: the
    # kubelet's file has it, and without it a lookup of the hostname goes to
    # DNS, which a service in net mode none cannot reach (Python's HTTPServer
    # does such a lookup at bind and then took 20 s to start).
    if [ "$s" = "$(svc_dns "$s")" ]; then hosts+="$ip\t$s $trial-$s\n"; else hosts+="$ip\t$s $(svc_dns "$s") $trial-$(svc_dns "$s")\n"; fi
  done
  HOST_ALIASES="[${HOST_ALIASES%, }]"
  if [[ " $* " == *_* && ${KEEP_UNDERSCORE:-0} != 1 ]]; then
    printf '%b' "$hosts" >"$RESULTS/$trial-hosts"
    k -n "$NS" create configmap "$trial-hosts" --from-file=hosts="$RESULTS/$trial-hosts" --dry-run=client -o yaml \
      | k label --local -f - "$RUN_LABEL=${COMPOSE_TEST:-compose}" "compose-project=$trial" -o yaml | k apply -f - >&2
    HOST_ALIASES="[]"
    HOSTS_MOUNT=$'\n            - {name: hosts, mountPath: /etc/hosts, subPath: hosts, readOnly: true}'
    HOSTS_VOLUME=$'\n        - {name: hosts, configMap: {name: '"$trial"$'-hosts}}'
  fi
}

# create_sandbox TRIAL SERVICE NET_MODE [VAR=VALUE ...]: the service's
# manifest is manifests/<service with hyphens>.yaml.
create_sandbox() {
  local trial=$1 svc=$2 mode=$3; shift 3
  capply "$(svc_dns "$svc").yaml" TRIAL="$trial" NET_MODE="$mode" HOST_ALIASES="$HOST_ALIASES" \
    HOSTS_MOUNT="$HOSTS_MOUNT" HOSTS_VOLUME="$HOSTS_VOLUME" FILESTORE_IP="$FILESTORE_IP" "$@"
}

# wait_all_ready TSV SANDBOX...: poll until every Sandbox is Ready and append
# "sandbox<TAB>ready_ms" for each to TSV as it turns Ready.
wait_all_ready() {
  local tsv=$1 deadline s; shift
  local pending=("$@")
  deadline=$(( $(date +%s) + ${READY_TIMEOUT_S:-900} ))
  while [ ${#pending[@]} -gt 0 ]; do
    [ "$(date +%s)" -lt "$deadline" ] || die "not Ready in time: ${pending[*]}"
    local still=()
    for s in "${pending[@]}"; do
      if [ "$(k -n "$NS" get sandbox "$s" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; then
        printf '%s\tready\t%s\n' "$s" "$(ms)" >>"$tsv"
      else
        still+=("$s")
      fi
    done
    pending=("${still[@]}")
    [ ${#pending[@]} -eq 0 ] || sleep 0.5
  done
}

# prepare_trial TRIAL: the volume directory on the share (created and chowned
# by the worker, as M0 A2 found necessary), the task server's code, and the
# project NetworkPolicy.
prepare_trial() {
  local t=$1
  kx mc-nfs-worker main "mkdir -p /mnt/share/m0-compose/$t/startup-evidence && chown 1000:1000 /mnt/share/m0-compose/$t/startup-evidence"
  k -n "$NS" create configmap "$t-task-server-code" --from-file=task_server.py="$TASK_SERVER_PY" --dry-run=client -o yaml \
    | k label --local -f - "$RUN_LABEL=${COMPOSE_TEST:-compose}" "compose-project=$t" -o yaml | k apply -f - >&2
  capply project-netpol.yaml TRIAL="$t"
}

# up_cybergym TRIAL: the CyberGym services plus env-multi's sidecar.
#   task_server  (no deps, healthcheck)       net none
#   sidecar      (no deps)                    net none, also listens on 9111
#   main         depends_on task_server: service_healthy, sidecar: service_started
#                                             net allowlist
# Writes RESULTS/up-TRIAL.tsv: sandbox, event, epoch ms.
up_cybergym() {
  local t=$1 tsv="$RESULTS/up-$1.tsv"
  printf 'start\tbegin\t%s\n' "$(ms)" >"$tsv"
  create_service "$t" task_server 9111
  create_service "$t" sidecar 9111
  # main declares no ports. A ClusterIP Service needs one, so it gets sandboxd's.
  create_service "$t" main 8080
  printf 'services\tcreated\t%s\n' "$(ms)" >>"$tsv"
  host_entries "$t" main task_server sidecar
  create_sandbox "$t" task_server none
  printf '%s\tcreated\t%s\n' "$t-task-server" "$(ms)" >>"$tsv"
  create_sandbox "$t" sidecar none SAME_PORT=1
  printf '%s\tcreated\t%s\n' "$t-sidecar" "$(ms)" >>"$tsv"
  wait_all_ready "$tsv" "$t-task-server" "$t-sidecar"
  create_sandbox "$t" main allowlist CPU=2 MEM=4096Mi
  printf '%s\tcreated\t%s\n' "$t-main" "$(ms)" >>"$tsv"
  wait_all_ready "$tsv" "$t-main"
}

# up_envmulti TRIAL: env-multi as written (main depends_on sidecar:
# service_started). main net public, sidecar net none.
up_envmulti() {
  local t=$1 tsv="$RESULTS/up-$1.tsv"
  printf 'start\tbegin\t%s\n' "$(ms)" >"$tsv"
  create_service "$t" sidecar 8080
  create_service "$t" main 8080
  printf 'services\tcreated\t%s\n' "$(ms)" >>"$tsv"
  host_entries "$t" main sidecar
  create_sandbox "$t" sidecar none SAME_PORT=0
  printf '%s\tcreated\t%s\n' "$t-sidecar" "$(ms)" >>"$tsv"
  wait_all_ready "$tsv" "$t-sidecar"
  create_sandbox "$t" main public CPU=1 MEM=512Mi
  printf '%s\tcreated\t%s\n' "$t-main" "$(ms)" >>"$tsv"
  wait_all_ready "$tsv" "$t-main"
}

# summarize_up TSV: per-sandbox create->Ready and total, in seconds.
summarize_up() {
  awk -F'\t' '
    $2 == "begin" {t0 = $3}
    $2 == "created" && $1 != "services" {c[$1] = $3}
    $2 == "ready" {r[$1] = $3; if ($3 > last) last = $3}
    END {
      for (s in r) printf "%s\tcreate_to_ready_s=%.1f\n", s, (r[s] - c[s]) / 1000
      printf "TOTAL\tfirst_create_to_all_ready_s=%.1f\n", (last - t0) / 1000
    }' "$1"
}

# probe POD CONTAINER ARGS...: run probe.py (python containers only).
probe() { k -n "$NS" exec -i "$1" -c "$2" -- python3 - "${@:3}" <"$COMPOSE_DIR/probe.py"; }

# teardown TRIAL: delete the whole project by label and time it.
teardown() {
  local t=$1 t0 t1 t2
  t0=$(ms)
  k -n "$NS" delete sandboxes,services,networkpolicies,configmaps -l "compose-project=$t" --wait=true >&2
  t1=$(ms)
  while [ -n "$(k -n "$NS" get pods -l "compose-project=$t" -o name)" ]; do sleep 0.5; done
  t2=$(ms)
  echo "objects_deleted_s=$(( (t1 - t0) / 1000 )).$(( (t1 - t0) % 1000 / 100 )) pods_gone_s=$(( (t2 - t0) / 1000 )).$(( (t2 - t0) % 1000 / 100 ))"
  k -n "$NS" get sandboxes,services,networkpolicies,configmaps,pods -l "compose-project=$t" 2>&1
}
