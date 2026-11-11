# 2026-11-11 工作记录

## Docker Desktop 重启后恢复环境

- 启动 Docker Desktop 后，`tenant-a-worker`、`tenant-b-worker` 是 `Exited (255)`，其他容器都在。`docker start` 两个节点后约 1 分钟，两个租户都 14/14、没有告警；`gputenant verify` 两个租户都通过（各约 1 分钟），说明能新建 Pod，Calico token 没有过期。
- 中间 HAMi 的容器因为 `unresolvable CDI devices nvidia.com/gpu=all` 重启了 2 次：节点的 `/run` 是 tmpfs，CDI 文件要等 nvml-mock 重新写。记为 troubleshooting 第 16 条，证据在 `results/docker-restart-20261111-164145/`。代码没有改。

## TC-10：租户内多用户按配额共享 GPU

- 背景：每个租户有独立节点，GPU 不跨租户共享，原来的测试看不出 HAMi 的“共享”。补上的叙述是：租户之间 Kamaji 硬隔离，租户内部 HAMi 按配额共享。
- `tests/tc-10.sh`：tenant-a（1×A100，40960 MiB）上建 `tc10-team-a`、`tc10-team-b`，各配 `limits.nvidia.com/gpumem: 20000`、`limits.nvidia.com/gpucores: 50`。
- **结果：通过，7 项检查**（`results/20261111-164346/`，代码版本 `64248f4-dirty`，TC-10 当时未提交）：
  - a1、b1（各 15000 MiB）、b2（4000 MiB）都 Running，a1 和 b1 的 GPU UUID 相同。
  - a2（6000 MiB）：team-a 合计 21000，超过配额；卡上合计 40000，放得下。被拒绝：`admission webhook "vgpu.hami.io" denied the request: exceeding resource quota for device NVIDIA`。
  - b2 不受影响，仍 Running。
- **变异测试**（`results/tc10-mutation-20261111-164923/`）：不给 team-a 建 ResourceQuota，a2 被创建并调度到 `tenant-a-worker`，TC-10 失败 2 项。说明 a2 被拒确实是因为配额。
- **是谁在执行配额**（`results/tc10-quota-source-20261111-164648/`）：两个命名空间各跑一个 15000 MiB 的 Pod 后，原生 ResourceQuota 的 `status.used` 仍是空的，`kubectl get quota` 显示的 `0/20k` 是 kubectl 补的 0。用 `--dry-run=server` 提交超配额的 Pod，同样被 HAMi webhook 拒绝；未超配额的通过。结论：原生配额控制器不统计 `limits.nvidia.com/*`，配额完全由 HAMi 执行。
- **没弄清的：** TC-10 末尾打印的 HAMi 指标 `hami_resource_quota_used` 里 team-b 是 0（当时 b1、b2 在跑，合计 19000）。单独复现时两个命名空间 5 秒内都显示 15000。这个输出只打印、不参与判断，原因没查。
- TC-10 已加进 `tests/run-all.sh` 的默认列表和 CI e2e（`.github/workflows/e2e.yml`），GitHub 上还没跑过。

## 看板重做（分支 `feat/dashboard-redo`，未提交）

- 按 less is more 把 15 个面板改成 5 个加一个折叠的“运维”行。PromQL 用 promqltest 离线验证并做了变异检查（`results/dashboard-promql-20261111-163159/`）。
- 真实环境（`results/dashboard-redo-20261111-165529/`）：所有查询在 Prometheus 上返回预期结果；tenant-a 放了 36000 MiB 演示 Pod（88%），表格进度条变红。用临时调低阈值的副本确认了“2/2”、状态列、告警列的红色都能渲染出来，副本已删除。
- 实测中改的：状态从“开通中 x/y”改成“未就绪 x/y”（节点挂掉时步骤数也会掉，指标区分不了），并标红；表格高度 6 改 5。
- 本机 3000 端口被另一个项目（`~/3900/project/frontend` 的 next-server）占着，WSL 里访问 `127.0.0.1:3000` 拿到的是它的 404。截图时用 scratchpad 里的 compose override 把 Grafana 额外发布到 3300，没改仓库。截图用 Playwright 缓存的 headless Chromium。
