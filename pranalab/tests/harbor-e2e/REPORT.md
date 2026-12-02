# Harbor 真实 trial 端到端：Terminal-Bench 2.0 oracle 在 gVisor 上（仅验证）

测试时间：2026-12-02 02:05–04:44 UTC。集群 `gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox`，命名空间 `harbor-poc`，
沙箱池 `gvisor`（c4-standard-8，0–5 节点）。本次没有改动 Harbor、上游 Harbor 集成（adapter）、agent-sandbox 组件、OpenTofu 或 GKE 配置，
只做了安装和配置：一个命名空间、上游的 Role、一条补充 NetworkPolicy，以及本目录的脚本。原始输出在 `results/`（已 git-ignore）。

## 结论

| 项目 | 结果 |
| --- | --- |
| 全量 89 个任务，oracle agent，首次尝试 | **76/89 通过（85.4%）**；对 gVisor 嫌疑任务重跑一次后 77/89 |
| 失败 13 个的归类 | 任务侧（oracle 或外部依赖已坏、测试缺陷）9；任务资源不足（OOM 1、CPU 超时 1）2；偶发超时 1；**gVisor 不兼容 1** |
| 确认的 gVisor 不兼容 | 1 个：`path-tracing-reverse`。gVisor 在 `/tmp` 挂独立 tmpfs，`rename("mystery", "/tmp/mystery")` 返回 `EXDEV`；runc 下通过 |
| 环境启动时间（Harbor 计时的 `start()`） | p50 15.1 s，p90 78.5 s，最大 168.8 s；热节点上约 3–10 s，冷扩容节点约 60–110 s |
| pod exec 路径（并发 20） | 89 个 trial 中 0 个因 exec 出错；exec 就绪 p50 0.4 s；额外探测 877 次 `true`：p50 0.4 s，p99 ≤1.5 s，2 次 500 握手错误 |
| 镜像拉取 | 无失败、无 Docker Hub 限流；252 次拉取共约 140 GB，单个最大 8.8 GB，拉取时间 p50 2.6 s、最大 27 s |
| 按原样能否跑通 | **不能**。需要三处配置变通（下节），三处都出在上游集成：Harbor 版本约束、DNS 出站规则、凭据刷新 |

上游集成本身跑通真实任务不需要改代码，但按 README 原样做会撞上三个问题：

1. **Harbor 版本。** 集成的 `preflight()` 不接受 Harbor ≥0.26 传入的 `kwargs`（Harbor `26f95e0e`，#4114），PranaLabs fork（0.27.0）一启动就
   `TypeError: AgentSandboxEnvironment.preflight() got an unexpected keyword argument 'kwargs'`（`results/fork027-preflight.log`）。
   只能用 PyPI `harbor==0.25.0`。集成的 `harbor>=0.25,<1` 约束过宽。
2. **NodeLocal DNSCache 下 DNS 不通。** `network=dns-public` 的出站规则只放行 `k8s-app=kube-dns` 的 Pod，本集群开启了 NodeLocal
   DNSCache，Pod 的 DNS 由同节点的 `node-local-dns` 应答，被策略丢弃。第一次冒烟 5/5 全部失败
   （`Temporary failure resolving 'archive.ubuntu.com'`，`results/smoke1-nodns.log`）。加一条放行 `node-local-dns:53` 的命名空间策略
   （`manifests/dns-node-local.yaml`，与 M0 C1 相同的选择器）后恢复。上游 README 的排障建议也是这样做。
3. **凭据不刷新。** 集成的 asyncio Kubernetes 客户端（SDK 的 claim 操作）只在启动时读一次 `gke-gcloud-auth-plugin` 的 token，
   之后不刷新；而插件给的是 gcloud 缓存里剩余寿命不定的 token。token 过期后所有 claim 调用 401，claim 留在集群里
   （冒烟 1 留下 3 个，b2 留下 3 个，日志中 24 次 `(401) Unauthorized`）。pod exec 走同步客户端（`kubernetes` 的 kubeconfig 加载器为 exec 插件设置了 `refresh_api_key_hook`），token 过期后的 exec、上传、下载都成功（如 b2 的 `caffe-cifar-10`、`compile-compcert` 在 03:15 之后完成并通过），所以**没有 trial 的结果因此改变**。
   变通：`run.sh` 每次开跑前清空 gcloud access token 缓存和 kubeconfig 旁的插件缓存，确认 token 至少剩 55 分钟，再把每个 Harbor 进程控制在一小时内（分三批）。
   超过一小时的单个 Harbor 作业仍会漏删 claim，需要 `cleanup --claims`。

另外两点是环境限制而不是缺陷：GKE DNS endpoint 不接受 ServiceAccount token，所以 Harbor 以操作者身份运行，Role 只能用
`kubectl auth can-i --as` 验证（全部所需动词为 yes，`results/rbac-can-i.tsv`）；每个任务申请 `ephemeral-storage: 10Gi`，节点可分配约 43.8 GiB，
**每节点最多 4 个 trial**，5 节点上限约 20 并发，这是本池先碰到的资源上限（CPU 申请最高 28.4/37.6，内存 57/129 GiB）。

## 环境与版本

