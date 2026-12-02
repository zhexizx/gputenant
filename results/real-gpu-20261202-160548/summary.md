# 真实 GPU 端到端验证结果（方案 B：Kamaji 真控制面 + 真 GPU 节点）

- 时间：2026-12-02 08:07:44 UTC
- 代码版本：78494ee
- 通过：10，失败：0

| 检查项 | 结果 |
|---|---|
| 实验 1a：容器内 nvidia-smi 显示受限显存 4096 MiB | PASS |
| 实验 1b：1500 MiB 分配成功，5000 MiB 触发 HAMi-core CUDA OOM 拦截 | PASS |
| 实验 2：变异对照开启 CUDA_DISABLE_CONTROL=true 后可分配 5000 MiB（证实拦截来自 libvgpu.so） | PASS |
| 实验 3：gpucores=30 耗时 10.360s vs gpucores=100 耗时 6.470s（1.60x 限流生效） | PASS |
| 实验 4a：双命名空间 Pod 共享同一张物理 GPU（GPU-e34ca4e0-16f2-2b7b-2ed3-fe9cfcad603d） | PASS |
| 实验 4b：team-a 超显存 Pod 触发 CUDA OOM 退出 | PASS |
| 实验 4c：同卡 team-b 稳态 CUDA 计算不受影响（Succeeded，restartCount=0） | PASS |
| 实验 4d：team-a 超配额 Pod 在物理卡仍有余量时被 HAMi webhook 拒绝 | PASS |
| 实验 5a：ValidatingAdmissionPolicy 拦截绕过 webhook 的 GPU Pod | PASS |
| 实验 5b：4 条告警规则全部加载且无 firing 告警（经 Konnectivity 隧道实测） | PASS |
