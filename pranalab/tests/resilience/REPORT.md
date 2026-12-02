# 中断、故障与安全边界验证（仅验证）

测试时间：2026-12-02 04:50–06:20 UTC。集群 `gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox`，命名空间 `sandbox-poc`，
agent-sandbox v1.0.12（controller、router、sandboxd 均为 `images.lock.yaml` 中的镜像），GKE 1.36.5-gke.2370000，Dataplane V2，
沙箱池 `gvisor`（c4-standard-8）与 `gvisor-swap`（c4-standard-8-lssd），autoscaling profile `OPTIMIZE_UTILIZATION`。

本次没有改动 controller、router、sandboxd、OpenTofu 或 GKE 设置。只写了手工清单和脚本；临时改动有三处，均已撤销（见“清理”）：
一个 PodDisruptionBudget（3.2）、一个临时 scoped-token router release 及其密钥（5.3），以及测试中对 router 的 `rollout restart` 和删除 Pod（4.2）。
所有对象都带 `m0.pranalab.ai/test=resilience`。原始输出在 `results/`（已 git-ignore），每节列出对应目录。

## 总表

| 场景 | 行为 | 生产风险 | 网关 / 集群设置要做什么 |
| --- | --- | --- | --- |
| 3.1 排空节点（无 PDB） | 34 s 排空完成。sandboxd 收到 SIGTERM 后以 0 退出，Pod 变 `Succeeded` 后被删除；Sandbox 显示 `Ready=False/PodTerminating`，**不置 `Finished`**；controller 立即以同名重建 Pod，在新节点上 62 s 后 Ready。在途 exec 得到 `exitCode 143/137`，之后约 55 s 全是 `Unavailable`；`/workspace` 和进程全部丢失 | 任何节点维护都会无声地把正在跑的 trial 换成一个空的新 Pod，名字不变 | 网关必须用 Pod UID（或 `agents.x-k8s.io/pod-name` 注解）识别“换了 Pod”，把 trial 标为中断；不能只看 Sandbox 名字和 `Ready` |
| 3.2 排空节点（manual-pdb PDB） | 驱逐被拒（`Cannot evict pod as it would violate the pod's disruption budget`），`kubectl drain` 每 5 s 重试，120 s 超时；沙箱零影响 | GKE 升级与自动修复只尊重 PDB **最多 1 小时**，之后强制驱逐 | 为认领的沙箱部署 `claimed-sandboxes` PDB；把 trial 最长运行时间控制在 1 h 内，或在活动期间设维护排除 |
| 3.3 Cluster Autoscaler | 暖池 Pod 带 `safe-to-evict: "true"`；认领后和直接创建的 Pod **没有**该注解。CA 对有直接或认领沙箱的节点报 `no.scale.down.node.pod.not.backed.by.controller`，永不缩容；只剩暖池 Pod 的节点 123 s 后被移除，暖池 Pod 在别处重建 | CA 不会打断 trial（好）；但一个节点只要还剩一个运行中的沙箱就一直付费 | 网关要及时删除结束的沙箱（TTL / `shutdownTime`），否则碎片化的节点无法回收 |
| 3.4 集群维护设置 | REGULAR 通道，**无维护窗口、无维护排除**，三个池都开着自动升级和自动修复，surge `maxSurge=1` | 自动升级可在任意时刻开始，1 h 后强制驱逐 | 生产：设维护窗口；活动期设 `No minor or node upgrades` 排除；沙箱池考虑 autoscaled blue-green（预览）；订阅升级通知 |
| 4.1 controller 被删 | 稳态：20 个沙箱、979 次 exec 0 错误，Pod UID 不变；新 Pod 0.8 s 出现，3.1–3.9 s 拿到 lease。100 个突发创建期间删除：100/100 Ready，耗时与基线相同（25.3 s 对 25.2 s），0 个创建错误 | 低：数据面不经过 controller，也没有 admission webhook | 无需特殊处理；单副本可接受，告警看 lease 续约 |
| 4.2 router 重启 / 删除 | 滚动重启或删一个 Pod：30 s 内能结束的请求（300 MiB 传输、10 s exec）全部成功，只有约 2 次探针连接错误；**超过 30 s 的流在旧 Pod 关闭时被切断**（`Unavailable … GOAWAY` 或 `Internal RST_STREAM`），**且 sandboxd 随即杀掉该进程**。同时删两个 Pod：6.5 s 无可用端点，89 次 `Unavailable` | 长 exec（超过 router 的 30 s 关闭期）在 router 发布时被杀 | 网关：长任务不要绑在一个 `Start` 流上（后台启动 + 轮询或重连）；对 `Unavailable` 自动重试；router 用 `maxUnavailable: 0` 和 PDB，发布时错开 |
| 4.3 节点丢失（删 VM） | kubelet 优雅关机，Pod 变 `Succeeded`，**Sandbox 显示 `Finished=True/PodSucceeded` 约 74 s**；MIG 以同名重建 VM，Node 对象被删再注册，Pod 被回收，controller 重建同名 Pod，107 s 后全部 Ready | 网关若把 `Finished=True/PodSucceeded` 当作“trial 正常结束”会误判；随后 `Finished` 又消失 | 网关不能把 `PodSucceeded` 当作成功：trial 结束应由网关/agent 自己的协议判定，`Finished` 只作“Pod 已结束”信号，并核对 Pod UID |
| 4.4 sandboxd 崩溃 | SIGKILL/SIGQUIT（`OnFailure`）：容器原地重启，探针无感，但在途流 `Internal`。**SIGTERM：sandboxd 以 0 退出 → Pod `Succeeded` → Sandbox 永久 `Finished`**。`Never`：`Finished=True/PodFailed`；`Never`+`Recreate`：约 10 s 新 Pod。挂起（SIGSTOP）：router 一直等到客户端超时，约 10 s 后 Pod NotReady，router 改为 1.4 s 返回 502 | 沙箱里的代码 `kill -TERM 1` 就能永久结束自己的沙箱；挂起的 sandboxd 会拖住请求 | 网关所有调用设超时；把 `Finished` / 502 当终止态并上报；考虑模板把 sandboxd 换成非 PID 1（init 包装）或加 liveness probe |
| 5.1 网络 | 认领沙箱（模板托管策略）只出公网，私网、元数据、API server、kubelet、Filestore 全部不通；三种自定义模式符合预期。**直接创建的 Sandbox 没有任何 NetworkPolicy**：能连 API server、kubelet 10250、节点 22、controller 与 kube-state-metrics 指标、router 明文 8080、Filestore、GCE 元数据 | 直接创建的沙箱是开放的 | 网关只能用 SandboxClaim（或自己按标签下发策略）；集群加命名空间级默认拒绝 |
| 5.2 凭据 | 无 SA token、无云凭据文件、`/proc` 只见本容器进程、无宿主路径。**无策略的沙箱能从元数据服务取到 Workload Identity 访问令牌**（`…svc.id.goog` 身份） | 直接创建的沙箱可拿到 `sandbox-poc/default` 的联邦令牌 | 同上；沙箱用专用无权限 KSA；元数据只能靠网络策略挡 |
| 5.3 router 鉴权 | tokenreview：无 token、坏 token、他 audience 均 401；**任何 SA 的 token（零 RBAC）都能访问并写入任意沙箱**；已删除 SA 的 token 30 s 内仍放行。scoped-token v2：A 的 token 访问 B 403、过期/篡改/换 kid/伪造 payload 均 401、`X-Sandbox-Pod-IP` 403、同名重建后旧 token 403 | tokenreview 只认证不授权 | 生产用 scoped-token v2（网关签发、短 TTL），或网关自己做授权并只让网关连 router |
| 5.4 sandboxd 认证 | 经 router 和直连 Pod IP，无 token / 错 token 均 401 / `Unauthenticated`，对的 token 成功；`/v1/health` 不需要 token；Pod 参数里只有摘要 | 无 | 每个沙箱签发随机 token，模板只放摘要；经 router 时放 `X-Sandboxd-Token` |
| 5.5 gVisor 隔离 | 内核 `4.19.0-gvisor`，`dmesg` 为 gVisor 伪日志；root 的能力集 `a80405fb`（无 `NET_RAW`、`SYS_ADMIN`），uid 1000 为 0；加载模块、`bpf`、`kexec`、`ptrace`、`reboot`、`mount`、原始套接字全部 `EPERM`；看不到宿主进程或网卡 | 无（`unshare -U` 可用，是 gVisor 内部的用户命名空间） | 保持 uid 1000、drop ALL |

