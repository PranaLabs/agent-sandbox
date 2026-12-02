# 沙箱网关平台（M1 T5）

2026-12-02 部署在 PoC 集群 `agent-sandbox`（项目 `pranalab-dev-agent-sandbox`）上，同日按独立评审（Codex，评审 `9bf0803d`）的 11 条意见修订。目的是给 sandbox-gateway 准备好它在集群里需要的东西：命名空间、`sandbox-gw` 的基线 NetworkPolicy、准入限制、scoped-token router、Redis、RBAC 和密钥。依据是 sandbox-gateway 的 `docs/design.md` 第 2、5.2、5.3、5.8、5.9 节和 ADR 0005。

已有的 `sandbox-router` release、controller 和 `sandbox-poc` 都没有改动（见“验证”）。

**本文所有命令都只针对 PoC 集群。** 先设置 kubeconfig 并确认当前 context，下面的命令都显式带 `--context`：

```sh
export KUBECONFIG=<PoC 的 kubeconfig>
CTX=gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox
[ "$(kubectl config current-context)" = "$CTX" ] || echo "当前 context 不是 PoC，停止"
```

`gateway-keys.sh` 和 `tests/gateway-platform/verify.sh` 在当前 context 不是 PoC 时拒绝运行；helmfile 的每次 helm 调用都带这个 context。

## 部署了什么

两个 release 都带 label `group=gateway-platform`，不 `needs` 任何已有 release，所以 `helmfile -l group=gateway-platform sync` 只动它们。前提：cert-manager（release `cert-manager`）已经在运行。

| Release | 命名空间 | 内容 |
| --- | --- | --- |
| `pranalab-gateway-platform` | `sandbox-gateway-system` | [`manifests/gateway-platform`](manifests/gateway-platform)：命名空间 `sandbox-gw` 和 `sandbox-router-scoped`；`sandbox-gw` 的基线 NetworkPolicy；三条 ValidatingAdmissionPolicy；RBAC 和 leader Lease；网关的出站 NetworkPolicy；Redis；scoped router 的证书、NetworkPolicy 和公钥 ConfigMap |
| `sandbox-router-scoped` | `sandbox-router-scoped` | 上游 v1.0.12 的 router chart，镜像和已部署的 router 相同（`sandbox-router-go:v1.0.12@sha256:d7e49efc…`），`createNamespace: false`，chart 自带的 NetworkPolicy 关闭 |

不由 helm 管理的对象：`sandbox-gateway-system` 命名空间本身（helmfile 或 `gateway-keys.sh` 创建），以及其中的两个密钥 Secret（`gateway-keys.sh` 创建，见“密钥”）。`sandbox-gw` 和 `sandbox-router-scoped` 只由 `pranalab-gateway-platform` 管理。

### 命名空间

| 命名空间 | 用途 |
| --- | --- |
| `sandbox-gw` | 网关管理的 Sandbox |
| `sandbox-gateway-system` | 网关本身（还没部署）、Redis、密钥 Secret、网关的客户端证书 |
| `sandbox-router-scoped` | 第二个 router。上游 chart 的资源名是写死的（`sandbox-router`、`sandbox-router-svc`），所以放进单独的命名空间 |

### `sandbox-gw` 的 NetworkPolicy（设计 5.3）

下表的策略都带 `gw.pranalab.ai/owner=platform`，网关不能修改或删除它们（见“准入限制”）。

