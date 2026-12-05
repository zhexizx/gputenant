# 真实 GPU 端到端验证报告

本地开发与 CI 自动化运行在单机 kind 与 `nvml-mock` 上，能够覆盖控制面编排、准入策略与调度逻辑，但存在两处模拟环境无法替代的边界：一是 Kamaji 托管控制面纳管非容器化的真实 Linux GPU 工作节点；二是 HAMi-core（`libvgpu.so`）在真实 CUDA 运行时下的显存硬拦截、算力限流与同卡故障隔离。

为补全这两项边界验证，本次实验在阿里云新加坡同 VPC 下的两台按量付费 ECS（管理节点 + NVIDIA Tesla T4 16GB 工作节点）上部署了完整的 Kamaji + HAMi 架构，并在关闭 `CUDA_DISABLE_CONTROL`（启用真实 `libvgpu.so` 拦截）的条件下执行端到端实测。实验于 `2026-12-02 08:05:48 UTC` 至 `08:07:44 UTC` 完成（基准提交 `78494ee`，过程中发现的脚本问题已同步回 `experiments/real-gpu/`），全部 10/10 项检查通过，原始日志归档在 [`results/real-gpu-20261202-160548/`](../results/real-gpu-20261202-160548/)。

## 验证结论

- **显存硬隔离与关闭控制对照**：申请 `gpumem=4096` 时，容器内 `nvidia-smi` 与 PyTorch 均仅可见 4096 MiB；正常分配 1500 MiB 通过，尝试超额分配 5000 MiB 被 HAMi-core `allocator.c:60` 拦截并抛出 `CUDA out of memory`。在同一环境开启 `CUDA_DISABLE_CONTROL=true` 作为对照组后，容器恢复可见整卡 15360 MiB 且 5000 MiB 分配成功，确认显存边界由 `libvgpu.so` 实际执行而非底层驱动或宿主机限制。
- **算力强制限流**：注入 `GPU_CORE_UTILIZATION_POLICY=force` 后，在相同 `n=2048` 矩阵乘负载（6 秒同步热身 + 1500 次迭代）下，将算力上限设为 30%（`gpucores=30`）相比 100% 算力（`gpucores=100`），耗时由 6.470s（3.98 TFLOPS）增至 10.360s（2.49 TFLOPS），达到 1.60x 降速。
- **同卡多命名空间配额与 OOM 故障隔离**：两个命名空间的 Pod 调度到同一张物理 T4 上共享显存，其中一方 Pod 超限申请 6000 MiB 被拦截并进入 `Failed` 时，同卡另一命名空间的稳态计算任务 0 重启正常完成 25 轮矩阵乘。此外，即使物理卡仍有充足余量，单个命名空间超出 `ResourceQuota`（6000 MiB）的申请仍会被 `vgpu.hami.io` 拒绝。
- **默认准入防护与隧道告警**：绕过 webhook 的 dry-run GPU Pod 被 `ValidatingAdmissionPolicy`（`require-hami-scheduler`）直接拒绝；经 apiserver service proxy 穿透 Konnectivity 隧道访问租户 Prometheus 正常，4 条默认告警规则全部加载且无触发告警。

## 实验环境

| 角色 | 实例规格 | 配置与版本 |
|---|---|---|
| 管理节点（节点 1） | `ecs.u1-c1m2.xlarge`（4C8G） | k3s 管理集群 + cert-manager `v1.21.2` + Kamaji（仓库同 chart / 同 digest 镜像）+ `TenantControlPlane` `tenant-gpu`（`NodePort` `:31443` / `:31132`） |
| GPU 工作节点（节点 2） | `ecs.gn6i-c4g1.xlarge`（4C15G） | Ubuntu 22.04.5 LTS（`5.15.0-190-generic`）、`containerd://2.2.1`（`nvidia` 默认 runtime）、kubelet/kubeadm `v1.36.4`、NVIDIA Tesla T4 16GB（Driver `580.126.09` / CUDA `12.8`，`devmem=15360`，UUID `GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d`） |
| 测试负载镜像 | `pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime` | PyTorch CUDA 真实张量分配与矩阵乘（GEMM） |

节点注解确认 HAMi 以真实 `hami-core` 模式纳管物理 GPU（见 [`env.txt`](../results/real-gpu-20261202-160548/env.txt)）：

```json
[{"id":"GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d","count":10,"devmem":15360,"devcore":100,"type":"NVIDIA-Tesla T4","mode":"hami-core","health":true}]
```

## 详细实测记录

10 项检查依次覆盖容器显存隔离与对照组、算力限流、同卡多命名空间共享与 OOM 故障隔离、配额拒绝以及默认准入和监控链路：

