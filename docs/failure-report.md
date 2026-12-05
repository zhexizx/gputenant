# 故障降级实验报告：隧道中断与 HAMi Webhook 不可用时的 GPU 调度

在 Kamaji 托管控制面架构下，租户 apiserver 运行在管理集群中，通过 Konnectivity 隧道访问工作节点上的组件。GPU Pod 创建时，apiserver 经隧道调用工作节点上的 HAMi mutating webhook（`vgpu.hami.io`，由 `hami-scheduler` 提供），由其校验显存/算力配额并将 `schedulerName` 改写为 `hami-scheduler`。由于该 webhook 默认配置为 `failurePolicy=Ignore`，一旦 Konnectivity 隧道断开或 `hami-scheduler` 进程不可用，webhook 调用失败后会静默放行，导致 GPU Pod 回落到 `default-scheduler` 并绕过 HAMi 核算。

本报告在 `tenant-b`（2 张 `nvml-mock` 模拟 T4，每张 16384 MiB，`nvidia.com/gpu=20`）上分别注入 **Konnectivity 隧道中断** 与 **HAMi webhook 进程不可用** 两类故障，对比默认配置、`failurePolicy=Fail`（方案 A）与 `ValidatingAdmissionPolicy`（方案 B）三种处理策略，验证 `containers` 与 `initContainers` 覆盖范围，并实测故障期间 Prometheus 告警规则的有效性与触发耗时。主要结论基于多轮完整运行结果归档（[`results/day4-5-20261102-194838/`](../results/day4-5-20261102-194838/)、[`results/day4-5-20261103-113034/`](../results/day4-5-20261103-113034/)、[`results/webhook-down-20261103-115651/`](../results/webhook-down-20261103-115651/) 及 [`results/day4-5-20261109-165724/`](../results/day4-5-20261109-165724/)），原始输出保存在各步骤子目录，探针汇总见对应目录的 `summary.md`。

## 核心结论

1. **默认配置（`failurePolicy=Ignore`）在隧道断开或 webhook 挂掉时都会静默放行 GPU Pod，绕过 HAMi 核算。** `kubectl apply` 约 0.2 秒即返回成功，用户看不到任何报错，Pod 退回 `default-scheduler`。实验未观察到超分，但仅因下游机制被动拦下：
   - `over-card` 申请了 `gpumem`/`gpucores`，节点不上报这两种资源，默认调度器让它一直 `Pending`（`Insufficient nvidia.com/gpucores, nvidia.com/gpumem`）。
   - 仅申请 `nvidia.com/gpu` 的 `gpu-only` 及仅在 init 容器申请 GPU 的 `gpu-init` 会被默认调度器调度到节点，随后 HAMi device-plugin 在 `Allocate` 时因 `no node lock naming a pending pod` 失败，Pod 进入终态 `Failed/UnexpectedAdmissionError`（0 个 HAMi 注解），不会重试。
2. **不采用 `failurePolicy=Fail`（方案 A）：隧道断开期间会拒绝租户内所有新建 Pod，包括不申请 GPU 的普通负载。** 耗时约 0.3 秒，报错 `failed calling webhook "vgpu.hami.io" ... No agent available`，连带阻断系统组件与控制器重建的普通 Pod。
3. **采用 `ValidatingAdmissionPolicy`（方案 B）作为默认防护：只拒绝绕过 HAMi 的 GPU Pod，且同时覆盖隧道断开与 webhook 故障。** 策略 `require-hami-scheduler` 在 apiserver 进程内原生执行，检查 `containers` 与 `initContainers` 的 `limits`/`requests`，拦截时返回明确原因 `GPU Pod must use hami-scheduler`（约 0.3 秒）。普通 Pod 照常创建；故障恢复后 GPU Pod 照常由 `hami-scheduler` 调度。
4. **替换失效的组件可用性告警，默认部署 4 条覆盖隧道与 webhook 的告警规则。** 原先用于监测隧道的 `KonnectivityAgentUnavailable`（监控 DaemonSet 不可用数）在断网 351 秒（三轮实测 339–351 秒）内始终未触发，因为断网不会让 agent Pod 不可用。集群现通过 [`scripts/05-tenant-guardrails.sh`](../scripts/05-tenant-guardrails.sh) 默认部署准入策略与 4 条告警规则：
   - 隧道故障状态告警：`ApiserverToNodePathDown`（阻断后 86–116 秒 firing）与 `KonnectivityAgentDisconnected`（阻断后 134–138 秒 firing）；
   - Webhook 故障状态告警：`HamiWebhookDown`（缩容至 0 后约 86 秒 firing）；
   - 通用事件告警：`HamiWebhookFailOpen`（同时覆盖隧道中断与 webhook 不可用，随首次放行触发，最后一次放行后约 5 分钟解除）。

