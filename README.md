# gputenant

[![ci](https://github.com/zhexizx/gputenant/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/zhexizx/gputenant/actions/workflows/ci.yml)
[![e2e](https://github.com/zhexizx/gputenant/actions/workflows/e2e.yml/badge.svg?branch=main)](https://github.com/zhexizx/gputenant/actions/workflows/e2e.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

基于 Kamaji 托管控制面和 HAMi GPU 虚拟化的多租户 GPU Kubernetes 平台。租户间通过独立控制面与节点硬隔离，租户内通过 HAMi 按显存与算力配额共享 GPU；提供幂等 CLI、REST API、`/metrics` 与 Grafana 看板，默认部署准入策略与告警以防故障时 GPU Pod 绕过 HAMi 核算。本地编排跑在单机 kind + `nvml-mock` 上，并已在**阿里云真实 NVIDIA Tesla T4 节点 + Kamaji 控制面**上补充端到端运行时隔离实测（见[`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)）。

![Grafana 看板](docs/images/dashboard.png)

*Grafana 看板（`scripts/dashboard.sh up` + `scripts/demo-teams.sh up`）：tenant-a 的 A100 #0 由两个命名空间共享，tenant-b 的 T4 #1 单用户占用、T4 #0 空闲（深灰）。展示的是 HAMi 分配率。*

## 主要结果

| 验证项 | 结果 | 证据 |
|---|---|---|
| 隧道断开时默认行为（`failurePolicy=Ignore`） | `kubectl apply` 0.2s 返回成功；GPU Pod 落到 `default-scheduler` 且无 HAMi 注解 | `docs/failure-report.md` |
| 改用 webhook `failurePolicy=Fail`（未采用） | 隧道断开期间拒绝所有新 Pod，包括不申请 GPU 的普通 Pod | 同上 |
| 改用 `ValidatingAdmissionPolicy`（已默认部署） | 仅拒绝绕过 `hami-scheduler` 的 GPU Pod（报错 `GPU Pod must use hami-scheduler`），普通 Pod 照常创建 | 同上、TC-09 |
| 故障告警 | 原计划的 `KonnectivityAgentUnavailable` 351s 未触发；新增 `ApiserverToNodePathDown`（86s）、`KonnectivityAgentDisconnected`（136s）准确 firing | 同上 |
| 租户内按配额共享 | 单张 A100（40960 MiB）上两命名空间各配 20000 MiB / 50% 算力：两方 Pod 共享同卡；超配额（6000 MiB）虽卡上仍有余量仍被 HAMi webhook 以 `exceeding resource quota` 拒绝，另一命名空间不受影响 | TC-10、`results/20261111-164346/` |
| 真实 GPU 运行时隔离 | 阿里云两台 ECS（Kamaji 真控制面 + Tesla T4 16GB 真节点）**10/10 PASS**：显存硬拦截（4096 MiB 视图、5000 MiB 触发 HAMi-core OOM）、变异对照、算力限流（`force` 策略下 `gpucores=30` vs `100` 耗时 10.360s vs 6.470s，1.60x）、同卡 OOM 不影响同卡其他 Pod、默认防护穿透 Konnectivity 正常 | [`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)、`results/real-gpu-20261202-160548/` |
| 幂等开通与恢复 | 14 个 Step 各自实现 `Check`/`Apply`/`Delete`，中途 kill 后重跑可断点续做，`delete` 按逆序清理半成品 | `internal/tenant/plan.go` |
| 开通耗时 | 从零开通 `t4×2` 租户 3 次中位数 **214.5s**（214.3 / 214.5 / 221.7s）；最慢三步：monitoring ~60s、calico ~55s、images ~30s | `results/measure-x-20261109-140325/` |

*耗时测量条件：WSL2 + Docker Desktop（24 CPU / 16 GB），管理集群与镜像已就绪，同时运行另外两个租户。*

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

14 个开通步骤：`tenants-namespace` → `control-plane` → `admin-kubeconfig` → `api-proxy` → `kubeconfig` → `worker-node` → `join` → `kube-proxy` → `calico` → `images` → `nvml-mock` → `hami` → `admission-policy` → `monitoring`。

## 运行

依赖：Docker（≥ 8 GiB 内存）、kind、kubectl、curl、git、Go 1.26（helm/jq 由 `scripts/00-tools.sh` 自动安装）。

```bash
./scripts/up.sh                  # 启动管理集群、构建镜像并开通 tenant-a（a100×1）与 tenant-b（t4×2）
./scripts/e2e.sh                 # 幂等开通 → gputenant verify → TC-00~10
./experiments/run.sh             # 降级实验：默认行为 → failurePolicy=Fail → ValidatingAdmissionPolicy → webhook 故障 → 告警
./scripts/dashboard.sh up        # 启动 API + Prometheus + Grafana（http://localhost:3000，先 docker build -t gputenant:dev .）
./scripts/demo-teams.sh up       # 在租户内创建多用户演示负载（down 清理）
./scripts/down.sh                # 仅删除本项目的容器与集群资源
```

真实云端双 ECS 验证脚本与说明见 [`experiments/real-gpu/README.md`](experiments/real-gpu/README.md)。

### CLI & REST API

```bash
# CLI（手动执行前先 source scripts/lib.sh）
bin/gputenant create tenant-c --gpu-profile t4 --gpu-count 2  # 可重跑，跳过已完成步骤
bin/gputenant status tenant-c                                 # 只读检查；未就绪或有告警 firing 时返回非 0
bin/gputenant verify tenant-c                                 # 冒烟测试：GPU 调度 + dry-run 验证准入策略拦截
bin/gputenant delete tenant-c                                 # 逆序清理，支持半成品租户

# REST API（bin/gputenant serve 默认监听 127.0.0.1:8080，无鉴权）
curl -X POST localhost:8080/tenants -d '{"name":"tenant-c","gpuProfile":"t4","gpuCount":1}'  # 202 + task ID；并发操作返回 409
curl localhost:8080/tasks/<task-id>     # 任务进度（内存态，重启后返回 404）
curl localhost:8080/tenants/tenant-c    # 实时执行 Check，以集群现状为准
curl -X DELETE localhost:8080/tenants/tenant-c
curl localhost:8080/metrics
```

> WSL + Docker Desktop 容器网络代理端口与 kubeconfig 路径说明见 [`docs/troubleshooting.md`](docs/troubleshooting.md)。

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

- **准入兜底选 `ValidatingAdmissionPolicy` 而非 webhook `failurePolicy=Fail`**：在 apiserver 侧原生执行，只拦截绕过 `hami-scheduler` 的 GPU Pod，避免控制面隧道故障时连带阻断普通工作负载；准入策略和告警默认强制部署。
- **两层隔离与租户内配额**：租户间用 Kamaji 独立控制面与节点硬隔离，租户内通过命名空间与 `ResourceQuota`（`limits.nvidia.com/gpumem`、`limits.nvidia.com/gpucores`）由 HAMi webhook 与调度器限制各团队用量；原生 ResourceQuota 不统计这两项，因此配额执行同样依赖 webhook 与默认准入兜底。
- **无状态幂等编排**：CLI 与 REST API 共用 `internal/tenant` 的 14 个 Step，不落盘状态文件，完全通过实时 `Check` 集群/Docker 状态决定跳过、续做或报告真实状态；API 重启丢内存任务后不会误报旧任务成功。
- **告警查询绕开 Konnectivity 隧道**：故障时经 apiserver proxy 查 Prometheus 刚好不通，因此改为在工作节点内直接请求租户 Prometheus ClusterIP；读取失败时不导出告警数，避免误显示为 0。
- **看板聚焦分配率与异常高亮**：Prometheus/Grafana 只抓 API 的 `/metrics`，从 HAMi 节点/Pod 注解还原每张物理卡的命名空间切分，展示的是**已分配比例**而非运行时利用率。

## 局限

- **本地自动化套件仍使用 `nvml-mock`**：CLI 14 步编排与 CI E2E 使用 `kindest/node` + `nvml-mock`（Pod 设 `CUDA_DISABLE_CONTROL=true`）；HAMi-core 真卡隔离（显存硬拦截、算力限流、同卡 OOM 隔离）已在云端真实 Tesla T4 节点上单独实测验证（见[`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)），但受限于云卡资源未并入日常 CI。
- **实验环境边界**：单卡仅支持同租户内多命名空间按配额共享，不支持跨租户共享；租户内配额仅在 HAMi 层生效，且仅实测了显存超配额（算力超配额未单独测）；本地 CLI 默认以 `kindest/node` 容器作为工作节点（真机 Linux 节点接入已在云端验证）；REST API 无鉴权，仅限本机使用。
- **未覆盖场景与已知环境问题**：未测试 Konnectivity 隧道“静默黑洞”故障；宿主机长休眠后 Calico token 过期、Docker Desktop 重启后工作节点需手动拉起、GitHub chart 下载偶发失败等排查见 [`docs/troubleshooting.md`](docs/troubleshooting.md)。

## 文档

- [`docs/real-gpu-verification.md`](docs/real-gpu-verification.md)：云端真实 Tesla T4 GPU + Kamaji 真控制面端到端验证报告（10/10 实测与 HAMi `default` vs `force` 限流策略分析）。
- [`docs/failure-report.md`](docs/failure-report.md)：降级实验完整报告（隧道断开、webhook 故障、准入策略对比、告警触发耗时）。
- [`docs/troubleshooting.md`](docs/troubleshooting.md)：搭建与实验中的 16 个问题、根因与处理。
- `docs/work-summary-*.md` 与 `results/`：按日期的开发记录与实测留档。