| 名字 | 选中 | 作用 |
| --- | --- | --- |
| `gw-default-deny` | 全部 Pod | 入站、出站全拒 |
| `gw-allow-dns` | 全部 Pod | 出站 53/UDP、53/TCP 到 `kube-system` 里的 `kube-dns` 和 `node-local-dns` Pod，以及 `169.254.20.10/32` |
| `gw-allow-sandboxd-ingress` | 全部 Pod | 入站 8080、9090，只来自 `sandbox-router-scoped` 的 router Pod 和 `sandbox-gateway-system` 里的 Pod。tokenreview router（`agent-sandbox-system`）不再放行（`allowTokenreviewRouter: false`） |
| `gw-net-public` | `gw.pranalab.ai/net=public` | 出站 `0.0.0.0/0`，排除 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10`、`169.254.0.0/16` 和控制面公网端点 `35.240.244.237/32` |
| `gw-net-none`、`gw-net-allowlist` | 对应的 label | 不放行任何东西，只让每种模式都有一条有名字的策略 |

- NetworkPolicy 只能放行，不能拒绝。元数据服务、节点网段、API server、kube-dns 的非 53 端口没有任何规则放行，所以一直不通。Pod 网段 `10.84.0.0/14`、Service 网段 `10.88.0.0/20`、节点和私有端点 `10.80.0.0/20`、Filestore `10.89.0.2` 都在 `10.0.0.0/8` 里。控制面公网端点变了要同步改 `values.yaml`。
- 集群只有 IPv4，没有任何规则放行 IPv6，所以公网 IPv6 出站也不通。
- 没有 `gw.pranalab.ai/net` label 的 Pod 和 `none` 一样，只有 DNS。
- 本集群（Dataplane V2）的 NodeLocal DNSCache 以 `-localip 0.0.0.0` 运行，不监听 `169.254.20.10`。Pod 的 `nameserver` 是 kube-dns 的 Service IP `10.88.0.10`，Dataplane V2 把它转到本节点的 `node-local-dns` Pod，所以 DNS 靠 `podSelector` 规则放行。`169.254.20.10` 规则留给按 iptables 模式运行 NodeLocal DNSCache 的集群。
- 对 Pod 后端的 Service，Dataplane V2 在地址转换之后按后端 Pod 评估策略，所以 Service IP 和 Pod IP 的结果一致（验证第 2 节）。“本节点不通”是在 PoC 上观察到的结果，不是 NetworkPolicy 在所有实现上的保证。

### 网关自己创建的 NetworkPolicy

基线之外的放行都由网关按需创建，并且必须符合准入限制（见下节）。两种形状：

**allowlist 沙箱**：每个沙箱一条，按 `gw.pranalab.ai/sandbox=<沙箱名>` 选中，ownerReference 指向它的 Sandbox，Sandbox 删除时自动回收。同一 project 的其他 allowlist 沙箱不会继承这条策略（验证里 `t5-allowlist` 只能到 1.1.1.1，`t5-allowlist2` 只能到 8.8.8.8）。

```yaml
metadata:
  name: <沙箱名>-egress
  labels: {gw.pranalab.ai/owner: gateway, app.kubernetes.io/managed-by: sandbox-gateway}
  ownerReferences: [{apiVersion: agents.x-k8s.io/v1beta1, kind: Sandbox, name: <沙箱名>, uid: <uid>, blockOwnerDeletion: true}]
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/sandbox: <沙箱名>}}
  policyTypes: [Egress]
  egress: [{to: [{ipBlock: {cidr: 203.0.113.0/24}}], ports: [{port: 443, protocol: TCP}]}]
```

**Compose network**：NetworkPolicy 的选择器只能匹配固定的 label 值，不能写“和自己的 project 值相同的 Pod”，所以一条策略表达不了“同 project 互通”。网关给每个 Compose network 建一条：成员 Pod 带 `gw.pranalab.ai/cnet-<network>=1`（一个 Pod 可以属于多个 network），策略选中 `{gw.pranalab.ai/project: P, gw.pranalab.ai/cnet-<network>: "1"}`，入站和出站都只放行这些成员，并且**只放行 Compose 文件里 `expose` 的端口**，sandboxd 的 8080、9090 永远不对其他沙箱开放。不同 network 的成员之间不通，即使属于同一 project（验证里 `t5-none` 在 n1、`t5-n2` 在 n2，互相不通，`t5-public` 同时在两个 network，和两边都通；按 Pod IP 和 Service ClusterIP 结果相同）。

```yaml
metadata:
  name: <project 哈希>-cnet-<network>
  labels: {gw.pranalab.ai/owner: gateway, app.kubernetes.io/managed-by: sandbox-gateway}
spec:
  podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/cnet-<network>: "1"}}
  policyTypes: [Ingress, Egress]
  ingress: [{from: [{podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/cnet-<network>: "1"}}}], ports: [{port: 7000, protocol: TCP}]}]
  egress: [{to: [{podSelector: {matchLabels: {gw.pranalab.ai/project: <P>, gw.pranalab.ai/cnet-<network>: "1"}}}], ports: [{port: 7000, protocol: TCP}]}]
