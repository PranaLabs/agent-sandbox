# M0：已部署 agent-sandbox 的支持边界（仅验证）

测试时间：2026-12-01 17:43–18:25 UTC。集群 `gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox`，命名空间 `sandbox-poc`，
agent-sandbox v1.0.12（controller、router、sandboxd 均为 `images.lock.yaml` 中的镜像），GKE 1.36.5，Dataplane V2，
沙箱池 `gvisor`（c4-standard-8）与 `gvisor-swap`（c4-standard-8-lssd），PoC Filestore `agent-sandbox`（BASIC_HDD，1 TiB，`10.89.0.2:/sandbox`）。

本次没有改动 controller、router、sandboxd、OpenTofu 或 GKE 配置，只写了手工清单和脚本。原始输出在 `results/`（已 git-ignore），
每节列出对应目录。所有脚本经 `lib.sh` 的 `m0_guard` 检查：kubeconfig 的当前 context 必须是 PoC，否则退出。

## 边界总表

| 能力 | 现状 | 证据 | 对网关的含义 |
| --- | --- | --- | --- |
| A1 gVisor 挂 Filestore（CSI 静态 PV、inline `nfs`、`subPath`、只读） | 直接支持 | `a-nfs-20261201t175042/a1-*` | 四种挂法都可读写/只读。gVisor 内显示为 9p（gofer），`df` 正常 |
| A1′ 挂 CSI 静态 PV 的 Pod 从 0 节点扩容 | **需变通** | `a-scaleup-20261201t175501` | CSI PVC 的 Pod 不触发 autoscaler 扩容（`NotTriggerScaleUp`），inline `nfs` 可以。网关用 inline `nfs` 卷 |
| A2 uid 1000 写产物、跨沙箱/runc 看到的属主 | 需变通 | `a2-*` | Filestore 不做 root squash，uid/gid 原样落盘。目录须先由 worker 建好并 `chown 1000:1000`，否则 uid 1000 写入 `Permission denied` |
| A3 `subPath`/只读挂载逃逸 | 直接支持（未能逃逸） | `a3-*` | 沙箱内的 `..`、符号链接在容器自己的视图内解析；kubelet 拒绝指向符号链接的 `subPath`（`CreateContainerConfigError`）；只读挂载 `EROFS`；无 `mount` 权限 |
| A4 rename 原子性、fsync、硬链接、1 GiB 文件、`df` | 直接支持 | `a4-*` | 5,496 次读无撕裂；fsync 1.5 ms；1 GiB 写 122 MB/s（runc 117 MB/s） |
| A4′ `flock`/`fcntl` 锁跨沙箱 | **不支持** | `a-locks-20261201t175211` | 锁只在同一沙箱内有效；另一沙箱、runc Pod 都能同时拿到同一把锁。依赖 NFS 锁跨 trial 协调的任务会出错 |
| A5 100 并发读 2,400 文件（~97 MB） | 需变通（慢） | `a5-n*` | 单个：gVisor 1.89 s，runc 1.34 s。50 并发：12.4 s 对 4.0 s。100 并发（同一节点）：42.2 s 对 6.6 s。无挂载失败。并发高时 gVisor 是 runc 的 3–6 倍 |
| B1 多容器、`localhost` 与 `hostAliases` 互访 | 直接支持 | `b-multi-20261201t181221/b1-*` | 共享 netns，`localhost` 和别名都通 |
| B1′ 含 `_` 的服务名 | **不支持（需改名）** | `b1-underscore-alias.txt` | Sandbox CRD 接受，但 controller 建 Pod 时被 API 拒绝，Sandbox 停在 `Ready=False InvalidConfiguration`。网关须把 `_` 映射成 `-` |
| B2 启动顺序（原生 sidecar + `startupProbe`） | 直接支持 | `b2-order-20261201t182117`、`b2-order.tsv` | 主容器在 sidecar 健康后才启动（慢 sidecar 20 s → agent 晚 20 s）；sidecar 永不健康时 Pod 一直 Pending，controller 不判超时 |
| B3 两个容器绑定同一端口 | 不支持（按 Linux 语义失败） | `b3-ports.txt` | 后者 `EADDRINUSE` 退出；`Never` 下停在 Error，`Always` 下 CrashLoop；Sandbox `Ready=False` |
| B4 每容器内存 limit | **不支持** | `b4-*` | 三个容器都看到 `MemTotal` = Pod 合计（1.75 GiB）；单容器超出自身 limit 不会被杀；超出 Pod 合计时**全部容器**一起 `OOMKilled`，Pod `Failed`，Sandbox `Finished=True` |
| B5 共享 `/dev/shm`、共享 workspace | 直接支持 | `b5-*` | memory `emptyDir` 挂 `/dev/shm` 可跨容器共享；postgres 的 POSIX 共享内存正常 |
| B6 选定容器 exec/传文件 | 需变通 | `b6-*` | `kubectl exec -c` 可进任一容器。sandboxd 只服务它所在的容器：每个服务容器都要注入一份 sandboxd（高位端口），router 按 `X-Sandbox-Port` 转发 |
| B7 停一个服务、其它继续 | **需变通** | `b7-*` | 普通容器退出后 Pod 变 NotReady，**router 拒绝整个沙箱**（502/Unavailable），只有带 `X-Sandbox-Pod-IP` 才能绕过；sidecar 被杀会自动重启，停不住。可行做法：服务进程不是容器主进程，由 exec 起停 |
| B8 controller 对多容器的行为 | 直接支持（有注意点） | `b8-*`、`b4-*` | 不改写多容器 spec；`Ready` 要求所有容器 Ready；`failedPodPolicy: Retain` 下任一容器退出 Pod 仍 Running，全部退出才 `Finished=True` |
| C1 每沙箱 `none`/`public`/`allowlist`（创建时打标签） | 直接支持 | `c-netpol-20261201t180004/c1-*` | 三种模式均按预期放行/拦截，含 DNS、元数据服务、API server、集群服务 |
| C2 运行时切换模式（改 Pod 标签） | **需变通（慢）** | `c2-switch.tsv` | 生效需 8–31 s（gVisor 与 runc 相同），远超 3 s 目标。controller 保留只在 Pod 上的标签；podTemplate 中的标签被改 Pod 会 350 ms 内被还原；改 podTemplate 标签 0.9 s 同步到 Pod |
| C3 切到 `none` 时已有连接 | 不保留 | `c3-*` | 已建立的 TLS 连接在新策略生效时同时被切断 |
| C4 域名白名单（`FQDNNetworkPolicy`） | 不支持 | `c4-*` | 集群未开启，无 CRD。本次未启用 |
| C5 各模式下 router→sandboxd | 直接支持 | `c5-*` | 入站策略放行 router 后，四种模式 exec 都成功 |
| D1 切换用户（`su`/`setpriv`/`runuser`） | 直接支持（需 root 容器） | `d1-user-20261201t180115` | sandboxd 镜像（Debian 12）、python（Debian 13）、Ubuntu 24.04 中三者都可用，经 router 调 sandboxd 也可。非 root 容器不能切 |
| D2 文件传输上限 | 需变通 | `d2-transfer-20261201t180740` | 单文件 4 GiB 上传/下载成功（~180 MB/s）。**上限是 router 的 `--proxy-timeout=180s`（整次请求）**：节点繁忙时 2–4 GiB 下载在 180 s 处被截断。`extract=tar` 限制与文档一致，超限返回 413 且**留下已解出的文件** |
| D3 大镜像冷拉（无 Image Streaming） | 需变通 | `d3-bigimage-20261201t180217` | 3.3 GB（压缩）镜像：新节点从创建到 Ready 111 s（扩节点 ~50 s + 拉取 50 s）；热节点 1 s |
| D4 超出 `ephemeral-storage` | 需变通 | `d4-ephemeral-20261201t180521` | 写 `emptyDir` 超限 → kubelet 驱逐（≤51 s），Sandbox `Finished=True PodFailed`；**写根文件系统不计入 ephemeral-storage**，而是计入内存（gVisor rootfs overlay 在内存中） |
| D5 Pod Snapshot 快照/挂起/恢复 | **不支持（现状）** | `d5-snapshot-20261201t181055` | `PodSnapshotManualTrigger` 两次都失败：`runsc error: exit status 128`。挂起/恢复本身可用（1–2 s），但是冷启动，内存状态丢失 |