## 实验环境与故障注入方法

实验在 `tenant-b`（2 张模拟 T4，每张 16384 MiB，`nvidia.com/gpu=20`）上执行。[`scripts/up.sh`](../scripts/up.sh) 在每个租户工作节点接入后会自动运行 [`scripts/05-tenant-guardrails.sh`](../scripts/05-tenant-guardrails.sh)，默认部署准入策略 `require-hami-scheduler`（[`manifests/guardrails/require-hami-scheduler.yaml`](../manifests/guardrails/require-hami-scheduler.yaml)）以及 Prometheus（chart `29.40.3`）和 4 条告警规则（[`manifests/guardrails/prometheus-values.yaml`](../manifests/guardrails/prometheus-values.yaml)）。从零重建后，TC-09 在两个租户上验证策略生效、4 条规则已加载、各项信号正常且无 firing 故障告警（[`results/20261103-111609/`](../results/20261103-111609/)，TC-00~09 全部通过）。

实验过程中会临时调整或移除默认准入策略、叠加实验告警规则，结束时恢复默认配置并复核。具体注入与验证做法如下：

| 项 | 做法 |
|---|---|
| 前置检查 | 执行 `scripts/04-verify-env.sh tenant-b` 确认环境正常、`hami-scheduler` Ready，排除调度器崩溃本身导致的放行（见 [`troubleshooting.md`](troubleshooting.md) 第 4 条） |
| 隧道阻断 | 用 `nsenter` 进入 `konnectivity-agent` Pod 的网络命名空间，在 `OUTPUT` 链添加 `-d 172.18.255.201 --dport 8132 -j DROP`。不在节点 `FORWARD` 链阻断，因为 Calico Felix 会定期重写跳转规则导致阻断不稳定（见 [`troubleshooting.md`](troubleshooting.md) 第 7 条） |
| 隧道断开门禁 | API `/readyz` 正常且 `kubectl logs ds/konnectivity-agent` 连续 3 次失败后，才创建故障组探针；观察结束时复核隧道仍处于断开状态且 agent PID 未变（2026-11-02 三轮均为 `2114`） |
| Webhook 故障注入 | webhook 由 `hami-scheduler` 提供；确认隧道正常后将其缩容至 0，分别在移除与装回准入策略两种状态下运行探针，再观察告警。开始前等待已有告警全部解除，且仅当 `activeAt` 晚于缩容时间才判定为本轮触发（见 [`troubleshooting.md`](troubleshooting.md) 第 10、11 条） |
| 对照组 | 隧道与 webhook 正常时先运行相同探针，要求 `over-card` 被 HAMi 拒绝、`gpu-only` 由 HAMi 调度并运行，否则不执行故障组。所有有效轮次的对照组均成立 |
| 探针集合 | `over-card`（`gpumem: 20000`，超过单卡、不超过两张卡总额）、`gpu-only`（仅申请 `nvidia.com/gpu: 1`）、`gpu-init`（仅在 `initContainers` 中申请 GPU）、`plain-probe`（不申请 GPU） |
| 观察记录 | 创建后观察 60 秒，记录 `kubectl apply` 结果与耗时、`schedulerName`、节点、Pod 状态、HAMi 注解，以及按 UID 过滤的 Warning 事件 |
| 环境恢复 | 每轮结束后删除探针、移除 iptables 阻断规则、将 webhook `failurePolicy` 恢复为 `Ignore`、恢复默认准入策略与 Prometheus 配置，再复检隧道、规则、策略与 GPU 容量 |

## 调度降级实验结果

### 1. Konnectivity 隧道中断

