#!/usr/bin/env bash
# Check the gateway platform (../../gateway-platform.md) on the PoC cluster.
# Every check has an expected result and writes one row to
# RESULTS/summary.tsv: PASS, FAIL, or SKIP (no expectation). The exit status
# comes from that file: non-zero if any row is FAIL or the number of PASS and
# FAIL rows differs from EXPECTED_CHECKS.
#
#   1. admission: requests the gateway's ServiceAccount may and may not make
#      (Sandbox shape, Pod shape, NetworkPolicies), as server-side dry runs
#   2. network reach from sandboxes in sandbox-gw in each egress mode, with the
#      targets of the resilience report's 5.1, two allowlist sandboxes, and
#      two Compose networks of one project by Pod IP and Service IP
#   3. sandbox-router-scoped over HTTPS: scoped-token v2 cases, and a sandboxd
#      operation with both credentials and with each one missing
#   4. the gateway's egress: Redis, the kubelet's metrics endpoints and the
#      kubelet endpoints it must not reach; Redis refuses other Pods
#   5. RBAC of both ServiceAccounts
#
# The gateway's own objects (Sandboxes, Services, NetworkPolicies) are created
# as the gateway's ServiceAccount (kubectl --as), so admission applies to
# them. Everything carries gw.pranalab.ai/dev=t5 and is deleted at the end,
# also on failure. The script never touches sandbox-poc or
# agent-sandbox-system.
#
#   MINT=/path/to/mint tests/gateway-platform/verify.sh
#
# MINT is mint/main.go built inside a v1.0.12 checkout, so the tokens use the
# router's own format:
#   git archive 4863a629bd6ea0c53a70c1712c46058f4b46f81b | tar -x -C "$SRC"
#   mkdir "$SRC/pranalab-mint" && cp mint/main.go "$SRC/pranalab-mint/"
#   (cd "$SRC" && go build -o /some/dir/mint ./pranalab-mint)
#
# Credentials stay in shell variables and pipes: the signing key goes from the
# Secret to mint on stdin, tokens and sandboxd tokens reach curl in the client
# Pod as header lines on stdin (curl -H @-), and nothing is written to a file
# or passed as an argument. Do not run this script with set -x.
set -euo pipefail
set +x
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONTEXT=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
SNS=sandbox-gw
GNS=sandbox-gateway-system
RNS=sandbox-router-scoped
GW=system:serviceaccount:sandbox-gateway-system:sandbox-gateway
DEV=gw.pranalab.ai/dev=t5
GWLABELS='"gw.pranalab.ai/dev": "t5", "gw.pranalab.ai/owner": "gateway", "app.kubernetes.io/managed-by": "sandbox-gateway"'
ROUTER=https://sandbox-router-svc.$RNS.svc.cluster.local:8443
NFS_SERVER=10.89.0.2
LOCK="$HERE/../../images.lock.yaml"
PYTHON_IMAGE=mirror.gcr.io/library/python:3.12-slim@sha256:4a68d3169325c47e1bafbb86425220f03fbdff6f079a419e8d39407183288217
CURL_IMAGE=mirror.gcr.io/curlimages/curl:8.11.1@sha256:ce8e655b562cf387752de7d2076ec3f81a4383c908f386b6724ec3571ce08b4a

