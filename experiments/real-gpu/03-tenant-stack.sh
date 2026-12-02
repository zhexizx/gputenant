#!/usr/bin/env bash
# 节点 1（CPU ECS）：在 GPU 工作节点 join 之后，在租户集群内安装
# Calico、HAMi（真 GPU 模式，固定同 commit）、默认防护（ValidatingAdmissionPolicy + Prometheus 4 条告警）。
#
# 用法:
#   ./experiments/real-gpu/03-tenant-stack.sh [MGMT_PRIVATE_IP]
# 可选环境变量:
#   TENANT=tenant-gpu
#   HAMI_IMAGE_REGISTRY=ghcr.io             # 必须拆出 registry，避免 chart 拼成 docker.io/ghcr.io/...
#   HAMI_IMAGE_REPO=zhexizx/hami
#   HAMI_IMAGE_TAG=2b8f4e29c48b             # 与 HAMI_COMMIT 前 12 位一致
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../scripts/lib.sh
source "$ROOT/scripts/lib.sh"

TENANT="${TENANT:-tenant-gpu}"
MGMT_IP="${1:-$(ip -4 route get 1.1.1.1 | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}')}"
TENANT_KC="$ROOT/kubeconfigs/$TENANT/kubeconfig"
[[ -f "$TENANT_KC" ]] || die "找不到租户 kubeconfig: $TENANT_KC，请先运行 01-mgmt-setup.sh"

HAMI_IMAGE_REGISTRY="${HAMI_IMAGE_REGISTRY:-ghcr.io}"
HAMI_IMAGE_REPO="${HAMI_IMAGE_REPO:-zhexizx/hami}"
HAMI_IMAGE_TAG="${HAMI_IMAGE_TAG:-${HAMI_COMMIT:0:12}}"

tk_gpu() { kubectl --kubeconfig "$TENANT_KC" "$@"; }

log "等待 GPU 工作节点注册到租户集群 $TENANT"
wait_until 120 "至少 1 个工作节点已注册" bash -c \
  "[[ \$(kubectl --kubeconfig '$TENANT_KC' get nodes --no-headers | wc -l) -ge 1 ]]" \
  || die "没有检测到工作节点，请确认节点 2 已运行 02-gpu-worker-setup.sh"
WORKER_NODE=$(tk_gpu get nodes -o jsonpath='{.items[0].metadata.name}')
log "检测到工作节点: $WORKER_NODE"

log "部署 Calico $CALICO_VERSION（IP 自动检测指向 $MGMT_IP）"
mkdir -p "$CACHE_DIR"
calico_yaml="$CACHE_DIR/calico-$CALICO_VERSION.yaml"
if [[ ! -s "$calico_yaml" ]]; then
  curl -fsSL "https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests/calico.yaml" -o "$calico_yaml"
fi
tk_gpu apply -f "$calico_yaml"
tk_gpu -n kube-system set env ds/calico-node \
  "CALICO_IPV4POOL_CIDR=$POD_CIDR" \
  "IP_AUTODETECTION_METHOD=can-reach=$MGMT_IP"
tk_gpu -n kube-system rollout status ds/calico-node --timeout=300s

wait_until 180 "工作节点 $WORKER_NODE Ready" bash -c \
  "kubectl --kubeconfig '$TENANT_KC' get node '$WORKER_NODE' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -qx True" \
  || die "工作节点未 Ready"
tk_gpu -n kube-system rollout status ds/konnectivity-agent --timeout=180s
tk_gpu get nodes -o wide

log "检出固定 commit 的 HAMi chart（$HAMI_COMMIT）"
mkdir -p "$SRC_DIR"
if [[ ! -d "$SRC_DIR/HAMi/.git" ]]; then
  git clone https://github.com/Project-HAMi/HAMi.git "$SRC_DIR/HAMi"
fi
git -C "$SRC_DIR/HAMi" fetch --quiet origin "$HAMI_COMMIT"
git -C "$SRC_DIR/HAMi" checkout --quiet --detach "$HAMI_COMMIT"

