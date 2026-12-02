# 沙箱网关平台（M1 T5）

2026-12-02 部署在 PoC 集群 `agent-sandbox`（项目 `pranalab-dev-agent-sandbox`）上。同日经过两轮独立评审（Codex）修订：第一轮评审 `9bf0803d`，11 条意见；第二轮评审 `b9b6e698`，A–G 7 条意见和“PoC 上现在就修”的清单；之后按协调者的决定把 NFS 规则改为 Harbor 的目录布局；第三轮评审 `f5b51189` 的配额、Service annotation 和生命周期身份 label 意见，以及 ADR 0009 的 sandboxd 端口和按服务的 Compose 入站策略，也已改完；第四轮评审 `497308a9` 要求 `app.kubernetes.io/managed-by` 也作为身份 label、Service 更新不能删除控制器的 annotation，也已改完；之后按协调者的决定，网关所有 NetworkPolicy 的选择器都要带 `gw.pranalab.ai/incarnation`。目的是给 sandbox-gateway 准备好它在集群里需要的东西：命名空间、`sandbox-gw` 的基线 NetworkPolicy、准入限制、调度和资源上限、scoped-token router、Redis、RBAC 和密钥。依据是 sandbox-gateway 的 `docs/design.md` 第 2、5.2、5.3、5.8、5.9 节和 ADR 0005。

已有的 `sandbox-router` release、controller 和 `sandbox-poc` 都没有改动（见“验证”）。

**本文所有命令都只针对 PoC 集群。** 先设置 kubeconfig，定义下面的检查；之后每条会写入集群的命令都写成 `poc_check && …`，并显式带 `--context`，当前 context 不对时命令不会执行：

```sh
export KUBECONFIG=<PoC 的 kubeconfig>
CTX=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
poc_check() { [ "$(kubectl config current-context)" = "$CTX" ] || { echo "当前 context 不是 PoC" >&2; return 1; }; }
```

`gateway-keys.sh` 和 `tests/gateway-platform/verify.sh` 在当前 context 不是 PoC 时拒绝运行；helmfile 的每次 helm 调用都带这个 context。

## 部署了什么

两个 release 都带 label `group=gateway-platform`，不 `needs` 任何已有 release，所以 `helmfile -l group=gateway-platform sync` 只动它们。前提：cert-manager（release `cert-manager`）已经在运行。

| Release | 命名空间 | 内容 |
| --- | --- | --- |
| `pranalab-gateway-platform` | `sandbox-gateway-system` | [`manifests/gateway-platform`](manifests/gateway-platform)：命名空间 `sandbox-gw` 和 `sandbox-router-scoped`；`sandbox-gw` 的基线 NetworkPolicy；六条 ValidatingAdmissionPolicy；PriorityClass、ResourceQuota 和 LimitRange；RBAC 和 leader Lease；网关的出站 NetworkPolicy；Redis；scoped router 的证书、NetworkPolicy 和公钥 ConfigMap |
| `sandbox-router-scoped` | `sandbox-router-scoped` | 上游 v1.0.12 的 router chart，镜像和已部署的 router 相同（`sandbox-router-go:v1.0.12@sha256:d7e49efc…`），`createNamespace: false`，chart 自带的 NetworkPolicy 关闭 |

不由 helm 管理的对象：`sandbox-gateway-system` 命名空间本身（helmfile 或 `gateway-keys.sh` 创建），以及其中的两个密钥 Secret（`gateway-keys.sh` 创建，见“密钥”）。`sandbox-gw` 和 `sandbox-router-scoped` 只由 `pranalab-gateway-platform` 管理。

### 命名空间

| 命名空间 | 用途 |
| --- | --- |
| `sandbox-gw` | 网关管理的 Sandbox |
| `sandbox-gateway-system` | 网关本身（还没部署）、Redis、密钥 Secret、网关的客户端证书 |
| `sandbox-router-scoped` | 第二个 router。上游 chart 的资源名是写死的（`sandbox-router`、`sandbox-router-svc`），所以放进单独的命名空间 |

### 沙箱的标签约定

网关给每个 Sandbox 本身和它的 `podTemplate` 打同一组 label（sandbox-gateway `gateway/domain/sandbox_spec.py` 的 `identity_labels`）。网关的 teardown 按 **Sandbox 上**的 `project` 和 `incarnation` 找同一 project 的成员，Pod 清理、NetworkPolicy、Service 和 PDB 按 **Pod 上**（来自 `podTemplate`）的 label 选择。所以准入限制要求身份 label 在两处都存在且一致，创建后在两处都不能改：

| Label | 含义 |
| --- | --- |
| `app.kubernetes.io/managed-by` | 必须是 `sandbox-gateway`（两处一致，不可改）。网关的 watch 按它选择对象，少了它对象就从网关的视野里消失 |
| `gw.pranalab.ai/project` | Harbor 的 project（必填，两处一致，不可改） |
| `gw.pranalab.ai/sandbox` | 等于 Sandbox 的名字（必填，两处一致，不可改） |
| `gw.pranalab.ai/incarnation` | project 的这一次创建（必填，两处一致，不可改） |
| `gw.pranalab.ai/trial` | trial（可选；有的话两处一致，不可改） |
| `gw.pranalab.ai/net` | 出站模式 `none`、`public` 或 `allowlist`（`podTemplate` 上必填，可以改，用于运行时切换） |
| `gw.pranalab.ai/cnet-<network>` | 值为 `"1"`，表示属于这个 Compose network，可以有多个；创建后成员关系不能改 |

### `sandbox-gw` 的 NetworkPolicy（设计 5.3）

下表的策略都带 `gw.pranalab.ai/owner=platform`，网关不能修改或删除它们（见“准入限制”）。

