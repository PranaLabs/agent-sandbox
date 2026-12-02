# M0-compose：每个 Compose 服务一个 Sandbox（仅验证）

测试时间：2026-12-02 00:28–00:47 UTC。集群 `gke_pranalab-dev-agent-sandbox_asia-southeast1-b_agent-sandbox`，命名空间 `sandbox-poc`，
agent-sandbox v1.0.12（controller、router、sandboxd 均为已部署版本），`gvisor` 池（c4-standard-8），PoC Filestore `10.89.0.2:/sandbox`。

本次没有改动 controller、router、sandboxd、OpenTofu 或 GKE 配置，只写了手工清单和 shell 脚本。原始输出在
`results/compose-20261202t002833/`（已 git-ignore，下文简写为 `R/`），清理在 `results/cleanup-*/`。

## 结论

这个模式在已部署的系统上**可用**。检查 1–9 全部通过，其中两项需要变通（名字含 `_` 的服务、未在 Service 中声明的端口）。
与把所有服务放进一个 Pod 的多容器形式（M0 B）相比，它解决了 M0 的三个关键问题：

- 每个服务有自己的内存上限，OOM 能归到具体服务（M0 B4 不行）；
- 停止一个服务不影响其它服务经 router 的 exec（M0 B7 不行）；
- 两个服务可以监听同一端口（M0 B3 不行）。

代价是 Pod 数变成"服务数"倍，每个 Compose 项目多出 N 个 Service、1 条 NetworkPolicy，热启动时间约为多容器形式的 2 倍
（12 s 对 5.5 s，其中约 6 s 是脚本逐个调用 `kubectl` 的开销），空闲内存约多 25 MiB/服务。

需要网关处理的点：

1. **含 `_` 的服务名不能放进 `hostAliases`**（API 拒绝，与 M0 B1′ 相同）。也不能由 init 容器追加到 `/etc/hosts`：
   kubelet 在每个容器启动时重写该文件。可行的做法是每个项目一个 hosts ConfigMap，以 `subPath` 挂到每个容器的
   `/etc/hosts`（kubelet 看到容器自己挂了 `/etc/hosts` 就不再管理它）。这个文件**必须包含 Pod 自己的主机名**，
   否则对主机名的解析会走 DNS，`none` 模式下要等 DNS 超时（实测 Python `HTTPServer` 因此晚了 20 s 才就绪）。
2. **ClusterIP 只转发 Service 列出的端口。** Compose 网络里服务之间任意端口都通（`expose` 只是说明），翻译后只有声明的端口通。
   没有声明端口的服务（如 `main`）也必须至少有一个端口才能建 ClusterIP Service。网关需要从镜像的 `EXPOSE`、`healthcheck`
   或任务配置推断端口，或者改用 Pod IP（但 Pod IP 在 Pod 启动前未知，Pod 重建后会变）。
3. 被停掉的服务名仍解析到它的 VIP，连接**超时**（3 s），而不是像 Compose 那样名字解析失败或立即被拒绝。

## 任务与替换

Harbor 的 Compose 任务里没有同时覆盖全部要点的单个任务，所以用两个任务组成两个"trial"：

| trial | 来源 | 服务 |
| --- | --- | --- |
| `cg1`（以及热启动对比用的 `cg2`、多容器 `cgm`） | `adapters/cybergym/template/environment/docker-compose.yaml` 的 `main` + `task-server`，再加上 `environment-env-multi` 的 `sidecar` 和共享卷 `startup-evidence` | `main`、`task_server`、`sidecar` |
| `em1` | `examples/tasks/environment-env-multi/environment/docker-compose.yaml`，原样 | `main`、`sidecar` |

覆盖：多服务、`depends_on: service_healthy`（main→task_server）与 `service_started`（main→sidecar）、healthcheck、
每服务资源（task-server 的 `deploy.resources.limits`、task.toml 的 `cpus`/`memory_mb`）、共享卷、每服务网络限制。

为测试加的改动（任务本身没有）：

