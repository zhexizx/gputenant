# 真实 GPU 端到端验证（方案 B：Kamaji 真控制面 + 真 GPU 节点）

本目录用于在中国大陆可直连的云环境中（推荐阿里云 / 腾讯云 **中国香港或新加坡地域**按量付费 ECS），验证：
1. **Kamaji 托管控制面 + 真实 Linux GPU VM 工作节点**（非 `kindest/node`、非 `nvml-mock`）；
2. **HAMi-core（`libvgpu.so`）真实 CUDA 运行时隔离**：显存硬拦截、变异对照、算力限流（`GPU_CORE_UTILIZATION_POLICY=force`）、同卡双命名空间配额与 OOM 故障隔离；
3. **默认防护**：`ValidatingAdmissionPolicy` 与 4 条 Prometheus 告警在真实 Konnectivity 隧道上正常工作。

---

## 一、云资源准备与避坑清单（同 VPC 两台 Ubuntu 22.04/24.04 ECS）

| 节点 | 推荐机型（阿里云为例） | 系统盘 | 角色 |
|---|---|---|---|
| **节点 1（管理）** | 普通 CPU ECS（4C8G 起，如 `ecs.u1-c1m2.xlarge` 或 `ecs.c7.xlarge`） | ≥ 60 GiB | k3s 管理集群 + cert-manager + Kamaji + 租户控制面 |
| **节点 2（GPU）** | **整卡直通** GPU ECS（**T4 16G** `ecs.gn6i-c4g1.xlarge` 或 **A10 24G** `ecs.gn7i-c8g1.2xlarge`） | **≥ 100 GiB** | 真实 GPU 工作节点（安装 NVIDIA 驱动 + containerd + HAMi） |

**开机器与连网避坑：**
1. **选整卡直通规格，避开 vGPU 切分卡**：务必选择直通整张物理 GPU 的实例（如 `ecs.gn6i-c4g1.xlarge` 1×T4 16GB），**不要选 `vgn` 系列 vGPU 切分实例**，避免与 HAMi 的 `hami-core` / `nvidia-smi` 视图冲突。
2. **系统盘与公网带宽**：GPU 节点需拉取数 GB 的 PyTorch CUDA 镜像，系统盘建议 **≥ 100 GiB**，公网带宽选**按使用流量 50～100 Mbps**（拉镜像几分钟即可完成，实际只按流量计费）。
3. **安全组入方向显式放通组内互通**：两台机器选**同一地域（新加坡或香港）、同一 VPC、同一安全组**，在安全组入方向显式放通**同安全组或 VPC 网段内的全部协议与端口**（至少包括 TCP `31443`、`31132`、`10250`、`179` 及 IPIP/UDP `4789`），并放行 SSH `22`。
4. **节点 2 驱动**：创建 GPU 节点时勾选自动安装 NVIDIA 驱动（或登录后运行 `sudo apt-get update && sudo apt-get install -y ubuntu-drivers-common && sudo ubuntu-drivers install && sudo reboot`），确保 `nvidia-smi` 正常输出。若镜像预装了 Docker/CUDA（带 `containerd.io`），`02-gpu-worker-setup.sh` 会自动兼容，不会强行覆盖安装 `containerd`。
5. **GHCR 镜像与 `registry`**：如果使用本仓库发布的 `ghcr.io/zhexizx/hami:2b8f4e29c48b`，需先在 GitHub Packages 页面将该镜像设为 Public（`03-tenant-stack.sh` 默认拆开传入 `HAMI_IMAGE_REGISTRY=ghcr.io` 与 `HAMI_IMAGE_REPO=zhexizx/hami`，避免 Helm chart 拼成 `docker.io/ghcr.io/...`）。
6. **防 SSH 断连**：建议本地用保活参数登录并在节点 1 的 `tmux` 会话中运行第 3、4 步：
   ```bash
   ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=5 root@<节点公网IP>
   tmux new -s gpu-verify
   ```

---

## 二、执行步骤（约 30～45 分钟）

两台机器分别克隆本仓库：

```bash
git clone https://github.com/zhexizx/gputenant.git && cd gputenant
```

### 1. 节点 1（CPU ECS）：启动管理集群与 Kamaji 租户控制面

```bash
sudo ./experiments/real-gpu/01-mgmt-setup.sh
```

完成后将生成的租户 kubeconfig 复制到节点 2：

```bash
scp kubeconfigs/tenant-gpu/kubeconfig root@<节点2私网IP>:/root/tenant-gpu.kubeconfig
```

### 2. 节点 2（GPU ECS）：配置 NVIDIA runtime 并加入 Kamaji 租户控制面

```bash
sudo ./experiments/real-gpu/02-gpu-worker-setup.sh /root/tenant-gpu.kubeconfig
```

### 3. 节点 1（CPU ECS）：部署 Calico、真卡 HAMi 与默认防护

```bash
./experiments/real-gpu/03-tenant-stack.sh
```

### 4. 节点 1（CPU ECS）：运行 5 项真卡验证并自动采集证据

```bash
./experiments/real-gpu/04-verify-real-gpu.sh
```

跑完后结果保存在 `results/real-gpu-<时间戳>/`（包含 `summary.md`、`env.txt` 和 5 份原始日志）。把该目录 `scp` 回本地仓库并核对后，**立即释放两台按量付费 ECS**。
