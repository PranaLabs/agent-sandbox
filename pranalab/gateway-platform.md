# 沙箱网关平台（M1 T5）

2026-12-02 部署在 PoC 集群 `agent-sandbox`（项目 `pranalab-dev-agent-sandbox`）上。目的是给 sandbox-gateway 准备好它在集群里需要的东西：命名空间、`sandbox-gw` 的基线 NetworkPolicy、scoped-token router、Redis、RBAC 和密钥。依据是 sandbox-gateway 的 `docs/design.md` 第 2、5.2、5.3、5.8、5.9 节和 ADR 0005。

已有的 `sandbox-router` release、controller 和 `sandbox-poc` 都没有改动（见“验证”第 3 节）。

## 部署了什么

两个新 release 都带 label `group=gateway-platform`，不 `needs` 任何已有 release，所以 `helmfile -l group=gateway-platform sync` 只动它们。

| Release | 命名空间 | 内容 |
| --- | --- | --- |
| `pranalab-gateway-platform` | `sandbox-gateway-system` | [`manifests/gateway-platform`](manifests/gateway-platform)：命名空间 `sandbox-gw` 和 `sandbox-router-scoped`；`sandbox-gw` 的基线 NetworkPolicy；RBAC；Redis；scoped router 的公钥 ConfigMap |
| `sandbox-router-scoped` | `sandbox-router-scoped` | 上游 v1.0.12 的 router chart，镜像和已部署的 router 相同（`sandbox-router-go:v1.0.12@sha256:d7e49efc…`）；参数见下 |

不由 helm 管理的对象：`sandbox-gateway-system` 命名空间里的两个 Secret，由 [`gateway-keys.sh`](gateway-keys.sh) 创建（见“密钥”）。

### 命名空间

| 命名空间 | 用途 |
| --- | --- |
| `sandbox-gw` | 网关管理的 Sandbox |
| `sandbox-gateway-system` | 网关本身（还没部署）、Redis、密钥 Secret |
| `sandbox-router-scoped` | 第二个 router。上游 chart 的资源名是写死的（`sandbox-router`、`sandbox-router-svc`），所以放进单独的命名空间 |

### `sandbox-gw` 的 NetworkPolicy（设计 5.3）