| 实验 | 隧道 | `over-card` | `gpu-only` | `gpu-init` | `plain-probe` |
|---|---|---|---|---|---|
| 基线（`failurePolicy=Ignore`） | 正常 | 已创建；`hami-scheduler`；Pending（`FilteringFailed`） | 已创建；`hami-scheduler`；Running（6 个 HAMi 注解） | 已创建；`hami-scheduler`；Running（6 个 HAMi 注解）* | Running |
| 基线（`failurePolicy=Ignore`） | 断开 | 已创建（0.2s）；`default-scheduler`；Pending（`Insufficient nvidia.com/gpucores, nvidia.com/gpumem`） | 已创建（0.2s）；`default-scheduler`；调度到节点后 `Failed/UnexpectedAdmissionError`（0 个 HAMi 注解） | 同 `gpu-only`（`Failed/UnexpectedAdmissionError`） | Running |
| 方案 A（`failurePolicy=Fail`） | 正常 | 同基线 | 同基线 | 同基线 | Running |
| 方案 A（`failurePolicy=Fail`） | 断开 | **被拒绝**（0.3s）：`failed calling webhook "vgpu.hami.io" ... No agent available` | **被拒绝**（0.3s），原因相同 | **被拒绝**（0.3s），原因相同 | **被拒绝**（0.3s），原因相同 |
| 方案 B（`ValidatingAdmissionPolicy`） | 正常 | 同基线 | 同基线 | 同基线 | Running |
| 方案 B（`ValidatingAdmissionPolicy`） | 断开 | **被拒绝**（0.3s）：`GPU Pod must use hami-scheduler` | **被拒绝**（0.3s），原因相同 | **被拒绝**（0.3s），原因相同 | Running |

*\*附带观察：隧道正常时，`gpu-init` 与 `gpu-only` 同时创建，`gpu-init` 先收到一次 `BindingFailed: node lock contention`，随后调度成功并运行。这是 HAMi 对同一节点绑定加锁的正常行为，与 `nvml-mock` 无关。*

### 2. HAMi Webhook 不可用（隧道正常）

将 `hami-scheduler` 缩容至 0 后，结果与隧道断开完全一致（数据来自 [`results/webhook-down-20261103-115651/`](../results/webhook-down-20261103-115651/)，与 [`results/day4-5-20261103-113034/webhook-down/`](../results/day4-5-20261103-113034/webhook-down/) 的探针表现一致）：

| 准入策略 | `over-card` | `gpu-only` | `gpu-init` | `plain-probe` |
|---|---|---|---|---|
| 去掉 | 已创建；`default-scheduler`；Pending | 已创建；`default-scheduler`；`Failed/UnexpectedAdmissionError` | 同 `gpu-only` | Running |
| 装回 | **被拒绝**：`GPU Pod must use hami-scheduler` | **被拒绝**，原因相同 | **被拒绝**，原因相同 | Running |

### 3. `initContainers` 覆盖与变异验证

策略的 `matchConditions` 同时检查 `containers` 与 `initContainers` 的 `limits` 与 `requests`。实施前先确认了 HAMi webhook 对仅在 `initContainers` 申请 GPU 的 Pod 同样会将 `schedulerName` 改写为 `hami-scheduler`，因此纳入 `initContainers` 不会误拒正常 Pod：

- **TC-09 dry-run 验证**：跳过 webhook 且仅在 init 容器申请 GPU 的 Pod 被拒绝；正常经过 webhook 的 init 容器 GPU Pod 照常允许。
- **变异测试**（[`results/guardrails-mutation-20261103-104921/`](../results/guardrails-mutation-20261103-104921/)）：在 `tenant-a` 临时回退为仅检查 `containers` 的旧表达式后，TC-09 仅这一项失败；恢复新表达式后全部通过。
- **故障实测**（[`results/day4-5-20261103-113034/`](../results/day4-5-20261103-113034/)）：隧道断开与 webhook 缩容至 0 时，`gpu-init` 在方案 B 下均被明确拒绝；移除策略后均回落到 `default-scheduler` 并以 `UnexpectedAdmissionError` 失败，与 `gpu-only` 一致。

### 4. 机制分析

