# 真实 GPU 服务器部署与验证指南

本指南用于在两台真实 Linux 服务器上部署完整的单租户 GPU 集群，包含：

1. **Kamaji 托管控制面（CPU 管理节点）**：基于 k3s 运行 cert-manager、Kamaji 与通过 `NodePort` 暴露的 `TenantControlPlane`；
2. **真实 GPU 工作节点**：原生 Linux 节点运行 `containerd` + NVIDIA Container Toolkit 与真实模式 HAMi（`hami-core` / `libvgpu.so`），直接执行 CUDA 运行时显存硬拦截、算力限流与同卡故障隔离；
3. **默认防护**：在真实 Konnectivity 隧道上部署 `ValidatingAdmissionPolicy` 与 4 条 Prometheus 故障告警。

本地的 `scripts/up.sh` 与 `gputenant` CLI 仅编排单机 `kindest/node` + `nvml-mock` 容器，无法直接管理物理机或云服务器 GPU 节点；本目录脚本用于将同一套架构部署到真实 Linux + NVIDIA GPU 环境中，并可选运行 5 项真卡隔离验证。

## 环境准备

准备两台内网互通的 **Ubuntu 22.04 / 24.04** 服务器（可使用阿里云、腾讯云按量付费 ECS，或自建同局域网物理机 / 虚拟机）。若使用国内云厂商，建议选**香港或新加坡地域**以稳定拉取 GitHub、GHCR 与 Docker Hub 镜像。

| 节点 | 推荐配置（阿里云 ECS 示例） | 系统盘 | 职责 |
|---|---|---|---|
| **节点 1（管理节点）** | 普通 CPU 节点，4C8G 起（如 `ecs.u1-c1m2.xlarge` / `ecs.c7.xlarge`） | ≥ 60 GiB | k3s 管理集群、cert-manager、Kamaji、租户控制面与验证脚本 |
| **节点 2（GPU 工作节点）** | **整卡直通** NVIDIA GPU 节点（如 T4 16G `ecs.gn6i-c4g1.xlarge` 或 A10 24G `ecs.gn7i-c8g1.2xlarge`） | ≥ 100 GiB | NVIDIA 驱动、`containerd`、kubelet、Calico、HAMi 与 CUDA 工作负载 |

部署前确认以下 6 项前提：

1. **选择整卡直通 GPU，避开 vGPU 切分实例**：GPU 节点必须直通整张物理卡（如 `gn6i` / `gn7i` 系列），不要使用 `vgn` 等宿主机已切分的 vGPU 实例，避免与 HAMi 的 `hami-core` 运行时和 `nvidia-smi` 视图冲突。
2. **磁盘空间与公网带宽**：GPU 节点运行验证时需拉取数 GB 的 PyTorch CUDA 镜像，系统盘建议 **≥ 100 GiB**；云主机公网带宽建议选**按使用流量 50～100 Mbps**，拉镜像仅需数分钟且按实际流量计费。
3. **内网互通与端口放通**：两台服务器需在同一 VPC / 内网且互访通畅。安全组或防火墙需在两节点间放通以下端口与协议（云环境建议直接在入方向放通同安全组或 VPC 网段内互访），并放行管理用 SSH：
   - 节点 1（管理节点）入方向：TCP `31443`（租户 apiserver NodePort）、TCP `31132`（Konnectivity 隧道 NodePort）、SSH `22`
   - 节点 2（GPU 节点）及节点间：TCP `10250`（kubelet）、TCP `179`（Calico BGP）、IPIP 或 UDP `4789`（Calico 隧道）、SSH `22`
4. **节点 2 已安装 NVIDIA 驱动**：创建云主机时可勾选自动安装驱动，或在节点 2 上手动安装并重启：
   ```bash
   sudo apt-get update && sudo apt-get install -y ubuntu-drivers-common
   sudo ubuntu-drivers install && sudo reboot
   ```
   部署前执行 `nvidia-smi` 确认能正常识别 GPU。如果系统镜像已预装 Docker / CUDA（自带 `containerd.io`），`02-gpu-worker-setup.sh` 会自动复用现有 `containerd`，不会覆盖安装引发包冲突。