```

label 值最长 63 个字符，project ID 和 network 名太长时要用哈希。

### 准入限制（ValidatingAdmissionPolicy）

RBAC 允许网关写 Sandbox，而 controller 会把 Sandbox 的 `podTemplate` 原样变成 Pod，所以单靠 RBAC，出错或被攻破的网关能以任意身份、挂任意卷运行 Pod；能写 NetworkPolicy 也就能打开基线。[`validating-admission.yaml`](manifests/gateway-platform/templates/validating-admission.yaml) 用 Kubernetes 内置的 ValidatingAdmissionPolicy（不加 webhook，不加组件）限制这些写入，`failurePolicy: Fail`，只对 `sandbox-gw` 生效。

| 策略 | 作用对象 | 要求 |
| --- | --- | --- |
| `gw-sandbox-shape` | 网关 SA 创建或更新的 Sandbox | `runtimeClassName=gvisor`；`serviceAccountName=sandbox-runtime`；`automountServiceAccountToken` 必须显式为 `false`；不能有 `hostNetwork`、`hostPID`、`hostIPC`；卷只能是 `emptyDir`、`configMap`、`downwardAPI`，或指向 `10.89.0.2:/sandbox` 及其子目录（不含 `..`）的 inline `nfs`，不能有 `hostPath`、`secret`、`projected`（包括 SA token）、PVC 等；容器和 initContainer 不能 `privileged`、不能加 capability、不能用 `hostPort`、不能通过 `env`/`envFrom` 读 Secret；不能有 `volumeClaimTemplates` |
| `gw-pod-shape` | `sandbox-gw` 里任何人创建的 Pod | 同上（Pod 由 controller 创建，所以不管 Sandbox 是谁写的都会被拦下） |
| `gw-networkpolicy` | 网关 SA 创建、更新、删除的 NetworkPolicy | 不能改或删 `gw.pranalab.ai/owner=platform` 的策略；新策略必须带 `gw.pranalab.ai/owner=gateway` 和 `app.kubernetes.io/managed-by=sandbox-gateway`；`podSelector.matchLabels` 必须含 `gw.pranalab.ai/project` 或 `gw.pranalab.ai/sandbox`；每条规则必须写明 peer 和数字端口；peer 只能是同命名空间里带 `gw.pranalab.ai/project` 的 Pod 或 ipBlock，不能用 `namespaceSelector`；ipBlock 必须是 IPv4，且不能和 `0.0.0.0/8`、`10.0.0.0/8`、`100.64.0.0/10`、`127.0.0.0/8`、`169.254.0.0/16`、`172.16.0.0/12`、`192.168.0.0/16`、`224.0.0.0/4`、`240.0.0.0/4`、`35.240.244.237/32` 有任何重叠（包括包含它们的大网段，比如 `0.0.0.0/0`、`8.0.0.0/5`）；入站规则不能开放 sandboxd 的 8080、9090（包括覆盖它们的端口范围） |

Sandbox 策略只管网关 SA 的写入，因为 controller 和管理员也会更新 Sandbox。public 模式要用平台的 `gw-net-public`（打 label），网关自己写不出 `0.0.0.0/0`。

### `sandbox-router-scoped`

- 2 副本，`system` 池，PDB `minAvailable: 1`。
- `--authz-mode=scoped-token`，只配置 v2 验证密钥 `--authz-scoped-token-verification-keys-file`，没有 v1 HMAC 密钥，所以只接受网关签的 Ed25519 token。
- `--cache-enabled=true --cache-namespace=sandbox-gw`（v2 要求开缓存）。Pod 读权限是 `sandbox-gw` 里的一个 Role，不是第二个 ClusterRole。
- **HTTPS 8443**。证书来自平台自己的 CA：自签 ClusterIssuer `pranalab-gateway-selfsigned` 签出 CA（Secret `pranalab-gateway-ca`，在 `cert-manager` 命名空间），ClusterIssuer `pranalab-gateway-ca` 签 router 的服务端证书 `sandbox-router-scoped-tls` 和网关的客户端证书 `sandbox-gateway-client-tls`（在 `sandbox-gateway-system`）。网关用自己证书 Secret 里的 `ca.crt` 校验 router，不需要读其他命名空间的 Secret。router 会监视证书文件，续期后自动重新加载。chart 总会监听明文 8080，但 NetworkPolicy 不放行它。
- NetworkPolicy `sandbox-router-scoped`（平台 release 渲染，取代 chart 的宽策略）：
  - 入站：8443 只来自 `sandbox-gateway-system` 里带 `app.kubernetes.io/name=sandbox-gateway` 的 Pod；8081（探针）只来自节点网段 `10.80.0.0/20`。指标端口没有人抓取，不放行。
  - 出站：DNS 到 `kube-dns`/`node-local-dns` 的 53；`sandbox-gw` 里带 `agents.x-k8s.io/sandbox-name-hash` 的 Pod 的 8080、9090；API server 私有端点 `10.80.0.2/32` 的 443（Dataplane V2 在转换 `kubernetes` Service 之后评估，所以按端点匹配）。没有 OTLP（tracing 关闭）。
- 公钥在 `immutable` 的 ConfigMap `sandbox-router-scoped-token-keys-<version>` 里，内容来自 [`values/scoped-token-keys.yaml`](values/scoped-token-keys.yaml)。所有列出的版本都会渲染，router 挂载 `active` 指定的那个。

### 网关 Pod 的出站（NetworkPolicy `sandbox-gateway`）

选中 `sandbox-gateway-system` 里带 `app.kubernetes.io/name=sandbox-gateway` 的 Pod，只放行：DNS；API server `10.80.0.2/32:443`；节点网段 `10.80.0.0/20` 的 10250（kubelet 指标）；Redis 6379；scoped router 8443；`sandbox-gw` 的 8080、9090（直连 sandboxd，ADR 0006）。入站暂不限制，等网关的 Deployment 定下调用方再加。**网关 Pod 必须带这个 label**，Redis 和 scoped router 也靠它识别网关。

### Redis

- `sandbox-gateway-redis` Deployment（1 副本，`Recreate`）和同名 Service（6379），`system` 池。
- 镜像 `redis:7.4.12-alpine`，由 `images.sh` 按 digest 从 `mirror.gcr.io/library/redis` 复制到 `asia-southeast1-docker.pkg.dev/pranalab-infra/services/redis`，digest 写在 `images.lock.yaml`。
- 不持久化：`--save "" --appendonly no`，`/data` 是 64Mi 的 emptyDir。重启后数据全丢，网关要能从 Sandbox 的 annotation 重建（ADR 0005 不在 Redis 里存 token）。这次没有演练重建。
- `--maxmemory 384mb --maxmemory-policy noeviction`：满了拒绝写入，不会悄悄淘汰网关的状态。资源 requests 100m/256Mi，limits 1 CPU/512Mi。
- uid 999、只读根文件系统、去掉全部 capability、不挂 SA token。
- 没有密码。NetworkPolicy `sandbox-gateway-redis` 只放行带 `app.kubernetes.io/name=sandbox-gateway` 的同命名空间 Pod 访问 6379，出站全拒。这个 label 是信任边界：能在 `sandbox-gateway-system` 建 Pod 的人就能连 Redis。生产建议换 Memorystore，并开 AUTH 和 TLS。

### RBAC

| 主体 | 权限 |
| --- | --- |
| KSA `sandbox-gateway`（`sandbox-gateway-system`） | Role `sandbox-gateway`（`sandbox-gw`）：`sandboxes`、`services`、`configmaps`、`networkpolicies`、`poddisruptionbudgets` 全部增删改查，受上面的准入限制约束；`pods` 只有 get/list/watch |
| | Role `sandbox-gateway-leader-election`（`sandbox-gateway-system`）：只对 chart 预先创建的 Lease `sandbox-gateway-leader` 有 get/watch/update/patch，不能创建或删除 Lease |
| | ClusterRole `sandbox-gateway-nodes`：`nodes` get，`nodes/metrics` get，`nodes/stats` get。**没有 `nodes/proxy`** |
| KSA `sandbox-runtime`（`sandbox-gw`） | 没有任何绑定，`automountServiceAccountToken: false`，没有 Workload Identity annotation。沙箱 Pod 必须用它（准入限制） |

网关没有 `pods/exec`、`pods/log`、Secret 的权限，也碰不到 `sandbox-poc`。

**为什么不给 `nodes/proxy`**：它让持有者通过 kubelet 在任意节点上 exec 和读日志，等于集群范围的工作负载访问。本集群（GKE 1.36）开着 KubeletFineGrainedAuthz（API server 指标 `kubernetes_feature_enabled{name="KubeletFineGrainedAuthz"} 1`，kubelet 侧已实测）：kubelet 对 `/metrics/*` 检查 `nodes/metrics`，对 `/stats/*` 检查 `nodes/stats`，只有它们不允许时才回落到 `nodes/proxy`。所以网关用 SA token 直接访问 `https://<节点 IP>:10250/metrics/resource`、`/metrics/cadvisor`、`/stats/summary` 都是 200，而 `/pods`、`/logs/`、`/configz`、`/containerLogs/…`、`POST /run/…`、`POST /exec/…` 都是 403（验证第 4 节）。

## 密钥

[`gateway-keys.sh`](gateway-keys.sh) 在本地生成密钥，直接写进 Secret，然后删除本地文件。私钥只存在于 mode 600 的私有临时目录里，不出现在命令行、日志或 `last-applied-configuration` annotation 里。脚本只打印公钥，当前 context 不是 PoC 时拒绝运行。

| Secret（`sandbox-gateway-system`） | 内容 | 用途 |
| --- | --- | --- |
| `sandbox-gateway-scoped-token-signing` | `<kid>.pem`（Ed25519 私钥，PKCS#8 PEM），`active-kid` | 网关签 scoped-token v2（设计 5.8） |
| `sandbox-gateway-sandboxd-token` | `<kid>`（32 字节随机数），`active-kid` | sandboxd token 的 HMAC 主密钥（ADR 0005） |

当前两者的 kid 都是 `2026-12a`。

- 往已有 Secret 里加 key 时，脚本先把二进制内容 base64 编码再交给 jq（jq 按 UTF-8 文本读文件，会改坏任意字节；评审用 32 字节样本得到了 96 个不同字节）。`./gateway-keys.sh self-test` 用 0–255 全部字节离线检查编码。
- 每次修改都是带 `resourceVersion` 的 merge patch：两个人同时操作时，后写的一方会因冲突失败，而不是覆盖对方。
- `active-kid` 是保留名，不能作 kid。`activate-*` 命令先检查 key 能解码（Ed25519 私钥，或恰好 32 字节），再切换 `active-kid`。

### 首次部署

```sh
cd pranalab
./gateway-keys.sh signing-key 2026-12a     # 打印 {"kid": ..., "publicKey": ...}
./gateway-keys.sh sandboxd-key 2026-12a
# 把打印出的公钥写进 values/scoped-token-keys.yaml 的 v1，提交
helmfile -l group=gateway-platform sync
```

脚本会在 `sandbox-gateway-system` 不存在时先创建它，`helm --create-namespace` 接受已存在的命名空间。

### 签名密钥轮换（先换读方，再换写方）

router 只在启动时读一次公钥文件，所以每次改公钥集合都要新增一个 ConfigMap 版本，让 Deployment 滚动。旧版本的 ConfigMap 保留在 values 里，直到回滚窗口过去，这样回滚或重启的 router 仍能挂载它。

1. `./gateway-keys.sh signing-key <新 kid>`：新私钥加进 Secret，`active-kid` 不变，网关继续用旧 key 签。
2. 在 `values/scoped-token-keys.yaml` 的 `sets` 里**追加** `v2`，包含旧公钥和新公钥，把 `active` 改成 `v2`，提交，然后 `helmfile -l group=gateway-platform sync`。等 `kubectl --context "$CTX" -n sandbox-router-scoped rollout status deploy/sandbox-router` 完成，确认两个副本都是新 ReplicaSet。
3. `./gateway-keys.sh activate-signing-key <新 kid>`：网关改用新 key 签。网关要重新读取 Secret（挂载的 Secret 约一分钟内更新；如果网关只在启动时读，就重启它），确认所有网关副本都已换用新 kid。
4. 等待旧 key 签出的**最后一个** token 过期（最长 TTL）。
5. 追加 `v3`（只含新公钥），`active` 改成 `v3`，sync，等滚动完成。
6. 回滚窗口过去后，从 `sets` 里删掉 `v1`（以及不再需要的 `v2`），sync；再从 Secret 里删除旧私钥：
   `kubectl --context "$CTX" -n sandbox-gateway-system patch secret sandbox-gateway-scoped-token-signing --type json -p '[{"op":"remove","path":"/data/<旧 kid>.pem"}]'`。

不要修改已经 sync 过的版本（ConfigMap 是 `immutable`）。

### sandboxd 主密钥轮换

1. `./gateway-keys.sh sandboxd-key <新 kid>`，再 `./gateway-keys.sh activate-sandboxd-key <新 kid>`：新沙箱的 annotation 写新 kid。
2. 旧沙箱的 annotation 还是旧 kid，网关继续用旧 key 为它们算 token。**所有**引用旧 kid 的 Sandbox 都删除之后，才能从 Secret 里删除旧 key。

## sync 与回滚

```sh
cd pranalab
[ "$(kubectl config current-context)" = "$CTX" ] || exit 1
helmfile -l group=gateway-platform diff    # 需要 helm-diff 插件
helmfile -l group=gateway-platform sync
```

### 回滚

读方（router）和写方（网关的签名 key）必须一起回滚，否则 router 会拒绝网关新签的每一个 token。

1. 先看两个 release 的历史：`helm --kube-context "$CTX" -n sandbox-gateway-system history pranalab-gateway-platform`，`helm --kube-context "$CTX" -n sandbox-router-scoped history sandbox-router-scoped`。
2. **如果回滚跨过了一次签名密钥轮换**：先用 `./gateway-keys.sh activate-signing-key <旧 kid>` 把写方切回旧 key（旧私钥必须还在 Secret 里），等网关所有副本换用旧 kid，再回滚 router。或者不回滚 router，改为追加一个同时包含新旧公钥的版本，让读方覆盖两把 key。
3. 先回滚 `pranalab-gateway-platform`（它保存所有 ConfigMap 版本和证书、策略），再回滚 `sandbox-router-scoped`：
   `helm --kube-context "$CTX" -n sandbox-gateway-system rollback pranalab-gateway-platform <revision>`，
   `helm --kube-context "$CTX" -n sandbox-router-scoped rollback sandbox-router-scoped <revision>`。
4. 确认 router 滚动完成，再用一个新签的 token 访问一个测试沙箱（`verify.sh` 第 3 节）。

### 整体移除

1. 删网关的沙箱：`kubectl --context "$CTX" -n sandbox-gw delete sandboxes --all`。
2. `helmfile -l group=gateway-platform destroy`。它先卸 `sandbox-router-scoped`，再卸 `pranalab-gateway-platform`；后者会删掉 `sandbox-gw` 和 `sandbox-router-scoped` 两个命名空间及其中的一切，以及准入策略、ClusterIssuer 和 `cert-manager` 里的 CA Certificate。cert-manager 留下的 Secret `pranalab-gateway-ca` 要单独删：`kubectl --context "$CTX" -n cert-manager delete secret pranalab-gateway-ca`。
3. `sandbox-gateway-system` 和其中的密钥 Secret 会留下，要单独删：`kubectl --context "$CTX" delete namespace sandbox-gateway-system`。

移除不影响 `agent-sandbox-system` 和 `sandbox-poc`。

## 仍需在生产解决的问题

- **router → sandboxd 是明文**：上游 REST 路径把 sandboxd token 以明文 HTTP 转发给 sandboxd。网关 → router 这一跳已是 HTTPS。生产需要 sandboxd 侧的 TLS（或 mesh），本次没有改。
- router 没有要求客户端证书（`--mtls-mode` 未开）；网关已有客户端证书，可以随时打开。
- ClusterIssuer `pranalab-gateway-ca` 是集群级的：能在任何命名空间创建 cert-manager `Certificate` 的人都能拿到这个 CA 签的证书。PoC 上只有管理员能创建。生产应改用命名空间级 Issuer 加 trust-manager 分发 CA。
- 网关对 Services、ConfigMaps、PDB 的写入没有准入限制（例如 `LoadBalancer` 类型的 Service）。需要时按同样方式加一条 ValidatingAdmissionPolicy。
- Redis 没有密码和 TLS，状态重建没有演练。

## 验证

脚本是 [`tests/gateway-platform/verify.sh`](tests/gateway-platform/verify.sh)。每项检查都写了期望值，有任何不符就以非零退出。本次结果：`tests/gateway-platform/results/verify-20261202t122140/summary.tsv`（不提交），**313 项全部通过**。

- 网关的对象（Sandbox、Service、NetworkPolicy）都用 `kubectl --as=system:serviceaccount:sandbox-gateway-system:sandbox-gateway` 创建，所以准入限制对它们生效。
- token 由 [`tests/gateway-platform/mint`](tests/gateway-platform/mint/main.go) 签发：在 v1.0.12 源码树里编译，调用上游的 `authz.MintScopedTokenV2Sandbox`。私钥通过管道从 Secret 读入；token 和 sandboxd token 只在 shell 变量和管道里，以 header 行的形式经 stdin 交给客户端 Pod 里的 `curl -H @-`，不写文件，不进任何进程的参数。

测试沙箱：`sandbox-gw` 里 6 个 Sandbox，都用 gVisor、`gvisor` 池、拓扑 B 的 sandboxd（initContainer 拷贝、`--root-dir=/`、每个沙箱一个随机 token 的 `--auth-token-sha256`）、KSA `sandbox-runtime`。

| 沙箱 | 模式 | project | Compose network | 网关建的策略 |
| --- | --- | --- | --- | --- |
| `t5-none` | none | t5a | n1 | — |
| `t5-public` | public | t5a | n1、n2 | — |
| `t5-n2` | none | t5a | n2 | — |
| `t5-allowlist` | allowlist | t5b | — | 只放行 `1.1.1.1/32:443`，owner 是该 Sandbox |
| `t5-allowlist2` | allowlist | t5b | — | 只放行 `8.8.8.8/32:443`，owner 是该 Sandbox |
| `t5-target` | none | t5c | — | — |

另有 `t5-cnet-n1`、`t5-cnet-n2` 两条 Compose 策略（端口 7000），`svc-t5-public`、`svc-t5-n2` 两个 Service，`t5-public`、`t5-n2`、`t5-target` 在 7000 上监听。客户端 `t5-gw` 在 `sandbox-gateway-system`，带网关 label、用 `sandbox-gateway` SA 和客户端证书 Secret；`t5-other` 在同一命名空间，什么都不带。

### 1. 准入（服务端 dry run，以网关 SA 发出；59 项）

| 请求 | 期望 | 结果 |
| --- | --- | --- |
| 合规的 Sandbox；加一个 `10.89.0.2:/sandbox/t5` 的 inline nfs 卷 | 允许 | 允许 |
| Sandbox：`runtimeClassName` 为 runc 或不写；SA 为 `default`；`automountServiceAccountToken` 为 true 或不写；`hostNetwork`/`hostPID`/`hostIPC`；`hostPath`、`secret`、projected SA token、PVC 卷；nfs 指向其他服务器、`/other`、`/sandbox/../x`；privileged 容器或 initContainer；加 `NET_ADMIN`；`env` 的 `secretKeyRef`、`envFrom` 的 `secretRef`；`hostPort`；`volumeClaimTemplates`（共 22 项） | 拒绝 | 全部被 `gw-sandbox-shape` 拒绝 |
| 网关直接建 Pod | 拒绝 | 拒绝（RBAC） |
| 管理员在 `sandbox-gw` 建合规 Pod / SA 为 `default` 的 Pod | 允许 / 拒绝 | 允许 / 被 `gw-pod-shape` 拒绝 |
| 管理员建 runc Pod / `hostPath` Pod | 拒绝 | 拒绝（分别被 RuntimeClass 不存在和 GKE 的 hostPath 限制先拦下） |
| 网关建 allowlist 策略（`1.1.1.1/32:443`）；建 Compose 策略（7000）；给自己的策略加 label；删自己的策略 | 允许 | 允许 |
| 网关建策略：缺网关 label；label 为 platform；`podSelector: {}`；只按 `net` 选；ipBlock `0.0.0.0/0`、`10.0.0.0/8`、`10.84.1.5/32`（Pod）、`10.80.0.2/32`（API）、`172.16.0.0/12`、`192.168.1.0/24`、`100.64.0.0/10`、`169.254.169.254/32`（元数据）、`169.254.20.10/32`、`35.240.244.237/32`、`8.0.0.0/5`（包含 10/8）、`::/0`；`namespaceSelector` peer；不属于任何 project 的 peer；规则缺 peer；规则缺端口；命名端口；入站 8080；入站端口范围 9000–9100 | 拒绝 | 全部被 `gw-networkpolicy` 拒绝 |
| 网关改 `gw-default-deny` 的 label；删 `gw-default-deny`；删 `gw-net-public` | 拒绝 | 全部被 `gw-networkpolicy` 拒绝 |

### 2. 从沙箱内部探测网络（对照韧性报告 5.1；每个来源 37 个目标）

| 目标 | none (n1) | public (n1+n2) | allowlist | allowlist2 | n2 | 韧性报告里直接创建的沙箱 |
| --- | --- | --- | --- | --- | --- | --- |
| 集群 DNS、公网域名解析 | 解析 | 解析 | 解析 | 解析 | 解析 | 解析 |
| 其他 project 沙箱的 8080 / 9090 / 7000 | 超时 | 超时 | 超时 | 超时 | 超时 | 超时 |
| `t5-public` Pod IP 和 Service 的 7000 | **通** | （自己） | 超时 | 超时 | **通** | — |
| `t5-public` 的 sandboxd 8080 | 超时 | （自己） | 超时 | 超时 | 超时 | — |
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

- 韧性报告 5.1 里所有“通”的内部目标，现在 5 个来源都不通，WI token 拿不到了。
- 两个 allowlist 沙箱属于同一 project，各自只到自己的目的地，没有互相继承。
- 同一 project 的两个 Compose network 之间不通，按 Pod IP 和 Service IP 结果相同；同一 network 内只通 7000，sandboxd 端口不通。
- 沙箱 Pod 里没有 `/var/run/secrets`；6 个 Pod 都是 `serviceAccountName=sandbox-runtime`、`automountServiceAccountToken=false`、`runtimeClassName=gvisor`。

### 3. 经过 `sandbox-router-scoped`（HTTPS，`--cacert` 用网关证书 Secret 的 `ca.crt`）

| 请求 | 期望 | 结果 |
| --- | --- | --- |
| A（`t5-none`）的 sandbox 级 token → A `/v1/health` | 200 | 200 |
| B（`t5-target`）的 token → A；A 的 token → B | 403 | 403、403 |
| 没有 token → A | 401 | 401 |
| 签名改一个字符；B 的 payload 配 A 的签名；kid 相同但用另一把私钥签 | 401 | 401、401、401 |
| 3 秒有效期、6 秒后使用 | 401 | 401 |
| A 的 token 走明文 `http://…:8080` | 不通 | 不通（`000`，NetworkPolicy 不放行） |
| `GET /v1/files/`：router token 和 sandboxd token 都有 | 200 | 200 |
| `GET /v1/files/`：只有 router token（sandboxd 拒绝） | 401 | 401 |
| `GET /v1/files/`：只有 sandboxd token（router 拒绝） | 401 | 401 |
| `GET /v1/files/`：router token 加 B 的 sandboxd token | 401 | 401 |

### 4. 网关 Pod 的出站、Redis 和 kubelet

| 检查 | 期望 | 结果 |
| --- | --- | --- |
| 网关 Pod → Redis `PING`；`CONFIG GET save/appendonly/maxmemory-policy` | `PONG`；空、`no`、`noeviction` | 一致 |
| 无 label 的 Pod → Redis；→ scoped router 8443 | 不通 | 都超时 |
| 网关 Pod → tokenreview router 8443；→ 公网 | 不通 | 都超时 |
| 网关 SA token 直连 kubelet：`GET /metrics/resource`、`/metrics/cadvisor`、`/stats/summary` | 200 | 200 |
| 同上：`GET /pods`、`/logs/`、`/configz`、`/containerLogs/kube-system/<node-local-dns Pod>/node-cache`、`POST /run/…`、`POST /exec/…` | 403 | 全部 403 |

### 5. RBAC（`kubectl auth can-i`，子资源用 `--subresource`）

| 主体和请求 | 期望 | 结果 |
| --- | --- | --- |
| `sandbox-gateway`：`sandbox-gw` 里 5 类对象 create/patch/delete；pods get/list/watch | yes | yes |
| `sandbox-gateway`：pods create/delete、`pods/exec`、`pods/log`、两个命名空间的 Secret、`sandbox-poc` 的 Sandbox | no | no |
| `sandbox-gateway`：update Lease `sandbox-gateway-leader` / create Lease / update 其他 Lease | yes / no / no | yes / no / no |
| `sandbox-gateway`：nodes get / list；`nodes/metrics`、`nodes/stats` get；`nodes/proxy` get / create | yes / no；yes；no / no | 一致 |
| `sandbox-runtime`：pods get/list/create、Sandbox get、Secret get | no | no |

### 既有组件

| 检查 | 结果 |
| --- | --- |
| 已有 router 和 controller | 镜像、参数不变，Running。helm release `sandbox-router` 仍是 revision 7，`agent-sandbox` 仍是 revision 5 |
| `sandbox-poc` | 所有对象的 resourceVersion 与修订前的快照相同 |
| 命名空间元数据 | `sandbox-router-scoped` 现在带 Helm 的 label 和 annotation（属于 `pranalab-gateway-platform`），第二次 sync（revision 3）后保持不变 |

已有 router 的 Deployment generation 在这段时间里有变化，原因是别人执行的 `kubectl rollout restart`：11:30–11:32 UTC 和 12:26 UTC（managedFields 的 manager 是 `kubectl-rollout`）。不是本任务做的，镜像和参数都没变。

测试沙箱、Service、策略和客户端 Pod 已删除，平台组件保持运行。
