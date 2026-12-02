#!/usr/bin/env bash
# 节点 1（CPU ECS）：在「Kamaji 真控制面 + 真 GPU 节点」上执行 5 项真卡验证，
# 原始日志与结果汇总自动保存到 results/real-gpu-<时间戳>/。
#
# 用法:
#   ./experiments/real-gpu/04-verify-real-gpu.sh
# 可选环境变量:
#   TENANT=tenant-gpu
#   CUDA_IMAGE=pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../scripts/lib.sh
source "$ROOT/scripts/lib.sh"

TENANT="${TENANT:-tenant-gpu}"
TENANT_KC="$ROOT/kubeconfigs/$TENANT/kubeconfig"
[[ -f "$TENANT_KC" ]] || die "找不到租户 kubeconfig: $TENANT_KC"

CUDA_IMAGE="${CUDA_IMAGE:-pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime}"
OUT_DIR="$ROOT/results/real-gpu-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT_DIR"

PASS=0
FAIL=0
SUMMARY_ROWS=()

tk_gpu() { kubectl --kubeconfig "$TENANT_KC" "$@"; }

pass() {
  PASS=$((PASS + 1))
  printf '  [PASS] %s\n' "$1"
  SUMMARY_ROWS+=("| $1 | PASS |")
}

fail() {
  FAIL=$((FAIL + 1))
  printf '  [FAIL] %s\n' "$1" >&2
  SUMMARY_ROWS+=("| $1 | FAIL |")
}