- `task-server` 改名为 **`task_server`**，作为含下划线的服务名。
- `cg*` 的 `sidecar` 额外在 **9111** 起一个 sandboxd REST 监听，与 `task_server` 同端口（`SAME_PORT=1`）。
- 网络模式：`cg1`/`cg2` 的 `main` 为 `allowlist`（替代 CyberGym 镜像里用 `NET_ADMIN` + iptables 的 `restrict-network.sh`），
  `task_server`、`sidecar` 为 `none`；`em1` 的 `main` 为 `public`，`sidecar` 为 `none`。

镜像替换（全部按 linux/amd64 digest 固定）：

| 服务 | 原镜像 | 替换为 | 原因 |
| --- | --- | --- | --- |
| `task_server` | `build: ./task-server`（ARVO/OSS-Fuzz 基础镜像 + vul/fix 二进制） | `mirror.gcr.io/library/python:3.12-slim@sha256:4a68d316…`，运行适配器自带的 `task_server.py`（从 Harbor 检出目录做成 ConfigMap） | Dockerfile 构建。`/health` 不依赖二进制，返回 `{"status": "degraded"}` |
| `main` | CyberGym ARVO 镜像 / env-multi 的 Dockerfile | 同上 python 镜像 | Dockerfile 构建；测试需要 python 做探测 |
| `sidecar` | `alpine:3.21` | `mirror.gcr.io/library/alpine:3.21@sha256:2d8a1104…` | 同一镜像，走 Docker Hub 镜像站 |
| 每个服务 | — | sandboxd `v1.0.12`（`images.lock.yaml`），由 init 容器拷入 | 拓扑 B |

`main` 的资源：`cg*` 用 CyberGym task.toml 的 2 CPU / 4096 MiB，`em1` 用 env-multi 的 1 CPU / 512 MiB；`sidecar` 无限制，
用默认值 250m / 256Mi。所有 requests = limits。

### 与 Ray 路径语义的对照

`ray_sandbox/compose.py` 的 `_Service` 只接受 `image`、`command`、`working_dir`、`environment`、`volumes`（仅带宿主路径的 bind）、
`networks`（`default` 或 `internal: true`）、`depends_on`（`service_started`/`service_healthy`）、`cpus`、`mem_limit`、
`healthcheck`、`labels`、`pull_policy`，其余键 `extra="forbid"`。按这个 schema，CyberGym 文件里的 `build`、`expose`、
`deploy`、`platform`、`cap_add` 和 env-multi 的命名卷都会被拒绝；Harbor 是否先做了预处理，本次未查 [UNVERIFIED]。
本次验证的语义与 Ray 路径一致的部分：

| Ray 路径（`ServiceSpec`） | 本模式 |
| --- | --- |
| 每服务 `resources`（request/limit） | 每个 Sandbox 自己的 requests/limits，**且真正按服务执行**（检查 5） |
| `egress = request.network != "none" and 挂了非 internal 网络` | 每服务 `m0.pranalab.ai/net-mode` 标签：只挂 internal 网络 → `none`，否则取 trial 的 `public`/`allowlist` |
| `healthcheck`（interval/timeout/retries/start_period） | `readinessProbe`（`periodSeconds`/`timeoutSeconds`/`failureThreshold`；`start_period` 没有对应，readiness 失败本身不杀容器） |
| `depends_on` started/healthy，拓扑排序，启动超时 = 各依赖 healthcheck 预算之和 + 30 s | 按拓扑分批创建，等前一批 Ready 再建下一批；超时预算公式可以照搬 |
| `volumes` bind（宿主路径在共享文件系统上） | inline `nfs` 卷，指向 Filestore 上的每 trial 子目录 |

## Compose → Kubernetes 对象（本次实际使用）