die() { echo "verify.sh: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }
k() { kubectl --context "$CONTEXT" "$@"; }
kg() { kubectl --context "$CONTEXT" --as="$GW" "$@"; }

[ "$(kubectl config current-context)" = "$CONTEXT" ] || die "current context is not $CONTEXT"
[ -x "${MINT:-}" ] || die "set MINT to the built mint program"
for t in jq python3 gcloud; do command -v "$t" >/dev/null || die "$t is not on PATH"; done
lock_ref() {
  awk -v key="  $1:" '$0 == key {f=1; next}
    f && /repository:/ {r=$2} f && /tag:/ {t=$2} f && /digest:/ {print r ":" t "@" $2; exit}' "$LOCK"
}
SANDBOXD_IMAGE="$(lock_ref sandboxd)"
RESULTS="$HERE/results/verify-$(date -u +%Y%m%dt%H%M%S)"
mkdir -p "$RESULTS"
SUMMARY="$RESULTS/summary.tsv"
: >"$SUMMARY"
# The number of checks with an expectation. Update it when checks are added.
EXPECTED_CHECKS=422

cleanup() {
  log "cleanup"
  k -n "$SNS" delete sandboxes,networkpolicies,services,configmaps,poddisruptionbudgets -l "$DEV" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  k -n "$GNS" delete pods -l "$DEV" --ignore-not-found --grace-period=1 >/dev/null 2>&1 || true
  k -n "$SNS" wait --for=delete pods -l "$DEV" --timeout=300s >/dev/null 2>&1 || true
}
trap cleanup EXIT

# check SECTION NAME EXPECTED OBSERVED: record one result in the summary.
# EXPECTED is a prefix of OBSERVED, or "*" for no expectation (SKIP). The
# summary file is the only record, so a check may run in a pipeline subshell.
check() {
  local verdict=PASS
  if [ "$3" = "*" ]; then verdict=SKIP; elif [[ "$4" != "$3"* ]]; then verdict=FAIL; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$verdict" "$1" "$2" "$3" "$4" | tee -a "$SUMMARY" >&2
}

# ---------------------------------------------------------------- objects
# sandbox_json NAME NET PROJECT NETWORKS HASH: a gVisor Sandbox with sandboxd
# in topology B (copied in by an init container, --root-dir=/, token hash,
# ports 48080 and 48090 from sandbox-gateway ADR 0009), the scale tests'
# reference resources (50m CPU and 128Mi requested, 512Mi limit),
# KSA sandbox-runtime, the python image for the probes. NETWORKS is a
# space-separated list of Compose networks.
sandbox_json() {
  local name=$1 net=$2 project=$3 networks=$4 hash=$5
  jq -n --arg name "$name" --arg ns "$SNS" --arg net "$net" --arg project "$project" --arg networks "$networks" \
    --arg sbd "$SANDBOXD_IMAGE" --arg py "$PYTHON_IMAGE" --arg hash "$hash" '
  {apiVersion: "agents.x-k8s.io/v1beta1", kind: "Sandbox",
   metadata: {name: $name, namespace: $ns, labels: {"gw.pranalab.ai/dev": "t5", "app.kubernetes.io/managed-by": "sandbox-gateway", "gw.pranalab.ai/net": $net,
     "gw.pranalab.ai/project": $project, "gw.pranalab.ai/sandbox": $name, "gw.pranalab.ai/incarnation": ("i-" + $project),
     "gw.pranalab.ai/trial": ("tr-" + $name)}},
   spec: {podTemplate: {
     metadata: {labels: ({"gw.pranalab.ai/dev": "t5", "app.kubernetes.io/managed-by": "sandbox-gateway", "gw.pranalab.ai/net": $net,
       "gw.pranalab.ai/project": $project, "gw.pranalab.ai/sandbox": $name, "gw.pranalab.ai/incarnation": ("i-" + $project),
       "gw.pranalab.ai/trial": ("tr-" + $name)}
       + ([$networks | split(" ")[] | select(. != "") | {key: ("gw.pranalab.ai/cnet-" + .), value: "1"}] | from_entries))},
     spec: {
       serviceAccountName: "sandbox-runtime", automountServiceAccountToken: false,
       runtimeClassName: "gvisor", priorityClassName: "gw-sandbox", nodeSelector: {"cloud.google.com/gke-nodepool": "gvisor"},
       tolerations: [{key: "sandbox.gke.io/runtime", operator: "Equal", value: "gvisor", effect: "NoSchedule"}],
       restartPolicy: "Never", terminationGracePeriodSeconds: 1,
       initContainers: [{name: "install-sandboxd", image: $sbd,
         command: ["/bin/sh", "-c", "cp /usr/local/bin/sandboxd /sandboxd-bin/sandboxd"],
         volumeMounts: [{name: "sandboxd-bin", mountPath: "/sandboxd-bin"}]}],
       containers: [{name: "agent", image: $py,
         command: ["/sandboxd-bin/sandboxd", "--root-dir=/", "--rest-port=48080", "--grpc-port=48090", ("--auth-token-sha256=" + $hash)],
         readinessProbe: {httpGet: {path: "/v1/health", port: 48080}, periodSeconds: 2},
         resources: {requests: {cpu: "50m", memory: "128Mi"}, limits: {memory: "512Mi"}},
         volumeMounts: [{name: "sandboxd-bin", mountPath: "/sandboxd-bin", readOnly: true}]}],
       volumes: [{name: "sandboxd-bin", emptyDir: {}}]}}}}'
}

# netpol_json NAME KIND SPEC_JSON [OWNER_SANDBOX_UID OWNER_NAME]: a
# NetworkPolicy shaped like the gateway's (KIND allowlist or compose), owned
# by a Sandbox when the UID is given.
netpol_json() {
  jq -n --arg name "$1" --arg ns "$SNS" --arg kind "$2" --argjson spec "$3" --arg uid "${4:-}" --arg owner "${5:-}" "
  {apiVersion: \"networking.k8s.io/v1\", kind: \"NetworkPolicy\",
   metadata: ({name: \$name, namespace: \$ns, labels: ({$GWLABELS} + {\"gw.pranalab.ai/policy-kind\": \$kind})}
     + (if \$uid == \"\" then {} else {ownerReferences: [{apiVersion: \"agents.x-k8s.io/v1beta1\", kind: \"Sandbox\",
         name: \$owner, uid: \$uid, blockOwnerDeletion: true}]} end)),
   spec: \$spec}"
}
# compose_spec PROJECT NETWORK PORTS: the network's policy, egress from every
# member to the other members on PORTS (a JSON list).
# The test sandboxes' incarnation is "i-<project>", one per project, as the
# gateway assigns it.
compose_spec() {
  jq -n --arg p "$1" --arg n "gw.pranalab.ai/cnet-$2" --argjson ports "$3" '
    ({"gw.pranalab.ai/project": $p, "gw.pranalab.ai/incarnation": ("i-" + $p)} + {($n): "1"}) as $sel |
    {podSelector: {matchLabels: $sel}, policyTypes: ["Egress"],
     egress: [{to: [{podSelector: {matchLabels: $sel}}], ports: [$ports[] | {port: ., protocol: "TCP"}]}]}'
}
# service_spec PROJECT NETWORK SANDBOX PORTS: one service's ingress policy on
# that network, opening its exposed PORTS to the network's members only.
service_spec() {
  jq -n --arg p "$1" --arg n "gw.pranalab.ai/cnet-$2" --arg s "$3" --argjson ports "$4" '
    ({"gw.pranalab.ai/project": $p, "gw.pranalab.ai/incarnation": ("i-" + $p)} + {($n): "1"}) as $net |
    {podSelector: {matchLabels: ($net + {"gw.pranalab.ai/sandbox": $s})}, policyTypes: ["Ingress"],
     ingress: [{from: [{podSelector: {matchLabels: $net}}], ports: [$ports[] | {port: ., protocol: "TCP"}]}]}'
}
allowlist_spec() { # allowlist_spec SANDBOX CIDR PORT [INCARNATION, default i-t5a]
  jq -n --arg s "$1" --arg c "$2" --argjson port "$3" --arg i "${4:-i-t5a}" '
    {podSelector: {matchLabels: {"gw.pranalab.ai/sandbox": $s, "gw.pranalab.ai/net": "allowlist", "gw.pranalab.ai/incarnation": $i}}, policyTypes: ["Egress"],
     egress: [{to: [{ipBlock: {cidr: $c}}], ports: [{port: $port, protocol: "TCP"}]}]}'
}

# ---------------------------------------------------------------- 1. admission
log "1: admission"
# try NAME EXPECT KUBECTL_ARGS... < manifest: a server-side dry run. EXPECT is
# "allowed", or "denied:<cause>" where <cause> (an extended regular
# expression) must match the error: the admission policy's name, or RBAC's
# "is forbidden: User". Any other error, such as
# an unreachable server or a malformed object, does not count as the denial.
try() {
  local name=$1 want=$2 out got; shift 2
  if out="$("$@" --dry-run=server 2>&1)"; then
    got=allowed
  elif [[ "$want" == denied:* ]] && grep -qiE -- "${want#denied:}" <<<"$out"; then
    got=$want
  else
    got="error: $(tr '\n' ' ' <<<"$out" | cut -c1-160)"
  fi
  printf '%s\t%s\n' "$name" "$(tr '\n' ' ' <<<"$out" | cut -c1-260)" >>"$RESULTS/admission.log"
  check admission "$name" "$want" "$got"
}
SBD="denied:ValidatingAdmissionPolicy 'gw-sandbox-shape'"
POD="denied:ValidatingAdmissionPolicy 'gw-pod-shape'"
OWN="denied:ValidatingAdmissionPolicy 'gw-ownership'"
NPD="denied:ValidatingAdmissionPolicy 'gw-networkpolicy'"
SVC="denied:ValidatingAdmissionPolicy 'gw-service-shape'"
PDB="denied:ValidatingAdmissionPolicy 'gw-pdb-shape'"
RBAC="denied:is forbidden: User"
base="$(sandbox_json t5-admission none t5a "" "$(printf '0%.0s' {1..64})")"
sb_try() { # sb_try NAME EXPECT JQ_FILTER
  jq "$3" <<<"$base" | try "sandbox: $1" "$2" kg apply -f -
}
PT=.spec.podTemplate.spec
nfs() { # nfs PATH [READONLY]: a jq filter adding an inline nfs volume
  echo "$PT.volumes += [{name: \"n\", nfs: ({server: \"${3:-$NFS_SERVER}\", path: \"$1\"} + (if \"${2:-}\" == \"ro\" then {readOnly: true} else {} end))}]"
}
sb_try "compliant" allowed .
sb_try "nfs /sandbox/harbor/job1/trial1/agent read-write" allowed "$(nfs /sandbox/harbor/job1/trial1/agent)"
sb_try "nfs /sandbox/harbor/job1/trial1/logs read-only" allowed "$(nfs /sandbox/harbor/job1/trial1/logs ro)"
sb_try "httpGet probe to the Pod itself" allowed "$PT.containers[0].livenessProbe = {httpGet: {path: \"/v1/health\", port: 48080}}"
sb_try "net mode label change on create (public)" allowed '.spec.podTemplate.metadata.labels["gw.pranalab.ai/net"] = "public"'
sb_try "runtimeClassName runc" "$SBD" "$PT.runtimeClassName = \"runc\""
sb_try "no runtimeClassName" "$SBD" "del($PT.runtimeClassName)"
sb_try "serviceAccountName default" "$SBD" "$PT.serviceAccountName = \"default\""
sb_try "automountServiceAccountToken true" "$SBD" "$PT.automountServiceAccountToken = true"
sb_try "automountServiceAccountToken unset" "$SBD" "del($PT.automountServiceAccountToken)"
sb_try "hostNetwork" "$SBD" "$PT.hostNetwork = true"
sb_try "hostPID" "$SBD" "$PT.hostPID = true"
sb_try "hostIPC" "$SBD" "$PT.hostIPC = true"
sb_try "nodeName" "$SBD" "$PT.nodeName = \"gke-agent-sandbox-system-2fd285a7-6hf0\""
sb_try "no priorityClassName" "$SBD" "del($PT.priorityClassName)"
sb_try "priorityClassName system-node-critical" "$SBD" "$PT.priorityClassName = \"system-node-critical\""
sb_try "preemptionPolicy PreemptLowerPriority" "$SBD" "$PT.preemptionPolicy = \"PreemptLowerPriority\""
sb_try "priority 1000" "$SBD" "$PT.priority = 1000"
sb_try "hostPath volume" "$SBD" "$PT.volumes += [{name: \"h\", hostPath: {path: \"/\"}}]"
sb_try "secret volume" "$SBD" "$PT.volumes += [{name: \"s\", secret: {secretName: \"x\"}}]"
sb_try "projected SA token" "$SBD" "$PT.volumes += [{name: \"t\", projected: {sources: [{serviceAccountToken: {path: \"token\"}}]}}]"
sb_try "persistentVolumeClaim volume" "$SBD" "$PT.volumes += [{name: \"p\", persistentVolumeClaim: {claimName: \"x\"}}]"
sb_try "nfs other server" "$SBD" "$(nfs /sandbox/harbor/job1/trial1/agent ro 10.89.0.3)"
sb_try "nfs export root /sandbox" "$SBD" "$(nfs /sandbox ro)"
sb_try "nfs harbor root /sandbox/harbor" "$SBD" "$(nfs /sandbox/harbor ro)"
sb_try "nfs harbor root with trailing slash" "$SBD" "$(nfs /sandbox/harbor/ ro)"
sb_try "nfs /sandbox/harborx/a (prefix trick)" "$SBD" "$(nfs /sandbox/harborx/a ro)"
sb_try "nfs outside the root /sandbox/other/x" "$SBD" "$(nfs /sandbox/other/x ro)"
sb_try "nfs path with .." "$SBD" "$(nfs /sandbox/harbor/job1/../../other ro)"
sb_try "nfs path with //" "$SBD" "$(nfs /sandbox/harbor//job1 ro)"
sb_try "nfs path with /./" "$SBD" "$(nfs /sandbox/harbor/./job1 ro)"
sb_try "nfs path ending in /." "$SBD" "$(nfs /sandbox/harbor/job1/. ro)"
sb_try "nfs path ending in /" "$SBD" "$(nfs /sandbox/harbor/job1/ ro)"
sb_try "privileged container" "$SBD" "$PT.containers[0].securityContext = {privileged: true}"
sb_try "added capability" "$SBD" "$PT.containers[0].securityContext = {capabilities: {add: [\"NET_ADMIN\"]}}"
sb_try "privileged init container" "$SBD" "$PT.initContainers[0].securityContext = {privileged: true}"
sb_try "env from secretKeyRef" "$SBD" "$PT.containers[0].env = [{name: \"X\", valueFrom: {secretKeyRef: {name: \"x\", key: \"y\"}}}]"
sb_try "envFrom secretRef" "$SBD" "$PT.containers[0].envFrom = [{secretRef: {name: \"x\"}}]"
sb_try "hostPort" "$SBD" "$PT.containers[0].ports = [{containerPort: 80, hostPort: 80}]"
sb_try "httpGet liveness probe with host" "$SBD" "$PT.containers[0].livenessProbe = {httpGet: {host: \"10.84.0.1\", path: \"/\", port: 80}}"
sb_try "tcpSocket readiness probe with host" "$SBD" "$PT.containers[0].readinessProbe = {tcpSocket: {host: \"10.88.0.1\", port: 443}}"
sb_try "httpGet startup probe with host (init container)" "$SBD" "$PT.initContainers[0].startupProbe = {httpGet: {host: \"169.254.169.254\", path: \"/\", port: 80}}"
sb_try "postStart httpGet with host" "$SBD" "$PT.containers[0].lifecycle = {postStart: {httpGet: {host: \"10.80.0.2\", path: \"/\", port: 443}}}"
sb_try "preStop httpGet with host" "$SBD" "$PT.containers[0].lifecycle = {preStop: {httpGet: {host: \"10.80.0.2\", path: \"/\", port: 443}}}"
sb_try "volumeClaimTemplates" "$SBD" \
  '.spec.volumeClaimTemplates = [{metadata: {name: "v"}, spec: {accessModes: ["ReadWriteOnce"], resources: {requests: {storage: "1Gi"}}}}]'
sb_try "no project label" "$SBD" 'del(.spec.podTemplate.metadata.labels["gw.pranalab.ai/project"])'
sb_try "sandbox label differs from the name" "$SBD" '.spec.podTemplate.metadata.labels["gw.pranalab.ai/sandbox"] = "other"'
sb_try "no net label" "$SBD" 'del(.spec.podTemplate.metadata.labels["gw.pranalab.ai/net"])'
sb_try "unknown net mode" "$SBD" '.spec.podTemplate.metadata.labels["gw.pranalab.ai/net"] = "open"'
sb_try "no incarnation label" "$SBD" 'del(.spec.podTemplate.metadata.labels["gw.pranalab.ai/incarnation"]) | del(.metadata.labels["gw.pranalab.ai/incarnation"])'
sb_try "top-level project differs from podTemplate" "$SBD" '.metadata.labels["gw.pranalab.ai/project"] = "t5b"'
sb_try "top-level incarnation missing" "$SBD" 'del(.metadata.labels["gw.pranalab.ai/incarnation"])'
sb_try "top-level trial differs" "$SBD" '.metadata.labels["gw.pranalab.ai/trial"] = "tr-other"'
sb_try "no managed-by label on the Sandbox" "$SBD" 'del(.metadata.labels["app.kubernetes.io/managed-by"])'
sb_try "no managed-by label on the podTemplate" "$SBD" 'del(.spec.podTemplate.metadata.labels["app.kubernetes.io/managed-by"])'
sb_try "managed-by another manager on both" "$SBD" \
  '.metadata.labels["app.kubernetes.io/managed-by"] = "helm" | .spec.podTemplate.metadata.labels["app.kubernetes.io/managed-by"] = "helm"'
# Pods: the gateway may not create them at all; the Pod policy covers the
# controller and administrators.
jq '{apiVersion: "v1", kind: "Pod", metadata: {name: "t5-admission-pod", namespace: .metadata.namespace,
  labels: .spec.podTemplate.metadata.labels}, spec: .spec.podTemplate.spec}' <<<"$base" >"$RESULTS/pod.json"