cleanup() {
  tk_gpu delete pod real-mem-limit real-mem-mutation real-core-100 real-core-30 \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  tk_gpu delete namespace real-team-a real-team-b \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_pod_phase() {
  local ns="$1" name="$2" timeout="$3" start deadline elapsed phase reason event last_print=0
  start=$SECONDS
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    phase=$(tk_gpu -n "$ns" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$phase" == "Succeeded" || "$phase" == "Failed" ]]; then
      echo "$phase"
      return 0
    fi
    elapsed=$((SECONDS - start))
    if ((elapsed - last_print >= 6)); then
      reason=$(tk_gpu -n "$ns" get pod "$name" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
      event=$(tk_gpu -n "$ns" get events --field-selector "involvedObject.name=$name" --sort-by=.lastTimestamp \
        -o json 2>/dev/null | jq -r '.items[-1].message // "" | gsub("[\r\n]+"; " ")' 2>/dev/null || true)
      printf '  [%3ds/%ss] %s/%s phase=%s%s%s\n' \
        "$elapsed" "$timeout" "$ns" "$name" "${phase:-Pending}" \
        "${reason:+ reason=$reason}" "${event:+ ($event)}" >&2
      last_print=$elapsed
    fi
    sleep 3
  done
  echo "${phase:-Timeout}"
  return 1
}

pod_gpu_uuid() {
  tk_gpu -n "$1" get pod "$2" -o jsonpath='{.metadata.annotations.hami\.io/vgpu-devices-allocated}' \
    | grep -oE 'GPU-[0-9a-f-]+' | head -1
}

log "采集集群与真卡基线信息 -> $OUT_DIR/env.txt"
{
  echo "=== Date ==="
  date -u
  echo "=== Git ==="
  git -C "$ROOT" rev-parse --short HEAD
  echo "=== CUDA_IMAGE ==="
  echo "$CUDA_IMAGE"
  echo "=== Nodes ==="
  tk_gpu get nodes -o wide
  echo "=== HAMi Node Annotation ==="
  tk_gpu get nodes -o jsonpath='{range .items[*]}{.metadata.name}: {.metadata.annotations.hami\.io/node-nvidia-register}{"\n"}{end}'
  echo "=== System Pods ==="
  tk_gpu -n kube-system get pods -o wide
  tk_gpu -n monitoring get pods -o wide
} | tee "$OUT_DIR/env.txt"

cleanup
sleep 3

# ---------------------------------------------------------------------------
# 实验 1：真实显存视图与硬拦截（不设 CUDA_DISABLE_CONTROL）
# ---------------------------------------------------------------------------
log "实验 1：显存硬拦截（gpumem=4096 MiB，首次拉取 PyTorch 镜像可能需 2~4 分钟）"
cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: real-mem-limit
spec:
  restartPolicy: Never
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      command: ["bash", "-c"]
      args:
        - |
          set -e
          echo "=== nvidia-smi ==="
          nvidia-smi --query-gpu=name,memory.total --format=csv,noheader
          python3 - <<'PY'
          import torch
          props = torch.cuda.get_device_properties(0)
          print(f"TORCH_TOTAL_MIB={props.total_memory / (1024**2):.1f}")
          t1 = torch.empty((1500, 1024, 256), dtype=torch.float32, device="cuda")
          torch.cuda.synchronize()
          print("ALLOC_1500_OK")
          del t1
          torch.cuda.empty_cache()
          try:
              t2 = torch.empty((5000, 1024, 256), dtype=torch.float32, device="cuda")
              torch.cuda.synchronize()
              print("ALLOC_5000_UNEXPECTED_OK")
          except RuntimeError as e:
              print(f"OOM_5000_CAUGHT: {e}")
          PY
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 4096
          nvidia.com/gpucores: 50
EOF

phase1=$(wait_pod_phase default real-mem-limit 480 || true)
tk_gpu logs real-mem-limit >"$OUT_DIR/01-mem-limit.log" 2>&1 || true
cat "$OUT_DIR/01-mem-limit.log"
if [[ "$phase1" == "Succeeded" ]] && grep -q '4096 MiB' "$OUT_DIR/01-mem-limit.log"; then
  pass "实验 1a：容器内 nvidia-smi 显示受限显存 4096 MiB"
else
  fail "实验 1a：容器内 nvidia-smi 未显示 4096 MiB（phase=$phase1）"
fi
if grep -q 'ALLOC_1500_OK' "$OUT_DIR/01-mem-limit.log" && grep -q 'OOM_5000_CAUGHT' "$OUT_DIR/01-mem-limit.log"; then
  pass "实验 1b：1500 MiB 分配成功，5000 MiB 触发 HAMi-core CUDA OOM 拦截"
else
  fail "实验 1b：显存分配/OOM 拦截未达预期"
fi
tk_gpu delete pod real-mem-limit --wait=true >/dev/null

# ---------------------------------------------------------------------------
# 实验 2：变异对照组（CUDA_DISABLE_CONTROL=true 时突破 4096 MiB）
# ---------------------------------------------------------------------------
log "实验 2：变异对照组（开启 CUDA_DISABLE_CONTROL=true）"
cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: real-mem-mutation
spec:
  restartPolicy: Never
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      env:
        - name: CUDA_DISABLE_CONTROL
          value: "true"
      command: ["bash", "-c"]
      args:
        - |
          set -e
          echo "=== nvidia-smi ==="
          nvidia-smi --query-gpu=name,memory.total --format=csv,noheader
          python3 - <<'PY'
          import torch
          props = torch.cuda.get_device_properties(0)
          print(f"TORCH_TOTAL_MIB={props.total_memory / (1024**2):.1f}")
          t2 = torch.empty((5000, 1024, 256), dtype=torch.float32, device="cuda")
          torch.cuda.synchronize()
          print("ALLOC_5000_OK")
          PY
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 4096
          nvidia.com/gpucores: 50
EOF

phase2=$(wait_pod_phase default real-mem-mutation 180 || true)
tk_gpu logs real-mem-mutation >"$OUT_DIR/02-mem-mutation.log" 2>&1 || true
cat "$OUT_DIR/02-mem-mutation.log"
if [[ "$phase2" == "Succeeded" ]] && grep -q 'ALLOC_5000_OK' "$OUT_DIR/02-mem-mutation.log"; then
  pass "实验 2：变异对照开启 CUDA_DISABLE_CONTROL=true 后可分配 5000 MiB（证实拦截来自 libvgpu.so）"
else
  fail "实验 2：变异对照未按预期突破限制（phase=$phase2）"
fi
tk_gpu delete pod real-mem-mutation --wait=true >/dev/null

# ---------------------------------------------------------------------------
# 实验 3：算力限流对比（gpucores=100 vs gpucores=30）
# ---------------------------------------------------------------------------
run_gemm_pod() {
  local name="$1" cores="$2"
  cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: $name
spec:
  restartPolicy: Never
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      # 显式开启 force 硬限流：HAMi 默认 default 策略在空闲单卡独占时允许弹性吃满算力。
      env:
        - name: GPU_CORE_UTILIZATION_POLICY
          value: "force"
      command: ["python3", "-c"]
      args:
        - |
          import time, torch
          n = 2048
          a = torch.randn(n, n, device="cuda")
          b = torch.randn(n, n, device="cuda")
          # 先做 6 秒带 synchronize 的热身，让 HAMi-core 令牌桶限流器收敛。
          warm_end = time.perf_counter() + 6.0
          while time.perf_counter() < warm_end:
              _ = a @ b
              torch.cuda.synchronize()
          t0 = time.perf_counter()
          iters = 1500
          for i in range(iters):
              _ = a @ b
              if (i + 1) % 5 == 0:
                  torch.cuda.synchronize()
          torch.cuda.synchronize()
          dt = time.perf_counter() - t0
          tflops = (2 * (n**3) * iters) / dt / 1e12
          print(f"CORES=$cores ELAPSED_SEC={dt:.3f} TFLOPS={tflops:.2f}")
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 4096
          nvidia.com/gpucores: $cores
EOF
  wait_pod_phase default "$name" 240 >/dev/null || true
  tk_gpu logs "$name" 2>&1 || true
  tk_gpu delete pod "$name" --wait=true >/dev/null
}

log "实验 3：算力限流实测（gpucores=100 vs gpucores=30）"
{
  run_gemm_pod real-core-100 100
  run_gemm_pod real-core-30 30
} | tee "$OUT_DIR/03-core-limit.log"

t100=$(awk '/CORES=100 / {for (i=1; i<=NF; i++) if ($i ~ /^ELAPSED_SEC=/) {sub(/^ELAPSED_SEC=/, "", $i); print $i; exit}}' "$OUT_DIR/03-core-limit.log" || true)
t30=$(awk '/CORES=30 / {for (i=1; i<=NF; i++) if ($i ~ /^ELAPSED_SEC=/) {sub(/^ELAPSED_SEC=/, "", $i); print $i; exit}}' "$OUT_DIR/03-core-limit.log" || true)
if [[ -n "$t100" && -n "$t30" ]] && awk -v a="$t100" -v b="$t30" 'BEGIN { exit !(b > a * 1.5) }'; then
  ratio=$(awk -v a="$t100" -v b="$t30" 'BEGIN { printf "%.2f", b / a }')
  pass "实验 3：gpucores=30 耗时 ${t30}s vs gpucores=100 耗时 ${t100}s（${ratio}x 限流生效）"
else
  fail "实验 3：算力限流对比未达预期（t100=${t100:-?}s, t30=${t30:-?}s）"
fi

# ---------------------------------------------------------------------------
# 实验 4：同卡双命名空间配额 + OOM 故障隔离
# ---------------------------------------------------------------------------
log "实验 4：同卡双命名空间配额共享 + OOM 故障隔离"
for ns in real-team-a real-team-b; do
  tk_gpu create namespace "$ns"
  cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: ResourceQuota
metadata:
  name: gpu
  namespace: $ns
spec:
  hard:
    limits.nvidia.com/gpumem: "6000"
    limits.nvidia.com/gpucores: "50"
EOF
done
sleep 10

# team-b 稳态计算负载（约 30s）
cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: steady
  namespace: real-team-b
spec:
  restartPolicy: Never
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      command: ["python3", "-c"]
      args:
        - |
          import time, torch
          a = torch.randn(2048, 2048, device="cuda")
          for i in range(25):
              c = a @ a
              torch.cuda.synchronize()
              if i % 5 == 0:
                  print(f"ITER={i} SUM={c[0,0].item():.2f}", flush=True)
              time.sleep(1)
          print("STEADY_OK", flush=True)
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 4096
          nvidia.com/gpucores: 40
EOF

wait_until 120 "real-team-b/steady Running" bash -c \
  "[[ \$(kubectl --kubeconfig '$TENANT_KC' -n real-team-b get pod steady -o jsonpath='{.status.phase}') == Running ]]" \
  || true

# team-a 故意申请超显存触发 OOM 退出
cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: oom-attacker
  namespace: real-team-a
spec:
  restartPolicy: Never
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      command: ["python3", "-c"]
      args:
        - |
          import torch
          print("TRYING_6000_MIB", flush=True)
          t = torch.empty((6000, 1024, 256), dtype=torch.float32, device="cuda")
          torch.cuda.synchronize()
          print("UNEXPECTED_SURVIVED", flush=True)
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 4096
          nvidia.com/gpucores: 40
EOF

phase_att=$(wait_pod_phase real-team-a oom-attacker 120 || true)
uuid_b=$(pod_gpu_uuid real-team-b steady)
uuid_a=$(pod_gpu_uuid real-team-a oom-attacker)
phase_steady=$(wait_pod_phase real-team-b steady 180 || true)
restarts_b=$(tk_gpu -n real-team-b get pod steady -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "?")

# 同时验证 team-a 配额拦截（holder 占 4096，再申请 3000 超 6000 配额）
cat <<EOF | tk_gpu apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: holder
  namespace: real-team-a
spec:
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      command: ["sleep", "120"]
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 4096
          nvidia.com/gpucores: 20
EOF
tk_gpu -n real-team-a wait pod/holder --for=condition=Ready --timeout=120s >/dev/null || true

set +e
quota_out=$(cat <<EOF | tk_gpu apply -f - 2>&1
apiVersion: v1
kind: Pod
metadata:
  name: over-quota
  namespace: real-team-a
spec:
  containers:
    - name: cuda
      image: $CUDA_IMAGE
      command: ["sleep", "60"]
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: 3000
          nvidia.com/gpucores: 10
EOF
)
quota_rc=$?
set -e

{
  echo "uuid_b=$uuid_b uuid_a=$uuid_a"
  echo "phase_att=$phase_att phase_steady=$phase_steady restarts_b=$restarts_b"
  echo "=== oom-attacker logs ==="
  tk_gpu -n real-team-a logs oom-attacker 2>&1 || true
  echo "=== steady logs ==="
  tk_gpu -n real-team-b logs steady 2>&1 || true
  echo "=== over-quota apply (rc=$quota_rc) ==="
  echo "$quota_out"
} | tee "$OUT_DIR/04-shared-fault-isolation.log"

if [[ -n "$uuid_a" && "$uuid_a" == "$uuid_b" ]]; then
  pass "实验 4a：双命名空间 Pod 共享同一张物理 GPU（$uuid_a）"
else
  fail "实验 4a：未确认共享同一张物理 GPU（a=$uuid_a, b=$uuid_b）"
fi
if [[ "$phase_att" == "Failed" ]] && grep -qiE 'OutOfMemory|out of memory' "$OUT_DIR/04-shared-fault-isolation.log"; then
  pass "实验 4b：team-a 超显存 Pod 触发 CUDA OOM 退出"
else
  fail "实验 4b：team-a 超显存 Pod 未按预期 OOM 退出（phase=$phase_att）"
fi
if [[ "$phase_steady" == "Succeeded" && "$restarts_b" == "0" ]] && grep -q 'STEADY_OK' "$OUT_DIR/04-shared-fault-isolation.log"; then
  pass "实验 4c：同卡 team-b 稳态 CUDA 计算不受影响（Succeeded，restartCount=0）"
else
  fail "实验 4c：team-b 稳态负载受影响（phase=$phase_steady, restarts=$restarts_b）"
fi
if ((quota_rc != 0)) && grep -qi 'quota' <<<"$quota_out"; then
  pass "实验 4d：team-a 超配额 Pod 在物理卡仍有余量时被 HAMi webhook 拒绝"
else
  fail "实验 4d：超配额 Pod 未被 HAMi webhook 拒绝（rc=$quota_rc）"
fi

# ---------------------------------------------------------------------------
# 实验 5：真 Kamaji 控制面 + 真 GPU 节点上的默认防护验证
# ---------------------------------------------------------------------------
log "实验 5：默认防护（ValidatingAdmissionPolicy + Prometheus 4 条告警 + Konnectivity 隧道代理）"
set +e
vap_out=$(tk_gpu create --dry-run=server -f "$GUARDRAILS_DIR/vap-gate-pod.yaml" 2>&1)
vap_rc=$?
set -e

# 经 apiserver service proxy 访问节点内 Prometheus，同步验证 Konnectivity 隧道畅通
prom_proxy="/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1"
rules_json=$(tk_gpu get --raw "$prom_proxy/rules")
alerts_json=$(tk_gpu get --raw "$prom_proxy/alerts")

{
  echo "=== VAP dry-run (rc=$vap_rc) ==="
  echo "$vap_out"
  echo "=== Loaded alert rules ==="
  jq -r '.data.groups[].rules[].name' <<<"$rules_json"
  echo "=== Firing alerts ==="
  jq -r '[.data.alerts[] | select(.state=="firing") | .labels.alertname]' <<<"$alerts_json"
} | tee "$OUT_DIR/05-guardrails.log"

if ((vap_rc != 0)) && grep -q 'GPU Pod must use hami-scheduler' <<<"$vap_out"; then
  pass "实验 5a：ValidatingAdmissionPolicy 拦截绕过 webhook 的 GPU Pod"
else
  fail "实验 5a：ValidatingAdmissionPolicy 未生效"
fi

rules_ok=1
loaded_names=$(jq -r '.data.groups[].rules[].name' <<<"$rules_json" 2>/dev/null || true)
for a in "${GUARDRAIL_ALERTS[@]}"; do
  grep -qx "$a" <<<"$loaded_names" || rules_ok=0
done
firing_cnt=$(jq '[.data.alerts[] | select(.state=="firing")] | length' <<<"$alerts_json" 2>/dev/null || echo 99)
if ((rules_ok == 1)) && [[ "$firing_cnt" == "0" ]]; then
  pass "实验 5b：4 条告警规则全部加载且无 firing 告警（经 Konnectivity 隧道实测）"
else
  fail "实验 5b：告警规则缺失或存在 firing 告警（rules_ok=$rules_ok, firing=$firing_cnt）"
fi

# ---------------------------------------------------------------------------
# 汇总报告
# ---------------------------------------------------------------------------
{
  echo "# 真实 GPU 端到端验证结果（方案 B：Kamaji 真控制面 + 真 GPU 节点）"
  echo ""
  echo "- 时间：$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo "- 代码版本：$(git -C "$ROOT" rev-parse --short HEAD)"
  echo "- 通过：$PASS，失败：$FAIL"
  echo ""
  echo "| 检查项 | 结果 |"
  echo "|---|---|"
  printf '%s\n' "${SUMMARY_ROWS[@]}"
} >"$OUT_DIR/summary.md"

log "验证完成：PASS=$PASS, FAIL=$FAIL，结果已保存到 $OUT_DIR/summary.md"
cat "$OUT_DIR/summary.md"
((FAIL == 0))