| 组件 | 版本 |
| --- | --- |
| 集群 | GKE 1.36.5-gke.2370000，COS（内核 6.12.113），containerd 2.2.7，Dataplane V2，NodeLocal DNSCache |
| 沙箱池 | `gvisor`：c4-standard-8，每节点 7.51 CPU / 25.9 GiB / 43.8 GiB ephemeral 可分配，hyperdisk-balanced 100 GB，`maxParallelImagePulls: 2`，无 Image Streaming。`gvisor-swap` 本次未用（全程 0 节点） |
| gVisor | GKE Sandbox；Pod 内 `uname -r` 为 `4.19.0-gvisor`，`MemTotal` 等于 Pod 内存 limit |
| agent-sandbox | controller、router v1.0.12（`pranalab/images.lock.yaml`），extensions 开启 |
| Harbor 集成 | `k8s-agent-sandbox-harbor` 上游 main `60c2c9dc`（v1.0.12 tag 中没有该集成，`bc731ac9` #2125 才加入），版本号 `1.0.13.dev51+g60c2c9dc0` |
| Python SDK | `k8s-agent-sandbox` 1.0.12（PyPI），`kubernetes` 37.0.3，`kubernetes-asyncio` 36.1.0 |
| Harbor | **上游 PyPI `harbor==0.25.0`**，Python 3.13，新建 venv。不用 PranaLabs fork（0.27.0）的原因见结论第 1 点 |
| 数据集 | `terminal-bench@2.0`，89 个任务，均有预构建镜像（`alexgshaw/*:20251031`，Docker Hub） |

## 方法

- `setup.sh`：建 `harbor-poc`（PSA `baseline`）、上游 Role（`examples/harbor-terminal-bench/deploy/rbac.yaml`，绑定到 ServiceAccount
  `harbor-runner`）、DNS 补充策略，并用模拟身份逐一检查 Role 的动词。清单在 `manifests/`。
- `run.sh JOB N [harbor 参数]`：刷新 token 后运行
  `harbor run -d terminal-bench@2.0 -a oracle -n N -k 1 -e k8s_agent_sandbox_harbor:AgentSandboxEnvironment`，
  `--ek namespace=harbor-poc kube_context=<PoC> runtime_class=gvisor node_selector=cloud.google.com/gke-nodepool=gvisor
  tolerations=[sandbox.gke.io/runtime=gvisor:NoSchedule] network=dns-public warm_replicas=0 ready_timeout_s=900`。
  其余集成选项为默认值：CPU 和内存 limit 等于任务申请（`*_limit_multiplier=1.0`）。同时记录 Pod 和事件的 watch，以及 `monitor.py`
  每 15 s 的节点数、申请与实际用量、和对最多 3 个运行中沙箱的 `true` exec 探测（与集成相同的 websocket pod exec API）。
  `he_guard` 要求 `KUBECONFIG` 的当前 context 必须是 PoC，Harbor 也显式传 `kube_context`。
- 冒烟：5 个任务（`regex-log`、`chess-best-move`、`log-summary-date-ranges`、`polyglot-c-py`、`sqlite-with-gcov`），`-n 5`。
- 全量：`batches.sh` 把 89 个任务轮转分成三批，避开 token 的一小时寿命：b1 20 个 `-n 8`，b2 35 个 `-n 20`，b3 34 个 `-n 20`。
  三批都从冷池（或刚缩容的池）开始，`warm_replicas=0`，每个 trial 冷建 Pod。
- 失败复核：每个可能与 gVisor 有关的失败，在 gVisor 上重跑一次（`rerun-gvisor-n3`），并用 `runc-check.sh` 在 `system` 池（runc，
  e2-standard-4）起一个同镜像、同内存 limit、CPU limit 相同的一次性 Pod，按 Harbor oracle 的方式上传 `solution/`、运行 `solve.sh`，
  再上传 `tests/`、运行 `test.sh`，读 `reward.txt`，结束后删除 Pod 和它的 NetworkPolicy。脚本在 Pod 内后台运行，`kubectl exec` 只做短轮询。
  system 池 CPU 较慢（e2 对 c4），所以 runc 对照只比较对错，不比较速度。
- 汇总：`report.py`（每个 trial 一行，关联 Pod 的节点、拉取时间、OOM/驱逐）和 `aggregate.py`（通过率、分位数、每批的池用量与 exec 探测）。

## 结果

### 每批

| 作业 | 任务 | 并发 | 通过 | 用时 | 节点（最大） | 运行中 Pod（最大） | CPU 申请 / 实用（最大） | 内存申请 / 实用（最大） | 环境启动 p50 / p90 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `smoke2` | 5 | 5 | 5 | 1 m | 2 | 5 | 4.0 / – | 4.9 / 3.0 GiB | 3.3 / 3.3 s |
| `full-b1-n8` | 20 | 8 | 18 | 32 m | 3 | 9 | 17.5 / 7.7 | 36.2 / 11.0 GiB | 8.6 / 33.4 s |
| `full-b2-n20` | 35 | 20 | 26 | 62 m | 5 | 19 | 28.4 / 11.4 | 57.1 / 14.1 GiB | 65.0 / 84.9 s |
| `full-b3-n20` | 34 | 20 | 32 | 9 m | 5 | 18 | 27.4 / 12.5 | 55.1 / 15.2 GiB | 11.9 / 64.6 s |
| **全量合计** | **89** | | **76（85.4%）** | | | | | | **15.1 / 78.5 s** |
| `rerun-gvisor-n3` | 3 | 3 | 1 | 15 m | 1 | 4 | 4.5 / 2.1 | 7.4 / 3.2 GiB | 8.8 / 11.7 s |

