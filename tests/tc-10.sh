#!/usr/bin/env bash
# 租户内多用户共享 GPU：同一个租户里，两个用户（命名空间）的 Pod 共享同一张卡，
# 每个用户受自己的显存配额限制，一个用户超配额不影响另一个。
# HAMi 只认 ResourceQuota 里 limits. 开头的设备资源（~/src/HAMi pkg/device/quota.go），
# 在 webhook 准入和调度过滤两个阶段检查。
#
# tenant-a 只有 1 张 A100（40960 MiB、100 算力），每个用户配额 20000 MiB、50 算力：
#   team-a/a1 15000、team-b/b1 15000、team-b/b2 4000  -> 都 Running，卡上共 34000
#   team-a/a2 6000 -> team-a 共 21000，超过配额；卡上 40000 还放得下，所以被拒只能是配额的原因
source "$(dirname "$0")/lib.sh"
tc_begin TC-10 "租户内多用户按配额共享 GPU"

NS_A=tc10-team-a
NS_B=tc10-team-b
QUOTA_MEM=20000
QUOTA_CORES=50

# team_pod <命名空间> <名称> <gpumem> <gpucores>：生成用户的 GPU Pod。
team_pod() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $2
  namespace: $1
spec:
  containers:
    - name: app
      image: $BUSYBOX
      command: ["sleep", "infinity"]
      env:
        - name: CUDA_DISABLE_CONTROL
          value: "true"
      resources:
        limits:
          nvidia.com/gpu: 1
          nvidia.com/gpumem: $3
          nvidia.com/gpucores: $4
EOF
}
team_quota() {
  cat <<EOF
apiVersion: v1
kind: ResourceQuota
metadata:
  name: gpu
  namespace: $1
spec:
  hard:
    limits.nvidia.com/gpumem: "$QUOTA_MEM"
    limits.nvidia.com/gpucores: "$QUOTA_CORES"
EOF
}
# pod_uuid <命名空间> <名称>：HAMi 分配给这个 Pod 的 GPU UUID。
pod_uuid() {
  tk "$A" -n "$1" get pod "$2" -o jsonpath='{.metadata.annotations.hami\.io/vgpu-devices-allocated}' | grep -oE 'GPU-[0-9a-f-]+' | head -1
}
cleanup() {
  tk "$A" delete namespace "$NS_A" "$NS_B" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
}

# 前面的 TC 留在 default 里的 GPU Pod 占着这张卡，先删掉，让容量只由本 TC 决定。
run tk "$A" delete pod gpu-share-1 gpu-share-2 gpu-share-3 gpu-share-4 gpu-mem-big --ignore-not-found --wait=true
cleanup
for ns in "$NS_A" "$NS_B"; do
  tk "$A" create namespace "$ns"
  team_quota "$ns" | tk "$A" apply -f -
done
run tk "$A" get resourcequota -A
# HAMi 调度器通过 informer 读到配额要一点时间。
sleep 10

for spec in "$NS_A a1 15000 20" "$NS_B b1 15000 20" "$NS_B b2 4000 10"; do
  read -r ns name mem cores <<<"$spec"
  team_pod "$ns" "$name" "$mem" "$cores" | tk "$A" apply -f -
  if tk "$A" -n "$ns" wait "pod/$name" --for=condition=Ready --timeout=120s; then
    pass "$ns/$name（${mem} MiB）在配额内：Running"
  else
    fail "$ns/$name（${mem} MiB）在配额内，却没有 Running"
    tk "$A" -n "$ns" describe pod "$name" | sed -n '/Events/,$p'
  fi
done

ua=$(pod_uuid "$NS_A" a1); ub=$(pod_uuid "$NS_B" b1)
echo "a1 -> ${ua:-<无>}，b1 -> ${ub:-<无>}"
check "分配到了 GPU UUID" test -n "$ua"
check_eq "两个用户的 Pod 共享同一张卡" "$ub" "$ua"

# team-a 再申请 6000：用户配额不够，卡上容量够。
printf '\n$ kubectl apply（%s/a2，6000 MiB，超过 %s 的配额）\n' "$NS_A" "$NS_A"
out=$(team_pod "$NS_A" a2 6000 10 | tk "$A" apply -f - 2>&1); rc=$?
echo "rc=$rc $out"
if ((rc != 0)); then
  check "超配额的 Pod 在准入时被拒绝，原因是配额" grep -qiE 'quota' <<<"$out"
else
  # 准入放行时，必须由调度器以配额为由拒绝，并且不能运行。
  wait_event_ns() { local d=$((SECONDS + 60)); while ((SECONDS < d)); do tk "$A" -n "$NS_A" describe pod a2 | sed -n '/Events/,$p' | grep -qiE "$1" && return 0; sleep 3; done; return 1; }
  check "超配额的 Pod 被调度器以配额为由拒绝" wait_event_ns 'ResourceQuotaNotFit|quota'
  tk "$A" -n "$NS_A" describe pod a2 | sed -n '/Events/,$p'
  if fetch_json a2_json "$A" -n "$NS_A" get pod a2; then
    check_eq "超配额的 Pod 没有被调度" "$(jq -r '.spec.nodeName // ""' <<<"$a2_json")" ""
  fi
fi

run tk "$A" -n "$NS_B" get pods -o wide
check_eq "另一个用户不受影响：$NS_B/b2 仍 Running" "$(tk "$A" -n "$NS_B" get pod b2 -o jsonpath='{.status.phase}')" Running

printf '\n$ HAMi 记录的配额用量\n'
prom_api "$A" query --data-urlencode 'query=hami_resource_quota_used' 2>/dev/null \
  | jq -r '.data.result[] | "\(.metric | del(.__name__, .instance, .job, .pod, .pod_template_hash) | tostring) \(.value[1])"' || true

cleanup
tc_end
