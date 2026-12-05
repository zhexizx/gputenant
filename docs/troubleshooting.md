# 排障记录

记录本项目在本地搭建（WSL2 + Docker Desktop / kind）与降级实验过程中实际遇到并验证过根因的问题，以及已固化进脚本和编排器的预防措施。

编号 `1`–`16` 沿用记录顺序以保持与代码注释、脚本提示及实验报告的交叉引用一致；下方先按场景提供速查索引。

## 问题速查索引

### 一、本地环境与网络接入

- [#1 从 WSL 访问租户 API 超时](#1-从-wsl-访问租户-api-超时)：Docker Desktop 网桥在虚拟机内，需通过 `socat` 本地端口代理访问
- [#6 预检把只读 sysctl 误判为可写](#6-预检把只读-sysctl-误判为可写)：特权容器内 `[ -w ]` 对 root 恒为真，需改为检查权限位
- [#13 容器化的 API 在 WSL 中访问不到](#13-容器化的-api-在-wsl-中访问不到)：`--network host` 落在虚拟机网络，需经 `api-proxy` 暴露到 `127.0.0.1:18081`

### 二、租户控制面与节点启动

- [#2 kubeadm join 等待 kubelet 超时](#2-kubeadm-join-等待-kubelet-超时)：节点继承 Docker Desktop swap，需在 TCP 下发 `failSwapOn: false`
- [#3 kube-proxy 与 Calico 同时崩溃且节点一直 NotReady](#3-kube-proxy-与-calico-同时崩溃且节点一直-notready)：`nf_conntrack_max` 只读导致 `kube-proxy` 崩溃，改为自管并设 `--conntrack-max-per-core=0`
- [#5 模拟 GPU 环境的正常差异说明](#5-模拟-gpu-环境的正常差异说明)：`nvml-mock` 标签、MIG 日志、`vgpu-monitor` 状态与模拟显存容量说明（非报错）

### 三、HAMi 调度与降级实验

- [#4 hami-scheduler CrashLoop 导致 GPU Pod 静默退回默认调度器](#4-hami-scheduler-crashloop-导致-gpu-pod-静默退回默认调度器)：旧版 Helm 值键名被静默忽略导致加载旧镜像
- [#7 在节点 FORWARD 链加 DROP 无法稳定断开隧道](#7-在节点-forward-链加-drop-无法稳定断开隧道)：Felix 定期置顶 `cali-FORWARD` 放行已有连接，改为在 agent 命名空间阻断
- [#8 准入策略已生效但门禁一直判定未生效](#8-准入策略已生效但门禁一直判定未生效)：`pipefail` 下把预期报错的 `kubectl` 直接接给 `grep -q` 导致管道返回非零
- [#9 实验前置检查把自身启动命令误判为冲突](#9-实验前置检查把自身启动命令误判为冲突)：复合命令父 shell 匹配到自身脚本名，改为排除自身及祖先进程
- [#10 上一步隧道告警未解除导致 webhook 故障实验中止](#10-上一步隧道告警未解除导致-webhook-故障实验中止)：隧道恢复后告警需 1–2 分钟解除，改为前置轮询等待
- [#11 事件型告警被误判为本次故障触发](#11-事件型告警被误判为本次故障触发)：`HamiWebhookFailOpen` 残留自上一步实验，改为校验 `activeAt` 晚于故障注入时间

### 四、日常重启、睡眠与外部依赖

- [#12 WSL 拉取 GHCR OCI chart 偶发失败](#12-wsl-拉取-ghcr-oci-chart-偶发失败)：WSL 与 Docker Desktop 间 vsock 凭证通信偶发超时，重试即可
- [#14 GitHub 对 Prometheus chart 间歇返回 504](#14-github-对-prometheus-chart-间歇返回-504)：边缘节点对单个 release 包瞬时 504，待恢复后重跑并确认恢复状态
- [#15 机器睡眠后 Calico CNI token 过期导致新 Pod 起不来](#15-机器睡眠后-calico-cni-token-过期导致新-pod-起不来)：单调时钟刷新落后于墙上时间过期，重启 `calico-node` 恢复
- [#16 Docker Desktop 重启后工作节点未自启及 HAMi 短暂报错](#16-docker-desktop-重启后工作节点未自启及-hami-短暂报错)：手动 `docker start` 节点容器，等待 `nvml-mock` 重写 CDI 文件后自愈

---

## 1. 从 WSL 访问租户 API 超时

- **现象：** `TenantControlPlane`（TCP）已 Ready，但在 WSL 中执行 `kubectl --kubeconfig tenant-a.kubeconfig get --raw /readyz` 报 `dial tcp 172.18.255.200:6443: i/o timeout`。
- **排查过程：** 从 `kamaji-control-plane` 容器内 `curl` 同一地址返回 `200`，说明租户控制面与 MetalLB 均正常。`docker info` 显示运行引擎为 `Docker Desktop`；WSL 内不存在 `docker0` 或 `br-*` 网桥网卡，`ip route get 172.18.255.200` 走默认网关。
- **根因：** 常规 Linux 原生 Docker 环境下宿主机可直接路由到 `kind` 网桥，但 WSL2 + Docker Desktop 架构下 `kind` 网桥位于 Docker Desktop 虚拟机内部，WSL 侧没有到 `172.18.0.0/16` 的路由。
- **处理：** 为每个租户启动一个 `socat` 代理容器（`tenant-*-api-proxy`），将 `127.0.0.1:16443+`（如 `16443`、`16444`）转发至对应租户的 MetalLB IP；宿主机侧 `tenant-*.kubeconfig` 改连本地代理端口，并显式设置 `tls-server-name` 为 LB IP，保证 TLS 证书校验依然生效。工作节点容器本身位于 `kind` 网络内，继续使用未改写地址的 `*.internal.kubeconfig`。

## 2. kubeadm join 等待 kubelet 超时

- **现象：** 执行 `kubeadm join` 报错 `The kubelet is not healthy after 4m0s`，节点内请求 `curl http://127.0.0.1:10248/healthz` 失败。
- **排查过程：** `journalctl -u kubelet` 报 `running with swap on is not supported`；节点内 `free -h` 显示有 4 GiB swap，而 `/var/lib/kubelet/config.yaml` 中 `failSwapOn: true`。
- **根因：** 工作节点容器共享 Docker Desktop 虚拟机的 swap 视图。`kind` 自行创建的节点之所以能启动，是因为 `kind` 生成配置时主动关闭了 `failSwapOn`；手动 `kubeadm join` 的节点使用的是 Kamaji 下发的默认 kubelet 配置。`--ignore-preflight-errors=all` 只跳过 `kubeadm` 预检，不会影响 kubelet 启动校验。
- **处理：** 在 `TenantControlPlane` 的 `kubelet.configurationJSONPatches` 中添加 `failSwapOn: false`，删除原节点容器后重新执行 join。

## 3. kube-proxy 与 Calico 同时崩溃且节点一直 NotReady

- **现象：** `kube-proxy` 处于 `CrashLoopBackOff`，`calico-node` 卡在 `Init:1/3`，节点状态持续 `NotReady` 并报 `cni plugin not initialized`。
- **排查过程：** `install-cni` 日志报 `dial tcp 10.96.0.1:443: connection refused`，这只是下游症状；真正源头在 `kube-proxy` 日志中的 `open /proc/sys/net/netfilter/nf_conntrack_max: permission denied`。
- **根因：** Kamaji 默认生成的配置中 `conntrack.maxPerCore: null`，`kube-proxy` 按默认值计算 `32768 × 24 核 = 786432`，大于当前值 `262144` 并尝试写入内核参数。节点容器内该 sysctl 只读，`kube-proxy` 启动即退出 → ClusterIP 规则未写入 → Calico 初始化无法通过 `10.96.0.1:443` 获取 token → CNI 始终未就绪。
- **走过的弯路：**
  1. **直接修改租户 `kube-proxy` ConfigMap 为 `maxPerCore: 0`**：仿照 `kind` 管理集群的配置改完后，一旦触发 TCP reconcile，Kamaji 会将 ConfigMap 还原为 `null`，`kube-proxy` 再次按 `786432` 崩溃。而且 `kubectl rollout status` 当时误报成功，因为容器在崩溃前短暂达到可用状态。
  2. **通过 `--cpuset-cpus` 将节点限制为 8 核**：希望让 `8 × 32768 = 262144` 刚好等于当前值。节点内 `nproc` 确实变为 8，但 `kube-proxy` 依然算出 `786432`。Kubernetes v1.36.4 的 `detectNumCPU` 通过 cAdvisor 读取 `/sys/devices/system/cpu` 拓扑，容器内可见的 CPU 拓扑仍是 24 核，不受 cpuset 影响。
  3. **未采用调高宿主机内核参数**：从 Docker 可进入的网络命名空间（包括 `--pid=host` + `nsenter -t 1 -n`）查看，该 sysctl 均为只读。
- **处理：** 不启用 TCP 的 `kubeProxy` addon，改为由 [`manifests/kube-proxy.yaml`](../manifests/kube-proxy.yaml) 自管 `kube-proxy`，并显式配置 `--conntrack-max-per-core=0`。验证脚本改为在触发 reconcile 与重启后直接检查 iptables 中的 `KUBE-SERVICES` 规则。
- **注意点：** 修改集群资源前先确认其控制权归属；验证修复是否持久要看实际生效状态，不能只看 `rollout status` 或 `nproc`。

## 4. hami-scheduler CrashLoop 导致 GPU Pod 静默退回默认调度器

- **现象：** TC-03 失败，测试 Pod 的 `schedulerName` 为 `default-scheduler` 且持续 `Pending`，事件报 `Insufficient nvidia.com/gpucores, nvidia.com/gpumem`；`hami-scheduler` 仅 `1/2 Ready`。
- **排查过程：** `vgpu-scheduler-extender` 容器日志报 `unknown flag: --extender-bind`。检查实际运行的镜像为 `projecthami/hami:v2.10.0` 而非本地构建的 `hami:local`；查看 `hami:local --help` 确认新镜像支持 `--extender-bind`。
- **根因：** 安装时沿用了旧版 HAMi chart 的参数键名（`scheduler.image.*`、`scheduler.kubeScheduler.imageTag`），而当前仓库固定的 chart commit 中这些键名已变更。Helm 遇到未定义键不会报错而是直接忽略，导致新版 chart 模板配上了上游旧镜像。正确键名为 `scheduler.extender.image.*`、`devicePlugin.monitor.image.*` 与 `scheduler.kubeScheduler.image.tag`。
- **处理：** 改用正确的 Helm 键名；在安装前增加模板渲染校验，并在验证脚本中检查实际运行镜像，发现回落到上游镜像立即报错。
- **注意点：** 此次故障也顺带印证了 webhook 不可用且 `failurePolicy=Ignore` 时，GPU Pod 会被静默放行并交给默认调度器。但该现象由调度器崩溃触发，需与 Konnectivity 隧道中断引起的放行场景区分（隧道降级结论见 [`docs/failure-report.md`](failure-report.md)）。

## 5. 模拟 GPU 环境的正常差异说明

以下四项均为本地 `kind` + `nvml-mock` 模拟环境下的正常行为，属于预期差异而非故障：

- **`nvidia.com/gpu.present` 节点标签**：`nvml-mock` chart `0.6.0` 不会自动给节点打标签（其 NOTES 明确要求手动添加），已由本项目的租户编排脚本与编排器自动补齐。
- **启动日志中的 `mig` 关键字**：当前固定版本的 HAMi 启动时会固定打印 MIG 相关 CLI flag，因此不能用 `grep -i mig` 无输出来判断 MIG 已关闭；实测 `migStrategy` 为 `none`，节点上报容量正常。
- **`vgpu-monitor` 容器状态**：使用当前本地构建的 `hami:local` 镜像时，两个租户的 `vgpu-monitor` 均可正常达到 `2/2 Ready`，在模拟环境下不会出现 `CrashLoopBackOff`。
- **模拟单卡显存容量**：模拟 A100 上报 `40960 MiB`，模拟 T4 上报 `16384 MiB`（因此针对 T4 的单卡超显存探针 `over-card` 申请 `20000 MiB` 即可稳定触发超限）。

## 6. 预检把只读 sysctl 误判为可写

- **现象：** 预检脚本输出 `可写=yes` 并跳过 conntrack 告警，但 `/proc/sys/net/netfilter/nf_conntrack_max` 的实际权限位是 `-r--r--r--`。
- **根因：** 在特权容器内以 `root` 身份执行 `[ -w <文件> ]` 时，权限位限制会被绕过，测试恒成立。
- **处理：** 改为解析 `stat -c %A` 的实际权限位判断是否可写。同时对检查脚本本身做反向测试（如故意传入错误 HAMi Helm 键、手动停止调度器），确认异常情况下能够真实报错。

## 7. 在节点 FORWARD 链加 DROP 无法稳定断开隧道

- **现象：** 首次隧道断网实验（`results/day4-5-20261102-173829/baseline/`）在 `tenant-b-worker` 节点的 `OUTPUT` 和 `FORWARD` 链插入 `-d <LB_IP> --dport 8132 -j DROP`。随后 4 分钟内 `kubectl logs ds/konnectivity-agent` 始终成功，断网门禁未通过，未创建测试 Pod；结束时 `FORWARD` 链上的 `DROP` 仅命中 13 个包。
- **排查过程：**
  - `konnectivity-agent` 非 `hostNetwork`（Pod IP `10.244.66.130`），访问控制面 LB 的流量走节点 `FORWARD` 链，不走 `OUTPUT` 链。
  - 单独复现并每 10 秒观察一次规则顺序：刚插入时 `DROP` 排在第 1 位，10 秒内 Calico 的 `cali-FORWARD` 即回到第 1 位，`DROP` 被挤到第 2 位。
  - agent 对应的 `cali-fw-calid395ae9544c` 首条规则为 `--ctstate RELATED,ESTABLISHED -j ACCEPT`。
  - 复现过程中有一次旧连接恰好断开，之后隧道持续不通且 `DROP` 计数持续增加。
- **根因：** Calico Felix 会定期把自身跳转规则重新插回链首。一旦 `cali-FORWARD` 回到第 1 位，agent 已建立的长连接就会在 `cali-fw-*` 中直接被 `ACCEPT`，不会命中后面的 `DROP`，只有新建连接会被拦截。隧道是否真正断开，完全取决于 `DROP` 位于第 1 位的那几秒内旧连接是否恰好断开，结果不稳定。
- **处理：** 改为通过 `nsenter -t <agent PID> -n` 将规则直接加到 `konnectivity-agent` Pod 网络命名空间的 `OUTPUT` 链。该命名空间内没有 Calico 规则，已建立的连接也会立即被拦截。阻断期间每次轮询都核对 agent PID 未变且规则仍在（若 Pod 重建导致命名空间切换、规则丢失，则整轮作废），实现见 [`experiments/lib.sh`](../experiments/lib.sh)。
- **注意点：** 规则插入成功不等于流量已被阻断，验证时必须同时核对规则顺序、命中计数以及实际连接状态。

## 8. 准入策略已生效但门禁一直判定未生效

- **现象：** `results/day4-5-20261102-193852/fix-b/` 中 apply 准入策略后等待 90 秒，实验门禁仍报 `准入策略没有生效` 并中止 `fix-b`。
- **排查过程：** 手动 apply 同一策略，15 秒后 `status.typeChecking` 为空（无 CEL 类型错误）；用 `kubectl create --dry-run=server` 创建违规 Pod 返回 `denied request: GPU Pod must use hami-scheduler`，说明策略已实际生效。
- **根因：** 门禁判断写成 `kubectl create --dry-run=server ... | grep -q '<拒绝信息>'`。[`scripts/lib.sh`](../scripts/lib.sh) 开启了 `set -euo pipefail`，局部的 `set +e` 只关闭了 `-e`，`pipefail` 依然有效。策略正常拒绝请求时 `kubectl` 返回退出码 `1`，即便 `grep -q` 匹配成功，整条管道仍返回 `1`。
- **处理：** 先将 `kubectl` 输出保存到变量，再判断变量内容是否包含拒绝信息。其余管道的上游命令均正常返回 `0`，不受影响。
- **注意点：** 在 `pipefail` 模式下检查命令的报错输出时，不要把预期返回非零的命令直接通过管道接给 `grep -q`。

## 9. 实验前置检查把自身启动命令误判为冲突

- **现象：** 将 `verify-from-scratch.sh` 与 `experiments/run.sh` 写在同一条命令行中依次执行时，重建完成后实验立即报 `有其他测试或环境脚本在运行`，打印出的冲突进程正是这行命令本身（`results/day4-5-20261103-111733/`）。
- **根因：** 前置检查 `guard` 用 `pgrep -af` 按命令行匹配 `scripts/verify-from-scratch.sh` 等脚本名。前一个脚本虽然已经退出，但运行整条复合命令的父 shell 仍在存活，其命令行仍包含该脚本名，从而匹配到了自己。
- **处理：** `guard` 匹配时沿 `/proc/<pid>/status` 的 `PPid` 向上遍历，排除自身及全部祖先进程。并发保护未放宽——真正并发运行的环境脚本是独立进程，不属于实验进程的祖先，照样会被拦截。
- **验证：** 已验证两类场景（外层命令行带有已结束的 `scripts/verify-from-scratch.sh` 不再误报；另起独立 `scripts/up.sh` 进程时仍报冲突），并于 2026-11-09 在真实实验中复现 `bash -c './scripts/04-verify-env.sh tenant-a; ./experiments/run.sh'`，前置检查无误报，基线、方案 A、方案 B、webhook 故障四步全部返回 `0`（`results/day4-5-20261109-162805/`）。

## 10. 上一步隧道告警未解除导致 webhook 故障实验中止

- **现象：** `results/day4-5-20261103-111859/` 中前三个实验通过，随后 `webhook-down.sh` 一启动就报 `开始前就有告警在 firing` 并中止。
- **根因：** 上一步方案 B 刚执行过隧道断网，恢复后 `ApiserverToNodePathDown` 与 `KonnectivityAgentDisconnected` 需要 1–2 分钟才自动解除，而原前置检查只即时查询一次。
- **处理：** 改为轮询等待（最长 300 秒），待故障状态告警全部解除后再启动实验。

## 11. 事件型告警被误判为本次故障触发

- **现象：** `results/day4-5-20261103-113034/webhook-down/` 报告 `CHECK PASS: HamiWebhookFailOpen 真实触发`，但核对发现其 `activeAt` 比本次缩容 webhook 早了 149 秒。
- **根因：** `HamiWebhookFailOpen` 统计最近 5 分钟的放行次数。上一步方案 B 的隧道实验也产生过放行，导致该告警在 webhook 故障实验开始时仍处于 `firing` 状态。旧检查仅判断“观察期间是否 firing”，未核对触发时刻；另外，脚本记录的“首次观察到”时间是在探针跑完后才开始采样，只能作为触发时间上限而非真实触发时间。
- **处理：** 实验开始前先等待该告警解除（最长 420 秒）；判定逻辑收紧为 `activeAt` 必须晚于 webhook 缩容时刻，并在实验报告中同时记录 `activeAt`。修复后重跑证据见 `results/webhook-down-20261103-115651/`。
- **注意点：** 验证一条告警确由本次故障触发，必须先确认故障注入前它未激活，再核对其触发时间晚于故障注入时刻。

## 12. WSL 拉取 GHCR OCI chart 偶发失败

- **现象：** 从零重建时，`nvml-mock` chart 渲染失败，报 `failed to perform "FetchReference" ... ghcr.io ... exit status 1`，前置日志出现 `WSL ... UtilAcceptVsock:271: accept4 failed 110`。
- **排查过程：** 几分钟后手动对同一个 chart 执行 `helm show chart` 一次成功，重跑全量重建也正常通过。
- **根因（推测，未复现验证）：** Helm 访问 OCI 仓库时会调用 Docker Desktop 的凭证助手，通信经过 WSL 与 Windows 之间的 vsock，该次连接超时。
- **处理：** 重试即可。如后续频繁出现，可为 OCI chart 拉取加重试，或参照 Kamaji chart 将其离线存入仓库。

## 13. 容器化的 API 在 WSL 中访问不到

- **现象：** `gputenant` 容器以 `--network host` 运行 `serve` 后，容器内 `wget 127.0.0.1:18080/healthz` 返回 `ok`，但 WSL 宿主机执行 `curl 127.0.0.1:18080` 连接被拒（`rc=7`）。此前使用 `8081` 端口时现象更隐蔽：`curl` 返回了 `404 page not found`，实际是 WSL 内另一个进程（ModelServe 的 operator）占用了 `8081`，请求并未到达容器。
- **排查过程：** 改为监听 `0.0.0.0` 后，WSL 本机与 `host.docker.internal` 仍不通，但位于 `kind` 网络中的容器可通过网关 `172.18.0.1:18080` 访问。说明 Docker Desktop 的 `--network host` 是其内部虚拟机网络而非 WSL 网络；容器内之前能连上管理集群的 `127.0.0.1:<端口>`，也是因为 `kind` 端口映射落在同一虚拟机内。
- **根因：** 与问题 [#1](#1-从-wsl-访问租户-api-超时) 相同——WSL 无法直达 Docker Desktop 虚拟机内部网络，只有通过 `-p` 发布的端口才会被转发至 WSL。
- **处理：** 沿用租户 API 的代理方式，在 [`deploy/docker-compose.yml`](../deploy/docker-compose.yml) 中增加位于 `kind` 网络的 `socat` 容器（`api-proxy`），将 `-p 127.0.0.1:18081` 转发到 `172.18.0.1:18080`（宿主机发布端口不能与容器内 host 网络端口相同，否则报 `address already in use`）。同在 `kind` 网络中的 Prometheus 直接抓取 `172.18.0.1:18080`。常规 Linux 原生 Docker 环境下 `--network host` 即本机网络，不需要这一层转发。
- **注意点：** 测试脚本拿到非预期响应时先确认响应来源；`404 page not found` 不符合本服务返回格式，应立即排查端口占用。

## 14. GitHub 对 Prometheus chart 间歇返回 504

- **现象：** 2026-11-09 运行 `experiments/alert.sh` 时，`helm upgrade` 报 `failed to fetch .../prometheus-29.40.3.tgz : 504 Gateway Timeout`，实验中止（`results/day4-5-20261109-162805/`、`results/day4-5-20261109-164827/`）。后续一轮实验本身通过，但收尾恢复 Prometheus 默认配置时再次遇到 504，环境停留在叠加了实验告警规则的状态（`results/day4-5-20261109-165724/`）。
- **排查过程：** `curl -I` 直连同一 URL，GitHub 在 0.06 秒内即返回 504（`x-github-edge-region: australiaeast`）；同一时间相邻版本 `prometheus-29.39.0.tgz` 返回正常的 302。16:47–17:10 期间每 30 秒探测一次呈间歇状态：约 8 分钟后恢复，几分钟后再次出现。
- **根因：** GitHub 边缘节点针对这一个 release 文件的瞬时故障，不在本项目代码。本项目受影响是因为 Prometheus chart 每次均在线下载，没有本地缓存。
- **处理：** 待该文件可下载后重跑 `experiments/alert.sh`，再用 `experiments/restore.sh` 恢复默认配置（重试第 3 次成功，实验规则已移除，两个租户 `gputenant status` 均恢复 `14/14`）。`gputenant create` 的 `monitoring` 步骤也会受同样问题影响，直接重跑即可（已完成步骤会自动跳过）。若后续频繁出现，可参照 Kamaji 将 chart 存入仓库并校验 `sha256`。
- **注意点：** 当恢复步骤也依赖外网时，恢复本身可能失败。脚本已准确报出“环境恢复失败”而未假装成功，跑完实验务必确认最后一行输出再离开。

## 15. 机器睡眠后 Calico CNI token 过期导致新 Pod 起不来

- **现象：** 2026-11-09 给看板截图时，`tenant-b` 新建 Pod 一直停在 `ContainerCreating`，事件报错 `plugin type="calico" failed (add): error getting ClusterInformation: connection is unauthorized: Unauthorized`。已在运行的 Pod 不受影响；`gputenant status tenant-b` 仍显示 `14/14` 且无告警（`results/calico-token-20261109-173550/before.txt`）。
- **排查过程：**
  - 节点 `/etc/cni/net.d/calico-kubeconfig` 中的 token 签发于 11/08 06:22 UTC，有效期 24 小时，至 11/09 06:22 已过期；`calico-node` 日志仅在建节点时写过一次。同期的 `tenant-a` 在 11/09 03:10 正常刷新过。
  - 核对 Calico v3.31.2 源码（`node/pkg/cni/token_watch.go`）：拿到 token 后休眠 `剩余有效期 ÷ 4` 并叠加最多 100% 随机抖动（即 6–12 小时后刷新），休眠使用 Go 的 `time.After`（按单调时钟计时）。
  - 两个节点上 `calico-node` 进程的累计运行时长（`ps -o etimes`，约 9.7 小时）比墙上时间（约 24.3 小时）少了约 14.6 小时，且虚拟机内 `CLOCK_MONOTONIC` 与 `CLOCK_BOOTTIME` 一致。说明 Windows 宿主机睡眠期间 Docker Desktop 虚拟机被整体暂停，单调时钟停止推进。
- **根因：** token 按墙上时间过期，刷新计时器按单调时钟推进。宿主机睡眠 14.6 小时后，`tenant-b` 抽到的刷新间隔超过 9.6 小时，直到 token 过期仍未唤醒刷新；`tenant-a` 抽到的间隔较短，恰好赶在过期前完成刷新。
- **处理：** 对 `tenant-b` 执行 `kubectl -n kube-system rollout restart ds/calico-node`，`calico-node` 启动时立即重新申请 token，新建 Pod 随即 `Running`（证据见 `results/calico-token-20261109-173550/after.txt`）。
- **注意点：**
  - `gputenant status` 只检查各步骤资源是否存在，无法发现“新 Pod 起不来”这类运行时问题；`gputenant verify` 会真实创建一个测试 GPU Pod，机器长休眠唤醒后建议先跑一次 `verify`。
  - 本地实验环境中，所有依赖定时器按周期刷新的组件都可能被宿主机睡眠拖过期，排查时优先对比进程运行时长（`ps -o etimes`）与墙上时间。

## 16. Docker Desktop 重启后工作节点未自启及 HAMi 短暂报错

- **现象：** 2026-11-11 重启 Docker Desktop 后，管理集群与 `tenant-*-api-proxy` 都在运行，但 `tenant-a-worker`、`tenant-b-worker` 处于 `Exited (255)`。手动 `docker start` 两个节点后，`gputenant status` 先停在 `12/14`（`tenant-a` 先是 `kube-proxy`、`monitoring` 未就绪，随后是 `hami`、`monitoring`），HAMi 容器报 `failed to inject CDI devices: unresolvable CDI devices nvidia.com/gpu=all` 并重启 2 次（`results/docker-restart-20261111-164145/hami-cdi-events.txt`）。
- **排查过程：**
  - 两个节点的重启策略是 `no`：`worker-node` 步骤执行 `docker run` 时未加 `--restart`（[`internal/tenant/steps_worker.go`](../internal/tenant/steps_worker.go)）；`kind` 自己建的管理集群节点带重启策略，因此会自动恢复。
  - 节点的 `/run` 是 tmpfs，容器重启后清空。`/var/run/cdi/nvidia.yaml` 由 `nvml-mock` 启动时写入，写入时间为 05:40:48 UTC；HAMi 容器在此之前启动因而找不到 CDI 设备，05:40:57 之后重试成功（`results/docker-restart-20261111-164145/cdi-timing.txt`）。
- **根因：** 两个因素叠加——工作节点容器没有配置自动重启策略；节点重启后 tmpfs 清空，CDI 描述文件需等 `nvml-mock` 重新写出，先启动的 HAMi 容器在文件就绪前找不到 `nvidia.com/gpu=all`，触发 kubelet 退避重试。
- **处理：** 手动执行 `docker start tenant-a-worker tenant-b-worker`，等待约 1 分钟后两个租户均恢复 `14/14`，`gputenant verify` 全部通过（`results/docker-restart-20261111-164145/status-poll.txt`、`verify-*.txt`），HAMi 依靠 kubelet 重试自动恢复。后续如给 `worker-node` 增加 `--restart unless-stopped`，需重新做一次从零验证。
- **注意点：** 确认容器都在运行时应按名字逐个核对，`docker ps` 有输出不代表工作节点已启动；依赖 tmpfs 上生成文件的组件在节点重启后存在短暂启动顺序竞争，先看事件并等待 kubelet 重试，不必急着重建。

---

## 预防措施与日常恢复检查

以下检查项已固化进脚本、编排器与测试套件中：

| 问题 | 已落地的检查或防护 | 位置 |
|---|---|---|
| #1 网络 | 打印引擎类型和路由；确认代理端口未被占用 | `scripts/00-preflight.sh` |
| #2 swap | join 前确认存在 swap 时已下发 `failSwapOn: false` | `scripts/03-tenant-worker.sh`、`internal/tenant/steps_worker.go` |
| #3 kube-proxy | 预检 conntrack；发现启用 addon 即报错；触发 reconcile 和重启后再核查 iptables 规则 | `scripts/00-preflight.sh`、`scripts/02-tenant-cp.sh`、`scripts/04-verify-env.sh` |
| #4 Helm 键 | 安装前渲染并检查镜像；部署后检查实际运行镜像 | `scripts/check-helm-render.sh`、`scripts/03-tenant-worker.sh`、`scripts/04-verify-env.sh` |
| 版本漂移 | Kamaji chart 存入仓库并校验 `sha256`，镜像固定 digest；记录运行中镜像 | `scripts/01-management.sh`、`scripts/04-verify-env.sh` |
| #7 隧道阻断 | 阻断规则加在 agent 命名空间；API 正常且隧道连续 3 次不通才创建测试 Pod；阻断期间核对 agent PID 与规则 | `experiments/lib.sh` |
| #9 实验冲突 | 排除自身及祖先进程，独立并发脚本仍拦截 | `experiments/lib.sh`（`guard`） |
| #10、#11 告警残留 | 开始前轮询等待告警解除；按 `activeAt` 判断是否为本次故障触发 | `experiments/webhook-down.sh` |
| 默认防护缺失 | 每个租户默认部署准入策略与 4 条告警；环境验证与 TC-09 均会检查 | `scripts/05-tenant-guardrails.sh`、`scripts/04-verify-env.sh`、`tests/tc-09.sh` |
| 手工改动掩盖问题 | 一条命令删除、从零重建并跑完全部测试 | `scripts/verify-from-scratch.sh` |

**Docker Desktop 重启、升级或宿主机长休眠后的推荐恢复顺序：**

1. 运行 `./scripts/00-preflight.sh` 核对引擎与本地代理状态。
2. 运行 `docker ps -a` 检查 `tenant-*-worker`，若为 `Exited` 则执行 `docker start` 拉起（见 [#16](#16-docker-desktop-重启后工作节点未自启及-hami-短暂报错)）。
3. 对每个租户执行 `bin/gputenant verify <tenant>` 验证新 Pod 创建与 GPU 调度正常（见 [#15](#15-机器睡眠后-calico-cni-token-过期导致新-pod-起不来)）。