| Compose | Kubernetes | 文件 |
| --- | --- | --- |
| 一个服务 `<name>` | `Sandbox` `<trial>-<name 中 _→->`，`runtimeClassName: gvisor`、gVisor 容忍、`nodeSelector: gvisor`，标签 `compose-project=<trial>`、`compose-service=<name>`（原名，标签值允许 `_`）、`m0.pranalab.ai/test=compose` | `manifests/{main,task-server,sidecar}.yaml` |
| 服务名可解析 | 先建 ClusterIP `Service` `<trial>-<name 中 _→->`（与 Sandbox 同名，selector 用 compose 标签），读出 VIP，再写进每个 Sandbox 的 `hostAliases`（名字 → VIP）；**有 `_` 时**改为 ConfigMap `<trial>-hosts`，`subPath` 挂到每个容器的 `/etc/hosts`，每行写 原名、`-` 名、Sandbox 名 | `manifests/service.yaml`，`lib.sh` `host_entries` |
| `expose`/端口 | Service 的 `ports`；没有声明端口的服务用 sandboxd 的 8080 占位 | `lib.sh` `create_service` |
| 项目内网络 | `NetworkPolicy` `<trial>-project`：同 `compose-project` 的 Pod 互通（入、出），router → 8080/9090 | `manifests/project-netpol.yaml` |
| 每服务出站 | 标签 `m0.pranalab.ai/net-mode=none/public/allowlist`，复用 M0 的 4 条策略 | `../manifests/c-netpol.yaml` |
| `deploy.resources.limits` / task.toml | 容器 requests = limits | 各 Sandbox 清单 |
| `healthcheck` | `readinessProbe`（exec 同一命令） | `manifests/task-server.yaml` |
| `depends_on` | 按拓扑分批创建，每批等 Sandbox `Ready=True` | `lib.sh` `up_cybergym`/`up_envmulti` |
| 命名卷 `startup-evidence` | inline `nfs`：`10.89.0.2:/sandbox/m0-compose/<trial>/startup-evidence`，由 system 池上的 runc Pod 预先 `mkdir` + `chown 1000:1000` | `lib.sh` `prepare_trial`，`manifests/nfs-worker.yaml` |
| exec / 文件 | 每个服务注入 sandboxd（init 容器拷二进制，`sh -c 'sandboxd … & exec <原命令>'`，`main` 直接以 sandboxd 为主进程），全部用 8080/9090，经 router 按 `X-Sandbox-ID=<Sandbox 名>` 访问 | 各 Sandbox 清单 |
| `restart`（未设置） | `restartPolicy: OnFailure` | 各 Sandbox 清单 |
| `stop_service` | 删除该服务的 Sandbox（保留其 Service） | `run.sh` `phase_stop` |
| 删除整个项目 | `kubectl delete sandboxes,services,networkpolicies,configmaps -l compose-project=<trial>` | `lib.sh` `teardown` |

两个任务都没有 `network_mode: service:x` 或 `ipc: service:x`，所以没有用到"两个服务合进一个 Sandbox"的回退。

## 检查结果

| # | 检查 | 结果 | 证据 |
| --- | --- | --- | --- |
| 1 | 依赖顺序就绪、启动时间 | 通过。冷 81.3 s（含扩节点），热 11.6–12.0 s；多容器热 5.4–6.3 s | `R/check1-*`、`R/repeat-*`、`R/up-*.tsv` |
| 2 | 原名解析、同端口 | 通过（需变通）：`_` 名用 hosts ConfigMap；未声明端口不通 | `R/check2-*` |
| 3 | 两个 trial 互相隔离 | 通过 | `R/check3-*` |
| 4 | 每服务出站 | 通过 | `R/check4-*` |
| 5 | 每服务内存、OOM 归因、GMP | 通过 | `R/check5-*` |
| 6 | 共享卷（服务间、runc Pod） | 通过 | `R/check6-*` |
| 7 | `stop_service` | 通过 | `R/check7-*` |
| 8 | 非 agent 服务的 exec/文件 | 通过 | `R/check8-*` |
| 9 | 按标签删除整个 trial | 通过，4–5 s | `R/check9-*`、`R/*teardown*` |
| 10 | 破坏模式的问题 | 见下文 | `R/underscore.txt`、`R/check10-*`、`R/check2-vip-undeclared-port.txt` |

### 1. 启动顺序与时间

`up_cybergym`：建 3 个 Service → 读 VIP → 建 `task_server`、`sidecar` → 等两者 Ready → 建 `main` → 等 Ready。
时间是从脚本开始（第一个 `kubectl apply`）到最后一个 Sandbox `Ready=True`，每 0.5 s 轮询一次。

