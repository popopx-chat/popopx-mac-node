# HEALTH_OBSERVABILITY — 本地诊断与观测

> 依据 upprompt1207.md P1-07。最后更新：2026-12-07。

## 1. 定位：纯投影，非实时探测

`NodeHealthMonitor`（`Sources/PopopxMacNode/Health/NodeHealth.swift`）把节点**已经持有**的数据折叠成一份诊断报告：

- 输入是 `ConsoleSnapshot`（`facade.snapshot()` 返回的同一份控制台快照）加 `NodeHealthRuntime`（监听地址、回环标志、控制台端口、SSE 观看数、进程运行时长——全部是服务器自己已有的事实）；
- `/api/health` 被客户端轮询，因此**不在健康路径上发起任何网络、进程或传感器探测**；报告是快照的纯函数（唯一例外是磁盘：见 §5）；
- 报告携带 `redaction` 策略字符串与 `schema_version: 1`，导出的任何副本都无法被误读为「实时探测文档」。

## 2. 报告结构

`NodeHealthReport`（JSON，`schema_version` 为 snake_case 键）：

| 段 | 类型 | 内容 |
| --- | --- | --- |
| `console` | `ConsoleHealthSection` | `state`（监听→ok，否则 critical）、回环、端口、观看数、uptime |
| `resources` | `ResourceHealthSection` | CPU%、内存已用/总量/百分比、内核内存压力、磁盘空闲/总量/百分比、判定所用磁盘下限、进程数、吞吐（可空）、采样时刻 |
| `scheduler` | `SchedulerMetrics` | 队列长度、运行中、完成/失败/取消/超时、成功率、失败率、平均执行时间（见 §4） |
| `engines` | `[EngineHealthRow]` | 每个业务引擎：`off`/`idle`/`busy`/`degraded`、运行次数、失败率、最近运行时间与时长、产物数 |
| `dependencies` | `[DependencyHealthRow]` | 8 个外部/本地依赖（见 §3），`ok`/`degraded`/`unavailable`/`off` |
| `overall` | `NodeHealthState` | `ok`/`degraded`/`critical`（见 §3） |
| `redaction` | String | 脱敏策略声明（双语） |

## 3. 判定规则

**总体状态** = `worst(console, resources)`，再对每个 `enabled` 且 `isTrouble`（degraded/unavailable）的依赖降级为至少 `degraded`。任务队列深度**不**改变总体状态——排队是正常工作，不是事故。

**资源**（`ResourceMonitor`）：

| 信号 | 判定 |
| --- | --- |
| 内核内存压力 `critical` | critical（权威信号，高于任何百分比） |
| 磁盘空闲 < `settings.mesh.minFreeDiskGB` 下限 | critical（低于下限时 compute 拒绝接单，是真实可用性问题） |
| 内存压力 `warning` | degraded |
| CPU ≥ 85% | degraded（繁忙≠事故） |
| 内存已用 ≥ 90% | degraded |
| 磁盘空闲 < 1.5 × 下限 | degraded |

**依赖**（每行是「本地已记录状态」的投影，不是 liveness 探测；`ok` 的含义是「本地没有证据表明有问题」）：

| 依赖 | 关键映射 |
| --- | --- |
| `ollama` | 轻量模式→off；`modelReady` 权威，pull 卡状态只解释原因（pulling/verifying→degraded，failed/refused→unavailable） |
| `smp-relay` | 守护进程 running 且控制通道连接→ok；未连接→degraded；二进制缺失→unavailable；未运行→off |
| `privacy-bridges` | 开关全关→off；工作区桥接开启时按可达目录/授权目录比较 |
| `gods-eye` | 开启但不可用→unavailable；运行中但健康码≠200→degraded |
| `updates` | 开启但配置不完整或从未检查→degraded |
| `cctvql` / `delistd` | 开启但未注册/二进制不可用→unavailable |
| `external-im` | 有启用平台即 on（审批队列只报告不判定） |

## 4. 调度指标定义

`SchedulerMetrics` 一种形状、两个来源：

- `source: "compute"`——今天的生产路径，聚合自 `ComputeManager` 保留的记录环（≤64 条），`ComputeSnapshot` 新增 `completedJobs`/`failedJobs`/`cancelledJobs`/`averageDurationSeconds` 四个终态聚合，不依赖被截断到 24 张的 job 卡；
- `source: "engine-scheduler"`——`EngineScheduler` actor 的 snapshot+records，**库级已实现并测试，生产接线随 P1-03**。