- **调度路径与快速失败**：正常情况下，apiserver 经隧道调用 HAMi webhook 将 `schedulerName` 改为 `hami-scheduler`，再由 HAMi 按单卡核算。隧道断开后，konnectivity-server 上没有可用 agent，webhook 调用立即失败，不会等满 `timeoutSeconds: 10`；`hami-scheduler` 缩容至 0 时同样立即失败。`Ignore` 模式下 Pod 原样放行，`schedulerName` 保持 `default-scheduler`。
- **基线未超分的原因**：这是 HAMi 实现细节和节点上报资源的偶然结果，并非故障保护设计：
  - 节点只上报 `nvidia.com/gpu`，不上报 `nvidia.com/gpumem` 和 `nvidia.com/gpucores`，所以申请后两者的 Pod 过不了默认调度器。
  - 仅申请 `nvidia.com/gpu` 的 Pod 能被调度，但 HAMi device-plugin 在 `Allocate` 时需要查找 HAMi 调度器留下的节点锁，找不到就返回 `no node lock naming a pending pod`，kubelet 将 Pod 置为 `Failed`。
  - 该状态是终态，不会重试；用户无法在创建时得知失败，只能等 Pod 启动失败后才发现。
- **方案 A 的代价**：webhook 规则匹配所有 Pod 的 `CREATE` 和 `UPDATE`，`namespaceSelector` 仅排除带有 `hami.io/webhook=ignore` 标签的命名空间。因此隧道断开期间租户内任何新 Pod 都无法创建，包括系统组件与控制器重建的 Pod（本次实验仅验证 `CREATE`，未测 `UPDATE`）。
- **方案 B 有效的原因**：`ValidatingAdmissionPolicy` 在 apiserver 进程内执行，既不经过隧道，也不依赖 webhook 进程。正常时 mutating webhook 先将 `schedulerName` 改为 `hami-scheduler`，策略检查放行；webhook 因隧道断开或进程挂掉被跳过时，`schedulerName` 仍是 `default-scheduler`，策略精确拒绝 GPU Pod，且对普通 Pod 和正常流量零影响。此外，带有 `hami.io/webhook=ignore` 标签的 GPU Pod 因跳过 webhook 同样会被该策略拒绝（TC-09 亦借此执行 dry-run 测试）。

## 故障告警验证

### 1. 为何放弃 `KonnectivityAgentUnavailable`

原方案考虑通过 `kube_daemonset_status_number_unavailable{daemonset="konnectivity-agent"} > 0` 监测隧道中断，但在 2026-11-02 断网 351 秒内始终未触发（三轮实测 339–351 秒均未触发），`kube_daemonset_status_number_unavailable` 始终为 `0`。原因是阻断网络不会导致 agent Pod 变为不可用：agent 没有 readiness 探针，liveness 探针只检查本地 `/healthz`。因此组件可用性告警无法发现隧道中断。

目前该规则不再默认部署；仅在 `experiments/alert.sh` 需要复现这一现象时，通过 [`manifests/experiments/prom-experiment-rules.yaml`](../manifests/experiments/prom-experiment-rules.yaml) 临时叠加。

### 2. 默认部署的 4 条告警规则与实测结果

所有规则部署在 Prometheus（chart `29.40.3`，`scrape_interval` 和 `evaluation_interval` 均为 15 秒，状态型规则 `for: 1m`）中。为避免监控查询本身受隧道中断影响，实验中的 Prometheus 查询直接在节点内通过 ClusterIP 发出，而不使用同样依赖隧道的 `port-forward`。

| 规则 | 类型 | PromQL 表达式 | 监测目标 | 实测触发情况 |
|---|---|---|---|---|
| `ApiserverToNodePathDown` | 状态 | `up{job="tunnel-probe"} == 0`（`for: 1m`） | apiserver 经隧道到节点的端到端路径不通 | 2026-11-02 阻断（09:00:12Z / 本地 20:00:12）后，09:00:27Z pending，09:01:27Z firing（**86 秒**） |
| `KonnectivityAgentDisconnected` | 状态 | `konnectivity_network_proxy_agent_open_server_connections < 1 or absent(konnectivity_network_proxy_agent_open_server_connections)`（`for: 1m`） | agent 到 konnectivity-server 无连接 | 2026-11-02 阻断后，09:01:12Z pending，09:02:12Z firing（**136 秒**） |
| `HamiWebhookDown` | 状态 | `up{job="hami-scheduler"} == 0 or absent(up{job="hami-scheduler"})`（`for: 1m`） | `hami-scheduler`（webhook 所在进程）指标端口不可达或无抓取目标 | 缩容至 0 后 26 秒 `activeAt`，约 **86 秒** firing |
| `HamiWebhookFailOpen` | 事件 | `increase(apiserver_admission_webhook_fail_open_count{name="vgpu.hami.io"}[5m]) > 0`（辅以 `unless ... offset 5m` 捕获首次出现的计数器，排除 Prometheus 启动前 5 分钟） | apiserver 记录到 HAMi webhook 调用失败并按 `Ignore` 放行，同时覆盖隧道与 webhook 故障；最后一次放行后约 5 分钟解除 | 缩容至 0 后 **26 秒**随第一批探针放行触发 |