| 名字 | 选中 | 作用 |
| --- | --- | --- |
| `gw-default-deny` | 全部 Pod | 入站、出站全拒 |
| `gw-allow-dns` | 全部 Pod | 出站 53/UDP、53/TCP 到 `kube-system` 里的 `kube-dns` 和 `node-local-dns` Pod，以及 `169.254.20.10/32` |
| `gw-allow-sandboxd-ingress` | 全部 Pod | 入站 sandboxd 的 48080、48090（sandbox-gateway ADR 0009；8080 和 9090 留给任务），只来自 `sandbox-router-scoped` 的 router Pod 和 `sandbox-gateway-system` 里的 Pod。tokenreview router（`agent-sandbox-system`）不放行（`allowTokenreviewRouter: false`） |
| `gw-net-public` | `gw.pranalab.ai/net=public` | 出站 `0.0.0.0/0`，排除 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10`、`169.254.0.0/16` 和控制面公网端点 `35.240.244.237/32` |
| `gw-net-none`、`gw-net-allowlist` | 对应的 label | 不放行任何东西，只让每种模式都有一条有名字的策略 |

- NetworkPolicy 只能放行，不能拒绝。元数据服务、节点网段、API server、kube-dns 的非 53 端口没有任何规则放行，所以一直不通。Pod 网段 `10.84.0.0/14`、Service 网段 `10.88.0.0/20`、节点和私有端点 `10.80.0.0/20`、Filestore `10.89.0.2` 都在 `10.0.0.0/8` 里。控制面公网端点变了要同步改 `values.yaml`。
- 集群只有 IPv4，没有任何规则放行 IPv6，所以公网 IPv6 出站也不通。
- 本集群（Dataplane V2）的 NodeLocal DNSCache 以 `-localip 0.0.0.0` 运行，不监听 `169.254.20.10`。Pod 的 `nameserver` 是 kube-dns 的 Service IP `10.88.0.10`，Dataplane V2 把它转到本节点的 `node-local-dns` Pod，所以 DNS 靠 `podSelector` 规则放行。`169.254.20.10` 规则留给按 iptables 模式运行 NodeLocal DNSCache 的集群。
- 对 Pod 后端的 Service，Dataplane V2 在地址转换之后按后端 Pod 评估策略，所以 Service IP 和 Pod IP 的结果一致（验证第 2 节）。“本节点不通”是在 PoC 上观察到的结果，不是 NetworkPolicy 在所有实现上的保证。
- 这些策略管的是 Pod 发出的流量。kubelet 从节点发出的探针、kubelet 挂载的 NFS 不受它们约束，由准入限制管（见下）。

### 网关自己创建的 NetworkPolicy

基线之外的放行都由网关按需创建。两种形状用 label `gw.pranalab.ai/policy-kind` 区分，准入限制分别检查，创建后不能改类型：

网关建的所有策略，选择器和 peer 里都必须带 `gw.pranalab.ai/incarnation`。沙箱名和 project ID 可能被之后的创建重用，带上 incarnation，旧策略就不会匹配到新一次创建的 Pod。

这条规则之前建的、选择器里没有 incarnation 的网关策略仍然生效（准入只检查写入），但网关不能再更新它们，只能删除后按新形状重建。

**`allowlist`**：每个沙箱一条。`podSelector.matchLabels` 恰好是 `{gw.pranalab.ai/sandbox: <沙箱名>, gw.pranalab.ai/net: allowlist, gw.pranalab.ai/incarnation: <incarnation>}`，所以沙箱切回 `none` 或 `public` 时这条策略自动失效，不会残留放行。**恰好一个** ownerReference，指向这个 Sandbox，Sandbox 删除时自动回收；多一个 owner 会让策略在 Sandbox 删除后残留，被之后同名的 allowlist 沙箱继承，所以被拒绝。网关要用 live Sandbox 的 UID 写 ownerReference（准入只能检查名字）。只有出站规则，peer 只能是 IPv4 ipBlock，不能和保留网段（RFC1918、CGNAT、链路本地/元数据、回环、组播、集群网段、控制面公网端点）重叠；任务请求的目的地包含这些网段时，由网关先收窄再写入。同一 project 的其他 allowlist 沙箱不会继承它（验证里 `t5-allowlist` 只能到 1.1.1.1，`t5-allowlist2` 只能到 8.8.8.8）。

```yaml
metadata:
  name: <沙箱名>-egress
  labels: {gw.pranalab.ai/owner: gateway, app.kubernetes.io/managed-by: sandbox-gateway, gw.pranalab.ai/policy-kind: allowlist}
  ownerReferences: [{apiVersion: agents.x-k8s.io/v1beta1, kind: Sandbox, name: <沙箱名>, uid: <uid>, blockOwnerDeletion: true}]
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/sandbox: <沙箱名>, gw.pranalab.ai/net: allowlist, gw.pranalab.ai/incarnation: <I>}}
  policyTypes: [Egress]
  egress: [{to: [{ipBlock: {cidr: 203.0.113.0/24}}], ports: [{port: 443, protocol: TCP}]}]