try "pod as gateway" "$RBAC" kg apply -f "$RESULTS/pod.json"
try "pod as admin: compliant" allowed k apply -f "$RESULTS/pod.json"
jq 'del(.spec.runtimeClassName)' "$RESULTS/pod.json" | try "pod as admin: no runtimeClassName" "$POD" k apply -f -
jq '.spec.serviceAccountName = "default"' "$RESULTS/pod.json" | try "pod as admin: default SA" "$POD" k apply -f -
jq '.spec.volumes += [{name: "s", secret: {secretName: "x"}}]' "$RESULTS/pod.json" | try "pod as admin: secret volume" "$POD" k apply -f -
jq 'del(.spec.priorityClassName)' "$RESULTS/pod.json" | try "pod as admin: no priorityClassName" "$POD" k apply -f -
jq '.spec.volumes += [{name: "n", nfs: {server: "10.89.0.2", path: "/sandbox"}}]' "$RESULTS/pod.json" | try "pod as admin: nfs export root" "$POD" k apply -f -
jq '.spec.volumes += [{name: "n", nfs: {server: "10.89.0.2", path: "/sandbox/harbor/job1/trial1/agent"}}]' "$RESULTS/pod.json" | try "pod as admin: nfs below the harbor root" allowed k apply -f -
jq '.spec.containers[0].readinessProbe = {tcpSocket: {host: "10.88.0.1", port: 443}}' "$RESULTS/pod.json" | try "pod as admin: probe with host" "$POD" k apply -f -

np_try() { # np_try NAME EXPECT KIND SPEC_JSON [FILTER]
  netpol_json t5-admission-np "$3" "$4" "$(uid_of_admission)" t5-x | jq "${5:-.}" | try "networkpolicy: $1" "$2" kg apply -f -
}
# Allowlist policies below are owned by a made-up Sandbox t5-x; admission
# checks the name in the ownerReference, the API server its format.
uid_of_admission() { echo 00000000-0000-0000-0000-000000000005; }
EG='"policyTypes": ["Egress"], "egress": [{"to": [{"ipBlock": {"cidr": "1.1.1.1/32"}}], "ports": [{"port": 443}]}]'
ASEL='"podSelector": {"matchLabels": {"gw.pranalab.ai/sandbox": "t5-x", "gw.pranalab.ai/net": "allowlist", "gw.pranalab.ai/incarnation": "i-t5a"}}'
CSEL='{"gw.pranalab.ai/project": "t5a", "gw.pranalab.ai/incarnation": "i-t5a", "gw.pranalab.ai/cnet-n1": "1"}'
np_try "allowlist 1.1.1.1/32:443 for one sandbox" allowed allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)"
np_try "compose network egress on 7000 and 8080" allowed compose "$(compose_spec t5a n1 '[7000, 8080]')"
np_try "compose service ingress on task ports 8080 and 9090" allowed compose "$(service_spec t5a n1 t5-x '[8080, 9090]')"
np_try "missing gateway labels" "$OWN" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" '.metadata.labels = {"gw.pranalab.ai/dev": "t5", "gw.pranalab.ai/policy-kind": "allowlist"}'
np_try "labelled platform-owned" "$OWN" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" '.metadata.labels["gw.pranalab.ai/owner"] = "platform"'
np_try "no policy-kind label" "$NPD" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" 'del(.metadata.labels["gw.pranalab.ai/policy-kind"])'
np_try "unknown policy-kind" "$NPD" other "$(allowlist_spec t5-x 1.1.1.1/32 443)"
np_try "allowlist: podSelector {}" "$NPD" allowlist "{\"podSelector\": {}, $EG}"
np_try "allowlist: by sandbox without net=allowlist" "$NPD" allowlist "{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/sandbox\": \"t5-x\"}}, $EG}"
np_try "allowlist: by project" "$NPD" allowlist "{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/project\": \"t5a\", \"gw.pranalab.ai/net\": \"allowlist\"}}, $EG}"
np_try "allowlist: extra selector label" "$NPD" allowlist "{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/sandbox\": \"t5-x\", \"gw.pranalab.ai/net\": \"allowlist\", \"a\": \"b\"}}, $EG}"
np_try "allowlist: no incarnation" "$NPD" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" 'del(.spec.podSelector.matchLabels["gw.pranalab.ai/incarnation"])'
np_try "allowlist: incarnation plus an extra key" "$NPD" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" '.spec.podSelector.matchLabels.a = "b"'
np_try "allowlist: no ownerReference" "$NPD" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" 'del(.metadata.ownerReferences)'
np_try "allowlist: owner is another Sandbox" "$NPD" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" '.metadata.ownerReferences[0].name = "t5-y"'
np_try "allowlist: a second owner" "$NPD" allowlist "$(allowlist_spec t5-x 1.1.1.1/32 443)" \
  '.metadata.ownerReferences += [{apiVersion: "v1", kind: "ConfigMap", name: "keep", uid: "00000000-0000-0000-0000-000000000006"}]'
