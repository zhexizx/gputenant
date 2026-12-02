#!/usr/bin/env bash
# 节点 2（GPU ECS，Ubuntu 22.04/24.04）：配置 containerd + NVIDIA Container Toolkit
# （将 nvidia 设为默认 runtime，供 HAMi 注入 libvgpu.so）、安装 kubeadm/kubelet，
# 并直接 join 到节点 1 上 Kamaji 托管的租户控制面。
#
# 用法:
#   sudo ./experiments/real-gpu/02-gpu-worker-setup.sh /root/tenant-gpu.kubeconfig
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../scripts/lib.sh
source "$ROOT/scripts/lib.sh"

TENANT_KC="${1:-}"
[[ -n "$TENANT_KC" && -f "$TENANT_KC" ]] || die "请传入从节点 1 复制过来的租户 kubeconfig，例如: sudo $0 /root/tenant-gpu.kubeconfig"
[[ "$(id -u)" -eq 0 ]] || die "请使用 sudo 或 root 执行本脚本"

log "检查宿主机真实 NVIDIA GPU 驱动"
if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
  die "nvidia-smi 不可用。请在购买 GPU ECS 时勾选预装驱动，或先运行 ubuntu-drivers install 并重启机器。"
fi
nvidia-smi --query-gpu=index,name,driver_version,memory.total --format=csv

log "关闭 swap 并配置 K8s 所需内核模块与 sysctl"
swapoff -a
sed -i '/[[:space:]]swap[[:space:]]/ s/^/#/' /etc/fstab

cat <<EOF >/etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

cat <<EOF >/etc/sysctl.d/99-k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

log "安装基础工具与检查 containerd"
export DEBIAN_FRONTEND=noninteractive
pkgs=(apt-transport-https ca-certificates curl gpg jq)
if command -v containerd >/dev/null 2>&1; then
  log "检测到宿主机已安装 containerd（$(containerd --version 2>/dev/null || echo existing)），跳过安装 containerd 避免与预装 docker-ce/containerd.io 冲突"
else
  pkgs+=(containerd)
fi
apt-get update -qq
apt-get install -y -qq "${pkgs[@]}"

mkdir -p /etc/containerd
containerd config default >/etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

log "安装 NVIDIA Container Toolkit 并将 containerd 默认 runtime 设为 nvidia（HAMi 硬性要求）"
if ! command -v nvidia-ctk >/dev/null 2>&1; then
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
    | gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
    | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
    >/etc/apt/sources.list.d/nvidia-container-toolkit.list
  apt-get update -qq
  apt-get install -y -qq nvidia-container-toolkit
fi

nvidia-ctk runtime configure --runtime=containerd --set-as-default
systemctl enable --now containerd
systemctl restart containerd

grep -q 'SystemdCgroup = true' /etc/containerd/config.toml || die "containerd 未启用 SystemdCgroup"
grep -qE "default_runtime_name = ['\"]nvidia['\"]" /etc/containerd/config.toml || die "containerd 默认 runtime 未设为 nvidia"

K8S_MINOR="${K8S_VERSION%.*}"   # e.g. v1.36.4 -> v1.36
K8S_PKG_VER="${K8S_VERSION#v}-*"
log "安装 kubeadm / kubelet / kubectl（$K8S_VERSION，仓库 $K8S_MINOR）"
mkdir -p /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/Release.key" \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
apt-get update -qq
apt-get install -y -qq "kubelet=$K8S_PKG_VER" "kubeadm=$K8S_PKG_VER" "kubectl=$K8S_PKG_VER"
apt-mark hold kubelet kubeadm kubectl >/dev/null
systemctl enable kubelet

if [[ -f /etc/kubernetes/kubelet.conf ]]; then
  log "检测到 /etc/kubernetes/kubelet.conf 已存在，跳过 kubeadm join"
else
  # Ubuntu 安装 kubelet 包后可能自动拉起并占用 10250；先停掉并确认无其他进程（如误装 k3s）占用。
  systemctl stop kubelet >/dev/null 2>&1 || true
  if ss -tlnp | grep -qE ':10250([[:space:]]|$)'; then
    ss -tlnp | grep 10250 >&2 || true
    die "10250 端口仍被其他进程占用（请检查是否误装了 k3s）"
  fi
  log "使用 $TENANT_KC 生成 bootstrap token 并加入 Kamaji 租户控制面"
  join_cmd=$(kubeadm token create --print-join-command --kubeconfig "$TENANT_KC")
  # 不打印 join 命令，避免暴露 bootstrap token
  bash -c "$join_cmd"
fi

wait_until 60 "kubelet 运行中" systemctl is-active --quiet kubelet || die "kubelet 未运行"

cat <<EOF

====================================================================
节点 2（真实 GPU 工作节点）已成功加入 Kamaji 租户控制面！

下一步：回到节点 1 执行：
  ./experiments/real-gpu/03-tenant-stack.sh
====================================================================
EOF