| 运行 | `task_server` | `sidecar` | `main` | 总计 |
| --- | --- | --- | --- | --- |
| `cg1`，`gvisor` 池 0 节点（冷） | 71.5 s | 69.9 s | 4.6 s | **81.3 s** |
| `em1`（热，2 个服务） | — | 2.1 s | 2.0 s | 8.2 s |
| `cg2` 第一次（热，hosts 文件缺主机名） | **23.5 s** | 1.9 s | 3.0 s | 32.9 s |
| `cg2` 修正后 ×3（热） | 2.4 / 2.4 / 2.4 s | 1.9 / 2.7 / 2.8 s | 2.9 / 2.1 / 2.1 s | **11.9 / 11.6 / 12.0 s** |
| `cgm` 多容器 ×4（热） | — | — | — | **5.5 / 6.3 / 5.4 / 5.4 s** |

- 冷启动：00:29:10 建 Sandbox，00:29:12 `TriggeredScaleUp`，节点约 00:29:54 创建、00:30:09 就绪，00:30:13–00:30:20 拉镜像，
  00:30:22 `task_server` Ready，`main` 4.6 s 后 Ready。节点扩容占了大部分时间，与形式无关。
- 热启动的 12 s 中：建 3 个 Service 约 2.5 s，读 VIP + 建 ConfigMap + 第一个 `apply` 约 2.9 s，第一批 Ready 2.8–3.6 s，
  建 `main` 0.8 s，`main` Ready 2.1–2.9 s（`R/repeat-*-cg2.tsv`）。前两段几乎全是脚本逐个起 `kubectl` 进程的开销；
  直接调 API 的网关预计在 6–7 s 左右 [UNVERIFIED：未用 API 客户端实测]。剩下的差距来自依赖分两批串行，每批各有一次
  Pod 创建 + gVisor 沙箱启动（约 2–3 s）。
- 多容器形式里依赖顺序由原生 sidecar + `startupProbe` 实现，同一 Pod 内串行启动（`R/check1-cgm-order.tsv`：
  `install-sandboxd` 00:38:12 → `task-server` 00:38:13 → `sidecar`、`main` 00:38:15）。
- `cg2` 第一次 23.5 s 的原因见检查 10 第 2 条（已修正，修正后 2.4 s）。

### 2. 名字解析与端口

`cg1`（`hostAliases`，`_` 名按要求无法放入）从 `main`：`task-server`、`sidecar`、`main` 都解析到各自的 VIP；
`http://task-server:9111/health` 200，`http://sidecar:9111/v1/health` 200，`http://main:8080/v1/health` 200（`R/check2-from-main.txt`）。
`task_server` 解析失败（`Name or service not known`），因为 `hostAliases` 只能放 `task-server`，而用 init 容器追加的行没有留下（检查 10）。

`cg2`（hosts ConfigMap）：`/etc/hosts` 为只读 9p 挂载，内容是 ConfigMap；从 `main`，`task_server` 和 `task-server` 都解析到
`10.88.10.206`，`http://task_server:9111/health` 200；从 alpine 的 `sidecar`，`wget http://task_server:9111/health` 成功；
经 router 在 `main` 里 `getent hosts task_server` 也成功（`R/check2-cg2-*.txt`）。

同端口：`sidecar` 的 `netstat` 显示 8080、9090、9111、9112 在监听，`task_server` 里再绑定 9111 返回 `EADDRINUSE`（它自己在用），
而 `main` 同时访问 `task-server:9111`（task server）和 `sidecar:9111`（sandboxd）都成功。另外每个服务的 sandboxd 都在 8080/9090，
互不冲突（`R/check2-same-port.txt`）。

env-multi 任务自己的检查：`main` 看到 `HARBOR_STARTUP_ENV_TEST=multi-container-injected`，`sidecar` 写入共享卷的是 `unset`，
与 Docker Compose 下一致（`R/check2-envmulti.txt`）。

**未声明的端口**：Service 只列 9111，同一 Pod 在 8080 也监听。经 VIP 访问 9111 `open`、8080 **超时**；直连 Pod IP 两个端口都 `open`
（`R/check2-vip-undeclared-port.txt`，用 system 池上的两个 runc Pod 测，Service 行为与运行时无关）。