| 检查项 | 验证目标 | 实测结果 | 证据日志 |
|---|---|---|---|
| 实验 1a：容器内显存视图 | 确认容器内观测到的显存容量受 `gpumem` 约束 | `gpumem=4096` 下，`nvidia-smi` 显示 `Tesla T4, 4096 MiB`，PyTorch 报告 `TORCH_TOTAL_MIB=4096.0` | [`01-mem-limit.log`](../results/real-gpu-20261202-160548/01-mem-limit.log) |
| 实验 1b：CUDA 显存硬拦截 | 确认超额张量分配在 CUDA 运行时被硬拦截 | 申请 1500 MiB 成功（`ALLOC_1500_OK`）；申请 5000 MiB（4.88 GiB）被 HAMi-core `allocator.c:60` 拦截（`Device 0 OOM 5349834752 / 4294967296`），PyTorch 抛出 `CUDA out of memory` | [`01-mem-limit.log`](../results/real-gpu-20261202-160548/01-mem-limit.log) |
| 实验 2：关闭控制对照组 | 排除宿主机或驱动侧干扰，证实拦截来自 `libvgpu.so` | 开启 `CUDA_DISABLE_CONTROL=true` 后，`nvidia-smi` 恢复显示整卡 `15360 MiB`（`TORCH_TOTAL_MIB=14911.7`），5000 MiB 分配成功（`ALLOC_5000_OK`） | [`02-mem-mutation.log`](../results/real-gpu-20261202-160548/02-mem-mutation.log) |
| 实验 3：算力强制限流 | 确认 `gpucores` 在强制模式下能够有效限制计算吞吐 | 注入 `GPU_CORE_UTILIZATION_POLICY=force`，`n=2048` 矩阵乘（6s 热身 + `iters=1500`）：`gpucores=100` 耗时 6.470s / 3.98 TFLOPS，`gpucores=30` 耗时 10.360s / 2.49 TFLOPS（耗时 1.60x） | [`03-core-limit.log`](../results/real-gpu-20261202-160548/03-core-limit.log) |
| 实验 4a：同卡双命名空间共享 | 确认不同命名空间工作负载可调度并共享同一物理卡 | `real-team-b/steady` 与 `real-team-a/oom-attacker` 均调度到同一张物理卡 `GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d` | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 4b：超显存异常 Pod 退出 | 确认共享卡场景下超额进程仍会被准确拦截并终止 | `real-team-a/oom-attacker`（限额 4096 MiB）尝试申请 6000 MiB，被拦截报错 `Device 0 OOM 6398410752 / 4294967296` 并进入 `Failed` | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 4c：同卡稳态负载隔离 | 确认邻近 Pod OOM 不会波及同卡正常任务 | 与 `oom-attacker` 共享同卡的 `real-team-b/steady` 正常完成 25 轮矩阵乘并输出 `STEADY_OK`（`phase_steady=Succeeded`，`restarts_b=0`） | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 4d：物理卡有余量时配额拒绝 | 确认命名空间配额独立于整卡剩余容量生效 | 两命名空间 `ResourceQuota` 均为 `limits.nvidia.com/gpumem: "6000"`；`holder` 占用 4096 MiB 后，申请 3000 MiB 的 `over-quota` 被 `vgpu.hami.io` 以 `exceeding resource quota for device NVIDIA` 拒绝 | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 5a：默认准入策略 | 确认未经过 HAMi 调度的 GPU Pod 会被原生准入拦截 | `ValidatingAdmissionPolicy` `require-hami-scheduler` 对跳过 webhook 的 `vap-gate` dry-run 返回拒绝：`GPU Pod must use hami-scheduler` | [`05-guardrails.log`](../results/real-gpu-20261202-160548/05-guardrails.log) |
| 实验 5b：告警规则与隧道代理 | 确认真实节点经 Konnectivity 隧道的监控与告警链路可用 | 经 apiserver service proxy 穿透 Konnectivity 隧道直连租户 Prometheus，4 条默认告警规则全部加载，firing 告警数为 `0`（`[]`） | [`05-guardrails.log`](../results/real-gpu-20261202-160548/05-guardrails.log) |

## 关键机制发现：HAMi default 弹性借用与 force 强制限流

在真卡上调试实验 3 时，直接对比单 Pod 下的 `gpucores=30` 与 `gpucores=100` 最初并未出现明显耗时差异。排查后定位到 HAMi-core 算力限流策略与 CUDA 异步提交两方面机制：

1. **`GPU_CORE_UTILIZATION_POLICY=default`（默认弹性借用）**：当物理卡空闲且仅被单个 Pod 独占时，HAMi-core 内部限流开关（`util_switch=0`）允许该 Pod 弹性吃满整卡 SM 算力，以减少集群空闲浪费；只有在多任务并发争抢或达到阈值时才介入限流。因此，在默认策略下对单 Pod 单独压测 `gpucores=30` 与 `gpucores=100`，不会观察到明显降速。
2. **`GPU_CORE_UTILIZATION_POLICY=force`（强制硬上限）**：显式注入该环境变量后，即使物理卡处于空闲独占状态，HAMi-core 的令牌桶限流器也会严格按 `gpucores` 比例限制 CUDA kernel 的提交速率，适合需要确定性算力上限的多租户场景或单卡限流基准测试。
3. **压测收敛与同步要点**：CUDA kernel 提交默认是异步的，若迭代次数偏少且不做同步，任务在初始令牌桶打满之前就会提交完毕，测不出稳态限流效果。在 `n=2048` 矩阵乘正式计时前加入 6 秒带 `torch.cuda.synchronize()` 的热身，并在正式阶段执行 `iters=1500` 且每 5 次迭代同步一次后，`gpucores=30` 稳定呈现出 1.60x 耗时（10.360s / 2.49 TFLOPS 对比 6.470s / 3.98 TFLOPS）。

## 复现方式

完整的云端环境搭建、自动化验证脚本与常见问题说明见 [`experiments/real-gpu/README.md`](../experiments/real-gpu/README.md)。
