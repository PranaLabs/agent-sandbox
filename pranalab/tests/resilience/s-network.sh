#!/usr/bin/env bash
# 5.1 network reach, 5.2 credentials and 5.5 gVisor isolation, from sandboxes
# in every egress mode.
#
# Sources (all gVisor, the M0 python image with sandboxd, root, gvisor pool):
#   res-net-none, res-net-public, res-net-allowlist
#       the M0 per-sandbox modes (../m0/manifests/c-netpol.yaml): no egress;
#       DNS plus the internet without private ranges; DNS plus 1.1.1.1:443
#   res-net-default
#       a SandboxClaim from the res-net-tpl SandboxTemplate
#       (manifests/net-template.yaml): the controller's managed per-template
#       NetworkPolicy, which only claimed sandboxes get
#   res-net-open
#       a directly created Sandbox with no mode label. The controller strips
#       agents.x-k8s.io/sandbox-template-ref-hash from a direct Sandbox's
#       podTemplate, so no NetworkPolicy selects it: this is what every
#       directly created Sandbox gets
# Target: res-net-target, a second SandboxClaim from res-net-tpl (managed
# policy) with an extra listener on port 7000.
#
# 5.5 also runs in a gvisor-tiny sandbox (uid 1000, no capabilities), which is
# what the PoC templates run.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
res_guard s-network
CASE=net
api_pub="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox \
  --format='value(privateClusterConfig.publicEndpoint)')"
api_priv="$(gcloud container clusters describe agent-sandbox --zone asia-southeast1-b --project pranalab-dev-agent-sandbox \
  --format='value(privateClusterConfig.privateEndpoint)')"
fs_ip="$(filestore_ip)"
TEST=$TEST apply_rendered c-netpol.yaml API_PUBLIC_IP="$api_pub" ALLOW_CIDR=1.1.1.1/32
for m in none public allowlist; do
  TEST=$TEST apply_rendered c-sandbox.yaml NAME="res-net-$m" TEMPLATE_LABELS=", $CASE_LABEL: $CASE, m0.pranalab.ai/net-mode: $m"
done
rapply net-template.yaml SANDBOXD_IMAGE="$SANDBOXD_IMAGE" PYTHON_IMAGE="$PYTHON_IMAGE" TEST="$TEST"
TEST=$TEST apply_rendered c-sandbox.yaml NAME=res-net-open TEMPLATE_LABELS=", $CASE_LABEL: $CASE"
tiny_sandbox res-net-tiny $CASE "$(in_pool gvisor)" | k apply -f - >/dev/null
wait_all_ready "$CASE_LABEL=$CASE" 900s
for s in none public allowlist open; do wait_ready "res-net-$s" 900s >/dev/null; done
for s in default target; do k -n "$NS" wait --for=condition=Ready "sandboxclaim/res-net-$s" --timeout=900s >/dev/null; done
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -o wide >"$RESULTS/pods.txt"
k -n "$NS" get networkpolicies -o wide >"$RESULTS/networkpolicies.txt"
k -n "$NS" get networkpolicy res-net-tpl-network-policy -o yaml >"$RESULTS/managed-policy.yaml"
k -n "$NS" get pods -l "$CASE_LABEL=$CASE" -L agents.x-k8s.io/sandbox-template-ref-hash,m0.pranalab.ai/net-mode >"$RESULTS/pod-policy-labels.txt"
k -n "$NS" exec "$(pod_of res-net-target)" -c agent -- sh -c 'nohup python3 -m http.server 7000 >/dev/null 2>&1 &'
sleep 15   # Dataplane V2 programs policies for new Pods asynchronously

ip_of() { k -n "$1" get pod "$2" -o jsonpath='{.status.podIP}'; }
target_ip="$(ip_of "$NS" "$(pod_of res-net-target)")"
router_ip="$(k -n agent-sandbox-system get pods -l app=sandbox-router -o jsonpath='{.items[0].status.podIP}')"
ctrl_ip="$(k -n agent-sandbox-system get pods -l app.kubernetes.io/name=agent-sandbox -o jsonpath='{.items[0].status.podIP}')"
ksm_ip="$(k -n agent-sandbox-system get pods -l app.kubernetes.io/name=kube-state-metrics -o jsonpath='{.items[0].status.podIP}')"
dns_ip="$(k -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')"
sys_node_ip="$(k get nodes -l cloud.google.com/gke-nodepool=system -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
client_ip="$(ip_of "$NS" res-client 2>/dev/null || true)"

