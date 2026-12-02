# 真实 GPU 端到端验证（方案 B：Kamaji 真控制面 + 真 GPU 节点）

本目录用于在中国大陆可直连的云环境中（推荐阿里云 / 腾讯云 **中国香港或新加坡地域**按量付费 ECS），验证：
1. **Kamaji 托管控制面 + 真实 Linux GPU VM 工作节点**（非 `kindest/node`、非 `nvml-mock`）；
2. **HAMi-core（`libvgpu.so`）真实 CUDA 运行时隔离**：显存硬拦截、变异对照、算力限流、同卡双命名空间配额与 OOM 故障隔离；
3. **默认防护**：`ValidatingAdmissionPolicy` 与 4 条 Prometheus 告警在真实 Konnectivity 隧道上正常工作。

---

## 一、云资源准备（同 VPC 两台 Ubuntu 22.04/24.04 ECS）

| 节点 | 推荐机型（阿里云为例） | 系统盘 | 角色 |
|---|---|---|---|
| **节点 1（管理）** | 普通 CPU ECS（4C16G，如 `ecs.c7.xlarge`） | 60 GiB | k3s 管理集群 + cert-manager + Kamaji + 租户控制面 |
| **节点 2（GPU）** | GPU ECS（**A10 24G** `ecs.gn7i-c8g1.2xlarge` 或 **T4 16G** `ecs.gn6i-c4g1.xlarge`） | 100 GiB | 真实 GPU 工作节点（安装 NVIDIA 驱动 + containerd + HAMi） |

**开机器时注意两点：**
1. 两台机器选**同一地域（香港或新加坡）、同一 VPC、同一安全组**，确保安全组放行组内互通（至少互通 TCP `31443`、`31132`、`10250`、`179`、IPIP/UDP `4789`）以及公网 SSH `22`。
2. 节点 2 创建时**勾选自动安装 NVIDIA 驱动**（或登录节点 2 后运行 `sudo ubuntu-drivers install && sudo reboot`），确保 `nvidia-smi` 正常输出。
3. 如果想直接拉取本仓库在 GHCR 发布的 `hami` 镜像，先在 GitHub Packages 页面将 `ghcr.io/zhexizx/hami` 设为 Public（或在节点 2 `ctr` 登录，或在 `03-tenant-stack.sh` 传入 `HAMI_IMAGE_REPO=projecthami/hami HAMI_IMAGE_TAG=v2.5.0`）。

---

## 二、执行步骤（约 30～45 分钟）

两台机器分别克隆本仓库（先在本地把本分支推上去，或 `scp` 上去）：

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

跑完后结果保存在 `results/real-gpu-<时间戳>/`（包含 `summary.md`、`env.txt` 和 5 份原始日志）。把该目录 `scp` 回本地仓库，即可写进 `docs/real-gpu-verification.md` 并更新 [README.md](../../README.md)，随后**立即释放两台按量付费 ECS**。