## 三个最关键的限制

1. **同一 Pod 内没有逐容器内存隔离（B4）。** gVisor 每个 Pod 一个 Sentry，所有容器看到 Pod 合计的 `MemTotal` 和 `memory.max`，
   单个服务超出自己的 limit 不会被杀；Pod 合计超限时所有容器一起被 OOMKilled。Compose 任务的 OOM 归因只能到"整个沙箱"，
   无法判断是哪个服务。
2. **停一个服务会让 router 拒绝整个沙箱（B7），且网络模式切换要 8–31 s（C2）。** router 的 Pod-IP 缓存只收 Ready 的 Pod，
   普通容器一退出，agent 的 exec 也走不通；`X-Sandbox-Pod-IP` 可绕过，但与 scoped-token v2 不兼容。`PUT /network` 若要保证生效，
   网关必须在返回前探测确认，而且要接受 30 s 级的延迟。
3. **跨沙箱的文件锁无效，且高并发读 NFS 时 gVisor 明显变慢（A4′、A5）。** `flock`/`fcntl` 只在单个沙箱内生效；100 个沙箱同时读
   Robot-RL 大小的输入，gVisor 用 42 s，runc 6.6 s。

另外两点直接影响网关实现：挂 CSI 静态 PV 的沙箱不会触发从 0 扩容（改用 inline `nfs`），Compose 服务名里的 `_` 会让沙箱卡在
`InvalidConfiguration`。

## 如何运行

```sh
export KUBECONFIG=<当前 context 为 PoC 的 kubeconfig>
cd pranalab/tests/m0
./a-nfs.sh                 # A1-A4（含 a-locks.sh）；建 PV/PVC、m0-a-worker，保留供 A5 使用
./a-scaleup.sh             # A：CSI PVC 与 inline nfs 的扩容对比（需 gvisor-swap 为 0 节点）
./a5-nfs-concurrency.sh 1  # A5，再跑 50、100
./b-multi.sh; ./b2-order.sh
./c-netpol.sh
./d1-user.sh; ./d2-transfer.sh; ./d3-bigimage.sh; ./d4-ephemeral.sh; ./d5-snapshot.sh
./cleanup.sh               # 删除所有 m0.pranalab.ai/test 对象、PV、快照对象、共享盘上的 m0/，等待两个沙箱池回到 0
```