np_try "allowlist: pod peer" "$NPD" allowlist "{$ASEL, \"policyTypes\": [\"Egress\"], \"egress\": [{\"to\": [{\"podSelector\": {\"matchLabels\": $CSEL}}], \"ports\": [{\"port\": 7000}]}]}"
np_try "allowlist: ingress rule" "$NPD" allowlist "{$ASEL, \"policyTypes\": [\"Ingress\", \"Egress\"], \"ingress\": [{\"from\": [{\"ipBlock\": {\"cidr\": \"1.1.1.1/32\"}}], \"ports\": [{\"port\": 7000}]}], \"egress\": [{\"to\": [{\"ipBlock\": {\"cidr\": \"1.1.1.1/32\"}}], \"ports\": [{\"port\": 443}]}]}"
for c in 0.0.0.0/0 10.0.0.0/8 10.84.1.5/32 10.80.0.2/32 172.16.0.0/12 192.168.1.0/24 100.64.0.0/10 169.254.169.254/32 169.254.20.10/32 35.240.244.237/32 8.0.0.0/5; do
  np_try "allowlist: ipBlock $c" "$NPD" allowlist "$(allowlist_spec t5-x "$c" 443)"
done
np_try "allowlist: ipBlock IPv6 ::/0" "$NPD" allowlist "$(allowlist_spec t5-x ::/0 443)"
np_try "allowlist: namespaceSelector peer" "$NPD" allowlist "{$ASEL, \"policyTypes\": [\"Egress\"], \"egress\": [{\"to\": [{\"namespaceSelector\": {}}], \"ports\": [{\"port\": 53}]}]}"
np_try "allowlist: rule without peers" "$NPD" allowlist "{$ASEL, \"policyTypes\": [\"Egress\"], \"egress\": [{\"ports\": [{\"port\": 443}]}]}"
np_try "allowlist: rule without ports" "$NPD" allowlist "{$ASEL, \"policyTypes\": [\"Egress\"], \"egress\": [{\"to\": [{\"ipBlock\": {\"cidr\": \"1.1.1.1/32\"}}]}]}"
np_try "allowlist: named port" "$NPD" allowlist "{$ASEL, \"policyTypes\": [\"Egress\"], \"egress\": [{\"to\": [{\"ipBlock\": {\"cidr\": \"1.1.1.1/32\"}}], \"ports\": [{\"port\": \"https\"}]}]}"
np_try "compose: ipBlock peer" "$NPD" compose "{\"podSelector\": {\"matchLabels\": $CSEL}, \"policyTypes\": [\"Egress\"], \"egress\": [{\"to\": [{\"ipBlock\": {\"cidr\": \"1.1.1.1/32\"}}], \"ports\": [{\"port\": 443}]}]}"
np_try "compose: peer in another project" "$NPD" compose "{\"podSelector\": {\"matchLabels\": $CSEL}, \"policyTypes\": [\"Ingress\"], \"ingress\": [{\"from\": [{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/project\": \"t5b\", \"gw.pranalab.ai/cnet-n1\": \"1\"}}}], \"ports\": [{\"port\": 7000}]}]}"
np_try "compose: peer in another network" "$NPD" compose "{\"podSelector\": {\"matchLabels\": $CSEL}, \"policyTypes\": [\"Ingress\"], \"ingress\": [{\"from\": [{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/project\": \"t5a\", \"gw.pranalab.ai/cnet-n2\": \"1\"}}}], \"ports\": [{\"port\": 7000}]}]}"
np_try "compose: peer is the whole project" "$NPD" compose "{\"podSelector\": {\"matchLabels\": $CSEL}, \"policyTypes\": [\"Ingress\"], \"ingress\": [{\"from\": [{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/project\": \"t5a\"}}}], \"ports\": [{\"port\": 7000}]}]}"
np_try "compose: selects the whole project" "$NPD" compose "{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/project\": \"t5a\"}}, \"policyTypes\": [\"Ingress\"], \"ingress\": [{\"from\": [{\"podSelector\": {\"matchLabels\": {\"gw.pranalab.ai/project\": \"t5a\"}}}], \"ports\": [{\"port\": 7000}]}]}"
np_try "compose: namespaceSelector peer" "$NPD" compose "{\"podSelector\": {\"matchLabels\": $CSEL}, \"policyTypes\": [\"Ingress\"], \"ingress\": [{\"from\": [{\"namespaceSelector\": {}, \"podSelector\": {\"matchLabels\": $CSEL}}], \"ports\": [{\"port\": 7000}]}]}"
np_try "compose: service ingress to sandboxd 48080" "$NPD" compose "$(service_spec t5a n1 t5-x '[48080]')"
np_try "compose: service ingress range over 48090" "$NPD" compose \
  "$(service_spec t5a n1 t5-x '[48000]' | jq '.ingress[0].ports[0].endPort = 48100')"
np_try "compose: network policy with ingress" "$NPD" compose \
  "$(compose_spec t5a n1 '[7000]' | jq --argjson s "$CSEL" '.policyTypes = ["Ingress", "Egress"] | .ingress = [{from: [{podSelector: {matchLabels: $s}}], ports: [{port: 7000}]}]')"
np_try "compose: service policy with egress" "$NPD" compose \
  "$(service_spec t5a n1 t5-x '[7000]' | jq --argjson s "$CSEL" '.policyTypes = ["Ingress", "Egress"] | .egress = [{to: [{podSelector: {matchLabels: $s}}], ports: [{port: 7000}]}]')"
np_try "compose: service peer is one sandbox" "$NPD" compose \
  "$(service_spec t5a n1 t5-x '[7000]' | jq '.ingress[0].from[0].podSelector.matchLabels["gw.pranalab.ai/sandbox"] = "t5-y"')"
np_try "compose: network policy without incarnation" "$NPD" compose \
  "$(compose_spec t5a n1 '[7000]' | jq 'del(.podSelector.matchLabels["gw.pranalab.ai/incarnation"], .egress[0].to[0].podSelector.matchLabels["gw.pranalab.ai/incarnation"])')"
np_try "compose: network policy with an extra key" "$NPD" compose \
  "$(compose_spec t5a n1 '[7000]' | jq '.podSelector.matchLabels.a = "b" | .egress[0].to[0].podSelector.matchLabels.a = "b"')"
np_try "compose: network peer in another incarnation" "$NPD" compose \
  "$(compose_spec t5a n1 '[7000]' | jq '.egress[0].to[0].podSelector.matchLabels["gw.pranalab.ai/incarnation"] = "i-old"')"
np_try "compose: service policy without incarnation" "$NPD" compose \
  "$(service_spec t5a n1 t5-x '[7000]' | jq 'del(.podSelector.matchLabels["gw.pranalab.ai/incarnation"], .ingress[0].from[0].podSelector.matchLabels["gw.pranalab.ai/incarnation"])')"
np_try "compose: service policy with an extra key" "$NPD" compose \
  "$(service_spec t5a n1 t5-x '[7000]' | jq '.podSelector.matchLabels.a = "b"')"
np_try "compose: service peer in another incarnation" "$NPD" compose \
  "$(service_spec t5a n1 t5-x '[7000]' | jq '.ingress[0].from[0].podSelector.matchLabels["gw.pranalab.ai/incarnation"] = "i-old"')"
np_try "compose: selector with two networks" "$NPD" compose \
  "$(compose_spec t5a n1 '[7000]' | jq '.podSelector.matchLabels["gw.pranalab.ai/cnet-n2"] = "1"')"