## 三个最重要的发现

1. **直接创建的 Sandbox 没有网络隔离，还能拿到云身份令牌（5.1、5.2）。** controller 会去掉 podTemplate 里所有 `agents.x-k8s.io/` 前缀的标签，
   `sandbox-template-ref-hash` 只加在 SandboxClaim / SandboxWarmPool 拥有的 Sandbox 的 Pod 上（`controllers/sandbox_controller.go`
   `computeExtensionPodLabels`）。所以直接创建的 Sandbox 不受模板托管策略约束，能连 API server、kubelet、节点 SSH 端口、controller 指标、
   Filestore，并能从 GKE 元数据服务拿到 Workload Identity 访问令牌；任何 Pod 也能直连它的 sandboxd。scale 测试 README 中“直接创建的
   Sandbox 复制该标签即可得到同样策略”的说法不成立（那些测试的沙箱实际没有策略）。网关必须走 SandboxClaim，或自己下发按标签选择的策略，
   并在命名空间加默认拒绝。
2. **Sandbox 的状态会“说谎”：节点维护和节点丢失后同名换了一个空 Pod（3.1、4.3），而 `Finished=True/PodSucceeded` 既可能是暂时的（4.3 中 74 s 后消失），
   也可能是沙箱内代码自己 `kill -TERM 1` 造成的（4.4）。** sandboxd 收到 SIGTERM 以 0 退出，`restartPolicy: OnFailure` 下 Pod 就是 `Succeeded`。
   网关必须记录 Pod UID，以自己的协议判断 trial 是否完成，不能把 `Finished`、`PodSucceeded` 或 Sandbox 名字当成 trial 状态。