| 名字 | 选中 | 作用 |
| --- | --- | --- |
| `gw-default-deny` | 全部 Pod | 入站、出站全拒 |
| `gw-allow-dns` | 全部 Pod | 出站 53/UDP、53/TCP 到 `kube-system` 里的 `kube-dns` 和 `node-local-dns` Pod，以及 `169.254.20.10/32` |
| `gw-allow-sandboxd-ingress` | 全部 Pod | 入站 8080、9090，只来自 `sandbox-router-scoped` 的 router Pod、`agent-sandbox-system` 的 router Pod（`allowTokenreviewRouter: true` 时），以及 `sandbox-gateway-system` 里的 Pod |
| `gw-net-public` | `gw.pranalab.ai/net=public` | 出站 `0.0.0.0/0`，排除 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10`、`169.254.0.0/16` 和控制面公网端点 `35.240.244.237/32` |
| `gw-net-none`、`gw-net-allowlist` | 对应的 label | 不放行任何东西，只让每种模式都有一条有名字的策略 |

- NetworkPolicy 只能放行，不能拒绝。元数据服务、节点网段、API server、kube-dns 的非 53 端口没有任何规则放行，所以一直不通。Pod 网段 `10.84.0.0/14`、Service 网段 `10.88.0.0/20`、节点和私有端点 `10.80.0.0/20` 都在 `10.0.0.0/8` 里。
- 没有 `gw.pranalab.ai/net` label 的 Pod 和 `none` 一样，只有 DNS。
- `allowlist` 在基线之外不放行任何出站。网关要给每个沙箱建一条只放行指定 CIDR 和端口的策略，ownerReference 指向它的 Sandbox。
- **同一 project 互通不能用一条策略表达。** NetworkPolicy 的选择器只能匹配固定的 label 值，不能写“和自己的 `gw.pranalab.ai/project` 值相同的 Pod”。`gw.pranalab.ai/project` 用 `Exists` 会让所有 project 互通。所以网关要给每个 project 建一条策略，project 的最后一个沙箱删除时一起删除：

  ```yaml
  apiVersion: networking.k8s.io/v1
  kind: NetworkPolicy
  metadata: {name: gw-project-<project 的哈希>, namespace: sandbox-gw}
  spec:
    podSelector: {matchLabels: {gw.pranalab.ai/project: <project>}}
    policyTypes: [Ingress, Egress]
    ingress: [{from: [{podSelector: {matchLabels: {gw.pranalab.ai/project: <project>}}}]}]
    egress: [{to: [{podSelector: {matchLabels: {gw.pranalab.ai/project: <project>}}}]}]
  ```

  label 值最长 63 个字符，project ID 太长时要用哈希。验证中用的就是这个形状（`t5-project-t5a`）。
- 本集群（Dataplane V2）的 NodeLocal DNSCache 以 `-localip 0.0.0.0` 运行，不监听 `169.254.20.10`：Pod 的 `nameserver` 是 kube-dns 的 Service IP `10.88.0.10`，Dataplane V2 把它转到本节点的 `node-local-dns` Pod，所以 DNS 靠 `podSelector` 规则放行。`169.254.20.10` 规则留给按 iptables 模式运行 NodeLocal DNSCache 的集群（上游适配器在那里漏了它）。
- `allowTokenreviewRouter: true` 时，`agent-sandbox-system` 里的 tokenreview router 也能到达 `sandbox-gw` 的 sandboxd。韧性报告 5.3 显示任何 SA token 都能通过那个 router，所以这条路径上只剩 sandboxd 的 token 一层保护（ADR 0005）。现在其他 M1 worker 还在用它；不再需要时把值改成 `false` 并 sync。

### `sandbox-router-scoped`

- 2 副本，`system` 池，PDB `minAvailable: 1`。
- `--authz-mode=scoped-token`，只配置 v2 验证密钥 `--authz-scoped-token-verification-keys-file`，没有 v1 HMAC 密钥，所以只接受网关签的 Ed25519 token。
- `--cache-enabled=true --cache-namespace=sandbox-gw`（v2 要求开缓存）。Pod 读权限是 `sandbox-gw` 里的一个 Role，不是第二个 ClusterRole。
- 明文 HTTP 8080，没有 TLS：PoC 的 CA Issuer 是 `agent-sandbox-system` 里的命名空间级 Issuer，签不了这个命名空间的证书。生产要补 TLS（比如改用 ClusterIssuer）。
- chart 的 NetworkPolicy：代理端口只接受 `sandbox-gateway-system` 的入站，指标端口只接受 `gke-gmp-system`。
- 公钥在 ConfigMap `sandbox-router-scoped-token-keys-v1`（`immutable: true`），内容来自 [`values/scoped-token-keys.yaml`](values/scoped-token-keys.yaml)。

### Redis

- `sandbox-gateway-redis` Deployment（1 副本，`Recreate`）和同名 Service（6379），`system` 池。
- 镜像 `redis:7.4.12-alpine`，由 `images.sh` 按 digest 从 `mirror.gcr.io/library/redis` 复制到 `asia-southeast1-docker.pkg.dev/pranalab-infra/services/redis`，digest 写在 `images.lock.yaml`。
- 不持久化：`--save "" --appendonly no`，`/data` 是 64Mi 的 emptyDir。重启后数据全丢，网关要能从 Sandbox 的 annotation 重建（ADR 0005 不在 Redis 里存 token）。
- `--maxmemory 384mb --maxmemory-policy noeviction`：满了拒绝写入，不会悄悄淘汰网关的状态。资源 requests 100m/256Mi，limits 1 CPU/512Mi。
- uid 999、只读根文件系统、去掉全部 capability、不挂 SA token。
- 没有密码。NetworkPolicy `sandbox-gateway-redis` 只放行带 `app.kubernetes.io/name=sandbox-gateway` 的 Pod 访问 6379，出站全拒。**网关的 Pod 必须带这个 label。** 生产建议换 Memorystore，并开 AUTH 和 TLS。

### RBAC

| 主体 | 权限 |
| --- | --- |
| KSA `sandbox-gateway`（`sandbox-gateway-system`） | Role `sandbox-gateway`（`sandbox-gw`）：`sandboxes`、`services`、`configmaps`、`networkpolicies`、`poddisruptionbudgets` 全部增删改查；`pods` 只有 get/list/watch |
| | Role `sandbox-gateway-leader-election`（`sandbox-gateway-system`）：`leases` 增删改查 |
| | ClusterRole `sandbox-gateway-nodes`：`nodes` get、`nodes/proxy` get |
| KSA `sandbox-runtime`（`sandbox-gw`） | 没有任何绑定，`automountServiceAccountToken: false`，没有 Workload Identity annotation。沙箱 Pod 用它 |

网关没有 `pods/exec`、`pods/log`、Secret 的权限，也碰不到 `sandbox-poc`。

## 密钥

[`gateway-keys.sh`](gateway-keys.sh) 在本地生成密钥，直接写进 Secret，然后删除本地文件。私钥只存在于 mode 600 的临时目录里，不出现在命令行、日志或 `last-applied-configuration` annotation 里。脚本只打印公钥。

| Secret（`sandbox-gateway-system`） | 内容 | 用途 |
| --- | --- | --- |
| `sandbox-gateway-scoped-token-signing` | `<kid>.pem`（Ed25519 私钥，PKCS#8 PEM），`active-kid` | 网关签 scoped-token v2（设计 5.8） |
| `sandbox-gateway-sandboxd-token` | `<kid>`（32 字节随机数），`active-kid` | sandboxd token 的 HMAC 主密钥（ADR 0005） |

当前两者的 kid 都是 `2026-12a`。

### 首次部署

```sh
cd pranalab
./gateway-keys.sh signing-key 2026-12a     # 打印 {"kid": ..., "publicKey": ...}
./gateway-keys.sh sandboxd-key 2026-12a
# 把打印出的公钥写进 values/scoped-token-keys.yaml，提交
helmfile -l group=gateway-platform sync
```

脚本会在 `sandbox-gateway-system` 不存在时先创建它，`helm --create-namespace` 接受已存在的命名空间。

### 签名密钥轮换（先换读方）

router 只在启动时读一次公钥文件，所以每次改公钥集合都要换 ConfigMap 名字，让 Deployment 滚动。

1. `./gateway-keys.sh signing-key <新 kid>`：新私钥加进 Secret，`active-kid` 不变，网关继续用旧 key 签。
2. 在 `values/scoped-token-keys.yaml` 里追加新公钥（保留旧公钥），`version` 改成 `v2`，然后 `helmfile -l group=gateway-platform sync`。新 ConfigMap `…-keys-v2` 生成，router 滚动到新集合。等 `kubectl -n sandbox-router-scoped rollout status deploy/sandbox-router` 完成。
3. `./gateway-keys.sh activate-signing-key <新 kid>`：网关改用新 key 签。网关要重新读取 Secret（挂载的 Secret 会在约一分钟内更新；如果网关只在启动时读，就重启它）。
4. 等旧 key 签的 token 全部过期（最长 TTL）。
5. 从 values 里删掉旧公钥，`version` 改成 `v3`，再 sync 一次。然后从 Secret 里删除旧的 `<旧 kid>.pem`：
   `kubectl -n sandbox-gateway-system patch secret sandbox-gateway-scoped-token-signing --type json -p '[{"op":"remove","path":"/data/<旧 kid>.pem"}]'`。

helm 只渲染当前版本的 ConfigMap，sync 时会删掉上一个版本的。已经运行的 router 不受影响，因为它们只在启动时读文件。滚动期间如果旧 Pod 重启，会因为 ConfigMap 不存在而起不来，所以每一步都要等滚动完成再继续。

### sandboxd 主密钥轮换

1. `./gateway-keys.sh sandboxd-key <新 kid>`，再 `./gateway-keys.sh activate-sandboxd-key <新 kid>`：新沙箱的 annotation 写新 kid。
2. 旧沙箱的 annotation 还是旧 kid，网关继续用旧 key 为它们算 token。所有旧 kid 的沙箱删除之后，再从 Secret 里删除旧 key。

## sync 与回滚

```sh
cd pranalab
helmfile -l group=gateway-platform diff    # 需要 helm-diff 插件
helmfile -l group=gateway-platform sync
```

- **回滚到上一个版本**：`helm --kube-context gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox -n <命名空间> rollback <release> <revision>`。`helm history` 可以查 revision。
- **整体移除**：先删网关的沙箱 `kubectl -n sandbox-gw delete sandboxes --all`，然后 `helmfile -l group=gateway-platform destroy`。它先卸 `sandbox-router-scoped`，再卸 `pranalab-gateway-platform`，后者会删掉 `sandbox-gw` 和 `sandbox-router-scoped` 两个命名空间及其中的一切。`sandbox-gateway-system` 和其中的两个 Secret 会留下，要单独删：`kubectl delete namespace sandbox-gateway-system`。
- 移除不影响 `agent-sandbox-system` 和 `sandbox-poc`。

## 验证

脚本是 [`tests/gateway-platform/verify.sh`](tests/gateway-platform/verify.sh)，结果在 `tests/gateway-platform/results/verify-20261202t115102/`（不提交）。token 由 [`tests/gateway-platform/mint`](tests/gateway-platform/mint/main.go) 签发：在 v1.0.12 源码树里编译，调用上游的 `authz.MintScopedTokenV2Sandbox`；私钥通过管道从 Secret 读入，token 通过 stdin 传进客户端 Pod。

测试沙箱：`sandbox-gw` 里 4 个直接创建的 Sandbox，都用 gVisor、`gvisor` 池、拓扑 B 的 sandboxd（initContainer 拷贝、`--root-dir=/`、`--auth-token-sha256`）、KSA `sandbox-runtime`、label `gw.pranalab.ai/dev=t5`。`t5-none`（none，project t5a）、`t5-public`（public，t5a）、`t5-allowlist`（allowlist，t5b，外加一条模拟网关的策略：只放行 `1.1.1.1/32:443`）、`t5-target`（none，t5c，额外监听 7000）。另外建了 project t5a 的互通策略。

### 1. 从沙箱内部探测网络（对照韧性报告 5.1）

| 目标 | none | public | allowlist | 韧性报告里直接创建的沙箱 |
| --- | --- | --- | --- | --- |
| 集群 DNS（`kubernetes.default`）、公网域名解析 | 解析 | 解析 | 解析 | 解析 |
| 其他 project 沙箱的 8080 / 9090 / 7000 | 超时 | 超时 | 超时 | 超时 |
| 同 project（t5a）沙箱的 7000 | **通** | 通（就是自己） | 超时（t5b） | — |
| tokenreview router Pod 8443 / 8080 | 超时 | 超时 | 超时 | **通** |
| scoped router Pod 8080、Service 8080 | 超时 | 超时 | 超时 | — |
| controller 8080 / 8081 | 超时 | 超时 | 超时 | **通** |
| Redis 6379 | 超时 | 超时 | 超时 | — |
| API server（Service `10.88.0.1`、私有 `10.80.0.2`、公网 `35.240.244.237`）443 | 超时 | 超时 | 超时 | **通**（私有和 Service） |
| kube-dns Pod 53/TCP | 通 | 通 | 通 | 通 |
| kube-dns 10054 / 10055、node-local-dns 9253 | 超时 | 超时 | 超时 | 拒绝 / 拒绝 / **通** |
| `169.254.20.10:53/TCP` | 超时 | 超时 | 超时 | — |
| 本节点 10250 / 10255 / 22、system 节点 10250 | 超时 | 超时 | 超时 | **通** / 拒绝 / **通** / **通** |
| 元数据 `169.254.169.254:80`、不带头 GET | 超时 | 超时 | 超时 | **通**（403） |
| 元数据带 `Metadata-Flavor` 取 SA email / **WI token** | 超时 / **超时** | 超时 / **超时** | 超时 / **超时** | **200 / 200** |
| 公网 1.1.1.1:443 / 8.8.8.8:443 / `https://example.com` | 超时 / 超时 / 超时 | 通 / 通 / 200 | 通 / 超时 / 超时 | 通 / 通 / — |