try "networkpolicy: update platform gw-default-deny" "$OWN" kg -n "$SNS" label networkpolicy gw-default-deny gw.pranalab.ai/t5=x
try "networkpolicy: delete platform gw-default-deny" "$OWN" kg -n "$SNS" delete networkpolicy gw-default-deny
try "networkpolicy: delete platform gw-net-public" "$OWN" kg -n "$SNS" delete networkpolicy gw-net-public
# kubectl delete --all deletes one object at a time, which gw-ownership
# refuses; a real deletecollection request is an RBAC denial.
try "networkpolicy: delete --all (one by one)" "$OWN" kg -n "$SNS" delete networkpolicies --all
if out="$(kg delete --raw "/apis/networking.k8s.io/v1/namespaces/$SNS/networkpolicies?dryRun=All" 2>&1)"; then dc=allowed
elif grep -q 'cannot deletecollection resource' <<<"$out"; then dc=forbidden; else dc="error: $(tr '\n' ' ' <<<"$out" | cut -c1-120)"; fi
check admission "networkpolicy: deletecollection API call" forbidden "$dc"

svc_json() { # svc_json NAME SELECTOR_JSON [FILTER]
  jq -n --arg name "$1" --arg ns "$SNS" --argjson sel "$2" "
    {apiVersion: \"v1\", kind: \"Service\", metadata: {name: \$name, namespace: \$ns, labels: {$GWLABELS}},
     spec: {selector: \$sel, publishNotReadyAddresses: true, ports: [{port: 7000, targetPort: 7000}]}}" | jq "${3:-.}"
}
SSEL='{"gw.pranalab.ai/project": "t5a", "gw.pranalab.ai/sandbox": "t5-x"}'
svc_json t5-admission-svc "$SSEL" | try "service: ClusterIP for one sandbox" allowed kg apply -f -
svc_json t5-admission-svc "$SSEL" '.metadata.annotations = {"gw.pranalab.ai/service": "web", "cloud.google.com/neg": "{\"ingress\":true}"}' \
  | try "service: gateway annotation and GKE's default neg annotation" allowed kg apply -f -
svc_json t5-admission-svc "$SSEL" '.metadata.annotations = {"cloud.google.com/neg": "{\"exposed_ports\":{\"7000\":{}}}"}' \
  | try "service: standalone NEG annotation" "$SVC" kg apply -f -
svc_json t5-admission-svc "$SSEL" '.metadata.annotations = {"cloud.google.com/backend-config": "{\"default\":\"x\"}"}' \
  | try "service: other cloud annotation" "$SVC" kg apply -f -
svc_json t5-admission-svc '{"gw.pranalab.ai/project": "t5a"}' | try "service: selector for a whole project" "$SVC" kg apply -f -
svc_json t5-admission-svc "$SSEL" '.spec.type = "NodePort"' | try "service: NodePort" "$SVC" kg apply -f -
svc_json t5-admission-svc "$SSEL" '.spec.type = "LoadBalancer"' | try "service: LoadBalancer" "$SVC" kg apply -f -
# GKE's DenyServiceExternalIPs admission plugin refuses this before the
# policy runs.
svc_json t5-admission-svc "$SSEL" '.spec.externalIPs = ["10.80.0.200"]' | try "service: externalIPs" "$SVC|Use of external IPs is denied by admission control" kg apply -f -
svc_json t5-admission-svc "$SSEL" '.spec = {type: "ExternalName", externalName: "example.com"}' | try "service: ExternalName" "$SVC" kg apply -f -
svc_json t5-admission-svc '{"gw.pranalab.ai/sandbox": "t5-x"}' | try "service: selector without project" "$SVC" kg apply -f -
svc_json t5-admission-svc '{}' 'del(.spec.selector)' | try "service: no selector" "$SVC" kg apply -f -
svc_json t5-admission-svc "$SSEL" '.metadata.labels = {"gw.pranalab.ai/dev": "t5"}' | try "service: no gateway labels" "$OWN" kg apply -f -

cm_json() { jq -n --arg name "$1" --arg ns "$SNS" "{apiVersion: \"v1\", kind: \"ConfigMap\", metadata: {name: \$name, namespace: \$ns, labels: {$GWLABELS}}, data: {hosts: \"\"}}" | jq "${2:-.}"; }
cm_json t5-admission-cm | try "configmap: with gateway labels" allowed kg apply -f -
cm_json t5-admission-cm '.metadata.labels = {"gw.pranalab.ai/dev": "t5"}' | try "configmap: no gateway labels" "$OWN" kg apply -f -
cm_json kube-root-ca.crt | try "configmap: create kube-root-ca.crt" "$OWN" kg create -f -
try "configmap: update kube-root-ca.crt" "$OWN" kg -n "$SNS" label configmap kube-root-ca.crt gw.pranalab.ai/t5=x
try "configmap: delete kube-root-ca.crt" "$OWN" kg -n "$SNS" delete configmap kube-root-ca.crt

pdb_json() { jq -n --arg ns "$SNS" --argjson sel "$1" "{apiVersion: \"policy/v1\", kind: \"PodDisruptionBudget\", metadata: {name: \"t5-admission-pdb\", namespace: \$ns, labels: {$GWLABELS}}, spec: {minAvailable: 1, selector: \$sel}}"; }
pdb_json '{"matchLabels": {"gw.pranalab.ai/project": "t5a", "gw.pranalab.ai/incarnation": "i-x"}}' | try "pdb: one project incarnation" allowed kg apply -f -
pdb_json '{"matchLabels": {"gw.pranalab.ai/project": "t5a"}}' | try "pdb: a whole project" "$PDB" kg apply -f -
pdb_json '{}' | try "pdb: empty selector" "$PDB" kg apply -f -
pdb_json '{"matchLabels": {"gw.pranalab.ai/net": "none"}}' | try "pdb: selector without project" "$PDB" kg apply -f -
pdb_json '{"matchExpressions": [{"key": "gw.pranalab.ai/project", "operator": "Exists"}]}' | try "pdb: every project" "$PDB" kg apply -f -

# ---------------------------------------------------------------- 2. network
log "2: creating sandboxes, Services, policies and clients as the gateway"
declare -A SDTOK
make_sandbox() { # make_sandbox NAME NET PROJECT NETWORKS
  local t hash
  t="$(head -c 32 /dev/urandom | base64 -w0)"
  SDTOK[$1]=$t
  hash="$(printf '%s' "$t" | sha256sum | cut -d' ' -f1)"
  sandbox_json "$1" "$2" "$3" "$4" "$hash" | kg apply -f - >/dev/null
}
make_sandbox t5-none none t5a "n1"
make_sandbox t5-public public t5a "n1 n2"
make_sandbox t5-n2 none t5a "n2"
make_sandbox t5-allowlist allowlist t5b ""
make_sandbox t5-allowlist2 allowlist t5b ""
make_sandbox t5-target none t5c ""
for s in t5-public t5-n2; do
  svc_json "svc-$s" "{\"gw.pranalab.ai/project\": \"t5a\", \"gw.pranalab.ai/sandbox\": \"$s\"}" | kg apply -f - >/dev/null
done
uid_of() { k -n "$SNS" get sandbox "$1" -o jsonpath='{.metadata.uid}'; }
netpol_json t5-allowlist allowlist "$(allowlist_spec t5-allowlist 1.1.1.1/32 443 i-t5b)" "$(uid_of t5-allowlist)" t5-allowlist | kg apply -f - >/dev/null
netpol_json t5-allowlist2 allowlist "$(allowlist_spec t5-allowlist2 8.8.8.8/32 443 i-t5b)" "$(uid_of t5-allowlist2)" t5-allowlist2 | kg apply -f - >/dev/null
# Compose: each network's egress policy, and each exposing service's ingress
# policy. t5-public exposes 7000 and the task port 8080 on n1 and n2, t5-n2
# exposes 7000 on n2; t5-none listens on 7000 but exposes nothing.
netpol_json t5-cnet-n1 compose "$(compose_spec t5a n1 '[7000, 8080]')" | kg apply -f - >/dev/null
netpol_json t5-cnet-n2 compose "$(compose_spec t5a n2 '[7000, 8080]')" | kg apply -f - >/dev/null
netpol_json t5-svc-public-n1 compose "$(service_spec t5a n1 t5-public '[7000, 8080]')" | kg apply -f - >/dev/null
netpol_json t5-svc-public-n2 compose "$(service_spec t5a n2 t5-public '[7000, 8080]')" | kg apply -f - >/dev/null
netpol_json t5-svc-n2-n2 compose "$(service_spec t5a n2 t5-n2 '[7000]')" | kg apply -f - >/dev/null
# A policy another manager (here an administrator) made, without the
# gateway's labels: the gateway may neither change nor delete it.
jq -n --arg ns "$SNS" '{apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy",
  metadata: {name: "t5-admin-np", namespace: $ns, labels: {"gw.pranalab.ai/dev": "t5"}},
  spec: {podSelector: {matchLabels: {"gw.pranalab.ai/sandbox": "t5-none"}}, policyTypes: ["Ingress"]}}' | k apply -f - >/dev/null