### 3. 两个 trial 之间的隔离

| 从 | 到 | 结果 |
| --- | --- | --- |
| `em1-main`（public） | `cg1` 三个 VIP 与三个 Pod IP | 全部超时 |
| `cg1-main`（allowlist） | `em1` 两个 VIP 与两个 Pod IP | 全部超时 |
| `cg1-task-server`（none） | `em1-main` VIP 与 Pod IP | 超时 |
| `m0-client`（runc，无出站策略） | `cg1` Pod 的 9111/8080 与 VIP | 全部超时（入站被拦） |

同名服务在两个项目里各自解析到自己的 VIP：`cg1-main` 里 `sidecar`=10.88.13.12，`em1-main` 里 `sidecar`=10.88.8.19
（`R/check3-*.txt`）。

### 4. 每服务出站

| 服务（模式） | DNS | `1.1.1.1:443` | `8.8.8.8:443` | 互联网 HTTP(S) | 元数据 | 项目内 |
| --- | --- | --- | --- | --- | --- | --- |
| `cg1-task-server`（none） | 失败 | 超时 | 超时 | — | 超时 | `sidecar:9111` 200，`main:8080` 200 |
| `cg1-main`（allowlist：DNS + 1.1.1.1/32:443） | 通 | open | 超时 | `https://example.com` 超时 | 超时 | `task-server:9111` 200 |
| `em1-main`（public） | 通 | open | open | `http://example.com` 200 | 超时；API server `10.88.0.1:443` 超时 | `sidecar:8080` 200 |
| `em1-sidecar`（none） | — | — | — | `example.com` 失败 | — | `main:8080` 成功 |

`none` 服务的入站（`main` → `task_server`）和出站（`task_server` → `sidecar`、`main`）在项目内都通：项目策略与模式策略相加，
项目策略放行同项目的 Pod（经 VIP 也一样，Dataplane V2 按后端 Pod 的身份判定）（`R/check4-*.txt`）。

### 5. 每服务内存

`em1-sidecar`（limit 256Mi）里 `/proc/meminfo` 的 `MemTotal` = **262144 kB**，即它自己的 limit（M0 B4 的多容器形式里每个容器看到的是 Pod 合计）。
`tail /dev/zero` 超限后：

- exec 中断（`containerManager.WaitPID failed: EOF`），事件 `SandboxChanged: Pod sandbox changed, it will be killed and re-created`：
  整个 gVisor 沙箱被杀，kubelet 重建（init 容器重跑），sidecar `restarts=1 last=OOMKilled/128`。
- 其它服务不受影响：`em1-main`、`cg1-main`、`cg1-task-server` restarts=0；`em1-main` 经 VIP 访问重启后的 `sidecar` 200，经 router exec 成功
  （`R/check5-after.txt`、`R/check5-others.txt`）。
- **Sandbox 自身的条件里看不到 OOM**：15 s 后 `em1-sidecar` 已是 `Ready=True DependenciesReady`。OOM 只在 Pod 的
  `lastState.terminated.reason` 里。网关要读 Pod 状态或 kube-state-metrics。
- GMP（150 s 后查询）：`kube_pod_container_status_last_terminated_reason{exported_namespace="sandbox-poc", exported_pod="em1-sidecar",
  exported_container="sidecar", reason="OOMKilled"} = 1`，只有这一条；`kube_pod_container_status_restarts_total` 只有 `em1-sidecar` 为 1，
  其余 4 个服务为 0（`R/check5-gmp.txt`）。按 `exported_pod` = Sandbox 名 = `<trial>-<service>` 即可归到 trial 和服务。

注意：沙箱重建后 Pod IP 可能变化；用 VIP 做名字解析不受影响，这也是先建 Service 的好处之一。

### 6. 共享卷

worker（system 池 runc Pod）预先建 `m0-compose/<trial>/startup-evidence` 并 `chown 1000:1000`。`cg1-main` 以 root 和
`setpriv --reuid=1000` 各写一个文件，`cg1-sidecar` 读到两者并写回一个文件，worker 看到全部 4 个文件，属主 `0:0` 与 `1000:1000`
原样保留；`em1` 的同名卷是另一个目录，只有自己的 `sidecar-env`（`R/check6-*.txt`）。inline `nfs` 卷要求目录事先存在，
所以预建这一步是必须的，不只是为了 uid 1000。