- 韧性报告 5.1 里所有“通”的内部目标，现在三种模式下都不通。WI token 拿不到了。
- `169.254.20.10` 不通是因为本集群上没有进程监听它（见上文），不是策略的问题；DNS 本身正常。
- 沙箱 Pod 里没有 `/var/run/secrets`；4 个 Pod 都是 `serviceAccountName=sandbox-runtime`、`automountServiceAccountToken=false`、`runtimeClassName=gvisor`。

### 2. 经过 `sandbox-router-scoped`（GET `/v1/health`，客户端 Pod 在 `sandbox-gateway-system`）

| 请求 | 结果 |
| --- | --- |
| A（`t5-none`）的 sandbox 级 token → A | 200 |
| B（`t5-target`）的 token → A | 403 |
| A 的 token → B | 403 |
| 没有 token → A | 401 |
| A 的 token，签名改一个字符 → A | 401 |
| B 的 payload 配 A 的签名 → B | 401 |
| 另一把私钥签、kid 相同的 token → A | 401 |
| 3 秒有效期、6 秒后使用的 token → A | 401 |
| 随后新签的 A 的 token → A（对照） | 200 |

### 3. Redis、RBAC 和既有组件

| 检查 | 结果 |
| --- | --- |
| 带 `app.kubernetes.io/name=sandbox-gateway` 的 Pod → Redis `PING` | `PONG`；`save` 为空、`appendonly no`、`maxmemory-policy noeviction` |
| 不带该 label 的 Pod → Redis 6379 | 超时 |
| `sandbox-gateway`：`sandbox-gw` 里 5 类对象 create/patch/delete；pods get/list/watch | 全部 yes |
| `sandbox-gateway`：pods create/delete、`pods/exec`、`pods/log`、Secret（两个命名空间）、`sandbox-poc` 的 Sandbox | 全部 no |
| `sandbox-gateway`：`sandbox-gateway-system` 的 Lease create / `sandbox-gw` 的 Lease create | yes / no |
| `sandbox-gateway`：nodes get / list；`nodes/proxy` get / create | yes / no；yes / no |
| `sandbox-runtime`：pods get/list/create、Sandbox get、Secret get | 全部 no |
| 已有 router 和 controller | 镜像、参数不变，Running。helm release `sandbox-router` 仍是 revision 7，`agent-sandbox` 仍是 revision 5 |
| `sandbox-poc` | 所有对象的 resourceVersion 不变 |

`verify.sh` 第一次运行（`results/verify-20261202t112038`）因为脚本按 annotation 找 Pod 名而中途退出：直接创建的 Sandbox 没有这个 annotation，Pod 和 Sandbox 同名。修正后重跑。重跑的 `rbac.tsv` 里 `pods/exec` 显示 yes，是脚本的问题：`kubectl auth can-i get pods/exec` 把 `exec` 当成 Pod 名。用 `--subresource=exec` 和 SubjectAccessReview 复查，`pods/exec`、`pods/log` 都是 no，脚本已改。

已有 router 的 Deployment generation 在测试期间从 5 变成 8：2026-12-02 11:30–11:32 UTC 有三次 `kubectl rollout restart`（managedFields 的 manager 是 `kubectl-rollout`），不是本任务做的，镜像和参数都没变。

测试沙箱和客户端 Pod 已删除，平台组件保持运行。