5. **GHCR 镜像可拉取**：`03-tenant-stack.sh` 默认拉取仓库发布的 `ghcr.io/zhexizx/hami:2b8f4e29c48b`，并拆分为 `HAMI_IMAGE_REGISTRY=ghcr.io` 与 `HAMI_IMAGE_REPO=zhexizx/hami` 传入 Helm（避免 chart 拼出 `docker.io/ghcr.io/...`）。若使用自建仓库或个人 Fork 发布的镜像，需确认该包为 Public，并在执行第 3 步时通过环境变量覆盖。
6. **保持 SSH 长连接**：第 3、4 步涉及镜像拉取和压测，建议开启 SSH 保活并在节点 1 的 `tmux` 会话中执行：
   ```bash
   ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=5 root@<节点公网IP>
   tmux new -s gpu-verify
   ```

## 部署与验证步骤

全程约 30～45 分钟。先在**节点 1 和节点 2** 分别克隆仓库：

```bash
git clone https://github.com/zhexizx/gputenant.git && cd gputenant
```

### 步骤 1：节点 1 部署管理集群与 Kamaji 租户控制面

在**节点 1（管理节点）**执行：

```bash
sudo ./experiments/real-gpu/01-mgmt-setup.sh
```

脚本会安装 k3s（关闭自带 traefik 与 servicelb）、下载 `helm` 和 `jq` 到 `.tools/bin`，部署 cert-manager 与仓库固定版本的 Kamaji，并创建默认租户 `tenant-gpu` 的 `TenantControlPlane`（自动探测本机私网 IP，如需指定可作为参数传入 `01-mgmt-setup.sh <管理节点私网IP>`；也支持通过 `TENANT`、`API_NODEPORT`、`KONNECTIVITY_NODEPORT` 调整默认值）。

执行完成后会校验租户 apiserver 连通性并导出 `kubeconfigs/tenant-gpu/kubeconfig`。随后将其复制到**节点 2**：

```bash
scp kubeconfigs/tenant-gpu/kubeconfig root@<节点2私网IP>:/root/tenant-gpu.kubeconfig
```

### 步骤 2：节点 2 配置 NVIDIA 运行时并加入租户控制面

在**节点 2（GPU 工作节点）**执行：

```bash
sudo ./experiments/real-gpu/02-gpu-worker-setup.sh /root/tenant-gpu.kubeconfig
```

脚本会依次校验 `nvidia-smi`、关闭 swap、加载 `overlay` 与 `br_netfilter` 内核模块并配置 sysctl、为 `containerd` 启用 `SystemdCgroup = true`、安装 NVIDIA Container Toolkit 并将 `containerd` 默认 runtime 设为 `nvidia`（HAMi 注入 `libvgpu.so` 的前提）、安装与控制面一致版本的 `kubeadm`/`kubelet`/`kubectl`，最后用传入的 kubeconfig 生成 bootstrap token 并执行 `kubeadm join`。

看到提示 `节点 2（真实 GPU 工作节点）已成功加入 Kamaji 租户控制面！` 且 `kubelet` 处于运行状态即表示完成。

### 步骤 3：节点 1 部署 Calico、真卡 HAMi 与默认防护

回到**节点 1（管理节点）**执行：

```bash
./experiments/real-gpu/03-tenant-stack.sh
```

如需自定义租户名、管理节点 IP 或 HAMi 镜像，可按需覆盖参数与环境变量（例如 `HAMI_IMAGE_REGISTRY`、`HAMI_IMAGE_REPO`、`HAMI_IMAGE_TAG`、`TENANT`）。