log "部署 HAMi（真 GPU，镜像 $HAMI_IMAGE_REGISTRY/$HAMI_IMAGE_REPO:$HAMI_IMAGE_TAG，不覆盖 nvidiaDriverRoot）"
# 显式分别设置各组件 *.image.registry 与 *.image.repository，
# 不用 global.imageRegistry，以免覆盖 scheduler.kubeScheduler 的 registry.k8s.io。
helm upgrade --install hami "$SRC_DIR/HAMi/charts/hami" \
  -n kube-system --kubeconfig "$TENANT_KC" \
  --set "devicePlugin.image.registry=$HAMI_IMAGE_REGISTRY" \
  --set "devicePlugin.image.repository=$HAMI_IMAGE_REPO" \
  --set "devicePlugin.image.tag=$HAMI_IMAGE_TAG" \
  --set "scheduler.extender.image.registry=$HAMI_IMAGE_REGISTRY" \
  --set "scheduler.extender.image.repository=$HAMI_IMAGE_REPO" \
  --set "scheduler.extender.image.tag=$HAMI_IMAGE_TAG" \
  --set "devicePlugin.monitor.image.registry=$HAMI_IMAGE_REGISTRY" \
  --set "devicePlugin.monitor.image.repository=$HAMI_IMAGE_REPO" \
  --set "devicePlugin.monitor.image.tag=$HAMI_IMAGE_TAG" \
  --set "scheduler.kubeScheduler.image.tag=$K8S_VERSION"

log "给工作节点打 gpu=on 标签并等待 HAMi 注册真实 GPU"
tk_gpu label node "$WORKER_NODE" gpu=on --overwrite
tk_gpu -n kube-system rollout status deploy/hami-scheduler --timeout=300s
wait_until 300 "节点 $WORKER_NODE 上报 nvidia.com/gpu > 0" bash -c \
  "cap=\$(kubectl --kubeconfig '$TENANT_KC' get node '$WORKER_NODE' -o jsonpath='{.status.capacity.nvidia\.com/gpu}'); [[ -n \"\$cap\" && \"\$cap\" -gt 0 ]]" \
  || die "节点未上报 nvidia.com/gpu，请检查 hami-device-plugin 日志"

log "HAMi 注册的真实 GPU 信息："
tk_gpu get node "$WORKER_NODE" -o jsonpath='{.metadata.annotations.hami\.io/node-nvidia-register}'
printf '\n'
tk_gpu -n kube-system get pods -o wide

log "部署默认防护：ValidatingAdmissionPolicy"
tk_gpu apply -f "$GUARDRAILS_DIR/require-hami-scheduler.yaml"
wait_until 90 "准入策略已生效（跳过 webhook 的 GPU Pod 被拒绝）" bash -c \
  "out=\$(kubectl --kubeconfig '$TENANT_KC' create --dry-run=server -f '$GUARDRAILS_DIR/vap-gate-pod.yaml' 2>&1); grep -q 'GPU Pod must use hami-scheduler' <<<\"\$out\"" \
  || die "准入策略未生效"

log "部署默认防护：Prometheus $PROMETHEUS_CHART_VERSION 与 4 条告警"
helm upgrade --install prometheus prometheus --repo "$PROMETHEUS_CHART_REPO" --version "$PROMETHEUS_CHART_VERSION" \
  -n monitoring --create-namespace --kubeconfig "$TENANT_KC" \
  -f "$GUARDRAILS_DIR/prometheus-values.yaml" --wait --timeout 8m
tk_gpu apply -f "$GUARDRAILS_DIR/prometheus-rbac.yaml"
tk_gpu -n monitoring get pods -o wide

cat <<EOF

====================================================================
租户集群 $TENANT（真 Kamaji 控制面 + 真 GPU 节点 + HAMi + 默认防护）已就绪！

下一步：运行真卡 5 项验证并采集证据日志：
  ./experiments/real-gpu/04-verify-real-gpu.sh
====================================================================
EOF