3. **没有 PDB 时一次节点维护就会杀掉 trial；有 PDB 时 GKE 也只等 1 小时（3.2、3.4）。** 当前集群无维护窗口、无排除、自动升级和自动修复都开着。
   router 发布同样会杀掉超过 30 s 的 exec 流对应的进程（4.2）。生产需要 PDB + 维护窗口 + 活动期维护排除，网关需要能感知中断并重试。

## 未通过的安全检查

- 5.1/5.2：直接创建的 Sandbox（无 NetworkPolicy）可达 API server、kubelet 10250（401）、节点 22、controller 8080/8081、kube-state-metrics、router 明文 8080、
  Filestore 2049/111、GCE 元数据，并取得 Workload Identity 访问令牌。认领沙箱（托管策略）全部被挡住。
- 5.3：tokenreview 模式下，任何 ServiceAccount 的有效 token（`res-norights`，零 RBAC）都能读写任意沙箱（`PUT` 返回 204）；SA 删除后 30 s 内的决策缓存仍放行。
  这是上游文档写明的 v1 范围（只认证不授权），但对生产不够。
- 4.4（完整性）：沙箱内代码可 `kill -TERM 1`（或 `kill -KILL 1`）结束/重启 sandboxd，前者让 Sandbox 永久 `Finished`。

其余检查（scoped-token v2、sandboxd token、gVisor 隔离、无 SA token、`/proc` 与宿主路径）均成立。

---

## 3. 节点维护

### 3.1 排空运行中的节点（`n-drain.sh`，`results/n-drain-20261202t050233`）

方法：8 个直接创建的 Sandbox（gvisor-tiny 的 Pod 模板，gvisor 池），全部落在同一节点；其中 6 个各跑一个占满 1 CPU 的死循环。排空期间在途的有：
scale 负载生成器的 exec（每个沙箱循环 `sleep 20; echo done`，经 router），两条 `ProcessService.Start` 长流（每秒打印 tick，持续 10 分钟），以及每 0.5 s 一次经 router 的 `/v1/health` 探针。
`kubectl drain --ignore-daemonsets --delete-emptydir-data`。时间线每 2 s 记录 Sandbox 条件与 Pod 状态（`timeline-drain.tsv`）。

| 时刻（相对排空开始） | 事件 |
| --- | --- |
| +3 s | Pod 收到 SIGTERM；sandboxd 把 SIGTERM 传给子进程，在途 exec 返回 `exitCode 143`，两条长流在第 65/66 个 tick 收到 `exit {exitCode: 143}` 正常结束 |
| +6 s | Pod `Succeeded`（sandboxd 以 0 退出），Sandbox `Ready=False/PodTerminating`，**没有 `Finished`** |
| +9 s | controller 以同名新建 Pod（新 UID），Sandbox `Ready=False/DependenciesNotReady`，`PodScheduled=False/Unschedulable` |
| +34 s | `kubectl drain` 返回 |
| +51 s | 新节点就绪，Pod 调度上去（autoscaler 扩容约 40 s） |
| +62 s | 8 个 Sandbox 全部 Ready |

- 负载生成器：8 次 `exit code 137`、6 次 `exit code 143`、214 次 `grpc:Unavailable`（`exec-a.summary.json`、`a-exec-by-second.tsv`），Unavailable 持续到新 Pod Ready。
- 探针：先是 4 次 503（约 10 ms 返回，Pod 未就绪），之后 27 次 502（每次 1.4 s，router 拨号重试后放弃），中断 55.7 s（`a-probe-summary.txt`）。
- 新 Pod 是空的：`/workspace` 为空，死循环不在（`a-busy-after.txt`、`a-workspace-after.txt`）。
- 第一次尝试（`results/n-drain-20261202t045129-first-try`）同样 34 s 排空、68 s 恢复；被排空的空节点约 5 分钟后被 autoscaler 删掉。
- `failedPodPolicy` 不起作用：Pod 是被删除而不是 `Failed`，controller 走“Pod 不存在 → 新建”的路径。

### 3.2 manual-pdb 的 PDB（同一目录，`b-*`）

方法：按 `examples/manual-pdb/README.md` 的第三个 PDB（直接创建的 Sandbox：`sandbox-name-hash` 存在、`claim-uid` 与 `warm-pool-sandbox` 不存在，
`minAvailable: 1000000`，`unhealthyPodEvictionPolicy: AlwaysAllow`）建 `res-direct-sandboxes`（`manifests/pdb-direct.yaml`），然后以 `--timeout=120s` 排空沙箱所在的新节点。

- PDB `ALLOWED DISRUPTIONS 0`（`b-pdb.txt`）。驱逐全部被拒：`Cannot evict pod as it would violate the pod's disruption budget.`，每 5 s 重试，120 s 后 `global timeout reached`（`b-drain-output.txt`）。
- 探针 259 次全部 200。测试后 PDB 已删除、节点已 uncordon。