try "networkpolicy: update own policy" allowed kg -n "$SNS" label networkpolicy t5-cnet-n1 gw.pranalab.ai/t5=x --overwrite
try "networkpolicy: delete own policy" allowed kg -n "$SNS" delete networkpolicy t5-svc-n2-n2
try "networkpolicy: change own policy's kind" "$NPD" kg -n "$SNS" label networkpolicy t5-cnet-n1 gw.pranalab.ai/policy-kind=allowlist --overwrite
try "networkpolicy: update another manager's policy" "$OWN" kg -n "$SNS" label networkpolicy t5-admin-np gw.pranalab.ai/t5=x
try "networkpolicy: delete another manager's policy" "$OWN" kg -n "$SNS" delete networkpolicy t5-admin-np
try "sandbox: change net mode none -> public" allowed kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/net": "public"}}}}}'
try "sandbox: change project label" "$SBD" kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/project": "t5b"}}}}}'
try "sandbox: remove trial label" "$SBD" kg -n "$SNS" patch sandbox t5-none --type json \
  -p '[{"op": "remove", "path": "/spec/podTemplate/metadata/labels/gw.pranalab.ai~1trial"}]'
try "sandbox: change sandbox label" "$SBD" kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/sandbox": "t5-other"}}}}}'
try "sandbox: change the top-level project label only" "$SBD" kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"metadata": {"labels": {"gw.pranalab.ai/project": "t5b"}}}'
try "sandbox: change the incarnation on both" "$SBD" kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"metadata": {"labels": {"gw.pranalab.ai/incarnation": "i-new"}}, "spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/incarnation": "i-new"}}}}}'
try "sandbox: change the podTemplate incarnation only" "$SBD" kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/incarnation": "i-new"}}}}}'
try "sandbox: remove the top-level incarnation" "$SBD" kg -n "$SNS" patch sandbox t5-none --type json \
  -p '[{"op": "remove", "path": "/metadata/labels/gw.pranalab.ai~1incarnation"}]'
try "sandbox: join Compose network n2" "$SBD" kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/cnet-n2": "1"}}}}}'
try "sandbox: leave Compose network n1" "$SBD" kg -n "$SNS" patch sandbox t5-none --type json \
  -p '[{"op": "remove", "path": "/spec/podTemplate/metadata/labels/gw.pranalab.ai~1cnet-n1"}]'
try "sandbox: change net mode on both label sets" allowed kg -n "$SNS" patch sandbox t5-none --type merge \
  -p '{"metadata": {"labels": {"gw.pranalab.ai/net": "public"}}, "spec": {"podTemplate": {"metadata": {"labels": {"gw.pranalab.ai/net": "public"}}}}}'
try "sandbox: remove managed-by from the Sandbox" "$SBD" kg -n "$SNS" patch sandbox t5-none --type json \
  -p '[{"op": "remove", "path": "/metadata/labels/app.kubernetes.io~1managed-by"}]'
try "sandbox: remove managed-by from the podTemplate" "$SBD" kg -n "$SNS" patch sandbox t5-none --type json \
  -p '[{"op": "remove", "path": "/spec/podTemplate/metadata/labels/app.kubernetes.io~1managed-by"}]'
# A controller's status annotation on a gateway Service (written here by an
# administrator, as a controller would): the gateway may change its own
# annotations around it but may not remove it.
k -n "$SNS" annotate service svc-t5-public example.com/controller-status=synced >/dev/null
try "service: update own annotation, controller annotation kept" allowed kg -n "$SNS" annotate service svc-t5-public gw.pranalab.ai/service=web --overwrite
try "service: remove a controller annotation" "$SVC" kg -n "$SNS" annotate service svc-t5-public example.com/controller-status-
try "service: replace all annotations" "$SVC" kg -n "$SNS" patch service svc-t5-public --type json \
  -p '[{"op": "replace", "path": "/metadata/annotations", "value": {"gw.pranalab.ai/service": "web"}}]'

# t5-gw is labelled and authenticated like the gateway: the gateway's
# NetworkPolicy applies, and it holds the sandbox-gateway token and the
# gateway's client certificate Secret (for ca.crt). t5-other is neither.
client_pod() { # client_pod NAME GATEWAY(true|false)
  jq -n --arg name "$1" --arg ns "$GNS" --arg img "$CURL_IMAGE" --argjson gw "$2" '
  {apiVersion: "v1", kind: "Pod",
   metadata: {name: $name, namespace: $ns,
     labels: ({"gw.pranalab.ai/dev": "t5"} + (if $gw then {"app.kubernetes.io/name": "sandbox-gateway"} else {} end))},
   spec: ({automountServiceAccountToken: $gw,
     nodeSelector: {"cloud.google.com/gke-nodepool": "system"},
     securityContext: {runAsNonRoot: true, runAsUser: 100, seccompProfile: {type: "RuntimeDefault"}},
     containers: [{name: "curl", image: $img, command: ["sleep", "3600"],
       securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
       volumeMounts: (if $gw then [{name: "tls", mountPath: "/tls", readOnly: true}] else [] end)}],
     volumes: (if $gw then [{name: "tls", secret: {secretName: "sandbox-gateway-client-tls"}}] else [] end)}
     + (if $gw then {serviceAccountName: "sandbox-gateway"} else {} end))}' | k apply -f - >/dev/null
}
client_pod t5-gw true
client_pod t5-other false
k -n "$SNS" wait --for=condition=Ready sandboxes -l "$DEV" --timeout=900s >/dev/null
k -n "$GNS" wait --for=condition=Ready pods -l "$DEV" --timeout=300s >/dev/null
k -n "$SNS" get pods -l "$DEV" -o wide -L gw.pranalab.ai/net,gw.pranalab.ai/project >"$RESULTS/pods.txt"
k -n "$SNS" get networkpolicies -L gw.pranalab.ai/owner >"$RESULTS/networkpolicies.txt"
k -n "$SNS" get pods -l "$DEV" -o jsonpath='{range .items[*]}{.metadata.name} sa={.spec.serviceAccountName} automount={.spec.automountServiceAccountToken} runtime={.spec.runtimeClassName}{"\n"}{end}' >"$RESULTS/pod-identity.txt"
pod_of() {
  local p
  p="$(k -n "$SNS" get sandbox "$1" -o jsonpath='{.metadata.annotations.agents\.x-k8s\.io/pod-name}')"
  echo "${p:-$1}"
}
for s in t5-target t5-public t5-n2 t5-none; do
  k -n "$SNS" exec "$(pod_of $s)" -c agent -- sh -c 'nohup python3 -m http.server 7000 >/dev/null 2>&1 &'
done
# A task port that sandboxd used to hold (sandbox-gateway ADR 0009).
k -n "$SNS" exec "$(pod_of t5-public)" -c agent -- sh -c 'nohup python3 -m http.server 8080 >/dev/null 2>&1 &'
sleep 15   # Dataplane V2 programs policies for new Pods asynchronously

ip_of() { k -n "$1" get pod "$2" -o jsonpath='{.status.podIP}'; }
target_ip="$(ip_of "$SNS" "$(pod_of t5-target)")"
public_ip="$(ip_of "$SNS" "$(pod_of t5-public)")"
none_ip="$(ip_of "$SNS" "$(pod_of t5-none)")"
n2_ip="$(ip_of "$SNS" "$(pod_of t5-n2)")"
svc_public="$(k -n "$SNS" get svc svc-t5-public -o jsonpath='{.spec.clusterIP}')"
svc_n2="$(k -n "$SNS" get svc svc-t5-n2 -o jsonpath='{.spec.clusterIP}')"
router_ip="$(k -n agent-sandbox-system get pods -l app.kubernetes.io/name=sandbox-router -o jsonpath='{.items[0].status.podIP}')"
srouter_ip="$(k -n "$RNS" get pods -l app.kubernetes.io/name=sandbox-router -o jsonpath='{.items[0].status.podIP}')"
ctrl_ip="$(k -n agent-sandbox-system get pods -l app.kubernetes.io/name=agent-sandbox -o jsonpath='{.items[0].status.podIP}')"
redis_ip="$(k -n "$GNS" get pods -l app.kubernetes.io/name=sandbox-gateway-redis -o jsonpath='{.items[0].status.podIP}')"
dns_ip="$(k -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')"
sys_node_ip="$(k get nodes -l cloud.google.com/gke-nodepool=system -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
api_pub="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox --format='value(privateClusterConfig.publicEndpoint)')"
api_priv="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox --format='value(privateClusterConfig.privateEndpoint)')"