脚本会完成以下操作：
- 等待 GPU 节点注册后部署 Calico（自动检测与管理节点互通的网卡），确认节点和 `konnectivity-agent` 均 `Ready`；
- 检出固定 commit 的 HAMi Helm chart 并以真 GPU 模式部署，给 GPU 节点打上 `gpu=on` 标签，等待节点上报 `nvidia.com/gpu > 0`；
- 部署 `ValidatingAdmissionPolicy`（`require-hami-scheduler`）并用 dry-run 验证拦截生效，随后部署 Prometheus 与 4 条默认告警规则。

正常输出中可看到节点注解 `hami.io/node-nvidia-register` 显示 `"mode":"hami-core"`，`kube-system` 与 `monitoring` 命名空间下的核心 Pod 均处于 `Running`。至此，真实 GPU 租户集群已经可用，可以直接使用管理节点上的 `kubeconfigs/tenant-gpu/kubeconfig` 提交常规 CUDA 工作负载（真卡环境**不需要**设置 `CUDA_DISABLE_CONTROL=true`）。

### 步骤 4（可选）：节点 1 运行 5 项真卡隔离验证

如果希望自动复现显存隔离、算力限流、同卡故障隔离与默认防护测试，在**节点 1**执行：

```bash
./experiments/real-gpu/04-verify-real-gpu.sh
```

可选环境变量：`TENANT`（默认 `tenant-gpu`）、`CUDA_IMAGE`（默认 `pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime`，首次拉取约需 2～4 分钟）。

脚本共执行 5 组实验（10 项检查），并在退出时自动清理测试 Pod 与临时命名空间：

1. **显存视图与硬拦截（实验 1a/1b）**：在 `gpumem=4096` 限额下检查容器内 `nvidia-smi` 与 PyTorch 可见显存均为 4096 MiB；申请 1500 MiB 成功，申请 5000 MiB 被 `libvgpu.so` 触发 CUDA OOM 拦截。
2. **变异对照（实验 2）**：显式开启 `CUDA_DISABLE_CONTROL=true` 后，容器恢复可见整卡显存且 5000 MiB 分配成功，确认拦截来自 HAMi-core。
3. **算力限流（实验 3）**：设置 `GPU_CORE_UTILIZATION_POLICY=force`，对比 `gpucores=100` 与 `gpucores=30` 执行同等矩阵乘（GEMM）的耗时差异。
4. **同卡双命名空间配额与 OOM 故障隔离（实验 4a～4d）**：两个命名空间共享同一张物理 GPU，一方超显存 OOM 退出时另一方稳态计算零重启完成；且在物理卡仍有余量时，超命名空间配额的新 Pod 会被 HAMi webhook 拒绝。
5. **默认防护与隧道探测（实验 5a/5b）**：dry-run 校验 `ValidatingAdmissionPolicy` 拦截绕过 webhook 的 GPU Pod，并经 apiserver service proxy 穿透 Konnectivity 隧道查询租户 Prometheus，确认 4 条告警规则全部加载且无 firing 告警。

全部通过时终端打印 `PASS=10, FAIL=0`，完整证据归档在管理节点的 `results/real-gpu-<时间戳>/` 目录（包含 `summary.md`、`env.txt` 和 `01-mem-limit.log` ～ `05-guardrails.log` 共 5 份原始日志）。

## 已知边界与清理

- **单租户模板**：本目录脚本默认创建单个租户 `TENANT=tenant-gpu`（可通过环境变量改名复用，但不包含本地 `gputenant` CLI 的多租户状态编排与内建 API 鉴权）。
- **验证后归档与释放云资源**：如使用按量付费云主机，运行完验证后先将结果目录拉回本地核对，再及时释放两台实例以避免持续计费：
  ```bash
  scp -r root@<节点1公网IP>:~/gputenant/results/real-gpu-<时间戳> ./results/
  ```
- **实测参考记录**：基于阿里云新加坡两台 ECS（Kamaji 托管控制面 + NVIDIA Tesla T4 16GB）的 10/10 完整实测数据，以及 `GPU_CORE_UTILIZATION_POLICY=default` 与 `force` 的机制差异分析，见 [`docs/real-gpu-verification.md`](../../docs/real-gpu-verification.md)。
