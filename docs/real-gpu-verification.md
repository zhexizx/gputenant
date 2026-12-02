# 真实 GPU 端到端验证报告（Kamaji 真控制面 + 真 GPU 节点）

本验证在**阿里云新加坡同 VPC 两台按量付费 ECS**上完成，用于补全单机 kind + `nvml-mock` 环境无法覆盖的两项边界：
1. **真实虚拟机工作节点**：验证 Kamaji 托管控制面（k3s 管理集群 + `TenantControlPlane` `NodePort` 暴露）直接纳管非容器化的真实 Linux GPU ECS；
2. **HAMi-core（`libvgpu.so`）真实 CUDA 运行时硬隔离**：不设置 `CUDA_DISABLE_CONTROL=true`，验证显存硬拦截、算力限流、同卡双命名空间配额与 OOM 故障隔离。

验证时间：`2026-12-02 08:05:48 UTC` ～ `08:07:44 UTC`（基准提交 `78494ee`，实测中暴露的脚本问题已同步回 `experiments/real-gpu/`），全部 **10/10 项通过**，原始日志归档在 [`results/real-gpu-20261202-160548/`](../results/real-gpu-20261202-160548/)。

---

## 一、实验环境

| 角色 | 实例规格 | 配置与版本 |
|---|---|---|
| **管理节点（节点 1）** | `ecs.u1-c1m2.xlarge`（4C8G） | k3s 管理集群 + cert-manager `v1.21.2` + Kamaji（仓库同 chart / 同 digest 镜像）+ `TenantControlPlane` `tenant-gpu`（`NodePort` `:31443` / `:31132`） |
| **GPU 工作节点（节点 2）** | `ecs.gn6i-c4g1.xlarge`（4C15G） | Ubuntu 22.04.5 LTS（`5.15.0-190-generic`）、`containerd://2.2.1`（`nvidia` 默认 runtime）、kubelet/kubeadm `v1.36.4`、**NVIDIA Tesla T4 16GB**（Driver `580.126.09` / CUDA `12.8`，`devmem=15360`，UUID `GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d`） |
| **测试负载镜像** | `pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime` | PyTorch CUDA 真实张量分配与矩阵乘（GEMM） |

节点注解确认 HAMi 以真实 `hami-core` 模式接入（[`env.txt`](../results/real-gpu-20261202-160548/env.txt)）：

```json
[{"id":"GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d","count":10,"devmem":15360,"devcore":100,"type":"NVIDIA-Tesla T4","mode":"hami-core","health":true}]
```

---

## 二、10 项实测结果汇总

| 检查项 | 实测结果 | 证据日志 |
|---|---|---|
| 实验 1a：容器内显存视图 | `gpumem=4096` 下，`nvidia-smi` 显示 `Tesla T4, 4096 MiB`，PyTorch 报告 `TORCH_TOTAL_MIB=4096.0` | [`01-mem-limit.log`](../results/real-gpu-20261202-160548/01-mem-limit.log) |
| 实验 1b：CUDA 显存硬拦截 | 申请 1500 MiB 成功（`ALLOC_1500_OK`）；申请 5000 MiB（4.88 GiB）被 HAMi-core `allocator.c:60` 拦截（`Device 0 OOM 5349834752 / 4294967296`），PyTorch 抛出 `CUDA out of memory` | [`01-mem-limit.log`](../results/real-gpu-20261202-160548/01-mem-limit.log) |
| 实验 2：变异对照组 | 开启 `CUDA_DISABLE_CONTROL=true` 后，`nvidia-smi` 恢复显示整卡 `15360 MiB`（`TORCH_TOTAL_MIB=14911.7`），5000 MiB 分配成功（`ALLOC_5000_OK`），证实拦截来自 `libvgpu.so` | [`02-mem-mutation.log`](../results/real-gpu-20261202-160548/02-mem-mutation.log) |
| 实验 3：算力限流实测 | 注入 `GPU_CORE_UTILIZATION_POLICY=force`，`n=2048` 矩阵乘（6s 热身 + `iters=1500`）：`gpucores=100` 耗时 **6.470s / 3.98 TFLOPS** vs `gpucores=30` 耗时 **10.360s / 2.49 TFLOPS**（耗时 **1.60x**） | [`03-core-limit.log`](../results/real-gpu-20261202-160548/03-core-limit.log) |
| 实验 4a：同卡双命名空间共享 | `real-team-b/steady` 与 `real-team-a/oom-attacker` 均调度到同一张物理卡 `GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d` | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 4b：超显存恶意 Pod 退出 | `real-team-a/oom-attacker`（限额 4096 MiB）尝试申请 6000 MiB，被拦截报错 `Device 0 OOM 6398410752 / 4294967296` 并进入 `Failed` | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 4c：同卡稳态负载隔离 | 与 `oom-attacker` 共享同卡的 `real-team-b/steady` 正常完成 25 轮矩阵乘并输出 `STEADY_OK`（`phase_steady=Succeeded`，`restarts_b=0`） | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 4d：物理卡有余量时配额拒绝 | 两命名空间 `ResourceQuota` 均为 `limits.nvidia.com/gpumem: "6000"`；`holder` 占用 4096 MiB 后，申请 3000 MiB 的 `over-quota` 被 `vgpu.hami.io` 以 `exceeding resource quota for device NVIDIA` 拒绝 | [`04-shared-fault-isolation.log`](../results/real-gpu-20261202-160548/04-shared-fault-isolation.log) |
| 实验 5a：默认准入策略 | `ValidatingAdmissionPolicy` `require-hami-scheduler` 对跳过 webhook 的 `vap-gate` dry-run 返回拒绝：`GPU Pod must use hami-scheduler` | [`05-guardrails.log`](../results/real-gpu-20261202-160548/05-guardrails.log) |
| 实验 5b：告警规则与隧道代理 | 经 apiserver service proxy 穿透 Konnectivity 隧道直连租户 Prometheus，4 条默认告警规则全部加载，firing 告警数为 `0`（`[]`） | [`05-guardrails.log`](../results/real-gpu-20261202-160548/05-guardrails.log) |

---

## 三、真机实测的关键发现：HAMi `default` 弹性借用 vs `force` 硬限流

在真卡上调试实验 3 时观察到 HAMi-core 算力限流的一个关键机制差异：

1. **`GPU_CORE_UTILIZATION_POLICY=default`（HAMi 默认行为）**：当物理卡空闲且仅被单个 Pod 独占时，HAMi-core 内部限流开关（`util_switch=0`）允许该 Pod **弹性吃满整卡 SM 算力**，以提高空闲利用率，只有在多任务并发争抢或达到阈值时才介入限流；因此单 Pod 单独测 `gpucores=30` 与 `gpucores=100` 时默认策略下不会看到明显降速。
2. **`GPU_CORE_UTILIZATION_POLICY=force`（强制硬上限）**：显式设置后，即使单卡空闲独占，HAMi-core 的令牌桶限流器也会严格按 `gpucores` 比例限制内核提交速率。
3. **压测收敛要点**：GPU 异步提交如果迭代次数太少且不做同步，初始令牌桶尚未打满即结束运行；在 `n=2048` 矩阵乘前加入 **6 秒带 `torch.cuda.synchronize()` 的热身**、正式计时 `iters=1500` 且每 5 次迭代同步一次后，`gpucores=30` 稳定呈现出 **1.60x** 耗时（`10.360s` / `2.49 TFLOPS` vs `6.470s` / `3.98 TFLOPS`）。

---

## 四、复现方式

完整自动化脚本与云端避坑指南见 [`experiments/real-gpu/README.md`](../experiments/real-gpu/README.md)。