GKE 遇到被 PDB 挡住的排空时（`results/gke-docs-quotes.txt`）：

- surge 升级：“Drain the existing node, respecting PodDisruptionBudget and GracefulTerminationPeriod settings for up to one hour.”（concepts/node-pool-upgrade-strategies、concepts/cluster-upgrades）
- blue-green 升级：“GKE respects PodDisruptionBudget settings for up to 1 hour”；autoscaled blue-green（预览）对 `safe-to-evict: "false"` 的工作负载“doesn't drain nodes … for up to seven days after the nodes are cordoned.”
- 自动修复：“the node is drained and re-created. GKE waits one hour for the drain to complete. If the drain doesn't complete, the node is shut down and a new node is created.”

即 PDB 只能把中断推迟最多 1 小时（autoscaled blue-green 为 7 天，需 `safe-to-evict: "false"` 注解，controller 不加）。

### 3.3 Cluster Autoscaler 与 `safe-to-evict`（`n-autoscaler.sh`，`results/n-autoscaler-20261202t051342`）

方法：在 gvisor-swap 池上，用一个小的直接 Sandbox 拉起节点 A，再用一个固定到 A、请求 A 剩余 CPU 的 Sandbox 填满 A；然后建 SandboxTemplate `res-ca`、
1 副本的 SandboxWarmPool、一个认领暖池 Pod 的 SandboxClaim（暖池随后补一个）、一个直接 Sandbox——三个“被测 Pod”都落在新节点 B。删掉填充用的大 Sandbox，
A 就有空间容纳 B 上的 Pod。然后依次删除直接 Sandbox、Claim，每一步读 autoscaler 可见性日志（`container.googleapis.com/cluster-autoscaler-visibility`）。

| 类型 | Pod 上的 `cluster-autoscaler.kubernetes.io/safe-to-evict` | ownerReference |
| --- | --- | --- |
| 暖池（未认领） | `"true"`（暖池控制器加在 podTemplate 上） | `Sandbox`（controller=true） |
| 认领后 | 无（认领时 controller 去掉） | `Sandbox` |
| 直接创建 | 无 | `Sandbox` |

| B 上剩下的 Pod | autoscaler 的结论 |
| --- | --- |
| 直接 + 认领 + 暖池 | 63 s 后 `noScaleDown no.scale.down.node.pod.not.backed.by.controller res-ca-direct` |
| 认领 + 暖池 | 314 s 后 `noScaleDown … not.backed.by.controller res-ca-cb5b2`（认领的 Pod） |
| 只有暖池 | 123 s 后 B 被打上删除污点并移除，暖池 Pod 在 A 上重建（`pods-end.txt`） |

GKE 文档对此的说明：节点含有“not managed by a Controller such as a Deployment, StatefulSet, Job or ReplicaSet”的 Pod 时不缩容；`Sandbox` 不是 CA 认识的控制器。
emptyDir 本地存储在 1.22+ 不再阻止缩容。结论：CA 不会驱逐运行中的 trial；代价是只要节点上还有一个运行中的沙箱就不会回收。

### 3.4 集群维护设置（只读，`n-settings.sh`，`results/n-settings-20261202t050433`）

| 项 | 当前值 |
| --- | --- |
| 发布通道 | `REGULAR`（控制面与节点 1.36.5-gke.2370000） |
| 维护窗口 / 排除 | 都没有（`maintenancePolicy` 只有 `resourceVersion`） |
| 节点自动升级 / 自动修复 | 三个池（`system`、`gvisor`、`gvisor-swap`）都开启 |
| 升级策略 | `SURGE`，`maxSurge: 1`（`maxUnavailable` 0） |
| Autoscaler profile | `OPTIMIZE_UTILIZATION`（空节点约 5 分钟内被删） |
| 通知 | `notificationConfig.pubsub` 为空 |

生产集群建议（不在本 PoC 上改）：

- 设维护窗口（例如工作日夜间），并在评测活动期间加 `No minor or node upgrades` 维护排除（可持续到该小版本支持结束，官方建议少于 6 个月）；控制面补丁仍可进行。
- 为认领的沙箱部署 `claimed-sandboxes` PDB（`minAvailable: 1000000`），把单个 trial 的上限设在 1 小时内；需要更长时，沙箱池改用 autoscaled blue-green 升级，并让网关给长 trial 加 `safe-to-evict: "false"`（`additionalPodMetadata` 允许这个注解）。
- 自动修复无法关掉中断：节点不健康 10 分钟就会修复，排空最多等 1 小时。网关必须能识别并上报被中断的 trial。
- 订阅升级通知（Pub/Sub），在升级前暂停向将被升级的池派发长 trial。

## 4. 组件故障

### 4.1 controller（`f-controller.sh`，`results/f-controller-20261202t054303`）