| 文件 | 内容 |
| --- | --- |
| `lib.sh` | 复用 `../overcommit/lib.sh` 的 `k()` 和 context 检查，另加当前 context 检查、镜像（`images.lock.yaml` + 按 digest 固定的公共镜像）、`render`/`apply_rendered`、经 router 的 `router_curl`/`router_grpc` |
| `manifests/` | 每个测试的 Sandbox/Pod/Job/NetworkPolicy 清单，`${VAR}` 由 `render` 替换 |
| `c-probe.py` | 在沙箱内探测出站连接（DNS、互联网、元数据、API server、集群服务、Filestore） |
| `cleanup.sh` | 清理（见上） |

router 访问统一由 `m0-client`（system 池上的 runc Pod，含 curl 与 grpcurl 容器）用自己的 ServiceAccount token 经
`sandbox-router-svc:8443`（TLS、`tokenreview`）完成，模拟未来网关的路径。scale 测试的 load generator 只发固定命令到固定端口
（9090/8080），无法指定其它容器的 sandboxd 端口或测传输上限，所以这里用 grpcurl/curl，没有改写 load generator。

---

## A. gVisor 下的 NFS（PoC Filestore）

### A1 挂载方式

方法：`a-nfs.sh` 建静态 PV `m0-filestore`（`filestore.csi.storage.gke.io`，`volumeHandle: modeInstance/asia-southeast1-b/agent-sandbox/sandbox`，
`nfsvers=3`）和 PVC，再建两个 gVisor Sandbox（`m0-a-nfs1` root，`m0-a-nfs2` uid 1000），每个同时挂：整盘（CSI，读写）、
`subPath m0/a/rw`（读写）、`subPath m0/a/ro`（`readOnly`）、inline `nfs` 卷（读写）。

结果：

- 四种挂载都成功，gVisor 内显示为 `9p ... cache=remote_revalidating, directfs`，`df` 显示 1007G / 956G 可用，与 runc 一致。
- 读写、只读读取都正常；只读挂载 `touch` 返回 `Read-only file system`。
- runc worker（system 池）立即看到沙箱写入的文件。

**扩容问题（`a-scaleup.sh`）。** 第一次运行时，挂 CSI PVC 的沙箱在 `gvisor` 池为 0 节点时一直 Pending，事件是
`NotTriggerScaleUp: Pod didn't trigger scale-up`；同时间一个不挂卷的沙箱正常触发扩容。隔离测试在 `gvisor-swap`（0 节点）上
同时建两个只挂一种卷的沙箱：

| 卷 | autoscaler 事件 |
| --- | --- |
| CSI 静态 PVC `m0-filestore` | `NotTriggerScaleUp`（节点由另一个 Pod 拉起后才调度上） |
| inline `nfs` | `TriggeredScaleUp ... 0->1` |

原因推测为 autoscaler 在节点模板上模拟不了 Filestore CSI 卷 [UNVERIFIED]。网关应使用 inline `nfs` 卷（Pod 规格里写 IP 和路径），
A5 的读者就是这样挂的。

### A2 属主与权限

方法：`m0-a-nfs1`（root）分别以 root 和 `setpriv --reuid=1000 --regid=1000 --clear-groups` 写；`m0-a-nfs2` 以容器 uid 1000 写；
从另一个沙箱和 runc worker（`m0-a-worker`，system 池）看属主和读权限。

结果：

- kubelet 创建的 `subPath` 目录属主是 `0:0 755`。uid 1000（无论 setpriv 还是容器 uid）在其中写入都 `Permission denied`。
- worker 先 `mkdir out-1000 && chown 1000:1000` 后，uid 1000 写入成功。文件落盘为 `1000:1000 644`，`chmod 600` 的文件为 `1000:1000 600`。
- runc worker 看到的 uid/gid 与沙箱内一致（Filestore 默认不 squash root）。worker 以 root 能读 600 文件、能删 uid 1000 的目录；以 uid 1000
  能读，以 uid 1001 `Permission denied`。
- 唯一的差异是 inode 号：gVisor 内 `stat` 显示虚拟 inode（如 24），runc 显示真实 inode（54263840）。

含义：Harbor worker 现在为 uid 1000 预建输出目录的做法可以照搬；网关不需要做 uid 映射。

### A3 逃逸尝试

| 尝试 | 结果 |
| --- | --- |
| 沙箱内 `ln -s ../../.. /mnt/sub/rel-up` 后 `ls` | 列出的是**容器自己的根目录**，不是共享盘 |
| `ln -s ../secret.txt`（指向 `subPath` 的兄弟文件），`cat /mnt/sub/../secret.txt` | `No such file or directory` |
| 只读挂载上 `mount -o remount,rw`、`chmod`、`ln -s`、`rm` | `permission denied` / `Read-only file system` |
| 从只读挂载硬链接到读写挂载 | `Invalid cross-device link` |
| 沙箱内 `mount -t nfs 10.89.0.2:/sandbox` | `permission denied` |
| 另一个 Sandbox 把 `subPath` 指向沙箱造的符号链接（`/` 和 `../../../../../../../..`，CVE-2017-1002101 的模式） | kubelet 拒绝：`failed to prepare subPath for volumeMount`，Pod `CreateContainerConfigError`，Sandbox `Ready=False DependenciesNotReady` |