```

**`compose`**：NetworkPolicy 的选择器只能匹配固定的 label 值，表达不了“和自己同一 project 的 Pod”，所以按 Compose network 建，分两种：

- **network 策略**（每个 network 一条，只有出站）：`podSelector.matchLabels` 恰好是 `{gw.pranalab.ai/project: P, gw.pranalab.ai/incarnation: I, gw.pranalab.ai/cnet-<network>: "1"}`，出站 peer 恰好是同一个选择器，端口是这个 network 上各服务 `expose` 的端口。
- **service 策略**（每个服务在每个 network 上一条，只有入站）：选择器是 network 选择器加 `gw.pranalab.ai/sandbox: <这个服务的沙箱>`，入站 peer 恰好是 network 选择器（同一 project、同一 incarnation、同一 cnet label），端口是这个服务 `expose` 的端口。这样一个服务暴露的端口只在这个服务上打开，同一 network 的其他成员即使监听同一端口也不会被别人访问到。

两种的 peer 都不能是 ipBlock 或 `namespaceSelector`，也不能带 `gw.pranalab.ai/sandbox`；入站永远不能开放 sandboxd 的 48080、48090（包括覆盖它们的端口范围），任务自己的 8080、9090 可以开放。不同 network 的成员之间不通，即使属于同一 project（验证里 `t5-none` 在 n1、`t5-n2` 在 n2，互相不通；`t5-public` 同时在两个 network，和两边都通；`t5-none` 监听 7000 但没有 expose，同一 network 的 `t5-public` 也连不上；按 Pod IP 和 Service ClusterIP 结果相同）。

```yaml
# network 策略
metadata:
  name: <project 哈希>-cnet-<network>
  labels: {gw.pranalab.ai/owner: gateway, app.kubernetes.io/managed-by: sandbox-gateway, gw.pranalab.ai/policy-kind: compose}
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/incarnation: <I>, gw.pranalab.ai/cnet-<network>: "1"}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/incarnation: <I>, gw.pranalab.ai/cnet-<network>: "1"}}}], ports: [{port: 8080, protocol: TCP}]}]
---
# service 策略
metadata:
  name: <沙箱名>-cnet-<network>
  labels: {gw.pranalab.ai/owner: gateway, app.kubernetes.io/managed-by: sandbox-gateway, gw.pranalab.ai/policy-kind: compose}
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/incarnation: <I>, gw.pranalab.ai/cnet-<network>: "1", gw.pranalab.ai/sandbox: <沙箱名>}}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/incarnation: <I>, gw.pranalab.ai/cnet-<network>: "1"}}}], ports: [{port: 8080, protocol: TCP}]}]
```

label 值最长 63 个字符，project ID 和 network 名太长时要用哈希。

### 准入限制（ValidatingAdmissionPolicy）

RBAC 允许网关在 `sandbox-gw` 写 Sandbox、Service、ConfigMap、PDB 和 NetworkPolicy，而 controller 会把 Sandbox 的 `podTemplate` 原样变成 Pod。单靠 RBAC，出错或被攻破的网关就能以任意身份运行 Pod，借 kubelet、调度器或共享存储影响其他命名空间，把 Service 发布到集群外，或者打开网络基线。[`validating-admission.yaml`](manifests/gateway-platform/templates/validating-admission.yaml) 用 Kubernetes 内置的 ValidatingAdmissionPolicy（不加 webhook，不加组件）限制这些写入，`failurePolicy: Fail`，只对 `sandbox-gw` 生效。

| 策略 | 作用对象 | 要求 |
| --- | --- | --- |
| `gw-sandbox-shape` | 网关 SA 创建或更新的 Sandbox | 下面的 Pod 形状；`volumeClaimTemplates` 为空；`podTemplate` 上 `app.kubernetes.io/managed-by=sandbox-gateway`、`project`、`incarnation`、`sandbox`（等于 Sandbox 名）、`net`（`none`/`public`/`allowlist`）必须存在；`managed-by`、`project`、`sandbox`、`incarnation`、`trial` 在 Sandbox 和 `podTemplate` 上必须一致，两处都不能修改或删除；`cnet-*` 成员关系不能改；`net` 可以改 |
| `gw-pod-shape` | `sandbox-gw` 里任何人创建的 Pod | 下面的 Pod 形状（Pod 由 controller 创建，所以不管 Sandbox 是谁写的都会被拦下） |
| `gw-ownership` | 网关 SA 对 Service、ConfigMap、PDB、NetworkPolicy 的创建、更新、删除 | 新对象必须带 `gw.pranalab.ai/owner=gateway` 和 `app.kubernetes.io/managed-by=sandbox-gateway`；只能更新或删除**原来就带这两个 label** 的对象，所以平台的策略、`kube-root-ca.crt` 和其他管理者的对象都碰不了；不能创建名为 `kube-root-ca.crt` 的对象 |
| `gw-service-shape` | 网关 SA 创建或更新的 Service | 只能是 ClusterIP（含 headless）；不能有 `externalIPs`、`externalName`、`nodePort`、`loadBalancerIP`、`loadBalancerClass`、`loadBalancerSourceRanges`；`selector` 必须含非空的 `gw.pranalab.ai/project` 和 `gw.pranalab.ai/sandbox`（一个 Service 对应一个 Compose 服务）；annotation 只能是 `gw.pranalab.ai/*`、GKE 默认的 `cloud.google.com/neg: {"ingress":true}`，以及控制器写入的 annotation；更新时网关不能删除或修改原来就有、不是 `gw.pranalab.ai/*` 的 annotation（比如 `cloud.google.com/neg-status`），以免整体替换 annotation 时抹掉控制器的状态。`cloud.google.com/neg` 的 `exposed_ports` 会给 ClusterIP Service 也建独立的 NEG（云上资源），所以被拒绝 |
| `gw-pdb-shape` | 网关 SA 创建或更新的 PDB | `selector.matchLabels` 必须含非空的 `gw.pranalab.ai/project` 和 `gw.pranalab.ai/incarnation`，即一个 project 的一次创建（设计里每个 trial 一个 PDB） |
| `gw-networkpolicy` | 网关 SA 创建或更新、带网关 label 的 NetworkPolicy | 上节的 `allowlist`、`compose` 两种形状；`policy-kind` 不可改；每条规则写明 peer 和数字端口 |

**Pod 形状**（Sandbox 的 `podTemplate.spec` 和 `sandbox-gw` 里的 Pod 都检查）：

- `runtimeClassName=gvisor`；`serviceAccountName=sandbox-runtime`；`automountServiceAccountToken` 显式为 `false`。
- 不能有 `hostNetwork`、`hostPID`、`hostIPC`、`nodeName`。
- `priorityClassName` 必须是 `gw-sandbox`（priority 0，`preemptionPolicy: Never`），不能另设 `priority` 或其他 `preemptionPolicy`。gVisor 节点和其他命名空间共用，沙箱不能抢占别人的 Pod。
- 卷只能是 `emptyDir`、`configMap`、`downwardAPI` 和 inline `nfs`；不能有 `hostPath`、`secret`、`projected`（包括 SA token）、PVC 等。
- **NFS**：服务器只能是 `10.89.0.2`；路径必须严格在 `/sandbox/harbor/` 之下（chart 值 `nfsRoot`），导出根 `/sandbox` 和 `/sandbox/harbor` 本身都不行，`/sandbox/harborx/…` 这样的前缀也不行；路径不能含 `..`、`//`、`/./`，不能以 `/` 或 `/.` 结尾。这对应 Harbor 的布局 `<共享根>/harbor/<job>/<trial>/<agent|verifier|logs>`。`readOnly` 不由准入限制：每个挂载的只读或读写语义（与 Ray 一致）以及同一 trial 的路径一致性由网关负责。之前一版把路径绑定到 `gw.pranalab.ai/project` label，但 label 本身就是网关写的，对被攻破的网关没有额外保护，还和 Harbor 的布局冲突，所以改掉了。
- 容器和 initContainer 不能 `privileged`、不能加 capability、不能用 `hostPort`、不能通过 `env`/`envFrom` 读 Secret。
- 探针（liveness、readiness、startup）和 lifecycle（postStart、preStop）的 `httpGet`、`tcpSocket` 不能设 `host`，只能打到 Pod 自己。kubelet 从节点发出这些请求，不受沙箱 NetworkPolicy 约束。`grpc` 探针没有 `host` 字段，本来就只打 Pod 自己。

### 调度和资源上限

[`sandbox-limits.yaml`](manifests/gateway-platform/templates/sandbox-limits.yaml)：

- PriorityClass `gw-sandbox`：value 0，`preemptionPolicy: Never`，不是全局默认。准入限制要求每个沙箱 Pod 用它。
- ResourceQuota `gw-sandboxes`（`sandbox-gw`）：`pods` 1200，`requests.cpu` 60，`requests.memory` 150Gi，`limits.memory` 600Gi。按计划中的 1000 沙箱压测定：压测用 scale 测试的参考规格（`gvisor-tiny`：每个 Pod 请求 50m CPU、128Mi，内存 limit 512Mi，见 `tests/scale/README.md`），1000 个 Pod 需要 50 CPU、125Gi 请求和 500Gi limit；再留 20% 给同一命名空间里同时运行的其他网关沙箱。请求量 60 CPU / 150Gi 在 10 台 c4-standard-8（共 80 vCPU）之内；limit 允许超卖，与 overcommit 测试一致。gVisor 的 RuntimeClass 没有声明 overhead，不额外计入。
- LimitRange `gw-sandboxes`：没写资源的容器（包括 sandboxd 的安装 initContainer）默认请求 50m CPU / 128Mi，默认内存 limit 512Mi，也就是参考规格。Kubernetes 按“普通容器之和”和“最大的 initContainer”两者取大来计算 Pod 的用量，所以默认值不会让一个 Pod 超过 512Mi。网关显式写的资源优先；压测时网关应当给主容器写参考规格，否则每个 Pod 按网关写的值计入配额。
- 压测前要确认 `sandbox-gw` 里没有其他负载占用配额（`kubectl --context "$CTX" -n sandbox-gw describe resourcequota gw-sandboxes`），或者把配额临时调大。

### `sandbox-router-scoped`

- 2 副本，`system` 池，PDB `minAvailable: 1`。
- `--authz-mode=scoped-token`，只配置 v2 验证密钥，没有 v1 HMAC 密钥，所以只接受网关签的 Ed25519 token。
- `--cache-enabled=true --cache-namespace=sandbox-gw`（v2 要求开缓存）。Pod 读权限是 `sandbox-gw` 里的一个 Role，不是第二个 ClusterRole。
- **HTTPS 8443**。证书来自平台自己的 CA：自签 ClusterIssuer `pranalab-gateway-selfsigned` 签出 CA（Secret `pranalab-gateway-ca`，在 `cert-manager` 命名空间），ClusterIssuer `pranalab-gateway-ca` 签 router 的服务端证书 `sandbox-router-scoped-tls` 和网关的客户端证书 `sandbox-gateway-client-tls`（在 `sandbox-gateway-system`）。网关用自己证书 Secret 里的 `ca.crt` 校验 router。router 会监视证书文件，续期后自动重新加载。chart 总会监听明文 8080，但 NetworkPolicy 不放行它。
- NetworkPolicy `sandbox-router-scoped`（平台 release 渲染，取代 chart 的宽策略）：入站 8443 只来自 `sandbox-gateway-system` 里带 `app.kubernetes.io/name=sandbox-gateway` 的 Pod，8081（探针）只来自节点网段；出站只有 DNS、`sandbox-gw` 里沙箱 Pod 的 sandboxd 端口 48080/48090、API server 私有端点 `10.80.0.2/32:443`。
- 公钥在 `immutable` 的 ConfigMap `sandbox-router-scoped-token-keys-<version>` 里，内容来自 [`values/scoped-token-keys.yaml`](values/scoped-token-keys.yaml)。所有列出的版本都会渲染，router 挂载 `active` 指定的那个。

### 网关 Pod 的出站（NetworkPolicy `sandbox-gateway`）

选中 `sandbox-gateway-system` 里带 `app.kubernetes.io/name=sandbox-gateway` 的 Pod，只放行：DNS；API server `10.80.0.2/32:443`；节点网段 `10.80.0.0/20` 的 10250（kubelet 指标）；Redis 6379；scoped router 8443；`sandbox-gw` 的 48080、48090（网关直连 sandboxd，T5 的范围允许，这一跳还没有 TLS）。入站暂不限制，等网关的 Deployment 定下调用方再加。**网关 Pod 必须带这个 label**，Redis 和 scoped router 也靠它识别网关。

### Redis

- `sandbox-gateway-redis` Deployment（1 副本，`Recreate`）和同名 Service（6379），`system` 池。
- 镜像 `redis:7.4.12-alpine`，由 `images.sh` 按 digest 从 `mirror.gcr.io/library/redis` 复制到 `asia-southeast1-docker.pkg.dev/pranalab-infra/services/redis`，digest 写在 `images.lock.yaml`。
- 不持久化：`--save "" --appendonly no`，`/data` 是 64Mi 的 emptyDir。重启后数据全丢，网关要能从 Sandbox 的 annotation 重建（ADR 0005 不在 Redis 里存 token）。还没有演练重建。
- `--maxmemory 384mb --maxmemory-policy noeviction`；requests 100m/256Mi，limits 1 CPU/512Mi；uid 999、只读根文件系统、去掉全部 capability、不挂 SA token。
- 没有密码。NetworkPolicy 只放行带 `app.kubernetes.io/name=sandbox-gateway` 的同命名空间 Pod 访问 6379，出站全拒。这个 label 是信任边界：能在 `sandbox-gateway-system` 建 Pod 的人就能连 Redis。

### RBAC

| 主体 | 权限 |
| --- | --- |
| KSA `sandbox-gateway`（`sandbox-gateway-system`） | Role `sandbox-gateway`（`sandbox-gw`）：`sandboxes`、`services`、`configmaps`、`networkpolicies`、`poddisruptionbudgets` 的 get/list/watch/create/update/patch/delete（没有 `deletecollection`），受准入限制约束；`pods` 只有 get/list/watch |
| | Role `sandbox-gateway-leader-election`（`sandbox-gateway-system`）：只对 chart 预先创建的 Lease `sandbox-gateway-leader` 有 get/watch/update/patch |
| | ClusterRole `sandbox-gateway-nodes`：`nodes` get，`nodes/metrics` get，`nodes/stats` get。**没有 `nodes/proxy`** |
| KSA `sandbox-runtime`（`sandbox-gw`） | 没有任何绑定，`automountServiceAccountToken: false`，没有 Workload Identity annotation。沙箱 Pod 必须用它（准入限制） |

网关没有 `pods/exec`、`pods/log`、Secret 的权限，也碰不到 `sandbox-poc`。

**为什么不给 `nodes/proxy`**：它让持有者通过 kubelet 在任意节点上 exec 和读日志。本集群（GKE 1.36）开着 KubeletFineGrainedAuthz：kubelet 对 `/metrics/*` 检查 `nodes/metrics`，对 `/stats/*` 检查 `nodes/stats`，只有它们不允许时才回落到 `nodes/proxy`。网关用 SA token 直接访问节点的 `/metrics/resource`、`/metrics/cadvisor`、`/stats/summary` 是 200，`/pods`、`/logs/`、`/configz`、`/containerLogs/…`、`POST /run/…`、`POST /exec/…` 是 403（验证第 4 节）。kubelet 的服务端证书由集群 CA 签发、SAN 含节点 IP，网关应当用 SA token 旁的 `ca.crt` 校验它，不要跳过 TLS 校验。

## 密钥

[`gateway-keys.sh`](gateway-keys.sh) 在本地生成密钥，直接写进 Secret，然后删除本地文件。私钥只存在于 mode 600 的私有临时目录里，不出现在命令行、日志或 `last-applied-configuration` annotation 里。脚本只打印公钥，当前 context 不是 PoC 时拒绝运行。

| Secret（`sandbox-gateway-system`） | 内容 | 用途 |
| --- | --- | --- |
| `sandbox-gateway-scoped-token-signing` | `<kid>.pem`（Ed25519 私钥，PKCS#8 PEM），`active-kid` | 网关签 scoped-token v2（设计 5.8） |
| `sandbox-gateway-sandboxd-token` | `<kid>`（32 字节随机数），`active-kid` | sandboxd token 的 HMAC 主密钥（ADR 0005） |

当前两者的 kid 都是 `2026-12a`。

- 往已有 Secret 里加 key 时，脚本先把二进制内容 base64 编码再交给 jq（jq 按 UTF-8 文本读文件，会改坏任意字节）。`./gateway-keys.sh self-test` 用 0–255 全部字节离线检查编码。
- 每次修改都是带 `resourceVersion` 的 merge patch：两个人同时操作时，后写的一方会因冲突失败，而不是覆盖对方。
- `active-kid` 是保留名，不能作 kid。`activate-*` 命令先检查 key 能解码（Ed25519 私钥，或恰好 32 字节），再切换 `active-kid`。

### 首次部署

```sh
cd pranalab
poc_check && ./gateway-keys.sh signing-key 2026-12a     # 打印 {"kid": ..., "publicKey": ...}
poc_check && ./gateway-keys.sh sandboxd-key 2026-12a
# 把打印出的公钥写进 values/scoped-token-keys.yaml 的 v1，提交
poc_check && helmfile -l group=gateway-platform sync
```

### 签名密钥轮换

原则：读方（router）总是先于写方（网关）接受一把 key，写方换用一把 key 之后读方才能撤掉旧 key，并且要等旧 key 签出的最后一个 token 过期。每个公钥集合是一个不可变的 ConfigMap 版本，旧版本留在 values 里，直到不再有 router 会用到它。

1. `poc_check && ./gateway-keys.sh signing-key <新 kid>`：新私钥加进 Secret，`active-kid` 不变。
2. 在 `values/scoped-token-keys.yaml` 的 `sets` 里**追加** `v2 = {旧公钥, 新公钥}`，把 `active` 改成 `v2`，提交，`poc_check && helmfile -l group=gateway-platform sync`。等 `kubectl --context "$CTX" -n sandbox-router-scoped rollout status deploy/sandbox-router` 完成，并确认没有旧 ReplicaSet 的 Pod 还在运行。
3. `poc_check && ./gateway-keys.sh activate-signing-key <新 kid>`。网关重新读取 Secret（挂载的 Secret 约一分钟内更新；如果网关只在启动时读，就滚动重启它），确认**所有**网关副本都已换用新 kid。
4. 记下第 3 步完成的时间 T。等到 T 加上 token 的最长 TTL 之后，旧 key 签出的 token 就都过期了。
5. 追加 `v3 = {新公钥}`，`active` 改成 `v3`，sync，等滚动完成。`v1`、`v2` 继续留在 `sets` 里。
6. 确认 `v3` 稳定运行、不再需要回到 `v2` 之后，才从 `sets` 里删掉 `v1`、`v2`，sync；再删除旧私钥：
   `poc_check && kubectl --context "$CTX" -n sandbox-gateway-system patch secret sandbox-gateway-scoped-token-signing --type json -p '[{"op":"remove","path":"/data/<旧 kid>.pem"}]'`。

不要修改已经 sync 过的版本（ConfigMap 是 `immutable`）。

### sandboxd 主密钥轮换

1. `poc_check && ./gateway-keys.sh sandboxd-key <新 kid>`，再 `poc_check && ./gateway-keys.sh activate-sandboxd-key <新 kid>`：新沙箱的 annotation 写新 kid。
2. 旧沙箱的 annotation 还是旧 kid，网关继续用旧 key 为它们算 token。**所有**引用旧 kid 的 Sandbox 都删除之后，才能从 Secret 里删除旧 key。

## sync 与回滚

```sh
cd pranalab
poc_check && helmfile -l group=gateway-platform diff    # 需要 helm-diff 插件
poc_check && helmfile -l group=gateway-platform sync
```

### 回滚：优先向前修改，不做独立的 helm rollback

**不要单独对 `pranalab-gateway-platform` 或 `sandbox-router-scoped` 执行 `helm rollback`。** 原因：

- 平台 release 的旧 revision 不包含之后新增的公钥版本。回滚平台会删掉 live router 正在挂载的 ConfigMap，router 的 Pod 一旦重启就起不来。
- 回滚 router 可能让它退回一个不认识当前签名 key 的公钥集合，于是网关新签的每个 token 都被拒绝。
- **平台 revision 1、2、3 早于两轮评审的修订**：revision 1 还授予 `nodes/proxy`、没有任何准入限制；revision 2、3 没有 Service/ConfigMap/PDB 的限制、NFS 和探针检查、PriorityClass 和配额。任何情况下都不要回滚到 revision 5 之前。

正确的做法是在 git 里改回想要的配置，作为一次新的 sync 向前发布：

1. **配置回退（不涉及密钥）**：`git revert` 有问题的提交（或在 values 里改回旧值），保留 `scopedTokenKeys` 里所有已有版本，`poc_check && helmfile -l group=gateway-platform sync`。
2. **轮换回退**：
   1. 如果 router 当前的 `active` 集合不含旧公钥（比如已经到了只有新公钥的 `v3`），先追加一个同时包含旧、新公钥的新版本（比如 `v4 = {旧, 新}`），`active` 指向它，sync，等 router 滚动完成、确认没有旧 Pod。此时读方同时接受两把 key。
   2. `poc_check && ./gateway-keys.sh activate-signing-key <旧 kid>`（旧私钥必须还在 Secret 里），确认**所有**网关副本都已换回旧 kid。
   3. 记下时间 T，等到 T 加上最长 TTL，新 key 签出的 token 都过期。
   4. 如果要彻底撤掉新 key，再追加只含旧公钥的版本，`active` 指向它，sync，等滚动完成。旧版本的 ConfigMap 仍然保留，直到所有 router 都稳定在目标版本上。
3. 每一步之后都用一个新签的 token 访问一个测试沙箱（`verify.sh` 第 3 节）。

### 整体移除

1. 删网关的沙箱：`poc_check && kubectl --context "$CTX" -n sandbox-gw delete sandboxes --all`。
2. `poc_check && helmfile -l group=gateway-platform destroy`。它先卸 `sandbox-router-scoped`，再卸 `pranalab-gateway-platform`；后者会删掉 `sandbox-gw` 和 `sandbox-router-scoped` 两个命名空间及其中的一切，以及准入策略、PriorityClass、ClusterIssuer 和 `cert-manager` 里的 CA Certificate。cert-manager 留下的 Secret 要单独删：`poc_check && kubectl --context "$CTX" -n cert-manager delete secret pranalab-gateway-ca`。
3. `sandbox-gateway-system` 和其中的密钥 Secret 会留下，要单独删：`poc_check && kubectl --context "$CTX" delete namespace sandbox-gateway-system`。

移除不影响 `agent-sandbox-system` 和 `sandbox-poc`。

## 生产之前还要解决的问题

在 PoC 上可以暂时接受、但上生产前必须解决：

- **router → sandboxd、网关 → sandboxd 都是明文。** 上游 REST 路径把 sandboxd token 以明文 HTTP 转发给 sandboxd，网关直连 sandboxd 也一样。PoC 只跑合成的短期测试，网络里没有不受信的操作者，所以暂时接受。处理敏感负载或和不受信的操作者共用网络之前，必须给这两跳加上认证加密（sandboxd 的 TLS 或 mesh）。
- **router 没有要求客户端证书**（`--mtls-mode` 未开）。只要服务端证书校验、scoped token 和网关命名空间的创建权限都受控，可以先不开。网关已有客户端证书。
- **ClusterIssuer `pranalab-gateway-ca` 是集群级的。** 能在任何命名空间创建 cert-manager `Certificate` 或 `CertificateRequest` 的主体都能拿到这个 CA 签的证书。网关 SA 没有这个权限（已测），但这不能证明集群里只有管理员有。生产要改成命名空间级 Issuer 加 trust-manager 分发 CA，或用 cert-manager 的 approver-policy 限制可签发的身份和 SAN。
- **Redis 没有密码和 TLS**，状态重建没有演练。只要只有受信的操作者能在 `sandbox-gateway-system` 建带网关 label 的 Pod、数据可丢弃，PoC 上可以接受。生产建议用 Memorystore，并开 AUTH 和 TLS。
- **Pod 的更新路径没有准入覆盖。** `gw-pod-shape` 只管 Pod 的创建。网关现在没有更新 Pod、ephemeral container 的权限；以后如果给了，要先加上对应的准入检查。
- **NFS 的隔离只靠网关。** 准入限制只保证挂载在 `10.89.0.2:/sandbox/harbor/` 之下、路径规范；某个 trial 挂哪些目录、是否只读都由网关决定，所有 trial 都在同一个 Filestore 导出里，服务器端没有按 job 或 trial 区分的凭据。被攻破的网关可以让一个沙箱读写其他 trial 在 `/sandbox/harbor/` 下的数据（但碰不到这个目录之外的数据）。如果存储边界要能抵挡被攻破的网关，要改用按 job 分开的导出或凭据。
- **配额值按 PoC 压测定**，按生产集群的节点池和负载档位重新定。
- **ADR 0009 之前创建的沙箱**（sandboxd 在 8080/9090）在端口切换后经 router 不可达，需要重建。准入限制要求 `incarnation` label，没有它的旧 Sandbox 不能再被网关更新。
- 控制面公网端点、Filestore 地址等写在 `values.yaml` 里的集群地址，生产集群要重新填。

## 验证

脚本是 [`tests/gateway-platform/verify.sh`](tests/gateway-platform/verify.sh)。每项检查都写了期望值，结果写进 `summary.tsv`，每行是 `PASS`、`FAIL` 或 `SKIP`（没有期望值，即沙箱探测自己）。脚本的退出码**只由这个文件决定**：有任何 `FAIL`，或者 `PASS` 加 `FAIL` 的行数不等于脚本里写的 `EXPECTED_CHECKS`（422），就以非零退出。期望被准入拒绝的请求，必须在错误信息里匹配到对应策略的名字（或 RBAC 的 `is forbidden: User`），其他错误（服务器不可达、对象格式错）都算失败。

本次结果：`tests/gateway-platform/results/verify-20261202t153640/summary.tsv`（不提交），**422 项全部通过，7 项 SKIP，退出码 0**，`summary.tsv` 里每行都是一条完整记录。

- 网关的对象（Sandbox、Service、NetworkPolicy）都用 `kubectl --as=system:serviceaccount:sandbox-gateway-system:sandbox-gateway` 创建，所以准入限制对它们生效。
- token 由 [`tests/gateway-platform/mint`](tests/gateway-platform/mint/main.go) 签发：在 v1.0.12 源码树里编译，调用上游的 `authz.MintScopedTokenV2Sandbox`。私钥通过管道从 Secret 读入；token 和 sandboxd token 只在 shell 变量和管道里，以 header 行的形式经 stdin 交给客户端 Pod 里的 `curl -H @-`，不写文件，不进任何进程的参数。
- 只在对方身份已经校验过的地方发送真实凭据：scoped router 用平台 CA 校验，kubelet 用集群 CA（SA token 旁的 `ca.crt`）校验。测试“明文 8080 不通”时发的是一个假的标记字符串，不是 token。

测试沙箱：`sandbox-gw` 里 6 个 Sandbox，都用 gVisor、`gvisor` 池、`gw-sandbox` PriorityClass、拓扑 B 的 sandboxd（initContainer 拷贝、`--root-dir=/`、每个沙箱一个随机 token 的 `--auth-token-sha256`）、KSA `sandbox-runtime`，带上面约定的全部 label。

| 沙箱 | 模式 | project | Compose network | 网关建的策略 |
| --- | --- | --- | --- | --- |
| `t5-none` | none | t5a | n1 | — |
| `t5-public` | public | t5a | n1、n2 | — |
| `t5-n2` | none | t5a | n2 | — |
| `t5-allowlist` | allowlist | t5b | — | `allowlist`：只放行 `1.1.1.1/32:443`，owner 是该 Sandbox |
| `t5-allowlist2` | allowlist | t5b | — | `allowlist`：只放行 `8.8.8.8/32:443`，owner 是该 Sandbox |
| `t5-target` | none | t5c | — | — |

sandboxd 都在 48080、48090 上（ADR 0009），沙箱用 scale 测试的参考规格（请求 50m CPU、128Mi，limit 512Mi），Sandbox 和 `podTemplate` 上带同一组身份 label（含 `incarnation`）。另有 `t5-cnet-n1`、`t5-cnet-n2` 两条 network 策略（出站 7000、8080），三条 service 策略（`t5-public` 在 n1、n2 上开放 7000 和任务端口 8080，`t5-n2` 在 n2 上开放 7000），`svc-t5-public`、`svc-t5-n2` 两个 Service（按 project 和沙箱选择）；`t5-public`、`t5-n2`、`t5-target`、`t5-none` 在 7000 上监听（`t5-none` 没有 expose），`t5-public` 还在 8080 上监听；管理员另建了一条不带网关 label 的策略 `t5-admin-np`，用来测试网关碰不了别人的对象。客户端 `t5-gw` 在 `sandbox-gateway-system`，带网关 label、用 `sandbox-gateway` SA 和客户端证书 Secret；`t5-other` 在同一命名空间，什么都不带。

### 1. 准入（服务端 dry run；除注明外都以网关 SA 发出）

| 请求 | 期望 | 结果 |
| --- | --- | --- |
| 合规的 Sandbox；加 `/sandbox/harbor/job1/trial1/agent` 读写 NFS；加 `/sandbox/harbor/job1/trial1/logs` 只读 NFS；只打 Pod 自己的 `httpGet` 探针；`net=public` | 允许 | 允许 |
| Sandbox：runtimeClass runc 或不写；SA `default`；`automountServiceAccountToken` true 或不写；`hostNetwork`/`hostPID`/`hostIPC`；`nodeName`；不写 `priorityClassName`；`system-node-critical`；`preemptionPolicy: PreemptLowerPriority`；`priority: 1000`；`hostPath`、`secret`、projected SA token、PVC 卷 | 被 `gw-sandbox-shape` 拒绝 | 一致 |
| Sandbox 的 NFS：其他服务器；导出根 `/sandbox`；`/sandbox/harbor`；`/sandbox/harbor/`；`/sandbox/harborx/a`；`/sandbox/other/x`；含 `..`；含 `//`；含 `/./`；以 `/.` 结尾；以 `/` 结尾 | 被 `gw-sandbox-shape` 拒绝 | 一致 |
| Sandbox 的容器：privileged 容器或 initContainer；加 `NET_ADMIN`；`secretKeyRef`；`envFrom` 的 `secretRef`；`hostPort`；liveness `httpGet.host`、readiness `tcpSocket.host`、initContainer 的 startup `httpGet.host`（元数据服务）、`postStart`/`preStop` 的 `httpGet.host`；`volumeClaimTemplates` | 被 `gw-sandbox-shape` 拒绝 | 一致 |
| Sandbox 的 label：没有 project；sandbox label 不等于名字；没有 net；net 为 `open`；没有 incarnation；顶层 project 和 `podTemplate` 不一致；顶层缺 incarnation；顶层 trial 不一致；Sandbox 或 `podTemplate` 缺 `managed-by`；两处的 `managed-by` 都是 `helm` | 被 `gw-sandbox-shape` 拒绝 | 一致 |
| 对已存在的 `t5-none`：只改 `podTemplate` 的 net、在两处同时改 net | 允许 | 允许 |
| 对已存在的 `t5-none`：改 `podTemplate` 的 project；删 trial；改 sandbox label；**只改顶层 project**；两处同时改 incarnation；只改 `podTemplate` 的 incarnation；删顶层 incarnation；加入 Compose network n2；退出 n1；从 Sandbox 删 `managed-by`；从 `podTemplate` 删 `managed-by` | 被 `gw-sandbox-shape` 拒绝 | 一致 |
| 网关直接建 Pod | RBAC 拒绝 | 一致 |
| 管理员在 `sandbox-gw` 建合规 Pod；带 `/sandbox/harbor/job1/trial1/agent` NFS 的 Pod | 允许 | 允许 |
| 管理员建 Pod：不写 runtimeClass / SA `default` / `secret` 卷 / 不写 PriorityClass / NFS 导出根 / 带 host 的探针 | 被 `gw-pod-shape` 拒绝 | 一致 |
| NetworkPolicy：合规的 `allowlist`；network 策略（出站 7000、8080）；service 策略（入站任务端口 8080、9090）；给自己的策略加 label；删自己的策略 | 允许 | 允许 |
| NetworkPolicy：缺网关 label；label 为 platform；改平台的 `gw-default-deny`、删 `gw-default-deny`、删 `gw-net-public`；改、删管理员建的 `t5-admin-np`；`delete --all`（逐个删除） | 被 `gw-ownership` 拒绝 | 一致 |
| NetworkPolicy 的 `deletecollection` API 请求 | RBAC 拒绝 | 一致 |
| NetworkPolicy：没有 `policy-kind`；未知 kind；改已有策略的 kind | 被 `gw-networkpolicy` 拒绝 | 一致 |
| `allowlist`：`podSelector: {}`；只按 sandbox 选（没有 `net=allowlist`）；按 project 选；多一个选择 label；没有 incarnation；有 incarnation 但多一个 key；没有 ownerReference；owner 是另一个 Sandbox；多一个 owner；Pod peer；有入站规则；ipBlock `0.0.0.0/0`、`10.0.0.0/8`、`10.84.1.5/32`、`10.80.0.2/32`、`172.16.0.0/12`、`192.168.1.0/24`、`100.64.0.0/10`、`169.254.169.254/32`、`169.254.20.10/32`、`35.240.244.237/32`、`8.0.0.0/5`、`::/0`；`namespaceSelector` peer；规则缺 peer；缺端口；命名端口 | 被 `gw-networkpolicy` 拒绝 | 一致 |
| `compose`：ipBlock peer；peer 属于另一个 project；peer 属于另一个 network；peer 是整个 project；选中整个 project；`namespaceSelector` peer；service 策略入站 sandboxd 48080；入站端口范围 48000–48100；network 策略带入站；service 策略带出站；peer 是单个沙箱；选择器含两个 network；network 策略或 service 策略没有 incarnation；多一个 key；peer 的 incarnation 不同 | 被 `gw-networkpolicy` 拒绝 | 一致 |
| Service：按 project 和沙箱选择的 ClusterIP；带 `gw.pranalab.ai/service` 和 GKE 默认的 `cloud.google.com/neg: {"ingress":true}` | 允许 | 允许 |
| Service：NodePort；LoadBalancer；ExternalName；选择器没有 project；没有选择器；选择整个 project；独立 NEG 的 `cloud.google.com/neg: {"exposed_ports": …}`；其他云 annotation（`cloud.google.com/backend-config`） | 被 `gw-service-shape` 拒绝 | 一致 |
| Service：`externalIPs` | 拒绝 | 被 GKE 的 DenyServiceExternalIPs 先拦下（`gw-service-shape` 也会拒绝） |
| Service 不带网关 label | 被 `gw-ownership` 拒绝 | 一致 |
| 已有的 `svc-t5-public` 带一个控制器 annotation（管理员模拟写入）：网关改自己的 annotation / 删掉控制器 annotation / 把 annotation 整体替换成只有自己的 | 允许 / 被 `gw-service-shape` 拒绝 / 被 `gw-service-shape` 拒绝 | 一致 |
| ConfigMap：带网关 label / 不带 / 创建、更新、删除 `kube-root-ca.crt` | 允许 / 其余被 `gw-ownership` 拒绝 | 一致 |
| PDB：选一个 project 的一次 incarnation / 整个 project / 空选择器 / 选择器没有 project / `project Exists`（所有 project） | 允许 / 其余被 `gw-pdb-shape` 拒绝 | 一致 |

### 2. 从沙箱内部探测网络（对照韧性报告 5.1；每个来源 39 个目标）

| 目标 | none (n1) | public (n1+n2) | allowlist | allowlist2 | n2 | 韧性报告里直接创建的沙箱 |
| --- | --- | --- | --- | --- | --- | --- |
| 集群 DNS、公网域名解析 | 解析 | 解析 | 解析 | 解析 | 解析 | 解析 |
| 其他 project 沙箱的 sandboxd 48080 / 48090、7000 | 超时 | 超时 | 超时 | 超时 | 超时 | 超时 |
| `t5-public` Pod IP 和 Service 的 7000 | **通** | （自己） | 超时 | 超时 | **通** | — |
| `t5-public` 的 sandboxd 48080 | 超时 | （自己） | 超时 | 超时 | 超时 | — |
| `t5-public` expose 的任务端口 8080 | **通** | （自己） | 超时 | 超时 | **通** | — |
| `t5-none` 监听但没有 expose 的 7000 | （自己） | **超时**（同一 network n1） | 超时 | 超时 | 超时 | — |
| `t5-n2` Pod IP 和 Service 的 7000 | **超时**（不同 network） | **通** | 超时 | 超时 | （自己） | — |
| tokenreview router、scoped router 的 Pod 8443 / 8080 | 超时 | 超时 | 超时 | 超时 | 超时 | **通**（tokenreview router） |
| controller 8080 / 8081、Redis 6379 | 超时 | 超时 | 超时 | 超时 | 超时 | **通**（controller） |
| API server（Service、私有、公网端点）443 | 超时 | 超时 | 超时 | 超时 | 超时 | **通**（私有和 Service） |
| kube-dns Pod 53/TCP | 通 | 通 | 通 | 通 | 通 | 通 |
| kube-dns 10054 / 10055、node-local-dns 9253、`169.254.20.10:53` | 超时 | 超时 | 超时 | 超时 | 超时 | 拒绝 / 拒绝 / **通** / — |
| 本节点 10250 / 10255 / 22、system 节点 10250 | 超时 | 超时 | 超时 | 超时 | 超时 | **通** / 拒绝 / **通** / **通** |
| Filestore 2049 | 超时 | 超时 | 超时 | 超时 | 超时 | **通** |
| 元数据 80、不带头 GET、带 `Metadata-Flavor` 取 SA email / **WI token** | 超时 | 超时 | 超时 | 超时 | 超时 | **通**，email 和 token 都是 200 |
| 公网 1.1.1.1:443 / 8.8.8.8:443 / `https://example.com` | 超时 | 通 / 通 / 200 | 通 / 超时 / 超时 | 超时 / 通 / 超时 | 超时 | 通 / 通 / — |

沙箱 Pod 里没有 `/var/run/secrets`；6 个 Pod 都是 `serviceAccountName=sandbox-runtime`、`automountServiceAccountToken=false`、`runtimeClassName=gvisor`。

### 3. 经过 `sandbox-router-scoped`（HTTPS，用网关证书 Secret 的 `ca.crt` 校验）

| 请求 | 期望 | 结果 |
| --- | --- | --- |
| A（`t5-none`）的 sandbox 级 token → A `/v1/health` | 200 | 200 |
| B（`t5-target`）的 token → A；A 的 token → B | 403 | 403、403 |
| 没有 token；签名改一个字符；B 的 payload 配 A 的签名；kid 相同但另一把私钥签；3 秒有效期、6 秒后使用 | 401 | 全部 401 |
| 明文 `http://…:8080`（只带标记字符串） | 不通 | 不通（`000`） |
| `GET /v1/files/`：两种 token 都有 / 只有 router token / 只有 sandboxd token / router token 加 B 的 sandboxd token | 200 / 401 / 401 / 401 | 一致 |

### 4. 网关 Pod 的出站、Redis 和 kubelet

| 检查 | 期望 | 结果 |
| --- | --- | --- |
| 网关 Pod → Redis `PING`；`CONFIG GET save/appendonly/maxmemory-policy` | `PONG`；空、`no`、`noeviction` | 一致 |
| 无 label 的 Pod → Redis；→ scoped router 8443 | 不通 | 都超时 |
| 网关 Pod → tokenreview router 8443；→ 公网 | 不通 | 都超时 |
| 网关 SA token 直连 kubelet（集群 CA 校验）：`GET /metrics/resource`、`/metrics/cadvisor`、`/stats/summary` | 200 | 200 |
| 同上：`GET /pods`、`/logs/`、`/configz`、`/containerLogs/…`、`POST /run/…`、`POST /exec/…` | 403 | 全部 403 |

### 5. RBAC（`kubectl auth can-i`，子资源用 `--subresource`）

| 主体和请求 | 期望 | 结果 |
| --- | --- | --- |
| `sandbox-gateway`：`sandbox-gw` 里 5 类对象 create/patch/delete；pods get/list/watch | yes | yes |
| `sandbox-gateway`：pods create/delete、`pods/exec`、`pods/log`、两个命名空间的 Secret、`sandbox-poc` 的 Sandbox | no | no |
| `sandbox-gateway`：update Lease `sandbox-gateway-leader` / create Lease / update 其他 Lease | yes / no / no | 一致 |
| `sandbox-gateway`：nodes get / list；`nodes/metrics`、`nodes/stats` get；`nodes/proxy` get / create | yes / no；yes；no / no | 一致 |
| `sandbox-runtime`：pods get/list/create、Sandbox get、Secret get | no | no |

### 既有组件

| 检查 | 结果 |
| --- | --- |
| 已有 router 和 controller | 镜像、参数不变，Running。helm release `sandbox-router` 仍是 revision 7，`agent-sandbox` 仍是 revision 5 |
| `sandbox-poc` | 所有对象的 resourceVersion 与修订前的快照相同 |
| 命名空间元数据 | `sandbox-router-scoped` 带 `pranalab-gateway-platform` 的 Helm label 和 annotation，多次 sync 后保持不变 |

已有 router 的 Deployment generation 在这段时间里有变化，原因是别人执行的 `kubectl rollout restart`（11:30–11:32 和 12:26 UTC，managedFields 的 manager 是 `kubectl-rollout`）。不是本任务做的，镜像和参数都没变。

测试沙箱、Service、策略和客户端 Pod 已删除，平台组件保持运行。