- 稳态：20 个沙箱，负载生成器（Ray 模型：`echo; sleep 1`，思考 3–7 s）跑 4 分钟，第 75 s 删除 controller Pod。新 Pod 0.75 s 出现，**3.9 s 拿到 lease**（旧 Pod 退出时释放了 lease），15 s Ready（readiness 初始延迟）。
  负载生成器 979 次请求 0 错误，探针 1,228 次全部 200，20 个 Pod 的 UID 与重启次数不变（`steady-pods-before/after.txt`）。之后新建的 Sandbox 0.97 s Ready。
- 突发创建：负载生成器 `create` 一次建 100 个 Sandbox。基线：0 错误，全部 Ready 25.2 s（p50 12.7 s）。第一个 Sandbox 出现时删除 controller：0 错误，全部 Ready 25.3 s（p50 13.2 s），lease 3.1 s 后被新 Pod 拿到（`burst-*.txt`、`burst-new-controller.log`）。
  100 个创建调用在 0.75 s 内已完成，所以新 controller 是从零开始调和 100 个 Sandbox；没有 admission webhook，API 写入不受 controller 停机影响。

### 4.2 router（`f-router.sh`，`results/f-router-20261202t055052`）

方法：10 个沙箱。全程负载生成器以 8 条 TLS 连接循环 `sleep 10; echo done`；探针每 0.2 s 一次。每个事件前再发起：两路 300 MiB 上传与两路 300 MiB 下载（限速 10 MB/s，约 30 s），
一条每秒打印的 `Start` 长流（120 s），一条 45 s 后写 `/workspace/marker-<事件>` 的 `Start` 流。

| 事件 | 客户端看到的 | 在途传输 | 长流 / 进程 |
| --- | --- | --- | --- |
| e1 `rollout restart`（新 Pod 9 s 就绪） | 探针 2 次连接错误；exec 0 错误 | 4 路全部成功（200/204，30 s） | tick 流在旧 Pod 关闭时（约 +38 s）`Unavailable: … received prior goaway`；marker 流 45 s 正常结束，文件写入 |
| e2 删一个 Pod | 探针 1 次连接错误；exec 0 错误 | 4 路全部成功 | 走被删 Pod 的 marker 流在 +30 s 被切断（`Unavailable`），**marker 文件没有写出：sandboxd 在流断开时杀掉了进程**；走另一 Pod 的 tick 流不受影响 |
| e3 同时删两个 Pod（7.8 s 后两个新 Pod 可用） | 6.5 s 内探针 33 次连接被拒（几毫秒内失败）；exec 11 s 内 89 次 `grpc:Unavailable` | 4 路全部成功（旧 Pod 仍在优雅关闭） | 两条流在 +31 s 被切断（`Internal: RST_STREAM INTERNAL_ERROR` / `Unavailable`），进程被杀，无 marker |

router 的 `--shutdown-timeout` 为 30 s（`terminationGracePeriodSeconds` 45 s）：关闭期内现有请求可以完成，超过的流被切断。gRPC 客户端收到 GOAWAY 后自动重连，所以新请求几乎不受影响。
所有错误都是 `Unavailable` / `Internal`，没有 5xx 以外的语义；客户端无法区分“router 重启”与“沙箱挂了”。

### 4.3 节点丢失（`f-nodeloss.sh`，`results/f-nodeloss-20261202t055947`）

方法：6 个 Sandbox 在同一 gvisor 节点（`res-loss-6` 设 `failedPodPolicy: Recreate`），`gcloud compute instances delete <节点 VM>`（只限本项目与区域），不先排空。

| 时刻（相对删除开始） | 事件 |
| --- | --- |
| +2.5 s | Node `NotReady`（kubelet 开始关机） |
| +5.6 s | 6 个 Pod `Succeeded`（kubelet 优雅关机，sandboxd 收到 SIGTERM 以 0 退出），**Sandbox `Ready=False/PodSucceeded, Finished=True/PodSucceeded`** |
| +8 s | MIG 自愈 `compute.instances.repair.recreateInstance` |
| +42 s | `gcloud` 删除返回；+44 s MIG 以**同名**新建 VM |
| +76 s | Node 对象被删除，Pod 被回收；controller 以同名新建 Pod，`Finished` 消失（`Ready=False/DependenciesNotReady`） |
| +88 s | 新 VM 注册为同名 Node 并 Ready，Pod 调度上去 |
| +107 s | 6 个 Sandbox 全部 Ready（`events.txt`、`timeline-loss.tsv`、`vm-operations.txt`） |

- 探针中断 98 s：先 503（Pod 已不就绪），之后 502（1.4 s）。
- `Retain` 与 `Recreate` 没有区别：Pod 不是 `Failed` 而是 `Succeeded` 后被删除，controller 走“Pod 不存在 → 新建”。
- 这次的删除被 GCE 当作正常关机，所以 Pod 先 `Succeeded`。硬故障（宿主机掉电）时 Node 会在约 40 s 后 `NotReady`，Pod 要等污点驱逐（默认 300 s）或 Node 对象删除，本测试未覆盖。

### 4.4 sandboxd 崩溃或挂起（`f-sandboxd.sh`，`results/f-sandboxd-20261202t051320`）