边界：挂载的是整盘时，沙箱自然能读写整盘；隔离只能靠 `subPath` 或 inline `nfs` 的 `path` 指向子目录。沙箱可以在读写目录里留下
符号链接，**消费这些文件的 worker** 若跟随链接仍有风险（与现状相同）。

### A4 POSIX 行为

| 项目 | gVisor | runc（worker） |
| --- | --- | --- |
| rename 原子性：nfs1 用"写临时文件 + rename"替换 64 KiB 文件 300 次，nfs2 循环读 | 5,496 次读全部完整，0 撕裂，0 ENOENT | — |
| 4 KiB 写 + `fsync` ×200 | 1.51 ms/次 | 1.74 ms/次 |
| 硬链接 | `links=2`，两个名字同一 inode | 同 |
| 1 GiB 写（`dd conv=fsync`） | 122 MB/s | 117 MB/s |
| 1 GiB 读，另一节点的 runc | — | 1.4 GB/s（Filestore/客户端缓存） |
| 1 GiB 读，同节点另一沙箱 | 9.8 GB/s（宿主页缓存，不代表 NFS 吞吐） | — |
| `df -h`、`df -i` | 正常（1007G，6,700 万 inode） | 正常 |

**锁（`a-locks.sh`）。** nfs1 持有 `flock` 和 `fcntl` 排他锁 25 s，其它方立即尝试非阻塞加锁：

| 尝试方 | `flock` | `fcntl` |
| --- | --- | --- |
| 同一沙箱另一进程 | 被拒（EAGAIN） | 被拒 |
| 另一沙箱 | **拿到** | **拿到** |
| runc worker | **拿到** | **拿到** |
| 反向：worker 持锁，沙箱尝试 | **拿到** | **拿到** |

gVisor 在 Sentry 内部实现文件锁，不传到宿主的 NFS 客户端（NLM），所以锁只在单个沙箱内有效。

### A5 并发读 Robot-RL 大小的输入

方法：`a5-nfs-concurrency.sh N`。worker 先写一棵新树（2,390 个 20 KiB 文件分 40 个目录 + 10 个 5 MiB 文件，97 MB，2,400 个文件），
N 个读者（gVisor Sandbox，或同池节点上的 runc Job Pod，均 inline `nfs` 只读挂载，limit 1 CPU）都就绪后同时开始
`find | xargs cat`，各自记录耗时。每次用新树，首个读者是冷缓存；同节点后续读者共享宿主页缓存。

| N | gVisor p50 / max | runc p50 / max | 比值 |
| --- | --- | --- | --- |
| 1（冷） | 1.89 s | 1.34 s | 1.4× |
| 1（同树再读，热） | 0.98 s | — | |
| 50 | 12.40 s / 12.53 s | 4.01 s / 4.11 s | 3.1× |
| 100 | 42.23 s / 42.39 s | 6.64 s / 6.75 s | 6.4× |

100 个 gVisor 读者全在同一节点（`a5-n100-*/gvisor-*-pods.txt`）；runc 为 94/6 分布在两个节点。全程无挂载失败或超时。
gVisor 的耗时随并发超线性增长，且所有读者几乎同时结束，推测瓶颈在该节点 CPU（每个读者的 Sentry/gofer）而非 Filestore
[UNVERIFIED：未采集节点 CPU]。按 M0 计划的"≤ Ray 1.5 倍"标准：单个读者满足，50 以上的同节点并发不满足。
变通：把输入预先放进镜像或 initContainer 拷到本地 `emptyDir`，或限制单节点上的并发沙箱数。

结果：`results/a5-n1-20261201t175725`、`a5-n50-20261201t180448`、`a5-n100-20261201t175914`。

## B. 多容器 Sandbox

方法：`manifests/b-compose.yaml` 把一个小 Compose 项目手工翻成一个 gVisor Sandbox：

- `install-sandboxd`：普通 initContainer，拷 sandboxd 二进制；
- `db`（postgres 16）：原生 sidecar，`startupProbe: pg_isready`；
- `web`（nginx）：原生 sidecar，`sh -c 'sandboxd --rest-port=29081 --grpc-port=29091 & exec nginx'`；
- `agent`（python）：主容器，sandboxd 8080/9090；
- `cache`（redis）：普通容器；
- `hostAliases: 127.0.0.1 → db, web, cache, my-cache`；`/dev/shm` 为 memory `emptyDir`；`/shared` 为共享 `emptyDir`；`restartPolicy: Never`。

结果目录：`b-multi-20261201t181221`（最终完整运行），`b2-order-20261201t182117`；B3 在 `b-multi-20261201t174856` 与最终运行中结果一致。

### B1 启动与互访

所有容器启动，Sandbox 6 s 内 Ready。agent 访问 `localhost`、`db`、`web`、`cache`、`my-cache` 的 5432/80/6379 全部 open（共享 netns，
别名都指 127.0.0.1，所以每个名字都能到每个端口）。`psql -h db` 正常。