### 7. `stop_service`

删除 `cg1-sidecar`：Sandbox 0.54 s 删除，Pod 1.9 s 消失（`R/check7-timing.txt`）。之后：

- `cg1-main`、`cg1-task-server` 仍 `Ready=True`、restarts=0；经 router exec `main` 和 `task_server` 都成功（`R/check7-*.txt`）。
- `sidecar` 的 Service 留着，EndpointSlice 为空；`sidecar` 仍解析到 `10.88.13.12`，连接**超时**。网关若要模仿 Compose 的行为，
  可以同时删 Service（名字不再解析需要重写 hosts，做不到即时），或者接受超时。
- 这一步里 `main` 访问 `task_server:9111/health` 成功，是因为之前在 `cg1-main` 里手工用 `kubectl exec` 追加过一行 `/etc/hosts`
  （检查 10 第 1 条的验证），不代表 `hostAliases` 方案能解析 `_` 名。

### 8. 非 agent 服务的 exec 与文件

经 router（`m0-client` 的 ServiceAccount token，TLS 8443）：

| 目标 | 操作 | 结果 |
| --- | --- | --- |
| `cg1-task-server`:9090 | `Execute`（hostname、os-release、`ls /code`） | 返回 `cg1-task-server`、Debian 13、`task_server.py` |
| `cg1-task-server`:8080 | `PUT /v1/files/tmp/poc.bin` 再 `GET` | 204，200 内容一致；`kubectl exec` 看到同一文件 |
| `cg1-sidecar`:9090（alpine） | `Execute`（alpine-release、`ls -l /startup`） | `3.21.10` 与共享卷文件列表 |
| `cg1-sidecar`:8080 | `GET /v1/files/startup/sidecar-env` | 200 `unset` |
| `cg1-main`:9090 | `Execute` | 成功 |

每个服务都在 8080/9090，不需要 M0 B6 那样的高位端口，router 按 Sandbox 名区分（`R/check8-*.txt`）。`task_server` 是 `none` 模式，
不影响 router 入站（项目策略和 `m0-net-ingress-router` 都放行 router → 8080/9090）。

### 9. 按标签删除整个 trial

`kubectl delete sandboxes,services,networkpolicies,configmaps -l compose-project=<trial> --wait=true`，再等 Pod 消失：

| trial | 对象删除完成 | Pod 全部消失 |
| --- | --- | --- |
| `cg1`（此时 2 个 Sandbox） | 3.4 s | 3.8 s |
| `em1` | 2.9 s | 4.1 s |
| `cg2` ×5 | 3.8–4.1 s | 4.2–5.1 s |
| `cgm`（多容器）×5 | 1.7–1.8 s | 3.8–5.5 s |

每次之后 `get sandboxes,services,networkpolicies,configmaps,pods -l compose-project=<trial>` 都是 `No resources found`
（`R/check9-*.txt`、`R/check1-*-teardown.txt`、`R/repeat-teardown.txt`）。共享卷目录不随之删除，由 worker 清理（cleanup.sh）。

### 10. 破坏模式或需要变通的地方

1. **`hostAliases` 不接受 `_`**（`R/underscore.txt`）：`ux-task-server` 的 Pod 被 API 拒绝，Sandbox 停在
   `Ready=False InvalidConfiguration: spec.hostAliases[0].hostnames[0]: Invalid value: "task_server": a lowercase RFC 1123 subdomain …`，
   没有 Pod。controller 不在 Sandbox 创建时校验，网关要自己检查。
2. **init 容器追加 `/etc/hosts` 无效**（`R/check10-init-hosts-lost.txt`）：init 容器 `printf … >>/etc/hosts` 成功退出，但三个服务容器里都没有
   这一行。kubelet 在每个容器启动时重写 Pod 的 hosts 文件。容器内 root 可以追加（`cg1-main` 手工验证），但容器重启后会丢，
   非 root 镜像不能写。