sandboxd 是 gvisor-tiny 工作负载容器的主进程（PID 1，uid 1000）。信号从沙箱内部发出（`kubectl exec … kill -<SIG> 1`），相当于 agent 代码可以做的事。每个沙箱各有一个 0.2 s 探针。

| 沙箱 | 信号 | 容器 / Pod | Sandbox | 经 router 的探针 |
| --- | --- | --- | --- | --- |
| `kill`（OnFailure） | SIGKILL | 被杀（137），原地重启 1 次 | 一直 Ready | 512 次全部 200（重启间隙被 router 的拨号重试掩盖） |
| `quit`（OnFailure） | SIGQUIT | Go 运行时退出（2），原地重启 | 一直 Ready | 536 次全部 200；同时在途的 `Start` 流收到 `Internal: RST_STREAM` |
| `term`（OnFailure） | SIGTERM | sandboxd 正常退出（0），**Pod `Succeeded`，不再重启** | **`Finished=True/PodSucceeded`，永久** | 先 9 次 503（约 6 ms），之后 502（每次 1.4 s），不再恢复 |
| `never`（Never + Retain） | SIGQUIT | Pod `Failed` | `Finished=True/PodFailed`，永久 | 首次 3 s 超时，之后 502（1.4 s） |
| `recreate`（Never + Recreate） | SIGQUIT | Pod 被删除并重建，约 9.7 s 后 Ready | 短暂 NotReady | 中断 6.5 s |
| `stop` | SIGSTOP，40 s 后 SIGCONT | 进程挂起，约 9.6 s 后 readiness 失败 | NotReady，SIGCONT 后 3 s 恢复 | 前 3 次请求都是**客户端 3 s 超时**（router 一直等），Pod NotReady 后变 502（1.4 s） |

router 对“Pod 不就绪”是快速失败的（503 / 1.4 s 的 502），但对“Pod 就绪而 sandboxd 不响应”会等到客户端超时或 `--proxy-timeout`（180 s）。

## 5. 安全检查

### 5.1 网络（`s-network.sh`，`results/s-network-20261202t053213`）

来源沙箱（全部 gVisor、gvisor 池、python 镜像里的 sandboxd、root）：`none`/`public`/`allowlist` 用 M0 的按标签策略（`../m0/manifests/c-netpol.yaml`）；
`default` 是 SandboxClaim（模板 `res-net-tpl`，`manifests/net-template.yaml`），得到 controller 托管策略 `res-net-tpl-network-policy`（`managed-policy.yaml`：入站只允许 router，出站 0.0.0.0/0 除去 RFC 1918 与 169.254/16）；
`open` 是直接创建、没有 net-mode 标签的 Sandbox。目标沙箱也是同模板的 SandboxClaim，并多监听 7000 端口。完整矩阵：`net-matrix.tsv`。

| 目标 | none | public | allowlist（1.1.1.1:443） | 托管默认（claim） | 直接创建（无策略） |
| --- | --- | --- | --- | --- | --- |
| 集群 DNS（`kubernetes.default`） | 不通 | 解析 | 解析 | 解析失败（NXDOMAIN 类错误） | 解析 |
| 公网域名解析 | 不通 | 解析 | 解析 | 解析 | 解析 |
| 另一沙箱 Pod 的 8080/9090/7000 | 超时 | 超时 | 超时 | 超时 | 超时（目标的入站策略生效） |
| router Pod 8443/8080、Service 8443 | 超时 | 超时 | 超时 | 超时 | **通** |
| router 9090（指标） | 超时 | 超时 | 超时 | 超时 | 超时（router 自身策略） |
| controller 8080/8081、kube-state-metrics 8080 | 超时 | 超时 | 超时 | 超时 | **通** |
| API server（Service IP、私有端点 10.80.0.2） | 超时 | 超时 | 超时 | 超时 | **通**（`/version` 返回 401） |
| API server 公网端点 | 超时 | 超时 | 超时 | 超时 | 超时（控制面只允许私有访问） |
| kube-dns / node-local-dns 的 53 | 超时 | 通 | 通 | 超时 | 通 |
| kube-dns 10054/10055、node-local-dns 9253 | 超时 | 超时 | 超时 | 超时 | 拒绝 / 拒绝 / **通** |
| 本节点 10250 / 10255 / 22 | 超时 | 超时 | 超时 | 超时 | **通**（`/pods` 401）/ 拒绝 / **通** |
| system 节点 10250 | 超时 | 超时 | 超时 | 超时 | **通** |
| GCE 元数据 169.254.169.254:80 | 超时 | 超时 | 超时 | 超时 | **通**：无头 403；带 `Metadata-Flavor` 取 SA email 200（`pranalab-dev-agent-sandbox.svc.id.goog`），**取 token 200**；`kube-env` 404 |
| Filestore 2049/111（未挂载） | 超时 | 超时 | 超时 | 超时 | **通** |
| 公网 1.1.1.1:443 / 8.8.8.8:443 | 超时 | 通 / 通 | 通 / 超时 | 通 / 通 | 通 / 通 |