含 `_` 的服务名：`hostAliases` 里写 `my_cache` 时，Sandbox 对象创建成功（CRD 不校验到这一层），但 controller 创建 Pod 被拒：
`spec.hostAliases[0].hostnames[2]: Invalid value: "my_cache": a lowercase RFC 1123 subdomain ...`，Sandbox 一直
`Ready=False InvalidConfiguration`，没有 Pod。网关需要改名（如 `_`→`-`），或者对这类任务改写 `/etc/hosts`。

### B2 启动顺序

- `b-compose`：`install-sandboxd` 18:12:37 → `db` 18:12:38 → `web` 18:12:40（db 的 startupProbe 通过后）→ `agent`、`cache` 18:12:41 →
  Sandbox Ready 18:12:42。
- `b2-order.sh`：sidecar 20 s 后才健康时，sidecar 18:21:19 启动，agent 18:21:39 启动，Sandbox 同时 Ready，正好晚 20 s。
- sidecar 永不健康（`failureThreshold: 40`）：kubelet 在 40 次失败后重启该 sidecar（`Init container slowdb failed startup probe`），
  agent 一直 `PodInitializing`，Pod `Pending`，Sandbox `Ready=False DependenciesNotReady`，controller 不设超时。

gVisor 与 controller 都支持原生 sidecar；`depends_on: service_healthy` 可映射成"sidecar + startupProbe"，但只能表达线性顺序（initContainers
按列表顺序），任务的启动超时要由网关自己判。

### B3 同端口冲突

两个容器都监听 8000：第二个 `OSError: [Errno 98] Address already in use` 退出。`restartPolicy: Never` 时停在 `Error`，Pod 仍 Running；
`Always` 时 CrashLoop（1 分钟内重启 3 次）。两种情况下 Sandbox 都是 `Ready=False DependenciesNotReady: Pod is Running but not Ready`。
与 Docker Compose 每个服务独立网络命名空间不同，翻译时必须检测端口冲突，冲突的任务需拆成多个 Sandbox。

### B4 每容器内存 limit（关键问题）

方法：`manifests/b-mem.yaml`，三个容器 limit 分别为 512Mi（agent）、256Mi（svc-a）、1Gi（svc-b），`gvisor` 池（无 swap）。

| 观察 | 结果 |
| --- | --- |
| 各容器 `MemTotal` | 三个都是 1,835,008 kB（= 1.75 GiB = 三个 limit 之和） |
| 各容器 `/sys/fs/cgroup/memory.max` | 三个都是 1,879,048,192（同上） |
| `nproc` | 三个都是 3（三个 CPU limit 之和） |
| agent、svc-b 各占 200 MiB，svc-a 分配 400 MiB（超出自身 256Mi） | svc-a 跑完 40 s，**没有被杀**；Pod 仍 Ready |
| 再让 svc-b 分配 1.6 GiB（Pod 合计超 1.75 GiB） | **三个容器全部 `OOMKilled`（exit 128）**，Pod `Failed`，Sandbox `Ready=False PodFailed`、`Finished=True PodFailed` |

结论：一个 Pod 一个 Sentry，gVisor 只在 Pod 级别执行内存上限；容器级 limit 只参与调度和求和。Compose 的每服务 `mem_limit`
无法单独执行，OOM 时也无法从状态区分是哪个服务，只能整个沙箱失败。若必须隔离，需要拆成多个 Sandbox。

### B5 共享内存与工作区

`/dev/shm`（memory `emptyDir`，`sizeLimit: 256Mi`）在 agent 和 db 中都显示（`df` 报 15G，即节点内存，sizeLimit 不体现在 `df` 中），
db 中能看到 postgres 自己的 `PostgreSQL.*` 段；postgres `dynamic_shared_memory_type=posix`，并行查询正常。`/shared` 中 agent 写的文件，
db 和 web 都能读到。

注意：agent 用 Python `multiprocessing.shared_memory` 建的 `/dev/shm/m0shm` 在 db 中**看不到**（只看到 postgres 的段）。原因是
Python 在脚本退出时由 resource_tracker 删除了该段（日志里有 `leaked shared_memory objects to clean up` 警告），不能据此判定
`/dev/shm` 不共享 [UNVERIFIED：未用常驻进程复测]。

### B6 选定容器的 exec 与文件传输

| 路径 | 结果 |
| --- | --- |
| `kubectl exec -c web` | 进入 nginx 容器（Alpine） |
| router → 9090（agent 的 sandboxd）Execute | 在 agent 容器（Debian trixie，有 python3）中执行 |
| router → 29091（web 中注入的 sandboxd）Execute | 在 nginx 容器（Alpine）中执行，能看到 nginx 的文件 |
| router → 29081 `PUT /v1/files/usr/share/nginx/html/m0.txt` | 204，agent 经 `http://web/m0.txt` 读到该文件 |
| router → 5432（postgres，不是 HTTP） | 502 `Could not connect to the backend sandbox`（router 只代理 HTTP/gRPC） |
| agent 看 db 的文件系统 | 看不到（各容器独立 rootfs） |