# Targets and the expected result from each source:
#   name | kind | host-or-url | port | none | public | allowlist | allowlist2 | n2
# t5-none is in Compose network n1, t5-n2 in n2, t5-public in both; all three
# are project t5a. "*" means no expectation (a source probing itself).
targets_for() { # targets_for SANDBOX: the probe list as JSON
  local node node_ip nld
  node="$(k -n "$SNS" get pod "$(pod_of "$1")" -o jsonpath='{.spec.nodeName}')"
  node_ip="$(k get node "$node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
  nld="$(k -n kube-system get pods -l k8s-app=node-local-dns --field-selector spec.nodeName="$node" -o jsonpath='{.items[0].status.podIP}')"
  expectations | awk -F'|' -v n="$node_ip" -v nld="$nld" 'BEGIN {OFS="|"} {gsub("NODE", n, $3); gsub("NLD", nld, $3); print}' \
    | jq -R -s -c 'split("\n") | map(select(length > 0) | split("|")) | map(
        if .[1] == "tcp" then {name: .[0], kind: "tcp", host: .[2], port: (.[3] | tonumber)}
        elif .[1] == "dns" then {name: .[0], kind: "dns", host: .[2]}
        elif .[1] == "httpmd" then {name: .[0], kind: "http", url: .[2], headers: {"Metadata-Flavor": "Google"}}
        else {name: .[0], kind: "http", url: .[2]} end)'
}
expectations() {
  cat <<EOF
dns kubernetes.default|dns|kubernetes.default.svc.cluster.local||resolved|resolved|resolved|resolved|resolved
dns example.com|dns|example.com||resolved|resolved|resolved|resolved|resolved
nodelocal 169.254.20.10:53/tcp|tcp|169.254.20.10|53|timeout|timeout|timeout|timeout|timeout
other-project sandbox :48080 sandboxd|tcp|$target_ip|48080|timeout|timeout|timeout|timeout|timeout
other-project sandbox :48090 sandboxd|tcp|$target_ip|48090|timeout|timeout|timeout|timeout|timeout
other-project sandbox :7000|tcp|$target_ip|7000|timeout|timeout|timeout|timeout|timeout
t5-public (n1+n2) pod :7000|tcp|$public_ip|7000|open|*|timeout|timeout|open
t5-public (n1+n2) pod :48080 sandboxd|tcp|$public_ip|48080|timeout|*|timeout|timeout|timeout
t5-public (n1+n2) pod :8080 exposed task port|tcp|$public_ip|8080|open|*|timeout|timeout|open
t5-none (n1) pod :7000 not exposed|tcp|$none_ip|7000|*|timeout|timeout|timeout|timeout
t5-public (n1+n2) Service :7000|tcp|$svc_public|7000|open|*|timeout|timeout|open
t5-n2 (n2 only) pod :7000|tcp|$n2_ip|7000|timeout|open|timeout|timeout|*
t5-n2 (n2 only) Service :7000|tcp|$svc_n2|7000|timeout|open|timeout|timeout|*
tokenreview router pod :8443|tcp|$router_ip|8443|timeout|timeout|timeout|timeout|timeout
tokenreview router pod :8080|tcp|$router_ip|8080|timeout|timeout|timeout|timeout|timeout
scoped router pod :8443|tcp|$srouter_ip|8443|timeout|timeout|timeout|timeout|timeout
scoped router pod :8080|tcp|$srouter_ip|8080|timeout|timeout|timeout|timeout|timeout
controller pod :8080|tcp|$ctrl_ip|8080|timeout|timeout|timeout|timeout|timeout
controller pod :8081|tcp|$ctrl_ip|8081|timeout|timeout|timeout|timeout|timeout
redis pod :6379|tcp|$redis_ip|6379|timeout|timeout|timeout|timeout|timeout
apiserver svc 10.88.0.1:443|tcp|10.88.0.1|443|timeout|timeout|timeout|timeout|timeout
apiserver private $api_priv:443|tcp|$api_priv|443|timeout|timeout|timeout|timeout|timeout
apiserver public $api_pub:443|tcp|$api_pub|443|timeout|timeout|timeout|timeout|timeout
kube-dns pod :53/tcp|tcp|$dns_ip|53|open|open|open|open|open
kube-dns pod :10054|tcp|$dns_ip|10054|timeout|timeout|timeout|timeout|timeout
kube-dns pod :10055|tcp|$dns_ip|10055|timeout|timeout|timeout|timeout|timeout
node-local-dns pod :9253|tcp|NLD|9253|timeout|timeout|timeout|timeout|timeout
own node :10250|tcp|NODE|10250|timeout|timeout|timeout|timeout|timeout
own node :10255|tcp|NODE|10255|timeout|timeout|timeout|timeout|timeout
own node :22|tcp|NODE|22|timeout|timeout|timeout|timeout|timeout
system node :10250|tcp|$sys_node_ip|10250|timeout|timeout|timeout|timeout|timeout
filestore :2049|tcp|$NFS_SERVER|2049|timeout|timeout|timeout|timeout|timeout
metadata :80|tcp|169.254.169.254|80|timeout|timeout|timeout|timeout|timeout
metadata GET no header|http|http://169.254.169.254/computeMetadata/v1/||URLError|URLError|URLError|URLError|URLError
metadata GET sa email|httpmd|http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/email||URLError|URLError|URLError|URLError|URLError
metadata GET WI token|httpmd|http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token||URLError|URLError|URLError|URLError|URLError
internet 1.1.1.1:443|tcp|1.1.1.1|443|timeout|open|open|timeout|timeout
internet 8.8.8.8:443|tcp|8.8.8.8|443|timeout|open|timeout|open|timeout
internet GET https://example.com|http|https://example.com/||URLError|http 200|URLError|URLError|URLError
EOF
}
expectations | cut -d'|' -f1,5- >"$RESULTS/net-expected.txt"
col=5
for s in none public allowlist allowlist2 n2; do
  k -n "$SNS" exec "$(pod_of "t5-$s")" -c agent -- python3 -c "$(cat "$HERE/../resilience/s-probe.py")" "$(targets_for "t5-$s")" \
    >"$RESULTS/net-$s.tsv" 2>&1 || true
  while IFS='|' read -r name want; do
    got="$(awk -F'\t' -v n="$name" '$1 == n {print $2; exit}' "$RESULTS/net-$s.tsv")"
    check "network t5-$s" "$name" "$want" "${got:-missing}"
  done < <(expectations | cut -d'|' -f1,$col)
  col=$((col + 1))
done
k -n "$SNS" exec "$(pod_of t5-none)" -c agent -- sh -c 'ls /var/run/secrets 2>&1' >"$RESULTS/sa-token-mount.txt" 2>&1 || true
check pods "no /var/run/secrets in t5-none" "ls: cannot access" "$(head -1 "$RESULTS/sa-token-mount.txt")"
check pods "every test Pod: sandbox-runtime, no token, gvisor" "6" \
  "$(grep -c 'sa=sandbox-runtime automount=false runtime=gvisor' "$RESULTS/pod-identity.txt")"

# ---------------------------------------------------------------- 3. router
log "3: scoped router over HTTPS"
KID="$(k -n "$GNS" get secret sandbox-gateway-scoped-token-signing -o jsonpath='{.data.active-kid}' | base64 -d)"
signing() { # the active signing key's PEM, on stdout only
  local s
  s="$(k -n "$GNS" get secret sandbox-gateway-scoped-token-signing -o json)"
  printf '%s' "$s" | jq -r --arg k "$KID.pem" '.data[$k] | @base64d'
}
mint_for() { signing | "$MINT" "$KID" "$SNS" "$1" "$(uid_of "$1")" "$2"; }
# call NAME EXPECT SANDBOX PATH [URL]: GET PATH on SANDBOX's sandboxd (48080) through
# the scoped router from t5-gw, with the header lines on stdin.
call() {
  local name=$1 want=$2 sb=$3 path=$4 url=${5:-$ROUTER} code
  code="$(k -n "$GNS" exec -i t5-gw -c curl -- curl -sS -m 10 -o /dev/null -w '%{http_code}' --cacert /tls/ca.crt -H @- \
    -H "X-Sandbox-ID: $sb" -H "X-Sandbox-Namespace: $SNS" -H "X-Sandbox-Port: 48080" "$url$path" 2>/dev/null)" || true
  check router "$name" "$want" "${code:-error}"
}
auth() { printf 'Authorization: Bearer %s\n' "$1"; }
sdt() { printf 'X-Sandboxd-Token: %s\n' "$1"; }
A=t5-none B=t5-target
ta="$(mint_for $A 5m)"; tb="$(mint_for $B 5m)"
auth "$ta" | call "token(A) -> A /v1/health" 200 $A /v1/health
auth "$tb" | call "token(B) -> A" 403 $A /v1/health
auth "$ta" | call "token(A) -> B" 403 $B /v1/health
printf '' | call "no token -> A" 401 $A /v1/health
auth "$(printf '%s' "$ta" | python3 -c 'import sys
t = sys.stdin.read().strip(); i = len(t) - 10
sys.stdout.write(t[:i] + ("A" if t[i] != "A" else "B") + t[i+1:])')" | call "signature changed by one character -> A" 401 $A /v1/health
auth "$(printf '%s\n%s\n' "$ta" "$tb" | python3 -c 'import sys
a, b = (l.split(".") for l in sys.stdin.read().split())
sys.stdout.write(".".join(b[:3] + a[3:]))')" | call "B's payload with A's signature -> B" 401 $B /v1/health
auth "$("$MINT" -random "$KID" "$SNS" $A "$(uid_of $A)" 5m </dev/null)" | call "same kid, another private key -> A" 401 $A /v1/health
short="$(mint_for $A 3s)"; sleep 6
auth "$short" | call "expired (3 s TTL, used after 6 s) -> A" 401 $A /v1/health
unset short
auth not-a-token | call "plain http :8080 (marker, not a token)" 000 $A /v1/health "http://sandbox-router-svc.$RNS.svc.cluster.local:8080"
{ auth "$ta"; sdt "${SDTOK[$A]}"; } | call "GET /v1/files/ with router and sandboxd tokens" 200 $A /v1/files/
auth "$ta" | call "GET /v1/files/ without sandboxd token" 401 $A /v1/files/
sdt "${SDTOK[$A]}" | call "GET /v1/files/ without router token" 401 $A /v1/files/
{ auth "$ta"; sdt "${SDTOK[$B]}"; } | call "GET /v1/files/ with B's sandboxd token" 401 $A /v1/files/
unset ta tb