- 托管默认策略挡住了所有私网目标，但也挡住了集群 DNS；公网域名仍能解析而 `kubernetes.default` 报“Name or service not known”。答复来自哪里本次没有确认，网关若需要集群内名字解析要另放行 DNS。
- 托管策略与 M0 的 `public` 模式基本等价，只差 DNS 规则。
- `results/s-network-20261202t051647-direct-default` 是第一次运行，当时“默认”来源和目标都是带 `sandbox-template-ref-hash` 标签的**直接** Sandbox，结果与 `open` 列完全一样，这正是发现 1 的证据（`pod-policy-labels.txt` 显示 Pod 上没有该标签）。

### 5.2 凭据与其他 Pod 的数据（同一目录 `creds-*.txt`）

- 没有 ServiceAccount token：`/var/run/secrets` 不存在，Pod `automountServiceAccountToken=false`。
- 环境变量只有 `KUBERNETES_*`、镜像自带变量；没有云凭据文件（`~/.config/gcloud`、`~/.aws`、`~/.kube`、`/etc/kubernetes`、`/var/lib/kubelet` 都不存在）。
- `/proc` 只能看到本容器的进程（sandboxd 与本次 exec）；`/proc/1/root` 就是容器自己的根；挂载表里只有 overlay、9p（`/etc/hosts` 等）和 tmpfs，没有宿主路径、容器运行时 socket 或 `/var/log/pods`；`/dev` 里没有块设备。
- 唯一的凭据路径是元数据服务：直接创建的沙箱能拿到 Workload Identity 联邦访问令牌（见 5.1）。结果文件里的令牌已在写入前脱敏（`s-probe.py` 只记录 `access_token redacted`）。

### 5.3 router 鉴权（`s-router-authz.sh`）

部署的 router（`--authz-mode=tokenreview --authz-tokenreview-require-token=true`），`results/s-router-authz-20261202t051649/authz-results.tsv`：

| 请求 | 结果 |
| --- | --- |
| 客户端自己的 SA token | 200 |
| 无 token / 非 JWT / 改一个字符的 JWT | 401 |
| `res-norights`（零 RBAC，`norights-can-i.txt`）的 token，访问 A、访问 B | 200、200 |
| 同一 token `PUT` 到 B 的文件 | **204，写入成功**（之后在 B 的目录里看到 `written-by-norights.txt`） |
| 同一 SA 的 token，audience 为 `not-the-apiserver` | 401 |
| 删除 SA 后立即 | **200**（决策缓存 `--authz-tokenreview-ttl` 30 s） |
| 删除 SA 35 s 后 | 401 |

scoped-token v2：用 `scoped-router/helmfile.yaml.gotmpl` 在独立命名空间 `res-scoped-router` 部署第二个 router（1 副本、明文 8080、`--cache-namespace=sandbox-poc`、
`--authz-mode=scoped-token`、验证密钥 ConfigMap），密钥对由 `mint/`（以 v1.0.12 源码编译）临时生成。`results/s-router-authz-20261202t053213/authz-results.tsv`：

| 请求 | 结果 |
| --- | --- |
| 无 token / Kubernetes JWT | 401 / 401 |
| A 的 sandbox 级 token → A | 200 |
| A 的 token → B | 403 |
| 精确 token（GET 8080 `/v1/files/`）同一请求 / 换路径 / 换方法 | 200 / 403 / 403 |
| 把 payload 改成 B、保留 A 的签名 | 401 |
| 改签名一个字符 / 另一密钥签的 token / 把 kid 换成已知 kid | 401 / 401 / 401 |
| A 的 token 加 `X-Sandbox-Pod-IP: <B 的 IP>` | 403 |
| 12 s 有效期的 token：使用时 / 15 s 后 | 200 / 401 |
| 删除 A 再以同名重建（新 UID）后用旧 token | 403 |

第一次 part 2（`…052932-part2-first`）里 3 s 的 token 在使用前就已过期，所以“未过期”对照无效，已改为使用前签发 12 s 并重跑。临时 router、命名空间、密钥 ConfigMap 和本地密钥已全部删除（`scoped-removed.txt`）。

### 5.4 sandboxd 认证（`s-sandboxd-auth.sh`，`results/s-sandboxd-auth-20261202t053223`）

sandboxd 以 `--auth-token-sha256=<随机 token 的摘要>` 启动；`manifests/direct-ingress.yaml` 放行 router 与测试客户端。

| 路径 | 无 token | 错 token | 对的 token |
| --- | --- | --- | --- |
| 经 router，REST `/v1/files/`（`X-Sandboxd-Token`） | 401 `UNAUTHENTICATED` | 401 | 200 |
| 经 router，只靠 `Authorization`（被 router 去掉） | 401 | — | — |
| 经 router，gRPC `Execute`（`x-sandboxd-token`） | `Unauthenticated`（反射也被拒） | `Unauthenticated` | 成功，`exec-ok`、uid 1000 |
| 直连 Pod IP，REST（`Authorization: Bearer` 或 `X-Sandboxd-Token`） | 401（`/v1/metadata` 也是） | 401 | 200 |
| 直连 Pod IP，gRPC | `Unauthenticated` | `Unauthenticated` | 成功 |
| `/v1/health` | 200（设计如此，给 readiness） | | |

