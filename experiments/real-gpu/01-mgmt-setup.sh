#!/usr/bin/env bash
# 节点 1（CPU ECS）：安装 k3s 管理集群、cert-manager、Kamaji（与仓库同 chart 和镜像 digest），
# 创建使用 NodePort 暴露的 TenantControlPlane（供同 VPC 的真 GPU 工作节点接入）。
#
# 用法:
#   sudo ./experiments/real-gpu/01-mgmt-setup.sh [MGMT_PRIVATE_IP]
# 可选环境变量:
#   TENANT=tenant-gpu
#   API_NODEPORT=31443
#   KONNECTIVITY_NODEPORT=31132
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../scripts/lib.sh
source "$ROOT/scripts/lib.sh"

TENANT="${TENANT:-tenant-gpu}"
API_NODEPORT="${API_NODEPORT:-31443}"
KONNECTIVITY_NODEPORT="${KONNECTIVITY_NODEPORT:-31132}"
MGMT_IP="${1:-$(ip -4 route get 1.1.1.1 | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}')}"
[[ -n "$MGMT_IP" ]] || die "无法自动检测本机 VPC 私网 IP，请作为参数传入: $0 <MGMT_PRIVATE_IP>"

OUT_KUBECONFIG="$ROOT/kubeconfigs/$TENANT/kubeconfig"
mkdir -p "$(dirname "$OUT_KUBECONFIG")" "$TOOLS_BIN"

log "管理节点私网 IP: $MGMT_IP，租户: $TENANT（API :$API_NODEPORT，Konnectivity :$KONNECTIVITY_NODEPORT）"

if ! command -v k3s >/dev/null 2>&1; then
  log "安装 k3s 作为管理集群（禁用 traefik 和 servicelb）"
  curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="--disable traefik --disable servicelb --write-kubeconfig-mode 600" sh -
fi

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
wait_until 120 "k3s 管理节点 Ready" bash -c 'kubectl get nodes --no-headers | grep -q " Ready "' || die "k3s 节点未就绪"
kubectl get nodes -o wide

log "安装 helm 和 jq 到 .tools/bin（不依赖 docker/kind）"
mkdir -p "$CACHE_DIR"
for c in kubectl curl sha256sum tar; do
  command -v "$c" >/dev/null || die "缺少 $c"
done
if [[ ! -x "$TOOLS_BIN/helm" ]]; then
  f="helm-$HELM_VERSION-linux-amd64.tar.gz"
  curl -fsSL "https://get.helm.sh/$f" -o "$CACHE_DIR/$f"
  want=$(curl -fsSL "https://get.helm.sh/$f.sha256sum" | cut -d' ' -f1)
  echo "$want  $CACHE_DIR/$f" | sha256sum -c -
  tar -xzf "$CACHE_DIR/$f" -C "$CACHE_DIR" linux-amd64/helm
  install -m 0755 "$CACHE_DIR/linux-amd64/helm" "$TOOLS_BIN/helm"
fi
if [[ ! -x "$TOOLS_BIN/jq" ]]; then
  base="https://github.com/jqlang/jq/releases/download/jq-$JQ_VERSION"
  curl -fsSL "$base/jq-linux-amd64" -o "$CACHE_DIR/jq-linux-amd64"
  want=$(curl -fsSL "$base/sha256sum.txt" | awk '$2 == "jq-linux-amd64" {print $1}')
  [[ -n "$want" ]] || die "sha256sum.txt 里没有 jq-linux-amd64"
  echo "$want  $CACHE_DIR/jq-linux-amd64" | sha256sum -c -
  install -m 0755 "$CACHE_DIR/jq-linux-amd64" "$TOOLS_BIN/jq"
fi

log "部署 cert-manager $CERT_MANAGER_VERSION"
kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml"
kubectl -n cert-manager rollout status deploy --timeout=300s

log "部署 Kamaji（与本地实验同 chart 与同 digest 镜像）"
echo "$KAMAJI_CHART_SHA256  $KAMAJI_CHART" | sha256sum -c -
kamaji_args=(--set 'resources=null' --set "image.tag=$KAMAJI_IMAGE_TAG")
helm upgrade --install kamaji "$KAMAJI_CHART" \
  --namespace kamaji-system --create-namespace \
  "${kamaji_args[@]}" --wait --timeout 8m
kubectl -n kamaji-system get pods
kubectl get datastores

log "创建租户控制面 $TENANT（K8s $K8S_VERSION，serviceType=NodePort）"
kubectl create namespace tenants --dry-run=client -o yaml | kubectl apply -f -
cat <<EOF | kubectl apply -f -
apiVersion: kamaji.clastix.io/v1alpha1
kind: TenantControlPlane
metadata:
  name: $TENANT
  namespace: tenants
  labels:
    tenant.clastix.io: $TENANT
spec:
  controlPlane:
    deployment:
      replicas: 1
    service:
      serviceType: NodePort
  kubernetes:
    version: $K8S_VERSION
    kubelet:
      configurationJSONPatches:
        - op: add
          path: /cgroupDriver
          value: systemd
  networkProfile:
    address: $MGMT_IP
    port: $API_NODEPORT
    podCidr: $POD_CIDR
  addons:
    coreDNS: {}
    kubeProxy: {}
    konnectivity:
      server:
        port: $KONNECTIVITY_NODEPORT
      agent:
        mode: DaemonSet
EOF

wait_until 480 "TenantControlPlane $TENANT Ready" bash -c \
  "[[ \$(kubectl -n tenants get tcp $TENANT -o jsonpath='{.status.kubernetesResources.version.status}') == Ready ]]" \
  || die "TenantControlPlane $TENANT 未就绪"
kubectl -n tenants rollout status "deploy/$TENANT" --timeout=300s

log "导出租户 admin kubeconfig -> $OUT_KUBECONFIG"
wait_until 60 "secret $TENANT-admin-kubeconfig 就绪" \
  kubectl -n tenants get secret "$TENANT-admin-kubeconfig" || die "未找到 admin kubeconfig secret"
kubectl -n tenants get secret "$TENANT-admin-kubeconfig" -o jsonpath='{.data.admin\.conf}' | base64 -d > "$OUT_KUBECONFIG"
chmod 600 "$OUT_KUBECONFIG"
if [[ -n "${SUDO_USER:-}" ]]; then
  chown -R "$SUDO_USER:$SUDO_USER" "$ROOT/kubeconfigs/$TENANT" "$ROOT/.tools" "$CACHE_DIR"
fi

log "验证租户 apiserver 可达（$MGMT_IP:$API_NODEPORT）"
kubectl --kubeconfig "$OUT_KUBECONFIG" get ns

cat <<EOF

====================================================================
节点 1（管理集群 + Kamaji 租户控制面）已就绪！

下一步：将租户 kubeconfig 传到节点 2（GPU ECS），并在节点 2 上执行加入脚本：
  scp $OUT_KUBECONFIG root@<GPU_NODE_IP>:/root/$TENANT.kubeconfig
  # 然后在节点 2 上执行：
  sudo ./experiments/real-gpu/02-gpu-worker-setup.sh /root/$TENANT.kubeconfig
====================================================================
EOF