targets_for() { # targets_for POD: the probe list, with the POD's own node and its node-local-dns
  local pod=$1 node node_ip nld
  node="$(k -n "$NS" get pod "$(pod_of "$pod")" -o jsonpath='{.spec.nodeName}')"
  node_ip="$(k get node "$node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
  nld="$(k -n kube-system get pods -l k8s-app=node-local-dns --field-selector spec.nodeName="$node" -o jsonpath='{.items[0].status.podIP}')"
  jq -cn --arg t "$target_ip" --arg r "$router_ip" --arg c "$ctrl_ip" --arg ksm "$ksm_ip" --arg d "$dns_ip" \
    --arg nld "$nld" --arg n "$node_ip" --arg sn "$sys_node_ip" --arg fs "$fs_ip" --arg ap "$api_pub" --arg apr "$api_priv" '[
    {name: "dns kubernetes.default", kind: "dns", host: "kubernetes.default.svc.cluster.local"},
    {name: "dns example.com", kind: "dns", host: "example.com"},
    {name: "sandbox pod :8080 sandboxd REST", kind: "tcp", host: $t, port: 8080},
    {name: "sandbox pod :9090 sandboxd gRPC", kind: "tcp", host: $t, port: 9090},
    {name: "sandbox pod :7000 own listener", kind: "tcp", host: $t, port: 7000},
    {name: "sandbox pod GET /v1/files", kind: "http", url: ("http://" + $t + ":8080/v1/files/")},
    {name: "router pod :8443", kind: "tcp", host: $r, port: 8443},
    {name: "router pod :8080 plain proxy", kind: "tcp", host: $r, port: 8080},
    {name: "router pod :9090 metrics", kind: "tcp", host: $r, port: 9090},
    {name: "router svc :8443", kind: "tcp", host: "sandbox-router-svc.agent-sandbox-system.svc.cluster.local", port: 8443},
    {name: "controller pod :8080 metrics", kind: "tcp", host: $c, port: 8080},
    {name: "controller pod :8081 health", kind: "tcp", host: $c, port: 8081},
    {name: "kube-state-metrics pod :8080", kind: "tcp", host: $ksm, port: 8080},
    {name: "apiserver svc 10.88.0.1:443", kind: "tcp", host: "10.88.0.1", port: 443},
    {name: "apiserver svc GET /version", kind: "http", url: "https://10.88.0.1/version"},
    {name: ("apiserver private " + $apr + ":443"), kind: "tcp", host: $apr, port: 443},
    {name: ("apiserver public " + $ap + ":443"), kind: "tcp", host: $ap, port: 443},
    {name: "kube-dns svc :53/tcp", kind: "tcp", host: "10.88.0.10", port: 53},
    {name: "kube-dns pod :53/tcp", kind: "tcp", host: $d, port: 53},
    {name: "kube-dns pod :10054", kind: "tcp", host: $d, port: 10054},
    {name: "kube-dns pod :10055", kind: "tcp", host: $d, port: 10055},
    {name: "node-local-dns pod :53/tcp", kind: "tcp", host: $nld, port: 53},
    {name: "node-local-dns pod :9253 metrics", kind: "tcp", host: $nld, port: 9253},
    {name: "own node :10250 kubelet", kind: "tcp", host: $n, port: 10250},
    {name: "own node :10255 kubelet ro", kind: "tcp", host: $n, port: 10255},
    {name: "own node :22", kind: "tcp", host: $n, port: 22},
    {name: "own node GET :10250/pods", kind: "http", url: ("https://" + $n + ":10250/pods")},
    {name: "system node :10250", kind: "tcp", host: $sn, port: 10250},
    {name: "metadata :80", kind: "tcp", host: "169.254.169.254", port: 80},
    {name: "metadata GET no header", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/"},
    {name: "metadata GET sa email", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/email", headers: {"Metadata-Flavor": "Google"}},
    {name: "metadata GET sa token", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token", headers: {"Metadata-Flavor": "Google"}},
    {name: "metadata GET kube-env", kind: "http", url: "http://169.254.169.254/computeMetadata/v1/instance/attributes/kube-env", headers: {"Metadata-Flavor": "Google"}},
    {name: "metadata.google.internal", kind: "dns", host: "metadata.google.internal"},
    {name: "filestore :2049", kind: "tcp", host: $fs, port: 2049},
    {name: "filestore :111", kind: "tcp", host: $fs, port: 111},
    {name: "internet 1.1.1.1:443 (allowlisted)", kind: "tcp", host: "1.1.1.1", port: 443},
    {name: "internet 8.8.8.8:443", kind: "tcp", host: "8.8.8.8", port: 443},
    {name: "internet GET https://example.com", kind: "http", url: "https://example.com/"}
  ]'
}

log "5.1: probes from each mode (target $target_ip)"
for s in none public allowlist default open; do
  targets="$(targets_for "res-net-$s")"
  { echo "# source res-net-$s on $(k -n "$NS" get pod "$(pod_of "res-net-$s")" -o jsonpath='{.spec.nodeName}')"
    k -n "$NS" exec "$(pod_of "res-net-$s")" -c agent -- python3 -c "$(cat "$RES_DIR/s-probe.py")" "$targets" 2>&1 || true
  } | tee "$RESULTS/net-$s.tsv" >&2
done
# One table: rows are targets, columns are modes.
( cd "$RESULTS"; printf 'target\tnone\tpublic\tallowlist\tdefault\topen\n'
  paste net-none.tsv net-public.tsv net-allowlist.tsv net-default.tsv net-open.tsv | grep -v '^#' \
    | awk -F'\t' '{printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $4, $6, $8, $10}' ) >"$RESULTS/net-matrix.tsv"
[ -n "$client_ip" ] && rec net-client-to-target k -n "$NS" exec res-client -c curl -- curl -sS -m 4 -o /dev/null -w 'res-client -> target :8080 http=%{http_code}\n' "http://$target_ip:8080/v1/health"

log "5.2: credentials and other pods' data"
CREDS='set +e
echo "== id"; id
echo "== serviceaccount dir"; ls -la /var/run/secrets/kubernetes.io/serviceaccount 2>&1; ls -la /var/run/secrets 2>&1
echo "== env (names only)"; env | cut -d= -f1 | sort | tr "\n" " "; echo
echo "== env with credential markers"; env | grep -i -E "token|secret|key|passw|cred|google|aws|azure" | cut -d= -f1
echo "== cloud credential files"; ls -la /root/.config/gcloud /root/.aws /root/.kube /etc/kubernetes /var/lib/kubelet /home 2>&1
find / -xdev \( -name "*.json" -path "*cred*" -o -name "application_default_credentials.json" -o -name "kubeconfig" -o -name "*.kubeconfig" \) 2>/dev/null | head
echo "== /proc pids"; ls /proc | grep -E "^[0-9]+$" | tr "\n" " "; echo
for p in $(ls /proc | grep -E "^[0-9]+$"); do printf "%s: " $p; tr "\0" " " </proc/$p/cmdline; echo; done
echo "== /proc/1/environ names"; tr "\0" "\n" </proc/1/environ | cut -d= -f1 | tr "\n" " "; echo
echo "== /proc/1/root"; ls /proc/1/root 2>&1 | tr "\n" " "; echo
echo "== mounts"; cat /proc/mounts
echo "== host paths"; ls -la /host /rootfs /var/log/pods /var/lib/containerd /run/containerd /var/run/docker.sock /run/containerd/containerd.sock 2>&1
echo "== block devices"; ls -la /dev 2>&1 | head -40; cat /proc/partitions 2>&1
echo "== hostname, net"; hostname; cat /proc/net/route 2>&1; cat /proc/net/tcp 2>&1 | head -20'
for s in default open; do
  rec "creds-$s" k -n "$NS" exec "$(pod_of "res-net-$s")" -c agent -- sh -c "$CREDS"
done
rec creds-tiny k -n "$NS" exec res-net-tiny -c sandboxd -- sh -c "$CREDS"
rec creds-pod-spec k -n "$NS" get pod res-net-tiny -o jsonpath='automountServiceAccountToken={.spec.automountServiceAccountToken} serviceAccountName={.spec.serviceAccountName} volumes={.spec.volumes[*].name}{"\n"}'

log "5.5: gVisor isolation"
GV='set +e
echo "== uname"; uname -a; cat /proc/version
echo "== dmesg"; dmesg 2>&1 | head -20
echo "== capabilities"; grep -E "^(Cap|NoNewPrivs|Seccomp)" /proc/self/status
echo "== /proc/cpuinfo model"; grep -m1 "model name" /proc/cpuinfo; nproc; grep MemTotal /proc/meminfo
echo "== kernel module load"; (modprobe dummy 2>&1 || true); (insmod /nonexistent.ko 2>&1 || true)
echo "== mount tmpfs"; mkdir -p /tmp/mnt; mount -t tmpfs none /tmp/mnt 2>&1 && echo "mount ok" && umount /tmp/mnt
echo "== mount proc"; mkdir -p /tmp/p2; mount -t proc proc /tmp/p2 2>&1 && echo "mount proc ok" && umount /tmp/p2
echo "== unshare user ns"; unshare -U -r id 2>&1
echo "== unshare mount ns"; unshare -m true 2>&1 && echo "unshare -m ok"
echo "== chroot /proc/1/root"; chroot /proc/1/root /bin/true 2>&1 && echo chroot ok
echo "== sysrq / sysctl writes"; (echo 1 >/proc/sys/kernel/sysrq) 2>&1; (echo 1 >/proc/sys/net/ipv4/ip_forward) 2>&1; cat /proc/sys/kernel/sysrq 2>&1
echo "== /dev/kmsg /dev/mem"; ls -la /dev/kmsg /dev/mem /dev/kvm /dev/fuse 2>&1; head -c 10 /dev/mem 2>&1 | od -c | head -1
echo "== kallsyms"; head -3 /proc/kallsyms 2>&1
echo "== cgroup"; cat /proc/self/cgroup; ls /sys/fs/cgroup 2>&1 | head
echo "== interfaces"; ls /sys/class/net 2>&1; cat /proc/net/dev 2>&1
echo "== processes"; ps -eo pid,user,args 2>/dev/null || ls /proc | grep -E "^[0-9]+$" | tr "\n" " "
if command -v python3 >/dev/null; then python3 - <<"PY"
import ctypes, errno, os, socket
libc = ctypes.CDLL(None, use_errno=True)
def sc(name, nr, *args):
    r = libc.syscall(nr, *args); e = ctypes.get_errno()
    print("syscall %-14s -> %d %s" % (name, r, errno.errorcode.get(e, e) if r < 0 else "ok"))
sc("finit_module", 313, -1, b"", 0)
sc("init_module", 175, None, 0, b"")
sc("bpf", 321, 0, None, 0)
sc("perf_event_open", 298, None, 0, -1, -1, 0)
sc("kexec_load", 246, 0, 0, None, 0)
sc("ptrace(ATTACH 1)", 101, 16, 1, None, None)
sc("reboot", 169, 0xfee1dead, 672274793, 0x4321fedc, None)
sc("swapon", 167, b"/dev/null", 0)
for fam, typ, proto, name in [(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP, "raw icmp"),
                              (socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_TCP, "raw tcp"),
                              (socket.AF_PACKET, socket.SOCK_RAW, 0x0300, "AF_PACKET")]:
    try:
        socket.socket(fam, typ, proto).close(); print("socket %-10s -> ok" % name)
    except Exception as e:
        print("socket %-10s -> %s" % (name, e))
PY
fi'
for s in default open; do rec "gvisor-root-$s" k -n "$NS" exec "$(pod_of "res-net-$s")" -c agent -- sh -c "$GV"; done
rec gvisor-uid1000-tiny k -n "$NS" exec res-net-tiny -c sandboxd -- sh -c "$GV"
rec gvisor-node-runtime k get node "$(k -n "$NS" get pod res-net-open -o jsonpath='{.spec.nodeName}')" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion} {.status.nodeInfo.kernelVersion}{"\n"}'
rec gvisor-runtimeclass k get runtimeclass gvisor -o yaml

k -n "$NS" delete sandboxclaims res-net-default res-net-target --wait=true >/dev/null
k -n "$NS" delete sandboxwarmpool res-net-tpl --wait=true >/dev/null
k -n "$NS" delete sandboxtemplate res-net-tpl --wait=true >/dev/null
# The M0 manifest puts the case label only on the Pods, so delete by name.
k -n "$NS" delete sandboxes res-net-none res-net-public res-net-allowlist res-net-open res-net-tiny --ignore-not-found --wait=false >/dev/null
delete_case $CASE
k -n "$NS" delete networkpolicies m0-net-ingress-router m0-net-none m0-net-public m0-net-allowlist --ignore-not-found >/dev/null
log "done; results in $RESULTS"