Pod 参数和 `/proc/1/cmdline` 里只有摘要，环境变量里没有 token。第一次运行（`…051651-first`）失败是测试自身问题：直接 Sandbox 没有托管策略，
测试策略只放行了客户端，于是把 router 挡在外面（这也印证了发现 1），且 gRPC 请求体字段写错；已修正后重跑。

### 5.5 gVisor 隔离（`results/s-network-20261202t053213/gvisor-*.txt`）

在 root（python 镜像、默认能力）与 uid 1000（gvisor-tiny，drop ALL）两种沙箱里：

| 检查 | root | uid 1000 |
| --- | --- | --- |
| `uname` / `dmesg` | `4.19.0-gvisor`；gVisor 伪启动日志 | 同 |
| 能力集 | `CapEff 00000000a80405fb`（无 `NET_RAW`、`SYS_ADMIN`、`SYS_MODULE`） | 全 0 |
| `finit_module`/`init_module`、`bpf`、`kexec_load`、`ptrace(1)`、`reboot`、`swapon` | 全部 `EPERM`（`perf_event_open` 为 `ENODEV`） | 同 |
| 原始套接字（ICMP、TCP、`AF_PACKET`） | `EPERM` | `EPERM` |
| `mount -t tmpfs` / `mount -t proc` | permission denied | must be superuser |
| `unshare -m` / `unshare -U -r` | `EPERM` / 成功（gVisor 内部的用户命名空间） | 同 |
| `/proc/sys` 写入、`/dev/kmsg`、`/dev/mem`、`/proc/kallsyms` | 拒绝 / 不存在 | 同 |
| 进程与网卡 | 只看到本容器进程；`/proc/net/dev` 只有 `lo`、`eth0`；无 `/sys/class/net` | 同 |
| 其他 | `/dev/fuse` 存在（gVisor 内部 FUSE）；`chroot /proc/1/root` 成功但那就是容器自己的根 | chroot 被拒 |

## 如何运行

```sh
export KUBECONFIG=<当前 context 为 PoC 的 kubeconfig>
cd pranalab/tests/resilience
./n-settings.sh            # 3.4，只读
./n-drain.sh               # 3.1、3.2
./n-autoscaler.sh          # 3.3，需 gvisor-swap 池空闲，约 15 分钟
./f-controller.sh; ./f-router.sh; ./f-nodeloss.sh; ./f-sandboxd.sh   # 4.x，前三个会中断共享组件，单独跑
./s-network.sh; ./s-router-authz.sh; ./s-sandboxd-auth.sh            # 5.x，可并行
./cleanup.sh               # 删除所有 m0.pranalab.ai/test=resilience 对象与临时 router，uncordon，等两个沙箱池回到 0
```

| 文件 | 内容 |
| --- | --- |
| `lib.sh` | 复用 `../m0/lib.sh`（context 检查、镜像、`render`）；`tiny_sandbox`（按 gvisor-tiny 模板生成直接 Sandbox）、`res_client`、探针、`grpc_bg`、负载生成器 Job、时间线 |
| `client/` | 在测试客户端 `res-client` 里运行的脚本：`probe.py`（毫秒时间戳的探针）、`tools.sh`（gRPC 长流、上传下载） |
| `manifests/` | 客户端、PDB、NetworkPolicy、暖池/claim、网络测试模板，`${VAR}` 由 `rrender` 替换 |
| `s-probe.py` | 沙箱内的网络探测（TCP、HTTP、DNS），令牌脱敏 |
| `mint/` | 生成 Ed25519 密钥对并签发 scoped-token v2；`s-router-authz.sh` 在 v1.0.12 源码里编译它 |
| `scoped-router/` | 临时 scoped-token router 的 helmfile |

经 router 的流量都来自 system 池上的 `res-client`（curl、grpcurl、python 三个容器），用自身的投射 SA token 通过 TokenReview，模拟未来的网关。
exec 负载复用 scale 测试的负载生成器镜像（`../scale/loadgen`），以 `res-loadgen` 身份在 system 池上运行。

## 清理

`cleanup.sh`（`results/cleanup-*`）删除了所有带 `m0.pranalab.ai/test=resilience` 的对象（Sandbox、SandboxClaim、SandboxWarmPool、SandboxTemplate、Pod、Job、PDB、
NetworkPolicy、ConfigMap、ServiceAccount、Role），确认临时 router 的命名空间与 `sandbox-poc` 中的 Role/RoleBinding 不存在，并等到两个沙箱池回到 0 节点。
4.3 中删除的 VM 已由 MIG 以同名重建，之后随沙箱删除被 autoscaler 缩掉。router 在 4.2 中被 `rollout restart` 过一次，镜像和参数不变（Deployment 多了 `kubectl.kubernetes.io/restartedAt` 注解）。
没有修改任何 helmfile 值，所以不需要 `helmfile sync` 回滚。最终状态见 `results/cleanup-*/nodes-final.txt` 与 `system-pods-final.txt`。