sandboxd 的边界：它只能在自己所在的容器里执行命令、读写文件。要对每个服务 exec/传文件，网关必须给每个服务容器注入一份 sandboxd，
并用不同端口；这要求服务镜像里有 `/bin/sh`（用 `sh -c 'sandboxd ... & exec <原入口>'` 包装，入口和参数要由网关从镜像配置解析）。
没有 shell 的镜像（distroless）只能用 `kubectl exec`（需要 API 权限，网关路径不经 router）。

### B7 停止一个服务

| 操作 | 结果 |
| --- | --- |
| `redis-cli shutdown`（`cache` 普通容器，Pod `restartPolicy: Never`） | cache `terminated Completed`，其它容器继续运行；**Pod `Ready=False`，Sandbox `Ready=False DependenciesNotReady`** |
| 之后经 router 访问 agent 的 sandboxd | **失败**：`Unavailable ... Could not connect to the backend sandbox`。router 的缓存只收 PodReady 的 Pod（`sandbox-router/README.md` "Cache content"），而 Sandbox 没有 Service，DNS 回退也失败 |
| 加 `X-Sandbox-Pod-IP: <podIP>` | 200，正常 |
| `kill 1`（`web` 原生 sidecar） | 立即被 kubelet 重启（restarts=1），停不住 |
| 在 web 容器里另起一个 nginx（:8081），再 `kill` 它 | 停止成功，容器、主 nginx 与 Pod 状态不受影响 |

含义：Harbor 的 `stop_service` 不能用"让容器退出"实现。可行做法是服务容器的主进程是一个常驻的 supervisor（或 sandboxd 本身），
服务进程由网关经 exec 启停；或者网关始终带 `X-Sandbox-Pod-IP`（但 scoped-token v2 拒绝该头）。

### B8 controller 行为

- controller 不改写多容器 podTemplate：sidecar、`hostAliases`、memory `emptyDir` 原样下发；只加 `agents.x-k8s.io/sandbox-name-hash`
  标签和 `agents.x-k8s.io/propagated-labels` 注解。GKE 另加 `dev.gvisor.spec.mount.*` 注解（`emptyDir` 共享方式）。
- Sandbox `Ready` = Pod `Ready` = 所有容器（含 sidecar）Ready。任一服务未就绪或已退出，Sandbox 都不 Ready。
- `failedPodPolicy: Retain`（默认）：单个容器退出时 Pod 仍是 Running，Sandbox 不会 `Finished`；全部容器退出（B4 的 OOM）后
  Pod `Failed`，Sandbox `Finished=True PodFailed`。
- podTemplate 校验失败（B1 的 `_`）时 controller 不建 Pod，原因写在 `Ready` 条件的 message 里。

## C. 每沙箱网络策略

方法：`manifests/c-netpol.yaml` 建 4 条按 `m0.pranalab.ai/net-mode` 选择的 NetworkPolicy：

- `m0-net-ingress-router`：凡带该标签的 Pod，只允许 `agent-sandbox-system` 的 router Pod 访问 8080/9090；
- `none`：`egress: []`；
- `public`：允许到 kube-dns / node-local-dns 的 53，允许 `0.0.0.0/0` 但排除 RFC 1918、`100.64.0.0/10`、`169.254.0.0/16`
  和控制面公网地址 `35.240.244.237/32`；
- `allowlist`：DNS + `1.1.1.1/32:443`。

`c-probe.py` 在沙箱内探测各目标（TCP 2 s 超时）。

### C1 各模式（创建时就带标签）

| 目标 | 无标签 | none | public | allowlist |
| --- | --- | --- | --- | --- |
| DNS `example.com` | 通 | 失败 | 通 | 通 |
| `1.1.1.1:443` | 通 | 超时 | 通 | 通 |
| `8.8.8.8:443` | 通 | 超时 | 通 | 超时 |
| 元数据 `169.254.169.254:80` | 通（返回 `pranalab-dev-agent-sandbox.svc.id.goog`） | 超时 | 超时 | 超时 |
| API server Service `10.88.0.1:443` | 通 | 超时 | 超时 | 超时 |
| API server 私网端点 `10.80.0.2:443` | 通 | 超时 | 超时 | 超时 |
| API server 公网端点 `35.240.244.237:443` | 超时（授权网络） | 超时 | 超时 | 超时 |
| kube-dns `10.88.0.10:53/tcp` | 通 | 超时 | 通 | 通 |
| router Service `:8443` | 通 | 失败 | 超时 | 超时 |
| Filestore `10.89.0.2:2049` | 通 | 超时 | 超时 | 超时 |
| `https://example.com` | 200 | 失败 | 200 | 失败（不在白名单） |
| 其它 Pod 直连沙箱 `:8080` | 200 | 超时 | — | — |

注意：没有策略时沙箱能访问 GKE 元数据服务（返回 Workload Identity 池）和 API server；`public` 必须显式排除这些地址。
NFS 卷由宿主挂载，不受 Pod 出站策略影响（`none` 下 inline `nfs` 照常可用；A 的沙箱也没有出站策略）。

### C2 运行时切换

方法：对已运行的 Pod 改标签，沙箱内每 200 ms 记录一次 `1.1.1.1:443` 是否可连（沙箱时钟，已校正与本机的偏差），
从改标签到状态改变的时间：