b2 用时 62 分钟是因为 `fix-ocaml-gc` 的 verifier 卡满 3600 s；其余 trial 在 30 分钟内结束。b3 有一半任务的镜像已在 b2 的节点上，启动更快。

### 时间分位（89 个 trial）

| 指标 | p50 | p90 | p99 | 最大 |
| --- | --- | --- | --- | --- |
| 环境启动（Harbor `environment_setup`） | 15.1 s | 78.5 s | 113.6 s | 168.8 s |
| 其中 claim Ready（集成日志） | 13.0 s | 76.0 s | 111.6 s | 166.2 s |
| 其中 exec 就绪探测 | 0.4 s | 0.4 s | 0.7 s | 0.8 s |
| 镜像拉取（kubelet `Pulled`） | 2.6 s | 10.4 s | 23.9 s | 27.1 s |
| 整个 trial | 73.5 s | 242.3 s | 2036 s | 3623 s |

环境启动的长尾来自节点扩容，不是拉取：28 个 trial 的 claim Ready 超过 50 s，它们都在等新节点（`TriggeredScaleUp`、
`Insufficient ephemeral-storage`），新节点就绪约 50–60 s，镜像在 c4 节点上经 Cloud NAT 拉取很快。没有 Image Streaming 时 8.8 GB 的镜像也只用了 27 s。

### pod exec 路径

- trial 内：89 个 trial 没有一个因 exec、上传或下载报错。Harbor 的异常只有超时（3）和 OOM 后下载 verifier 目录失败（1）。
- `monitor.py` 在 b1、b2、b3 期间共探测 877 次：p50 0.4 s，p90 0.4–0.6 s，p99 0.6–1.5 s。最大值 12.2 s（b1）和 20.9 s（b2）是单次尖刺，
  出现在节点满载编译时。2 次 `Handshake status 500`，时间与被探测 Pod 的 trial 结束重合，推测是探测打到了正在删除的 Pod。
- 集成的 claim 操作在 token 过期后 401（见结论第 3 点）；exec 本身不受影响。

### 失败分类

| 任务 | 结果 | 类别 | 证据 | 复核 |
| --- | --- | --- | --- | --- |
| `path-tracing-reverse` | reward 0 | **gVisor：文件系统行为** | verifier `os.rename("mystery", "/tmp/mystery")` → `OSError: [Errno 18] Invalid cross-device link` | gVisor 重跑同样失败；**runc 通过（3/3）** |
| `crack-7z-hash` | AgentTimeoutError 900 s | 资源：CPU 超时（任务侧） | oracle 用 John the Ripper 在 1 CPU 上暴力破解，900 s 内没跑完 | gVisor 重跑同样超时；runc（1 CPU limit）也 900 s 超时，当时进度 78% |
| `filter-js-from-html` | DownloadVerifierDirError | 资源：OOM（任务侧） | verifier 期间容器 `OOMKilled`（2Gi limit），之后下载 `/logs/verifier` 失败 | runc 同 2Gi limit 下也在 verifier 199 s 时 OOMKilled。TB 2.1 把它的内存从 4G 提到 8G（2.0 包内实际是 2G） |
| `fix-ocaml-gc` | VerifierTimeoutError 3600 s | 偶发超时 | verifier 重新 clone OCaml、`make -j4`、跑测试；首次在并发 20 下卡满 3600 s，没取回输出 | **gVisor 重跑通过**（verifier 535 s）；runc 通过（837 s） |
| `install-windows-3.11` | reward 0 | 任务测试缺陷 | `pgrep qemu-system` 返回两个 PID，fixture 拼出 `/proc/10820\n10822/cmdline`；其余 3 项通过 | **runc 同样失败**（`10893\n10895`）。TB 2.1 改写了这个测试 |
| `build-pmars` | reward 0 | 任务侧：钉死的包已下架 | `E: Version '1.22.21' for 'dpkg-dev' was not found` | TB 2.1 已修（去掉 pin） |
| `rstan-to-pystan` | reward 0 | 任务侧：钉死的包已下架 | `E: Version '8.5.0-2ubuntu10.6' for 'curl' was not found` | TB 2.1 已修 |
| `make-doom-for-mips` | reward 0 | 任务侧：apt 索引过期 | oracle `apt-get install` 404，clang 没装上，`frame.bmp` 未生成 | TB 2.1 已修（加 `apt-get update`） |
| `mcmc-sampling-stan` | AgentTimeoutError 1800 s | 任务侧：外部依赖漂移 | 未钉版本的 `RcppParallel` 需要 cmake：`RcppParallel requires cmake (>= 3.5); cmake was not found`，`rstan` 装不上 | TB 2.1 已修（"Removed apt or package pin"） |
| `protein-assembly` | reward 0 | 任务侧：oracle 不确定 | `dnachisel ... NoSolutionError`，`/app/gblock.txt` 未生成 | TB 2.1 已修 |
| `qemu-startup` | reward 0 | 任务侧：apt 镜像 404 | VM 已启动（Alpine 登录提示），verifier `apt-get install curl` 在 `bullseye-security` 上 404 | 上游示例在 GKE runc 上记录了同一失败 |
| `qemu-alpine-ssh` | reward 0 | 任务侧：apt 镜像 404 | 同上 | 同上 |
| `build-cython-ext` | reward 0 | 任务侧：测试缺陷 | 10/11 通过，最后一项跑仓库自带测试 `1 failed, 17 passed` | 上游示例在 GKE runc 上记录了同一失败 |