3. **可行的 `_` 方案：hosts ConfigMap 挂到 `/etc/hosts`**（`R/check2-cg2-*.txt`）。容器显式挂载 `/etc/hosts` 时 kubelet 不再管理该文件，
   内容由网关决定，不受 RFC 1123 限制，非 root 镜像也可用。必须写入 Pod 自己的主机名（Sandbox 名），否则：`cg2-task-server` 第一次
   用 23.5 s 才就绪，readiness 在 00:37:35–00:37:54 失败 8 次。原因是 `task_server.py` 的 `HTTPServer(("0.0.0.0", 9111))` 在 bind 时调
   `socket.getfqdn()`，查 Pod 主机名，hosts 里没有就走 DNS，`none` 模式下 DNS 被拦，等超时。加上 `<VIP> task_server task-server cg2-task-server`
   之后为 2.4 s。M0 网关若用这种方式，hosts 文件应包含 localhost、所有服务（原名与 `-` 名）、各 Sandbox 名。
4. **ClusterIP 只转发声明的端口**（`R/check2-vip-undeclared-port.txt`）：见检查 2。另外 ClusterIP Service 至少要有一个端口，
   不监听任何端口的服务（Harbor 的 `main` 通常如此）也要占一个（本次用 sandboxd 的 8080）。
5. **Service 与 Sandbox 同名**：controller 对 `spec.service` 未设置的 Sandbox 不创建 headless Service，也不接管已有的同名无主 Service
   （代码：`reconcileService`，`desired == nil` + unowned → 不处理），实测 Sandbox 都 `Ready=True`，没有冲突。但 router 的回退路径是
   `http://<X-Sandbox-ID>.<ns>.svc`：Pod 未就绪、缓存未命中时，router 会把请求发到这个 ClusterIP，而它只转发 Compose 端口，
   不含 sandboxd 的 8080/9090 [UNVERIFIED：未构造该场景]。给 Service 另起名字（如 `<trial>-<service>-c`）可以避开。
6. **依赖就绪的语义差异**：Service 只把 Ready 的 Pod 放进 endpoints。一个有 healthcheck 的服务在健康之前，经 VIP 是连不上的；
   Compose 里 `service_started` 的依赖方可以在对方未健康时就连接。需要时可设 `publishNotReadyAddresses: true` [UNVERIFIED：未测]。
7. **OOM 不反映在 Sandbox 条件上**（检查 5）：需看 Pod 或 kube-state-metrics。OnFailure 下沙箱被整个重建，服务内存状态丢失。
8. 未遇到 `hostAliases` 条数、Service 数量方面的限制（每个项目 2–3 条/个，远低于任何上限）；controller 对多个 Sandbox 并发创建、
   删除没有异常。

## 能直接用 / 需要变通 / 不能用

| 类别 | 内容 |
| --- | --- |
| 直接可用 | 每服务一个 gVisor Sandbox；ClusterIP VIP + `hostAliases`（无 `_` 名）；按拓扑分批创建 + readiness 等待；项目级 NetworkPolicy + 每服务出站模式；每服务 requests/limits 与 OOM 归因（GMP）；inline `nfs` 共享卷；每服务 sandboxd 经 router exec/文件（统一 8080/9090）；删 Sandbox 实现 `stop_service`；按 `compose-project` 标签一次删除 |
| 需要变通 | `_` 服务名（hosts ConfigMap 挂 `/etc/hosts`，含自身主机名）；未声明的端口（推断端口或用 Pod IP）；无端口服务的 Service（占位端口）；共享卷目录须预建并 chown；OOM 要从 Pod/KSM 读；停掉的服务名连接超时而非失败 |
| 不能用 / 未覆盖 | Compose 中"任意端口互通"的完整语义（ClusterIP 做不到）；`network_mode`/`ipc: service:x`（需合进一个 Sandbox，本次任务里没有）；`cap_add: NET_ADMIN` 式的容器内 iptables（用 NetworkPolicy 代替） |

## 成本：与多容器形式对比