费率只对终态（完成+失败+取消+超时）计算：`successRate = completed / terminal`；`failureRate = (failed + timedOut) / terminal`；**取消既不算成功也不算失败**；终态为零时两者为 `nil`（「没有速率」而不是「速率是 0」）。平均执行时间只统计同时带 `startedAt` 与 `finishedAt` 的记录。

引擎行：`runs` 含失败（`TenBusinessEngines` 语义），成功率 = `(runs − failures) / runs`；`enabled` 且失败率 ≥ 0.5 → `degraded`；关闭的引擎保留历史但状态为 `off`。`off` 是选择，不是事故。

## 5. 磁盘样本新鲜度

`HardwareProfiler.profile()` 对进程生命周期做记忆化，`hardware.freeDisk` 是**启动日快照**。为避免健康轮询用陈旧磁盘值判断，`ResourceMonitor.DiskSample.live(path:)` 在调用时读取 `attributesOfFileSystem`（`systemFreeSize`/`systemSize`），`/api/health` 路由每请求注入一次；`NodeHealthMonitor.assess(snapshot:runtime:disk:at:)` 的 `disk:` 参数优先于 profile 值，缺省回落（诚实但仅与进程同龄）。测试 `testLiveDiskSampleOverridesTheLaunchDayProfile` 锁定：profile 显示 512 GB 空闲时，实时样本 5 GB 使 resources 判为 critical。

## 6. 脱敏保证与测试证据

**结构性**：报告只含数值、枚举与 URL **主机名**——不写 Token、密钥、URL 路径、查询串、文件系统路径或组件错误原文。`DependencyHealthMonitor.host(of:)` 只取 authority 主机名；「裸域名」仅当无斜杠/空格/`@` 且含点时才接受。

**行为性**（字节级）：`testDependencyDetailsNeverCarrySecretsPathsOrQueries` 向快照注入 webhook 密钥、webhook 路径 token、endpoint 查询串密钥、Frigate 密码与 `/Users/owner/private` 路径，断言序列化字节不含任何一项、而主机名（frigate.local 等）保留。`test_healthCarriesARedactedDiagnosticsReport`（`WebConsoleBindTests`）断言 `/api/health` 匿名 401、带 bearer 200 且 body 含 `diagnostics`/`schema_version:1` 而不含 bearer 本身。

测试记录（2026-12-07）：`NodeHealthTests` 13/13；全量套件 `Executed 636 tests, with 0 failures`。

## 7. 诚实边界

- 报告是**本地投影**：依赖状态来自最近一次本地记录，不代表此刻的连通性；
- `engine-scheduler` 来源自 2026-12-08 起有生产接线（P1-03）：`/api/health` 的 `scheduler_queues` 逐请求给出 `compute-scheduler` 与 `command-gateway` 两行的真实快照；
- 计算聚合受记录环（≤64 条）约束——费率是近期窗口，不是全历史；
- 无 Prometheus/OTLP 导出，无独立本地诊断 CLI；诊断经控制台 bearer 在回环上提供；
- 内存/CPU 来自 `loadSample()`（实时），磁盘由路由注入实时样本，其余字段与快照同龄。

## 8. 生产调度队列（scheduler_queues，2026-12-08）

`diagnostics` 增加 additive 字段 `scheduler_queues`：由 `NodeConsoleFacade.schedulerDiagnostics()`（默认空实现，组合根覆写）逐请求提供。App 给出两行——`compute-scheduler`（ComputeManager 的任务队列）与 `command-gateway`（命令路由的并发 1 队列）。每行由 `SchedulerMetrics.scheduler(snapshot:records:)` 从真实快照 + 最近 100 条记录构建（计数、队列深度、成功率/失败率、平均时长、timedOut 计数）；只在读取时合成，`scheduler`（compute 聚合）的既有位置不变，`overall` 不因队列指标变化（排队是正常工作量，不是事故）。`NodeHealthTests.testSchedulerQueuesJoinTheReportAdditively` 锁定：默认空、注入原样出现、编码键 `scheduler_queues`、overall 不变。
