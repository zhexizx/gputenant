# gputenant

[![ci](https://github.com/zhexizx/gputenant/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/zhexizx/gputenant/actions/workflows/ci.yml)
[![e2e](https://github.com/zhexizx/gputenant/actions/workflows/e2e.yml/badge.svg?branch=main)](https://github.com/zhexizx/gputenant/actions/workflows/e2e.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

面向多团队共享 GPU 集群的场景，构建多租户 Kubernetes 算力平台，重点解决跨租户资源隔离、单卡算力利用率低和插件故障时配额绕过等问题。

系统采用两层隔离架构：租户间通过 Kamaji 托管独立控制面与工作节点实现硬隔离，租户内基于 HAMi 与命名空间配额按显存和算力切分共享单卡。租户的创建与销毁通过一条 CLI 命令或一次 REST API 请求自动完成，底层编排器将开通流程拆分为 14 个无状态幂等子步骤，实时探测集群状态以支持中断续做与逆序回收；故障防护方面，针对控制面隧道或 webhook 异常导致的 GPU Pod 静默放行问题，默认引入 `ValidatingAdmissionPolicy` 精确拦截违规请求，避免影响普通业务调度；同时绕开隧道构建故障期可用的 Prometheus 告警与 Grafana 分配率看板。

本地编排与 CI 自动化运行在单机 kind + `nvml-mock` 上，并已在**阿里云真实 NVIDIA Tesla T4 节点 + Kamaji 托管控制面**上完成端到端运行时隔离验证（见 [`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)）。

![Grafana 看板](docs/images/dashboard.png)

*Grafana 看板（`scripts/dashboard.sh up` + `scripts/demo-teams.sh up`）：tenant-a 的 A100 #0 由两个命名空间共享，tenant-b 的 T4 #1 单用户占用、T4 #0 空闲（深灰）。展示的是 HAMi 分配率。*

## 核心验证结果

### 1. 两层隔离与单卡共享

- **租户内按配额共享单卡**：在单张模拟 A100（40960 MiB）上为两个命名空间各配置 20000 MiB 显存 / 50% 算力配额，两方 Pod 正常共享同一张卡；即便物理卡仍有余量，单个命名空间超配额申请（6000 MiB）仍会被 HAMi webhook 以 `exceeding resource quota` 拒绝，另一命名空间不受影响（TC-10、`results/20261111-164346/`）。
- **真实 GPU 运行时隔离（10/10 通过）**：在阿里云两台 ECS（Kamaji 托管控制面 + NVIDIA Tesla T4 16GB 工作节点）完成实测，验证了显存、算力与故障边界：
  - **显存硬拦截**：分配 4096 MiB 显存时，容器内仅可见 4096 MiB，申请 5000 MiB 触发 HAMi-core OOM 拦截；关闭 HAMi 虚拟化控制（对照组）后恢复可见整卡 15360 MiB 且 5000 MiB 分配成功，确认拦截来自 HAMi-core。
  - **算力限流**：开启 `force` 强制限流策略后，将算力限额设为 30%（`gpucores=30`）相比 100% 算力执行同等矩阵乘，耗时由 6.470s 增至 10.360s（**1.60x**）。
  - **同卡故障隔离与默认防护**：同卡上某一命名空间 Pod 因超显存触发 OOM 退出时，同卡另一命名空间的正常计算任务不受影响、0 重启完成；`ValidatingAdmissionPolicy` 与经隧道的 Prometheus 告警规则检查均正常（[`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)、`results/real-gpu-20261202-160548/`）。

### 2. 故障期防配额绕过与告警

控制面与工作节点之间通过 Konnectivity 隧道通信，实验对比了隧道中断时三种处理策略并验证了告警有效性（[`docs/failure-report.md`](docs/failure-report.md)）：

- **默认配置会静默放行**：HAMi webhook 默认使用 `failurePolicy=Ignore`，隧道断开时 `kubectl apply` 在 0.2s 内返回成功，GPU Pod 回落到 `default-scheduler` 且不带 HAMi 注解，绕过配额与调度核算。
- **直接改为全量拒绝会误伤普通业务**：将 webhook 改为 `failurePolicy=Fail` 后，隧道断开期间会拒绝租户内所有新建 Pod，包括不申请 GPU 的普通工作负载，因此未采用。
- **默认引入 `ValidatingAdmissionPolicy` 精确拦截**：在 apiserver 侧原生执行，隧道断开时仅拒绝绕过 `hami-scheduler` 的 GPU Pod（报错 `GPU Pod must use hami-scheduler`），普通 Pod 照常创建（TC-09）。
- **替换失效告警**：原计划依赖组件状态的 `KonnectivityAgentUnavailable` 在断网 351s 内始终未触发；新增端到端隧道探测（`ApiserverToNodePathDown`）与连接数规则（`KonnectivityAgentDisconnected`）后，分别在断网后 **86s** 与 **136s** 准确告警并在恢复后解除。

### 3. 租户编排效率与容错恢复

- **无状态幂等与断点续做**：执行 `gputenant create` 或调用 `POST /tenants` 时，编排器内部自动顺序执行 14 个子步骤（见下方“架构”），每步各自实现 `Check` / `Apply` / `Delete` 且不落盘状态文件；创建中途被强行中断后重跑同一命令即可跳过已完成步骤继续执行，`delete` 按逆序清理未建完的半成品（[`internal/tenant/plan.go`](internal/tenant/plan.go)）。
- **开通耗时**：从零开通 `t4×2` 租户 3 次实测中位数 **214.5s**（214.3 / 214.5 / 221.7s），最慢三步为 monitoring（~60s）、calico（~55s）和 images（~30s）（`results/measure-x-20261109-140325/`，环境为 WSL2 + Docker Desktop 24 CPU / 16 GB，管理集群与镜像已就绪，同时运行另外两个租户）。

## 架构

```text
宿主机 Docker（kind 网络 172.18.0.0/16）
├── kamaji-control-plane        管理集群：Kamaji、cert-manager、MetalLB
│   └── tenants 命名空间
│       ├── tenant-a 控制面      TenantControlPlane（apiserver、etcd、konnectivity-server），MetalLB 分配 LB IP
│       └── tenant-b 控制面
├── tenant-a-worker             工作节点（kindest/node），经 Konnectivity 隧道连回控制面
│   └── Calico、kube-proxy、nvml-mock、HAMi（webhook / scheduler / device-plugin）、
│       ValidatingAdmissionPolicy、Prometheus 与 4 条告警
├── tenant-a-api-proxy          socat，将租户 apiserver 暴露在 127.0.0.1:16443+
└── tenant-b-worker / tenant-b-api-proxy
```

**租户自动开通流程**（执行 `gputenant create` 或 `POST /tenants` 时由程序内部自动按顺序完成，无需手动分步操作；`delete` 按相反顺序回收）：

1. **托管控制面（5 步）**：创建 `tenants` 命名空间（`tenants-namespace`）→ 创建 Kamaji 租户控制面（`control-plane`）→ 导出管理员凭证（`admin-kubeconfig`）→ 启动本地 API 代理（`api-proxy`）→ 生成租户 kubeconfig（`kubeconfig`）
2. **工作节点与 GPU 虚拟化（7 步）**：启动工作节点容器（`worker-node`）→ 加入租户集群（`join`）→ 部署 `kube-proxy`（`kube-proxy`）→ 部署 Calico 网络（`calico`）→ 导入节点镜像（`images`）→ 启动模拟 GPU（`nvml-mock`）→ 部署 HAMi 调度与虚拟化组件（`hami`）
3. **默认防护与监控（2 步）**：下发准入拦截策略（`admission-policy`）→ 部署 Prometheus 与 4 条故障告警规则（`monitoring`）

## 运行

### 1. 本地 / 单机快速启动（模拟 GPU，适合体验与开发）

本地模式基于 `kind` 与 `nvml-mock` 运行，无需物理 GPU。

依赖：Docker（≥ 8 GiB 内存）、kind、kubectl、curl、git、Go 1.26（helm 与 jq 由 `scripts/00-tools.sh` 自动安装到 `.tools/bin`）。

**步骤 1：初始化平台与默认租户**

```bash
./scripts/up.sh
```

该脚本会完成工具检查、本地镜像与 `bin/gputenant` CLI 构建、拉起 `kamaji` 管理集群，并自动开通两个示例租户：`tenant-a`（模拟 A100×1）与 `tenant-b`（模拟 T4×2），同时生成各自的 `kubeconfigs/<租户名>/kubeconfig`。

**步骤 2：通过 CLI 或 REST API 管理租户**

手动调用 CLI 或启动 API 前，先加载项目环境变量（导入管理集群 `KUBECONFIG`、`GPUTENANT_HOME` 与 `.tools/bin`）：

```bash
source scripts/lib.sh

# CLI：开通、查看、冒烟验证与回收租户
bin/gputenant create tenant-c --gpu-profile t4 --gpu-count 2  # 可重跑，跳过已完成步骤
bin/gputenant status tenant-c                                 # 只读检查；未就绪或有告警 firing 时返回非 0
bin/gputenant verify tenant-c                                 # 冒烟测试：GPU 调度 + dry-run 验证准入策略拦截
bin/gputenant delete tenant-c                                 # 逆序清理，支持半成品租户
```

也可以通过内置 REST API 操作（另开终端或在后台启动 `bin/gputenant serve`，默认监听 `127.0.0.1:8080`，无鉴权）：

```bash
# 启动 API 服务（需已执行 source scripts/lib.sh）
bin/gputenant serve

# 在另一终端调用接口
curl -X POST localhost:8080/tenants -d '{"name":"tenant-c","gpuProfile":"t4","gpuCount":1}'  # 202 + task ID；并发操作返回 409
curl localhost:8080/tasks/<task-id>     # 任务进度（内存态，重启后返回 404）
curl localhost:8080/tenants/tenant-c    # 实时执行 Check，以集群现状为准
curl -X DELETE localhost:8080/tenants/tenant-c
curl localhost:8080/metrics
```

**步骤 3：使用已开通的租户提交最小 GPU 任务**

以 `tenant-a` 为例，使用生成的 `kubeconfigs/tenant-a/kubeconfig` 即可像普通 Kubernetes 集群一样操作该租户：

```bash
# 查看租户节点及可分配的虚拟 GPU 份数（HAMi 默认将每张卡切为 10 份）
kubectl --kubeconfig kubeconfigs/tenant-a/kubeconfig get nodes
kubectl --kubeconfig kubeconfigs/tenant-a/kubeconfig get node -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}{"\n"}'

# 提交一个申请 1000 MiB 显存、10% 算力的最小 GPU Pod
# 本地 nvml-mock 模式无真实 CUDA 驱动，需设 CUDA_DISABLE_CONTROL=true（同 manifests/verify/gpumem-pod.yaml）
kubectl --kubeconfig kubeconfigs/tenant-a/kubeconfig apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: gpu-demo
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: app
      image: busybox:1.37
      command: ["sleep", "infinity"]
      env:
        - name: CUDA_DISABLE_CONTROL
          value: "true"
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 1000
          nvidia.com/gpucores: 10
EOF

# 等待就绪并确认由 hami-scheduler 调度且完成显存绑定（scheduler=hami-scheduler、bind=success）
kubectl --kubeconfig kubeconfigs/tenant-a/kubeconfig wait pod/gpu-demo --for=condition=Ready --timeout=120s
kubectl --kubeconfig kubeconfigs/tenant-a/kubeconfig get pod gpu-demo \
  -o jsonpath='scheduler={.spec.schedulerName} phase={.status.phase} bind={.metadata.annotations.hami\.io/bind-phase} alloc={.metadata.annotations.hami\.io/vgpu-devices-allocated}{"\n"}'

# 清理示例 Pod
kubectl --kubeconfig kubeconfigs/tenant-a/kubeconfig delete pod gpu-demo
```

**步骤 4：启动看板与清理环境**

```bash
docker build -t gputenant:dev .
./scripts/dashboard.sh up        # 启动 API（:18081）+ Prometheus（:9090）+ Grafana（http://localhost:3000，匿名只读）
./scripts/demo-teams.sh up       # 可选：在租户内创建多命名空间配额负载，供看板展示单卡切分（down 清理）

# 清理看板与本地集群（自定义租户如 tenant-c 需先用 bin/gputenant delete 删除）
./scripts/dashboard.sh down
./scripts/down.sh                # 仅删除本项目的 kamaji 集群及 tenant-a / tenant-b 容器与配置
```

> WSL + Docker Desktop 容器网络代理端口与 kubeconfig 路径说明见 [`docs/troubleshooting.md`](docs/troubleshooting.md)。

### 2. 部署到自己的真实 GPU 服务器（Linux + NVIDIA GPU）

`scripts/up.sh` 与 `gputenant` CLI 当前仅编排本地 `kindest/node` + `nvml-mock` 容器，**不能**直接运行在物理机或云服务器 GPU 节点上。

真实 Linux + NVIDIA GPU 环境使用 [`experiments/real-gpu/`](experiments/real-gpu/README.md) 下的脚本部署（准备同 VPC / 内网互通的两台 Ubuntu 22.04/24.04 节点，并分别克隆本仓库）：

1. **管理节点（普通 CPU 服务器，建议 4C8G 起）**：安装 k3s、cert-manager、Kamaji 并创建租户控制面，再将生成的 kubeconfig 复制到 GPU 节点：
   ```bash
   sudo ./experiments/real-gpu/01-mgmt-setup.sh
   scp kubeconfigs/tenant-gpu/kubeconfig root@<GPU节点私网IP>:/root/tenant-gpu.kubeconfig
   ```
2. **GPU 工作节点（整卡直通 NVIDIA GPU，已装驱动且 `nvidia-smi` 可用）**：配置 containerd + NVIDIA Container Toolkit 并加入租户控制面：
   ```bash
   sudo ./experiments/real-gpu/02-gpu-worker-setup.sh /root/tenant-gpu.kubeconfig
   ```
3. **管理节点**：部署 Calico、真卡模式 HAMi 与默认防护：
   ```bash
   ./experiments/real-gpu/03-tenant-stack.sh
   ```
   完成后即可使用管理节点上的 `kubeconfigs/tenant-gpu/kubeconfig` 提交真实 CUDA 工作负载（真卡环境无需设置 `CUDA_DISABLE_CONTROL`）。

当前真实 GPU 部署路径为单租户模板脚本（默认 `TENANT=tenant-gpu`），不含内建 API 鉴权；完整机型选择、安全组端口放通、驱动准备与 GHCR 镜像说明见 [`experiments/real-gpu/README.md`](experiments/real-gpu/README.md)。

### 3. 复现测试与实验（可选）

```bash
./scripts/e2e.sh                            # 本地端到端测试：幂等开通租户 → gputenant verify → status → TC-00~10
./experiments/run.sh                        # 降级与告警实验：默认行为 → failurePolicy=Fail → ValidatingAdmissionPolicy → webhook 故障 → 告警
./scripts/demo-teams.sh up                  # 在租户内创建多用户命名空间配额与示例负载（down 清理）
./experiments/real-gpu/04-verify-real-gpu.sh  # 真实 GPU 管理节点上运行 5 项真卡隔离验证并留档到 results/real-gpu-<时间戳>/
```

## 测试与 CI

| 测试 | 覆盖内容 |
|---|---|
| TC-00~02 | 测试框架自检；租户控制面、API 代理、节点与 Konnectivity 隧道 |
| TC-03~05 | webhook 注入 `hami-scheduler`；HAMi 分配/绑定/释放锁；3 个 Pod 共享单卡 |
| TC-06~08 | 算力超分拒绝、显存超分拒绝；跨租户隔离（双租户，本地运行） |
| TC-09 | 默认防护：ValidatingAdmissionPolicy 与 4 条告警生效 |
| TC-10 | 租户内双命名空间按 HAMi 配额共享单卡；超配额拒绝且另一命名空间不受影响 |
| 真卡验证 | 云端 Kamaji 真控制面 + Tesla T4 16GB：HAMi-core 显存拦截、变异对照、算力限流（`force`）、同卡 OOM 故障隔离与默认防护（10/10） |
| Go 单测 | 步骤编排、状态判断、HAMi 注解解析、REST API（202/409/404、重启不误报、panic 不锁死）、`/metrics` |

- **PR CI**（`ci.yml`）：gofmt、go vet、`go test -race`、构建、shellcheck。
- **E2E**（`e2e.yml`，push `main` / 定时 / 手动）：GitHub Actions 从 GHCR 拉镜像，开通 `tenant-a` 并跑 `verify` + TC-00~07 + TC-09~10（约 9 分钟）。
- **Release**（`release.yml`，`v*` tag）：构建并推送 `gputenant` 及固定 commit 的 `hami`、`nvml-mock` 镜像至 GHCR。

## 设计取舍

- **故障期准入拦截选用控制面原生策略**：控制面隧道或 HAMi webhook 异常时，默认忽略策略会导致 GPU Pod 绕过配额静默放行，而直接将 webhook 改为失败即拒绝（`failurePolicy=Fail`）又会在故障期连带阻断不申请 GPU 的普通业务。系统因此默认在控制面侧部署 Kubernetes 原生 `ValidatingAdmissionPolicy`（并与告警规则一并强制下发），在不依赖隧道连通性的前提下，仅精确拦截绕过 `hami-scheduler` 的 GPU Pod，避免影响常规工作负载调度。
- **两层隔离兼顾强边界与单卡利用率**：多团队共用集群既要防止跨租户的故障扩散和权限越界，又要避免整卡独占带来的算力闲置。系统在租户间通过 Kamaji 托管独立控制面与专属工作节点实现硬隔离，在租户内通过命名空间与 HAMi 配额按显存和算力共享单卡；由于 Kubernetes 原生 ResourceQuota 不统计 GPU 显存与算力配额，这类限制实际由 HAMi webhook 与调度器执行，因此同样依赖上述默认准入策略在插件异常时兜底。
- **无状态幂等编排替代外部状态文件**：租户开通横跨控制面、网络、虚拟化与监控等多个环节，若依赖外部状态文件记录进度，中途失败、手动改动或服务重启都容易造成状态漂移。CLI 与 REST API 因此共用同一套 14 步无状态幂等流程，不落盘状态文件，完全通过实时探测集群与容器现状决定跳过、断点续做或回报健康状态，也避免了 API 重启丢失内存任务后误报旧任务成功。
- **告警采集绕开控制面隧道**：通过控制面代理查询租户内 Prometheus 的常规路径本身依赖 Konnectivity 隧道，一旦隧道断开，监控读取会与故障本身同时失效。为保证故障期告警依然可用，状态检查改为直接从工作节点内请求租户 Prometheus；当读取失败时指标层省略告警计数而非上报 `0`，避免在异常时给出“无告警”的误导信号。
- **观测看板聚焦分配率而非硬件利用率**：在多团队共享单卡的场景下，平台侧首要关注的是各命名空间已划走的资源份额与异常状态，而非瞬时波动的底层硬件负载。Prometheus 与 Grafana 统一抓取 API 的 `/metrics`，还原每张物理卡在各命名空间间的切分比例与告警异常，展示口径明确为**已分配份额**而非运行时硬件利用率。

## 局限

- **本地自动化与真卡验证分离**：本地 CLI 编排与日常 CI 均基于 `kind` 和 `nvml-mock` 模拟 GPU 运行；真实的 HAMi-core 硬件隔离（显存硬拦截、算力限流与同卡 OOM 隔离）已在云端 NVIDIA Tesla T4 节点上单独实测验证（见 [`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)），但受限于云端 GPU 成本与可用性，尚未接入日常 CI。
- **共享范围与配额测试边界**：单卡切分仅支持同一租户内跨命名空间共享，不支持跨租户复用同一张物理卡；租户内配额在 HAMi 层执行，当前仅显式测试了显存超配额场景，算力超配额尚未单独测试。
- **部署形态与接口安全边界**：CLI 当前面向本地容器化工作节点，真实 Linux GPU 节点需通过 [`experiments/real-gpu/`](experiments/real-gpu/README.md) 下的独立脚本接入；REST API 不含鉴权机制，仅适用于本地或受信任环境。
- **未覆盖故障模式与本地环境注意事项**：尚未测试 Konnectivity 隧道“连接不断但流量静默丢弃”的黑洞故障；本地环境中宿主机长休眠后 Calico token 过期、Docker Desktop 重启后工作节点需手动拉起、GitHub chart 下载偶发失败等问题与排查方式见 [`docs/troubleshooting.md`](docs/troubleshooting.md)。

## 文档

- [`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)：云端真实 Tesla T4 GPU + Kamaji 真控制面端到端验证报告（10/10 实测与 HAMi `default` vs `force` 限流策略分析）。
- [`docs/failure-report.md`](docs/failure-report.md)：降级实验完整报告（隧道断开、webhook 故障、准入策略对比、告警触发耗时）。
- [`docs/troubleshooting.md`](docs/troubleshooting.md)：搭建与实验中的 16 个问题、根因与处理。
- `docs/archive/` 与 `results/`：按日期归档的开发记录与原始实测留档。