| 项目 | 每服务一个 Sandbox（`cg2`） | 一个多容器 Sandbox（`cgm`） |
| --- | --- | --- |
| 每 trial 的 Pod | 3 | 1 |
| 其它对象 | 3 Sandbox、3 Service（+3 EndpointSlice）、1 NetworkPolicy、1 hosts ConfigMap | 1 Sandbox（NetworkPolicy 视需要） |
| 热启动到全部 Ready | 11.6–12.0 s（脚本用 kubectl；预计 API 直调 6–7 s） | 5.4–6.3 s |
| 冷启动（0 节点） | 81.3 s，主要是扩节点 | 未测，扩节点部分相同 |
| 删除到 Pod 消失 | 4.2–5.1 s | 3.8–5.5 s |
| 空闲内存（`kubectl top`，90 s 后） | 18 + 36 + 49 = **103 MiB** | **53 MiB**（7 + 7 + 38） |
| 空闲 CPU | 2 + 1 + 22 m | 3 m |
| 调度 | 每个 Pod 单独调度，可分散到多个节点 | 整个项目必须放进一个节点 |
| init 容器 / sandboxd 实例 | 每服务一份 | 一份 init，每服务一个 sandboxd（不同端口） |

每多一个服务，大约多 25 MiB 空闲内存（一个 gVisor Sentry + 一个 sandboxd）和一次 2–3 s 的沙箱启动（依赖链上串行）。
`task_server` 的 22m CPU 来自每 3 s 一次的 exec readiness 探测（在 gVisor 中起一个 python）；多容器形式里同一命令是 `startupProbe`，
成功后不再执行。

## 如何运行

```sh
export KUBECONFIG=<当前 context 为 PoC 的 kubeconfig>
cd pranalab/tests/m0/compose
./run.sh                      # setup underscore up names isolation egress volume exec stop oom teardown compare
./run.sh repeat top vipports  # 热启动重复 3 次、空闲资源、VIP 未声明端口
./cleanup.sh                  # 删除所有 m0.pranalab.ai/test=compose 对象和共享盘上的 m0-compose/，等两个沙箱池回到 0
```

`RUN_DIR=results/<目录>` 可以在同一个结果目录里续跑某几个阶段。`HARBOR_DIR` 指向 Harbor 检出目录（默认
`~/orca/workspaces/harbor/sandbox-overcommit-modes`），用于读取 `task_server.py`。

| 文件 | 内容 |
| --- | --- |
| `lib.sh` | 复用 `../lib.sh`（context 检查、镜像、router 辅助函数）；渲染清单、建 Service、生成 hosts、分批创建与等待、按标签删除 |
| `run.sh` | 各检查阶段 |
| `probe.py` | 在服务内探测 TCP、HTTP、DNS |
| `manifests/` | 每个服务的 Sandbox、Service、项目 NetworkPolicy、多容器对照、NFS worker、VIP 端口检查 |
| `cleanup.sh` | 清理 |

运行中的一处偏差：`repeat` 阶段运行时编辑了 `run.sh`，脚本在所有轮次结束后报了一个语法错误退出（`./run.sh: line 244`），
不影响已记录的结果。终端日志在 `R/logs/`。

## 清理

见 `results/cleanup-*/`：`sandbox-poc` 中带 `m0.pranalab.ai/test=compose` 的对象已全部删除，共享盘上的 `m0-compose/` 已删除
（只剩 `lost+found`）。最终节点见下。

2026-12-02 00:44–00:47 UTC 的清理结果（`results/cleanup-20261202t004441`）。`cleanup.sh` 删除对象之后，又在 system 池上单独跑了 `run.sh vipports`
（两个 runc Pod 和一个 Service，跑完即删）；之后再查 `kubectl -n sandbox-poc get all,sandboxes,networkpolicies,configmaps -l m0.pranalab.ai/test=compose`
为 `No resources found`。最终节点：

```
NAME                                     STATUS   ROLES    AGE   VERSION               GKE-NODEPOOL
gke-agent-sandbox-system-2fd285a7-6hf0   Ready    <none>   16h   v1.36.5-gke.2370000   system
gke-agent-sandbox-system-2fd285a7-j1rr   Ready    <none>   16h   v1.36.5-gke.2370000   system
```