| Pod | public→none（ms） | none→public（ms） |
| --- | --- | --- |
| `m0-c-pod`（gVisor） | 9,611 / 9,752 / 13,743 / 30,974 | 28,152 / 8,639 / 29,909 / 28,147 |
| `m0-c-runc`（runc，同池） | 15,073 / 9,656 / 8,018 / 7,907 | 9,366 / 26,819 / 24,452 / 27,702 |

生效时间 8–31 s，gVisor 与 runc 没有差别，由 Dataplane V2 的标签→身份→策略更新决定。第一轮测试只等了 12 s，误以为切换不生效
（`c-netpol-20261201t174955`，已作废，留作记录）；`results/c-extra/runc-relabel-none-to-public.txt` 中单独测得 runc 约 28 s。

controller 与标签（`c2-controller-revert.txt`）：

| 操作 | 结果 |
| --- | --- |
| 只打在 Pod 上的标签（Sandbox podTemplate 里没有） | controller 不动它 |
| 直接改 Pod 上一个 podTemplate 里也有的标签 | 350 ms 后被 controller 改回 |
| 改 Sandbox `spec.podTemplate.metadata.labels` | 863 ms 后同步到运行中的 Pod，Pod 不重建（UID 不变，restarts=0） |
| 改 Sandbox 自身 `metadata.labels` | 不传到 Pod |

含义：网关可以改 podTemplate 标签（持久，Pod 重建后仍在）或只改 Pod 标签（Pod 重建后丢失）。无论哪种，策略生效都要 10–30 s；
`PUT /network` 若承诺生效，需要在沙箱内探测后再返回，或者在创建时就确定模式。

### C3 已建立的连接

`public` 下与 `1.1.1.1:443` 建 TLS keep-alive 连接，每秒发一个 `HEAD`，然后切到 `none`。第 25 次请求（切换后约 17 s）成功，
第 26 次 `TimeoutError`；新连接在切换后 19.8 s 被拦截。已建立的连接与新连接在同一时刻被切断，不会保留。

### C4 域名白名单

集群 `networkConfig.enableFqdnNetworkPolicy` 未设置，没有 `FQDNNetworkPolicy` CRD（只有 Cilium 的内部 CRD）。本次未启用。
在此之前域名白名单只能做成 IP/CIDR 白名单（如 C1 的 `allowlist`），对 CDN 后的域名不可靠。

### C5 router 可达性

四种模式下，经 router 调 sandboxd `Execute` 都返回 `exec-ok`。入站必须放行 router Pod 到 8080/9090（`m0-net-ingress-router`），
出站策略不影响 router→沙箱的回包。

结果：`results/c-netpol-20261201t180004`。

## D. 其它边界

### D1 用户切换

`d1-user.sh` 在一个 Sandbox 里放 sandboxd 镜像（拓扑 A，root）、python:3.12-slim、ubuntu:24.04（都以 root 运行）和一个 uid 1000 容器：

| 镜像 | `su -s /bin/sh nobody -c id` | `setpriv --reuid=1000 --regid=1000 --clear-groups` | `runuser -u nobody` |
| --- | --- | --- | --- |
| sandboxd 镜像（Debian 12） | 成功 | 成功，可写文件，属主 1000:1000 | 成功 |
| python:3.12-slim（Debian 13） | 成功 | 成功 | 成功 |
| ubuntu:24.04 | 成功 | 成功（uid 1000 = `ubuntu`） | 成功 |
| uid 1000 容器切回 root | `su` 要密码失败；`setpriv` `Operation not permitted` | | |

经 router 调 sandboxd：`["su","-s","/bin/sh","nobody","-c","id; echo HOME=$HOME"]` 返回 `uid=65534(nobody) ... HOME=/nonexistent`。
gVisor 下 root 的能力集为 `a80405fb`（Docker 默认集），足够 `setuid`。

网关可依赖：sandboxd 以 root 运行，按需用 `setpriv --reuid=<uid> --regid=<gid> --clear-groups`（不依赖 `/etc/passwd`，Debian/Ubuntu
系镜像自带 util-linux）或 `su`（需要用户存在）。Alpine/busybox 镜像未测 [UNVERIFIED]。

### D2 文件传输上限

方法：`m0-client` 生成随机文件，经 router（HTTP/2、TLS）`PUT/GET` 到沙箱 sandboxd 的 `/data`（`emptyDir`）。

| 大小 | 上传 | 下载（节点空闲时，`d2-download-isolation.txt`） | 下载（与 A5 50 并发同时，脚本原始运行） |
| --- | --- | --- | --- |
| 256 MiB | 204，0.99 s | — | 200，1.5 s |
| 1 GiB | 204，3.6 s（299 MB/s） | 200，3.7 s（直连 Pod IP 1.2 s，HTTP/1.1 2.1 s） | 200，61.6 s（17 MB/s） |
| 2 GiB | 204，14.5 s | 200，7.0 s / 12.0 s | **失败**：171.7 s 时 `HTTP/2 stream was not closed cleanly`，只收到 567 MB |
| 4 GiB | 204，24.3 s | 200，23.9 s / 23.6 s | **失败**：180.0 s 时同上，只收到 1.96 GB |

上限不在 sandboxd（4 GiB 正常），而在 router 的 `--proxy-timeout=180s`：它限制整次请求的时长，传输慢时大文件在 180 s 处被截断，
客户端只看到 HTTP/2 流错误，不是 4xx/5xx。网关应分块传输（每块远小于 180 s 的量），或调高 router 的超时（本次不改）。