关于探测路径与告警行为的关键观测：

- **端到端隧道探测路径**：`tunnel-probe` 通过 apiserver 节点代理（`/api/v1/nodes/<node>/proxy/metrics`）抓取 kubelet，与 webhook 调用走完全相同的链路（`apiserver → konnectivity → 节点`）。Prometheus chart 自带的 `kubernetes-nodes` 任务直连 kubelet，不经过隧道，无法用于探测隧道中断。
- **稳态与恢复校验**：隧道正常时，三项基础信号均为正常值（连接数 `1`、探测 `up` `1`、不可用数 `0`），无告警触发；解除阻断后全部恢复正常，告警解除（时间戳记录于 `alert/alerts-history.json`）。
- **Webhook 故障告警归因**（[`results/webhook-down-20261103-115651/`](../results/webhook-down-20261103-115651/)）：`hami-scheduler` 缩容至 0 后，观察 196 秒内两条隧道告警均保持 `inactive`，证明仅靠隧道告警无法发现 webhook 自身故障。同时，apiserver 指标 `apiserver_admission_webhook_fail_open_count` 从 `24` 增至 `32`，精确对应本轮 8 次 Pod 创建——包括装回准入策略后被拒绝的 4 次，因为 fail-open 发生在 mutating webhook 阶段，而 `ValidatingAdmissionPolicy` 校验在其之后。
- **跨步骤残留修正**：在更早一轮（[`results/day4-5-20261103-113034/webhook-down/`](../results/day4-5-20261103-113034/webhook-down/)）中，`HamiWebhookFailOpen` 的 `activeAt` 比缩容早 149 秒，实际来自前一步隧道实验的残留，旧检查逻辑曾误判通过。此后改为实验开始前等待所有告警解除，并要求 `activeAt` 晚于缩容时间（见 [`troubleshooting.md`](troubleshooting.md) 第 11 条）。

### 3. 隧道告警耗时的三轮对比

| 告警 | 2026-11-02 | 2026-11-03 | 2026-11-09 |
|---|---|---|---|
| `ApiserverToNodePathDown`（阻断后 firing） | 86 秒 | 116 秒 | 105 秒 |
| `KonnectivityAgentDisconnected`（阻断后 firing） | 136 秒 | 134 秒 | 138 秒 |
| `KonnectivityAgentUnavailable`（对照） | 351 秒内未触发 | 349 秒内未触发 | 339 秒内未触发 |

三轮实验均采用 `for: 1m`、抓取与评估间隔 15 秒，实验脚本每 15 秒左右轮询一次，因此 firing 时间存在十几秒的采样误差。

## 局限

- **模拟 GPU 与驱动边界**：本实验的 GPU 由 `nvml-mock` 模拟。`UnexpectedAdmissionError` 来自真实运行的 HAMi device-plugin（commit `2b8f4e29`），其他 HAMi 版本或真实 GPU 驱动下的细微行为未在此逐一验证（真实 NVIDIA T4 环境下的默认准入策略与告警规则检查另见 [`real-gpu-verification.md`](real-gpu-verification.md)）。
- **观察窗口**：每轮故障观察窗口为 60 秒（基线、方案 A、方案 B 与告警均在多轮独立运行中复现了一致结果，见下文留档）。
- **隧道故障形态**：仅模拟了“agent 到 server 的报文被丢弃”这一种断连场景；未测试 server 仍以为 agent 在线但数据面不通（黑洞）的情况，该场景下 webhook 调用可能会等满 `timeoutSeconds: 10` 才超时。
- **Webhook 故障形态**：仅模拟了无可用 webhook 后端（`hami-scheduler` 缩容至 0），未模拟 webhook 响应超时或返回错误。
- **准入覆盖与副作用**：方案 A 仅验证了 `CREATE` 操作，未测 `UPDATE` 的影响。方案 B 已覆盖 `containers` 与 `initContainers` 的 `limits`/`requests`，同时会拒绝带有 `hami.io/webhook=ignore` 标签的 GPU Pod（TC-09 亦利用这一行为执行 dry-run 测试）。
- **告警盲区与参数敏感度**：
  - `HamiWebhookDown` 仅检查 `hami-scheduler` 进程的指标端口，无法发现“进程存活但 webhook 处理逻辑故障”；`HamiWebhookFailOpen` 可覆盖此类情况，但只在有新 Pod 创建并发生放行时才触发。
  - `HamiWebhookFailOpen` 为捕获计数器首次出现并避免重启误报，在 Prometheus 启动后的前 5 分钟内不评估“新出现计数器”分支，该窗口内首次放行会漏报。
  - 告警触发时间依赖 `scrape_interval`、`evaluation_interval` 与 `for: 1m` 配置，修改参数后耗时会相应变化。