按任务要求的类别计数：镜像拉取 0，调度或资源（仅等待、未失败）0，OOM 1，超时 2（CPU 不足 1、偶发 1），gVisor 下才失败的命令 1，网络 0
（修 DNS 后），集成或 pod exec 0（claim 漏删见上，不影响结果），任务侧不稳定或已坏 9（含 CPU 超时之外的 `mcmc-sampling-stan`）。

`fix-ocaml-gc` 的 runc 对照：通过，verifier 837 s（system 池 e2-standard-4，1 CPU limit）；gVisor 重跑 535 s（c4-standard-8，1 CPU limit）。
gVisor 没有让这个编译加测试的 verifier 变慢，首次的 3600 s 超时是一次性的卡住（没取回输出，原因不明），归为偶发。
第一次 runc 对照用一个长时间没有输出的 `kubectl exec` 跑 verifier，662 s 时被工作站一侧的 `i/o timeout` 切断
（`results/runc-fix-ocaml-gc-*-exec-timeout`），这是工具问题；`runc-check.sh` 之后改为在 Pod 内后台运行脚本、短 exec 轮询退出码。

### 发布的 oracle 基线

Terminal-Bench 没有公布 2.0 的 oracle 通过率。可引用的是：

- [Terminal-Bench 2.1 公告](https://www.tbench.ai/news/terminal-bench-2-1) 说 2.1 修了 2.0 中 28/89 个任务，主因是外部依赖随时间变化；逐任务原因见
  [terminal-bench-2 PR #53](https://github.com/harbor-framework/terminal-bench-2/pull/53)。本次 13 个失败中有 8 个在这 28 个之内：
  `build-pmars`、`rstan-to-pystan`、`make-doom-for-mips`、`protein-assembly`（PR 中明确是 oracle 在 2.0 已坏），
  `mcmc-sampling-stan`（去掉包 pin）、`install-windows-3.11`（测试改写）、`filter-js-from-html`（内存提高）、`crack-7z-hash`（PR 未说明原因）。
- 上游示例 `examples/harbor-terminal-bench/README.md`（agent-sandbox main）在 GKE runc 上跑 10 个任务的 sample，记录了
  `qemu-startup`、`qemu-alpine-ssh`、`build-cython-ext` 三个同样的任务侧失败。
- [Terminal-Bench 仓库](https://github.com/harbor-framework/terminal-bench)建议对新的沙箱环境用 `-k 5` 多跑几次 oracle，并说明维护者在 Modal 上开发任务。

扣除这 11 个有公开记录的任务侧失败，剩下的是 `path-tracing-reverse`（gVisor）和 `fix-ocaml-gc`（偶发，重跑通过）。

## gVisor 特有的不兼容

| 任务 | 失败命令 | 原因 | 证据 |
| --- | --- | --- | --- |
| `path-tracing-reverse` | verifier `tests/test_outputs.py:30` `os.rename("mystery", "/tmp/mystery")`（工作目录 `/app`） | runsc 在 Pod spec 没有 `/tmp` 挂载时自己挂一个 tmpfs：Pod 内 `/proc/mounts` 有 `none /tmp tmpfs`，`stat` 显示 `/` 与 `/app` 为 `dev=36`（overlay），`/tmp` 为 `dev=46`。跨设备 `rename(2)` 返回 `EXDEV`。runc 下 `/tmp` 在根文件系统上，同一设备 | `results/jobs/full-b2-n20/path-tracing-reverse__*/verifier/test-stdout.txt`、`results/jobs/rerun-gvisor-n3/path-tracing-reverse__*`、`results/runc-path-tracing-reverse-*` |

同一行为的另一面（未单独造成失败）：gVisor 下 `/tmp` 是内存 tmpfs，写进 `/tmp` 的数据计入 Pod 内存而不是 ephemeral-storage
（M0 D4 已发现根文件系统同样如此）。`filter-js-from-html` 的 verifier 往 `/tmp/xss_testcases` 写文件，但 runc 下它在 2Gi 也 OOM，
所以这次 OOM 不归 gVisor。

没有发现不支持的系统调用、`/proc` 或 `/sys` 差异导致的失败：编译型任务（`compile-compcert`、`caffe-cifar-10`、`sqlite-with-gcov`、OCaml）、
QEMU 系列（`install-windows-3.11` 的 VM 能启动，`qemu-*` 能进到登录提示）、PyTorch、R、git、网络服务类任务都能在 gVisor 上完成 oracle。

## 对迁移真实任务的含义

1. **单镜像任务基本可以直接迁移。** 89 个 Terminal-Bench 2.0 任务中，按 2.0 包原样只有 1 个因 gVisor 失败，其余失败在 runc 或公开记录中同样存在。
2. **`/tmp` 与根文件系统不在同一设备。** 任务或 verifier 依赖"`/tmp` 与工作目录在同一文件系统"（`rename`、硬链接）时会在 gVisor 下失败。
   Pod spec 改不了这一点：给 `/tmp` 挂 `emptyDir` 仍然是另一个挂载，`rename` 一样 `EXDEV`；runsc 自己挂 `/tmp` 的行为在 GKE Sandbox 上没有开关。
   平台文档应写明 gVisor 下 `/tmp` 是独立的内存 tmpfs（计入 Pod 内存），迁移真实任务时把"往 `/tmp` 移动文件"列为检查项，
   必要时由任务改用 `shutil.move` 或同目录下的临时路径。
3. **上游集成要修三处才能用于生产作业：** 适配 Harbor ≥0.26 的 `preflight(kwargs)`；`dns-public` 的 DNS 规则同时放行 `node-local-dns`；
   asyncio 客户端刷新 exec-plugin 凭据（`kubernetes_asyncio` 有 `refresh_token` 但需要调用方启动），否则任何超过 token 寿命的作业都会漏删 claim、
   之后新建 claim 也会失败。在这些修好之前，PranaLabs 自己的 Harbor fork（0.27）不能直接用这个集成。
4. **容量按 ephemeral-storage 规划。** 每个任务 10Gi，每节点 4 个；要 20 以上并发需要更大的启动盘或更多节点。CPU 实际用量只有申请的 40–45%。
5. **冷启动 p90 约 80 s 来自扩容。** 镜像拉取不是瓶颈（Docker Hub 直拉，无限流）。若需要更快，靠预热节点或 `warm_replicas`，而不是镜像加速。
6. **资源与超时按 2.1 的修订对齐。** 1 CPU / 2G 的任务在 gVisor 和 runc 下都有超时与 OOM，迁移时应采用 Terminal-Bench 2.1 的资源值，
   或用集成的 `memory_limit_multiplier`（上游 `tb2.yaml` 用 2）。

## 运行中遇到的问题与处理

| 时间 | 现象 | 处理 | 记录 |
| --- | --- | --- | --- |
| 02:05 | fork Harbor 0.27 preflight `TypeError` | 改用 PyPI `harbor==0.25.0` | `results/fork027-preflight.log` |
| 02:06–02:22 | 冒烟 1：5/5 因 DNS 失败；最后 3 个 claim 删除 401 | 加 `manifests/dns-node-local.yaml`；`cleanup --claims` | `results/smoke1-nodns.*` |
| 02:58–03:59 | b2：03:15 起 claim 删除 401（token 是 02:15 签发的缓存 token） | `run.sh` 改为清 gcloud 与插件缓存并检查剩余寿命；`cleanup --claims` 删了 3 个 | `results/full-b2-n20.leftover-claims.txt` |
| 03:10 | Orca 重启，终端等待提前返回 | 改为等 `run.sh` 进程退出；b3 推迟到 b2 结束后 | – |
| 03:20 | runc 对照 Pod 留下 NetworkPolicy（`kubectl delete` 参数写错） | 手工删除，修正 `runc-check.sh` | – |
| 04:09 | `run.sh` 的 watch 进程没被 trap 停掉，b3 的事件文件混入了重跑的事件 | 停掉进程，`run.sh` 改为直接后台运行 `kubectl` | `report.py` 按 Pod 名关联，结果不受影响 |

## 如何运行

```sh
export KUBECONFIG=<当前 context 为 PoC 的 kubeconfig>
export HARBOR_VENV=<装了 harbor==0.25.0 和集成的 venv>
#   uv venv -p 3.13 $HARBOR_VENV && uv pip install -p $HARBOR_VENV harbor==0.25.0 <agent-sandbox main>/clients/integrations/harbor
cd pranalab/tests/harbor-e2e
$HARBOR_VENV/bin/harbor download terminal-bench@2.0 -o /tmp/tb2 && cp -r /tmp/tb2/terminal-bench results/tasks
./setup.sh
./run.sh smoke2 5 -i regex-log -i chess-best-move -i log-summary-date-ranges -i polyglot-c-py -i sqlite-with-gcov
./batches.sh batches/b1.txt full-b1-n8 8
./batches.sh batches/b2.txt full-b2-n20 20
./batches.sh batches/b3.txt full-b3-n20 20
./batches.sh batches/rerun.txt rerun-gvisor-n3 3
./runc-check.sh path-tracing-reverse
$HARBOR_VENV/bin/python aggregate.py results/jobs/full-b1-n8 results/jobs/full-b2-n20 results/jobs/full-b3-n20
./cleanup.sh
```

| 文件 | 内容 |
| --- | --- |
| `lib.sh` | context 检查 `he_guard`、`k()`、路径 |
| `manifests/namespace-rbac.yaml` | `harbor-poc` 命名空间、上游 Role、ServiceAccount 与 RoleBinding |
| `manifests/dns-node-local.yaml` | 放行 `kube-dns`/`node-local-dns` 53 端口的补充出站策略 |
| `setup.sh` | 应用清单，模拟身份检查 Role |
| `run.sh` | 刷新 token、运行一个 Harbor 作业、记录 Pod/事件/监控 |
| `batches.sh`、`batches/` | 三批全量与重跑的任务列表 |
| `monitor.py` | 每 15 s 的池用量和 exec 探测 |
| `runc-check.sh` | system 池 runc 对照 |
| `report.py`、`aggregate.py` | 每 trial 表格与汇总 |
| `cleanup.sh` | 集成的 `cleanup --all`、删命名空间、确认无残留、等两个沙箱池回到 0 |

## 清理

04:43 UTC 运行 `cleanup.sh`（`results/cleanup.log`）：集成的 `cleanup --all` 删除 0 个 claim（之前漏删的已用 `--claims` 删掉）、89 个 warm pool、
89 个 SandboxTemplate（随之删除各自的 NetworkPolicy）；再删除 DNS 补充策略、Role、ServiceAccount、RoleBinding 和 `harbor-poc` 命名空间。
之后全集群没有 `harbor-poc` 之外的 SandboxClaim、SandboxWarmPool、SandboxTemplate 或 Sandbox（`sandbox-poc` 中原有的 phase-1 模板与空 warm pool 不属于本次），
runc 对照 Pod 和它们的 NetworkPolicy 也都已删除。两个沙箱池在 04:43 已是 0 节点（最后一个 gVisor 节点在重跑结束约 15 分钟后缩掉）：

```
$ kubectl get nodes -L cloud.google.com/gke-nodepool        # 2026-12-02 04:43:52 UTC
NAME                                     STATUS   ROLES    AGE   VERSION               GKE-NODEPOOL
gke-agent-sandbox-system-2fd285a7-6hf0   Ready    <none>   20h   v1.36.5-gke.2370000   system
gke-agent-sandbox-system-2fd285a7-j1rr   Ready    <none>   20h   v1.36.5-gke.2370000   system
```

本地：gcloud 和插件的 token 缓存只是被清空过，下次调用会重新签发；装 Harbor 的 venv 和下载的数据集在会话临时目录，不在仓库里。

## 附录：89 个 trial

`b1`/`b2`/`b3` 为所在批次；时间单位秒；`pull` 为 kubelet 记录的拉取时间（0 表示节点上已有）。

| 任务 | 批 | 申请 | reward | 结果 | 环境启动 | pull | agent | verifier | 合计 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| adaptive-rejection-sampler | b1 | 1c/2G | 1 | pass | 3.8 | 0.657 | 19.6 | 10 | 35.7 |
| bn-fit-modify | b1 | 1c/2G | 1 | pass | 9 | 5.753 | 31.8 | 14.5 | 57.8 |
| break-filter-js-from-html | b2 | 1c/2G | 1 | pass | 9.6 | 6.349 | 1.9 | 9.9 | 23.9 |
| build-cython-ext | b3 | 1c/2G | 0 | fail | 24.9 | 21.182 | 70.6 | 8 | 105.8 |
| build-pmars | b2 | 1c/2G | 0 | fail | 19.2 | 2.129 | 4.9 | 9.2 | 35.5 |
| build-pov-ray | b3 | 1c/2G | 1 | pass | 14.2 | 5.412 | 22.4 | 18.9 | 58 |
| caffe-cifar-10 | b2 | 1c/2G | 1 | pass | 8.8 | 5.093 | 1080.1 | 23.3 | 1121.4 |
| cancel-async-tasks | b3 | 1c/2G | 1 | pass | 4 | 0.317 | 2 | 23.8 | 31.8 |
| chess-best-move | b2 | 1c/2G | 1 | pass | 75 | 10.323 | 9.3 | 8.6 | 95.1 |
| circuit-fibsqrt | b1 | 1c/2G | 1 | pass | 28.1 | 6.811 | 2.3 | 49.6 | 82.6 |
| cobol-modernization | b1 | 1c/2G | 1 | pass | 8.1 | 2.149 | 4.7 | 6.6 | 21.8 |
| code-from-image | b3 | 1c/2G | 1 | pass | 5 | 0.796 | 2.6 | 8.3 | 18.4 |
| compile-compcert | b2 | 2c/4G | 1 | pass | 72.2 | 2.209 | 1271.6 | 7.3 | 1360 |
| configure-git-webserver | b3 | 1c/2G | 1 | pass | 68.5 | 2.164 | 22.5 | 10.6 | 104.2 |
| constraints-scheduling | b2 | 1c/2G | 1 | pass | 3.9 | 1.145 | 2.1 | 10.9 | 19.1 |
| count-dataset-tokens | b3 | 1c/2G | 1 | pass | 13.3 | 4.96 | 38.4 | 7.3 | 61.3 |
| crack-7z-hash | b2 | 1c/2G | 0 | error: AgentTimeoutError | 81.3 | 4.476 | 900.1 | 7.5 | 992.4 |
| custom-memory-heap-crash | b3 | 1c/2G | 1 | pass | 57.1 | 27.067 | 4.7 | 14.4 | 78.5 |
| db-wal-recovery | b1 | 1c/2G | 1 | pass | 8.1 | 3.059 | 2 | 10.2 | 22.6 |
| distribution-search | b1 | 1c/2G | 1 | pass | 6.1 | 2.596 | 2.2 | 8 | 18.4 |
| dna-assembly | b2 | 1c/2G | 1 | pass | 3.4 | 0.542 | 16.5 | 11.9 | 36.1 |
| dna-insert | b3 | 1c/4G | 1 | pass | 4.6 | 0.771 | 14.1 | 9.2 | 30.3 |
| extract-elf | b2 | 1c/2G | 1 | pass | 83.2 | 10.848 | 2.1 | 10.4 | 98.2 |
| extract-moves-from-video | b3 | 1c/2G | 1 | pass | 44.1 | 1.141 | 2.1 | 13.1 | 61.4 |
| feal-differential-cryptanalysis | b2 | 1c/2G | 1 | pass | 6.4 | 0.755 | 2.3 | 16.9 | 27.7 |
| feal-linear-cryptanalysis | b3 | 1c/2G | 1 | pass | 6.4 | 2.342 | 2.5 | 7.4 | 18.5 |
| filter-js-from-html | b2 | 1c/2G |  | error: DownloadVerifierDirError | 59.7 | 8.139 | 2.2 | 112.9 | 177.2 |
| financial-document-processor | b1 | 1c/4G | 1 | pass | 4.4 | 1.459 | 51.9 | 8.3 | 67.5 |
| fix-code-vulnerability | b1 | 1c/2G | 1 | pass | 22.9 | 4.955 | 2.4 | 5.5 | 33.3 |
| fix-git | b3 | 1c/2G | 1 | pass | 10.2 | 3.66 | 2.1 | 7.7 | 22.2 |
| fix-ocaml-gc | b2 | 1c/2G |  | error: VerifierTimeoutError | 12.1 | 9.141 | 2.1 | 3600.1 | 3622.7 |
| gcode-to-text | b3 | 1c/2G | 1 | pass | 42.8 | 0.768 | 82.2 | 6.2 | 134 |
| git-leak-recovery | b2 | 1c/2G | 1 | pass | 14.2 | 2.077 | 2.3 | 9.3 | 27.9 |
| git-multibranch | b3 | 1c/2G | 1 | pass | 7.4 | 3.99 | 2.1 | 18.1 | 29.7 |
| gpt2-codegolf | b2 | 1c/4G | 1 | pass | 67.8 | 6.153 | 2.1 | 17.8 | 89.9 |
| headless-terminal | b3 | 1c/2G | 1 | pass | 5.4 | 0.905 | 2.1 | 24.3 | 34.1 |
| hf-model-inference | b1 | 1c/2G | 1 | pass | 72.6 | 0 | 20.4 | 8.9 | 104.3 |
| install-windows-3.11 | b1 | 2c/4G | 0 | fail | 34.5 | 23.433 | 287.5 | 24 | 349 |
| kv-store-grpc | b2 | 1c/2G | 1 | pass | 65 | 1.819 | 6.3 | 5.6 | 79.3 |
| large-scale-text-editing | b3 | 1c/2G | 1 | pass | 10.3 | 1.177 | 2 | 80.4 | 94.9 |
| largest-eigenval | b2 | 1c/2G | 1 | pass | 78.7 | 2.174 | 6.6 | 5.6 | 93.2 |
| llm-inference-batching-scheduler | b3 | 1c/2G | 1 | pass | 5.2 | 0.814 | 4.3 | 7.2 | 18.9 |
| log-summary-date-ranges | b2 | 1c/2G | 1 | pass | 66.3 | 0.794 | 19.4 | 7 | 95.4 |
| mailman | b3 | 1c/2G | 1 | pass | 16.6 | 3.253 | 26.5 | 28.3 | 73.5 |
| make-doom-for-mips | b2 | 1c/2G | 0 | fail | 90.4 | 4.29 | 6.8 | 42.7 | 142.2 |
| make-mips-interpreter | b1 | 1c/2G | 1 | pass | 33.3 | 14.896 | 2.4 | 15.8 | 53.6 |
| mcmc-sampling-stan | b1 | 4c/8G | 0 | error: AgentTimeoutError | 7.6 | 4.764 | 1800.1 | 8.5 | 1819.6 |
| merge-diff-arc-agi-task | b3 | 1c/4G | 1 | pass | 5.1 | 0.445 | 11.9 | 8.7 | 28.3 |
| model-extraction-relu-logits | b2 | 1c/2G | 1 | pass | 10.2 | 1.308 | 2.1 | 14.2 | 28.5 |
| modernize-scientific-stack | b3 | 1c/2G | 1 | pass | 29.3 | 5.841 | 2.5 | 12 | 46.3 |
| mteb-leaderboard | b2 | 1c/4G | 1 | pass | 106.1 | 0 | 143.6 | 8.5 | 261.3 |
| mteb-retrieve | b3 | 1c/2G | 1 | pass | 168.8 | 0 | 14.6 | 50.3 | 237.5 |
| multi-source-data-merger | b2 | 1c/2G | 1 | pass | 65.8 | 3.618 | 2.7 | 12.5 | 83.2 |
| nginx-request-logging | b3 | 1c/2G | 1 | pass | 5.1 | 0.863 | 7 | 8.9 | 23.3 |
| openssl-selfsigned-cert | b1 | 1c/2G | 1 | pass | 4.4 | 1.682 | 2.3 | 6.9 | 15.7 |
| overfull-hbox | b1 | 2c/4G | 1 | pass | 7 | 4.032 | 20.1 | 28.9 | 58.7 |
| password-recovery | b2 | 1c/2G | 1 | pass | 10.7 | 1.096 | 2.2 | 10.9 | 26.1 |
| path-tracing | b3 | 1c/2G | 1 | pass | 78.4 | 9.392 | 2 | 19.8 | 102.6 |
| path-tracing-reverse | b2 | 1c/2G | 0 | fail | 71.9 | 4.152 | 2.1 | 10.3 | 86.6 |
| polyglot-c-py | b3 | 1c/2G | 1 | pass | 8.1 | 2.298 | 1.9 | 14.2 | 26.3 |
| polyglot-rust-c | b2 | 1c/2G | 1 | pass | 77.1 | 4.051 | 2 | 13.4 | 94.8 |
| portfolio-optimization | b3 | 1c/4G | 1 | pass | 61 | 4.007 | 55 | 76.9 | 195.1 |
| protein-assembly | b2 | 1c/4G | 0 | fail | 52.9 | 3.742 | 139.9 | 7.8 | 203.1 |
| prove-plus-comm | b1 | 1c/2G | 1 | pass | 22.7 | 16.156 | 2.2 | 10.8 | 38 |
| pypi-server | b1 | 1c/2G | 1 | pass | 5.8 | 2.606 | 40.3 | 8.6 | 57.4 |
| pytorch-model-cli | b3 | 1c/2G | 1 | pass | 5.2 | 0.971 | 51 | 64.1 | 122.9 |
| pytorch-model-recovery | b2 | 1c/2G | 1 | pass | 81.6 | 0 | 8.1 | 55.1 | 147.6 |
| qemu-alpine-ssh | b3 | 1c/4G | 0 | fail | 15.1 | 10.784 | 66.3 | 5.6 | 89.2 |
| qemu-startup | b2 | 1c/4G | 0 | fail | 90.1 | 12.971 | 63.9 | 4 | 160.3 |
| query-optimize | b3 | 1c/2G | 1 | pass | 6.9 | 1.601 | 2.8 | 485.1 | 497 |
| raman-fitting | b2 | 1c/2G | 1 | pass | 72.2 | 4.816 | 14.2 | 8.8 | 98.1 |
| regex-chess | b3 | 1c/2G | 1 | pass | 5.8 | 1.182 | 2.2 | 274.8 | 285.2 |
| regex-log | b1 | 1c/2G | 1 | pass | 3.3 | 0.461 | 1.9 | 13.2 | 20.8 |
| reshard-c4-data | b1 | 1c/2G | 1 | pass | 25.4 | 21.335 | 1.9 | 126.3 | 155.7 |
| rstan-to-pystan | b2 | 4c/8G | 0 | fail | 27.7 | 1.033 | 12.5 | 7.9 | 52.1 |
| sam-cell-seg | b3 | 1c/4G | 1 | pass | 24.6 | 8.046 | 53.4 | 59.6 | 140.1 |
| sanitize-git-repo | b2 | 1c/2G | 1 | pass | 11.5 | 1.849 | 2.6 | 7.7 | 24.1 |
| schemelike-metacircular-eval | b3 | 1c/2G | 1 | pass | 66.2 | 1.981 | 2 | 129.8 | 200.2 |
| sparql-university | b2 | 1c/2G | 1 | pass | 9 | 1.539 | 1.9 | 12.2 | 25.3 |
| sqlite-db-truncate | b3 | 1c/2G | 1 | pass | 4.1 | 1.261 | 2.1 | 8.1 | 16.3 |
| sqlite-with-gcov | b2 | 1c/2G | 1 | pass | 3.9 | 0.576 | 39.6 | 10.3 | 56.2 |
| torch-pipeline-parallelism | b1 | 1c/4G | 1 | pass | 25.6 | 2.733 | 1.9 | 78.5 | 108.1 |
| torch-tensor-parallelism | b1 | 1c/4G | 1 | pass | 25.8 | 3.642 | 1.9 | 110 | 140.2 |
| train-fasttext | b3 | 1c/4G | 1 | pass | 58.5 | 7.642 | 113.2 | 13.8 | 188.3 |
| tune-mjcf | b2 | 1c/2G | 1 | pass | 74.2 | 2.153 | 2 | 24.3 | 102.9 |
| video-processing | b3 | 1c/2G | 1 | pass | 12.4 | 4.99 | 1.9 | 13.7 | 30.5 |
| vulnerable-secret | b2 | 1c/2G | 1 | pass | 5.9 | 2.967 | 2 | 7.4 | 17.5 |
| winning-avg-corewars | b3 | 1c/2G | 1 | pass | 11.4 | 7.231 | 1.9 | 9.6 | 25.3 |
| write-compressor | b2 | 1c/2G | 1 | pass | 86.1 | 7.274 | 32.1 | 11.7 | 132.3 |
