# P4-09 Observability — 交付记录

日期：2026-12-08
状态：**DONE（本地三绿，库层 + 接线）**；面板浏览器交互 **PARTIAL**（§7）
CI **NOT VERIFIED**（R-12）；未提交（任务书 §21）。

本阶段补的是「看得见」：五个真实累计计数、一组有界 gauge 采样、一块
step-3 指标面板、一条 `metrics.json` 账本，以及此前缺失的 agent 调度器
诊断行（F14）。指标是诊断品——账本写失败只会产生 warning，绝不让任务失败。

## 1. 交付切片

| 切片 | 内容 |
| --- | --- |
| P4-09a 指标模型/中心 `NodeMetricsCenter` | `NodeMetricsLimits`（64 采样 / 报告 20）、`NodeMetricsCounter` 五计数、`NodeMetricsSample`（at/approvalPending/schedulerQueueDepth）。`final class @unchecked Sendable` + `NSLock`：三个生产缝保持同步调用。`metrics.json` schema 1 复用 `AgentJSONLedger`（损坏隔离、未来 schema 只读、reset 在只读时拒绝）。持久化失败只记 `persistenceWarning`。 |
| P4-09b 三条生产缝 | ① `AgentTaskStore`：create→`taskCreated`；transition→failed/timedOut→`taskFailed`、cancelled→`taskCancelled`（可选 tap，不装则行为完全一致）。② `WorkflowCoordinator.execute()`：身份校验通过、进入 `.running` 后 `workflowExecution`。③ `TenBusinessEngines.recordExecution`：回执入账后 `engineInvocation`（`attachMetricsTap`）。 |
| P4-09c Gauge 采样 | App 的 workflow ticker 每 60 秒读一次 `agentApprovals.pending().count` 与 gateway 调度器 `snapshot().queueDepth`，写一条采样；负值在中心内夹到 0；64 条环形保留最新。 |
| P4-09d 控制面动词 | `status`（计数 + 按 limit 夹取的采样 + 节点侧生成的纯文本报告 `text`）与 `reset`（清零计数与采样并落盘，只读时拒绝）。未知动词拒绝。 |
| P4-09e F14 调度器可见性 | agent 流水线的 `EngineScheduler` 此前无历史、无诊断行：init 传入 `historyURL`（`ledger/agent-scheduler.json`），`schedulerDiagnostics()` 增加 source=`agent-pipeline` 一行（snapshot + 最近 100 条记录）。 |
| P4-09f 一条路由 | `POST /api/metrics/control`（status/reset）。 |
| P4-09g 控制台面板（step-3） | 七个 stat 卡（创建/失败/取消/工作流/引擎/待审批/队列）、最近 10 条采样列表、刷新、复制（节点生成的 `text`，绝不页面拼装）、重置（5 秒两步确认）；加载骨架、空采样、只读警示、错误四态。 |
| P4-09h i18n | 19 个 `mt*` 键进 base 目录 + pt-BR / ko / ar 三份 TSV。 |
| P4-09i 测试 | 10 项 `NodeMetricsCenterTests`（见 §5），其中 1 项走 `AgentTaskStore` 真实缝。 |

## 2. 语义承诺

- **计数只增不减**（除显式 reset）。没有「当前运行中」这类会回落的数——
  这类状态已有 Task Center 自己的读数，不重复记账。
- **报告文本由节点生成。** 页面复制的是 `report.text`，不会在浏览器里
  拼出一个与磁盘不一致的数字。
- **诊断不反噬主业。** tap 可选；持久化失败不影响任务/工作流/引擎的
  任何状态转换。
- **重置是显式的。** 两步确认 + 服务端只读裁决；重置后重新读盘计数为 0。

## 3. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Metrics/NodeMetricsCenter.swift`（新） | 上述中心与模型。 |
| `Sources/PopopxMacNode/Agent/AgentTask.swift` | `metrics` tap + 三处记录（create/transition 终态）。 |
| `Sources/PopopxMacNode/Agent/Idempotency.swift` | （同阶段 F04，见备份文档） |
| `Sources/PopopxMacNode/Workflow/WorkflowCoordinator.swift` | init 增 `metrics`；execute 起点计数。 |
| `Sources/PopopxMacNode/Engines/TenBusinessEngines.swift` | `attachMetricsTap` + 回执计数。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 构建中心、传给两处；engine tap；ticker 每 60 秒采样；`metricsControl` facade 委托；`schedulerDiagnostics` 第三行；scheduler `historyURL`。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `AppPaths.metricsFile`；`ConsoleRoute.metricsControl`；facade 要求 + 缺省 `unavailable`。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | 路由分派；`ROUTE.metricsControl`；step-3 面板 HTML + `renderMetrics/fetchMetrics/metricsCopy/metricsReset` 四个 `PPX.metrics*` 入口；base 目录 +19 行。 |
| `Sources/PopopxMacNode/WebConsole/ConsoleTranslations.swift` | pt-BR/ko/ar 各 +19 行。 |
| `Tests/PopopxMacNodeTests/NodeMetricsCenterTests.swift`（新，10） | 计数跨重启、采样环形与最新保留、负值夹零、status 文本含每项计数、reset 落盘、未知动词、未来 schema 只读且内存计数不动、损坏隔离、AgentTaskStore 真实缝（create→total、failed→failed、cancelled→cancelled）、tap 可选。 |

## 4. 边界

- **纯本地。** 没有导出端点、没有外发；复制通过系统剪贴板。
- **不采集内容。** 账本里只有数字与时间戳，没有任务 ID、消息或路径。
- **采样分辨率 60 秒。** 面板展示的是趋势与最后值，不是实时仪表。

## 5. 测试与门

- 三绿：`swift build` / `swift build --build-tests` / `swift test`。
- `NodeMetricsCenterTests` 10/0（含真实 `AgentTaskStore` 缝）。
- `PhaseHConsoleRoutesTests` 11/0（P4-07/08/09 共用）：指标侧覆盖匿名
  401、GET 405、未知动词在 facade 之前拒绝、`" Status "` 归一后转发。
- 路由计数钉 59；`node --check`、i18n 三语键集一致同批通过。

## 6. 如何验证

```bash
swift test --filter NodeMetricsCenterTests
```

## 7. 已知边界 / 待办

- **PARTIAL — 面板浏览器交互未执行。** 没有经真实浏览器点击刷新/复制/
  重置；结构门与服务测试已绿。验证方法：启动节点 → step-3 → 观察计数
  随任务/工作流增加、复制文本与磁盘一致、重置后计数归零。
- **F14 行需要一次真实调度才可见。** 诊断接口现在总会返回
  `agent-pipeline` 行；其历史内容在首个任务调度完成后才有记录。
- **F04/F05 已并入本阶段测试口径**（6 项 `RecoveryOnBootTests`），
  详见 `P4_BACKUP_RECOVERY.md` §5。