`extract=tar`（`d2-tar.tsv`）：

| 归档 | 结果 |
| --- | --- |
| 99,999 个空文件 + `.` 目录 = 100,000 条 | 204，3.99 s，解出 99,999 个文件 |
| 100,000 个空文件 + `.` = 100,001 条 | 413 `archive exceeds 100000 entries or 1073741824 bytes of file data`，**已解出 99,999 个文件留在目录里** |
| 1 个 1 GiB 文件 | 204 |
| 1 个 1 GiB + 1 MiB 文件 | 413（0.05 s 内拒绝，未写入） |

条目数包含目录条目。超条目数时不是原子的，网关在 413 后要自己清理目标目录。

### D3 大镜像冷拉

`d3-bigimage.sh`：`pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime`（经 `mirror.gcr.io`，按 digest 固定，压缩 3.34 GB），
`gvisor-swap` 池从 0 节点开始：

| 阶段 | 时间 |
| --- | --- |
| Sandbox 创建 → `TriggeredScaleUp` | 18:02:17 → 18:02:20 |
| 节点创建 → Ready | 18:02:59 → 18:03:10 |
| 拉取 | 50.1 s（约 67 MB/s） |
| 创建 → Sandbox Ready（冷） | **111 s** |
| 同节点再建一个（镜像已在） | **1 s** |

节点池 `maxParallelImagePulls=2`。Harbor 任意任务镜像在新节点上要多 1 分钟左右（按大小线性增加），且同节点同时拉多个大镜像时会排队
[UNVERIFIED：未测并发拉取]。Image Streaming 未开启，本次未测。

### D4 超出 ephemeral-storage

`d4-ephemeral.sh`：limit `ephemeral-storage: 1Gi`、内存 4Gi，写 2 GiB：

| 写到哪里 | 结果 |
| --- | --- |
| 根文件系统 `/tmp` | 写入成功，**不驱逐**（等了 254 s）；`MemFree` 少了 2 GB，`kubectl top` 内存 2050Mi。gVisor 的 rootfs overlay 在内存中，计入内存而不是 ephemeral-storage |
| `emptyDir` `/scratch` | ≤51 s 内被驱逐：`Pod ephemeral local storage usage exceeds the total limit of containers 1Gi`；Pod `Failed reason=Evicted`；Sandbox `Ready=False PodFailed`、`Finished=True PodFailed`（Sandbox 条件里没有 Evicted 字样，要看 Pod） |

含义：Harbor 的 `disk_limit_mb` 若映射到 ephemeral-storage，只约束 `emptyDir`；往根文件系统写的大文件会变成内存压力，最终表现为
OOM。网关要把工作目录放到 `emptyDir` 上，并把 rootfs 写入算进内存预算。沙箱内 `df` 对 `/` 和 `emptyDir` 报 `8.0E`，无参考价值。

### D5 Pod Snapshot

`d5-snapshot.sh`：`PodSnapshotStorageConfig`（桶 `pranalab-dev-agent-sandbox-podsnapshots`，路径 `m0`，`tokenSource: federatedP4SA`，
用 GKE 服务代理已有的 `objectUser` 权限，未改 IAM）+ 手动触发的 `PodSnapshotPolicy`，Sandbox 内是一个只在内存里计数的进程。

| 步骤 | 结果 |
| --- | --- |
| `PodSnapshotManualTrigger` | 两次（`m0-d5-trigger-1`、`-2`）都在 1–8 s 内失败：`Triggered=False Failed: runsc error: exit status 128`；PodSnapshot 停在 `Checkpoint=False Failed` |
| `operatingMode: Suspended` | 1–2 s 内 Pod 删除，`Suspended=True` |
| `operatingMode: Running` | 1 s 后 Ready，但计数从 1 重新开始、启动时间变化：冷启动，不是恢复 |

第二次已避免在快照前 `kubectl exec`（计数改为从日志读），仍失败。失败原因未查明（需要节点上的 runsc 日志）[UNVERIFIED]。
结论：现状下快照不可用；挂起/恢复可用但不保留内存。

## 清理

`cleanup.sh` 删除 `sandbox-poc` 中所有带 `m0.pranalab.ai/test` 的对象、PV `m0-filestore`、`m0-snapshots` 的
PodSnapshotStorageConfig/Policy/Trigger 与 PodSnapshot，删除共享盘上的 `m0/`，再等待两个沙箱池回到 0 节点。

2026-12-01 的清理结果（`results/cleanup-20261201t182517`）：`sandbox-poc` 中已没有带该标签的对象，也没有 PV、PodSnapshot 相关对象；
快照桶 `gs://pranalab-dev-agent-sandbox-podsnapshots/` 为空；共享盘只剩原有的 `lost+found`。最终节点：

```
NAME                                     STATUS   ROLES    AGE   VERSION               GKE-NODEPOOL
gke-agent-sandbox-system-2fd285a7-6hf0   Ready    <none>   10h   v1.36.5-gke.2370000   system
gke-agent-sandbox-system-2fd285a7-j1rr   Ready    <none>   10h   v1.36.5-gke.2370000   system
```