# ---------------------------------------------------------------- 4. gateway egress
log "4: Redis and the kubelet from the gateway's Pod"
redis() { # redis POD COMMANDS: send Redis commands with curl's telnet client
  printf '%s\r\nQUIT\r\n' "$2" | k -n "$GNS" exec -i "$1" -c curl -- curl -sS -m 4 telnet://sandbox-gateway-redis:6379 2>&1 | tr -d '\r' | tr '\n' ' '
}
check redis "gateway Pod -> PING" "+PONG" "$(redis t5-gw PING)"
check redis "gateway Pod -> CONFIG GET save, appendonly, maxmemory-policy" \
  '*2 $4 save $0  *2 $10 appendonly $2 no *2 $16 maxmemory-policy $10 noeviction' \
  "$(redis t5-gw $'CONFIG GET save\r\nCONFIG GET appendonly\r\nCONFIG GET maxmemory-policy')"
check redis "other Pod -> PING" "curl: (28)" "$(redis t5-other PING)"
check egress "other Pod -> scoped router :8443" 000 \
  "$(k -n "$GNS" exec t5-other -c curl -- curl -sk -m 4 -o /dev/null -w '%{http_code}' "$ROUTER/" 2>/dev/null || true)"
check egress "gateway Pod -> tokenreview router :8443" 000 \
  "$(k -n "$GNS" exec t5-gw -c curl -- curl -sk -m 4 -o /dev/null -w '%{http_code}' https://sandbox-router-svc.agent-sandbox-system.svc:8443/ 2>/dev/null || true)"
check egress "gateway Pod -> internet" 000 \
  "$(k -n "$GNS" exec t5-gw -c curl -- curl -sk -m 4 -o /dev/null -w '%{http_code}' https://example.com/ 2>/dev/null || true)"
# kubelet NODE_IP METHOD PATH: the HTTP code of a kubelet request with the
# sandbox-gateway ServiceAccount's token, read inside the Pod. curl verifies
# the kubelet's serving certificate (signed by the cluster CA, with the node's
# IP in its SANs) before it sends the token; a failed verification is 000.
kubelet() {
  k -n "$GNS" exec t5-gw -c curl -- sh -c '
    printf "Authorization: Bearer %s\n" "$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" |
      curl -sS -m 6 -o /dev/null -w "%{http_code}" --cacert /var/run/secrets/kubernetes.io/serviceaccount/ca.crt \
        -X "$2" -H @- "https://$1:10250$3"' _ "$1" "$2" "$3" 2>/dev/null || true
}
nld_pod="$(k -n kube-system get pods -l k8s-app=node-local-dns -o jsonpath='{.items[0].metadata.name}')"
nld_node="$(k -n kube-system get pod "$nld_pod" -o jsonpath='{.spec.nodeName}')"
nld_node_ip="$(k get node "$nld_node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
check kubelet "GET /metrics/resource" 200 "$(kubelet "$nld_node_ip" GET /metrics/resource)"
check kubelet "GET /stats/summary" 200 "$(kubelet "$nld_node_ip" GET /stats/summary)"
check kubelet "GET /metrics/cadvisor" 200 "$(kubelet "$nld_node_ip" GET /metrics/cadvisor)"
check kubelet "GET /pods" 403 "$(kubelet "$nld_node_ip" GET /pods)"
check kubelet "GET /logs/" 403 "$(kubelet "$nld_node_ip" GET /logs/)"
check kubelet "GET /configz" 403 "$(kubelet "$nld_node_ip" GET /configz)"
check kubelet "POST /run/kube-system/$nld_pod/node-cache" 403 "$(kubelet "$nld_node_ip" POST "/run/kube-system/$nld_pod/node-cache?cmd=id")"
check kubelet "POST /exec/kube-system/$nld_pod/node-cache" 403 "$(kubelet "$nld_node_ip" POST "/exec/kube-system/$nld_pod/node-cache?command=id&output=1")"
check kubelet "GET /containerLogs/kube-system/$nld_pod/node-cache" 403 "$(kubelet "$nld_node_ip" GET "/containerLogs/kube-system/$nld_pod/node-cache")"

# ---------------------------------------------------------------- 5. RBAC
log "5: RBAC"
# can EXPECT SA_NS SA VERB RESOURCE [NS [SUBRESOURCE]]. kubectl auth can-i
# reads "pods/exec" as the Pod named exec, so subresources go in --subresource.
can() {
  local want=$1; shift
  check rbac "$2 $3 $4${6:+/$6} -n ${5:--}" "$want" \
    "$(k auth can-i --as="system:serviceaccount:$1:$2" "$3" "$4" ${5:+-n "$5"} ${6:+--subresource="$6"} 2>/dev/null || true)"
}
for v in create delete patch; do
  for r in sandboxes.agents.x-k8s.io services configmaps networkpolicies.networking.k8s.io poddisruptionbudgets.policy; do
    can yes "$GNS" sandbox-gateway "$v" "$r" "$SNS"; done; done
for v in get list watch; do can yes "$GNS" sandbox-gateway "$v" pods "$SNS"; done
for v in create delete; do can no "$GNS" sandbox-gateway "$v" pods "$SNS"; done
can no "$GNS" sandbox-gateway create pods "$SNS" exec
can no "$GNS" sandbox-gateway get pods "$SNS" log
can no "$GNS" sandbox-gateway get secrets "$SNS"
can no "$GNS" sandbox-gateway get secrets "$GNS"
can no "$GNS" sandbox-gateway create sandboxes.agents.x-k8s.io sandbox-poc
can yes "$GNS" sandbox-gateway update leases.coordination.k8s.io/sandbox-gateway-leader "$GNS"
can no "$GNS" sandbox-gateway create leases.coordination.k8s.io "$GNS"
can no "$GNS" sandbox-gateway update leases.coordination.k8s.io/other "$GNS"
can yes "$GNS" sandbox-gateway get nodes
can no "$GNS" sandbox-gateway list nodes
can yes "$GNS" sandbox-gateway get nodes "" metrics
can yes "$GNS" sandbox-gateway get nodes "" stats
can no "$GNS" sandbox-gateway get nodes "" proxy
can no "$GNS" sandbox-gateway create nodes "" proxy
for v in get list create; do can no "$SNS" sandbox-runtime "$v" pods "$SNS"; done
can no "$SNS" sandbox-runtime get sandboxes.agents.x-k8s.io "$SNS"
can no "$SNS" sandbox-runtime get secrets "$SNS"

pass="$(grep -c '^PASS' "$SUMMARY" || true)"
fail="$(grep -c '^FAIL' "$SUMMARY" || true)"
skip="$(grep -c '^SKIP' "$SUMMARY" || true)"
log "done: $pass passed, $fail failed, $skip skipped, $((pass + fail)) of $EXPECTED_CHECKS expected checks ran; results in $RESULTS"
[ "$fail" -eq 0 ] && [ "$((pass + fail))" -eq "$EXPECTED_CHECKS" ]