## 复现与原始留档

### 复现命令

```bash
./experiments/run.sh          # 环境检查 → 基线 → 方案 A → 方案 B → webhook 故障 → 告警
./experiments/webhook-down.sh # 只跑 webhook 故障
./experiments/restore.sh      # 被强行中断后恢复默认配置
```

Prometheus 与准入策略为集群默认部署。上述实验脚本会在运行期间临时移除准入策略、叠加实验告警规则，并在结束时自动恢复默认配置并校验。

### 原始留档清单

| 运行目录 | 结果说明 |
|---|---|
| [`results/day4-5-20261102-173829/`](../results/day4-5-20261102-173829/) | 在节点 `FORWARD` 链阻断，4 分钟内隧道未断开，门禁拦截未创建故障组 Pod（[`troubleshooting.md`](troubleshooting.md) 第 7 条） |
| [`results/day4-5-20261102-193852/`](../results/day4-5-20261102-193852/) | 改为在 agent 网络命名空间阻断；基线与方案 A 有效且结论与后续轮次一致；方案 B 因门禁脚本 bug 中止（[`troubleshooting.md`](troubleshooting.md) 第 8 条），告警未运行 |
| [`results/day4-5-20261102-194838/`](../results/day4-5-20261102-194838/) | 隧道断开基线、方案 A、方案 B 与告警四个步骤全部完成（`overall=0`），确立隧道断开核心结论与首轮告警耗时 |
| [`results/guardrails-mutation-20261103-104921/`](../results/guardrails-mutation-20261103-104921/) | `initContainers` 变异测试：`tenant-a` 回退旧表达式时仅该项失败，恢复新表达式后全部通过 |
| [`results/20261103-111609/`](../results/20261103-111609/) | 默认防护合入后从零重建验证，TC-00~09 全部通过 |
| [`results/day4-5-20261103-111733/`](../results/day4-5-20261103-111733/) | 与环境重建写在同一行启动，前置检查 `pgrep` 误匹配到自身命令行并判定冲突，未执行（[`troubleshooting.md`](troubleshooting.md) 第 9 条） |
| [`results/day4-5-20261103-111859/`](../results/day4-5-20261103-111859/) | 前三步通过；webhook 故障一开始因上一步隧道告警尚未解除而中止（[`troubleshooting.md`](troubleshooting.md) 第 10 条） |
| [`results/day4-5-20261103-113034/`](../results/day4-5-20261103-113034/) | 加入默认防护与 `gpu-init` 探针后五个步骤全部完成（`overall=0`）；webhook 故障步骤中 `HamiWebhookFailOpen` 残留自上一步，不作归因依据 |
| [`results/webhook-down-20261103-115651/`](../results/webhook-down-20261103-115651/) | 单独重跑 webhook 故障，开始前等待所有告警解除（`rc=0`），确立 webhook 故障与两条新增告警的归因结论 |
| [`results/day4-5-20261109-162805/`](../results/day4-5-20261109-162805/) | 复查前置检查修复：与 `04-verify-env.sh` 写在同一行启动未误报（[`troubleshooting.md`](troubleshooting.md) 第 9 条）；前四步返回 0 且探针结果一致；告警步骤因 GitHub 下载 Prometheus chart 返回 504 未执行 |
| [`results/day4-5-20261109-164827/`](../results/day4-5-20261109-164827/) | 单独重跑告警，同样因 chart 下载 504 中止，环境自动恢复 |
| [`results/day4-5-20261109-165724/`](../results/day4-5-20261109-165724/) | 单独重跑告警，两条检查均通过（见三轮耗时对比）；结束恢复 Prometheus 默认配置时再次遇到 504，随后用 `experiments/restore.sh` 恢复 |
