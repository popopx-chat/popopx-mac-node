# P4-11 Performance Budgets — 交付记录

日期：2026-12-08
状态：**DONE（本地绿）**；CI **NOT VERIFIED**（R-12）；未提交（任务书 §21）。

预算测试是**病理守卫**，不是基准测试：每个计时上限是实测本地成本的
~10–100 倍，通过只说明「没有意外的 O(n²) 或无界环」，不说明「这台机器快」。
每个可增长面同时被断言有**有限上限**——「不设上限」不是换取速度的合法手段。

## 1. 上限清单（`PerformanceBudgetTests.testEveryGrowingSurfaceHasAFiniteCap`）

| 面 | 常量 | 上限 |
| --- | --- | --- |
| HTTP 请求体 | `LocalWebConsoleServer.maxBodyBytes` | 8 MiB |
| 工具目录 | `ToolRegistry.toolLimit` | 256 |
| 工具审计流水 | `ToolRegistry.auditLimit` | 256 |
| 任务记录 | `AgentTaskStore.taskLimit` | 256 |
| 任务进度环 | `AgentTaskStore.progressLimit` | 64 |
| 通知记录环 | `NodeNotificationLimits.maximumRecords` | 200 |
| 通知保留 | `minimumRetentionDays` … `maximumRetentionDays` | 1–30 天 |
| 指标采样环 | `NodeMetricsLimits.maximumSamples` | 64 |
| 备份快照数 | `NodeBackupLimits.maximumSnapshots` | 20 |
| 单备份项 | `NodeBackupLimits.maximumItemBytes` | 32 MiB |
| 单快照总量 | `NodeBackupLimits.maximumTotalBytes` | 128 MiB |
| 执行回执文档 | `EngineExecutionDocument.maximumRecords` | 512 |

## 2. 计时预算与实测（2026-12-08，本机，`swift test --filter PerformanceBudgetTests`）

| 测试 | 负载 | 预算 | 实测 |
| --- | --- | --- | --- |
| `testToolSchemaValidationBudget` | 20 000 次 schema 校验 | < 2.0 s | 0.034 s |
| `testRegistrationDryRunBudget` | 5 000 次注册干跑 | < 2.0 s | 0.035 s |
| `testMetricsSeamBudget` | 500 计数 + 64 采样（含一次落盘） | < 10.0 s | 0.148 s |
| `testNotificationPublishBudget` | 120 次发布（每次两次持久化） | < 15.0 s | 0.102 s |
| `testTaskStoreTransitionBudget` | 50 创建 + 100 迁移（created→queued→running） | < 10.0 s | 0.090 s |
| `testBackupCreateBudget` | 8 项 × 128 KiB 快照 | < 5.0 s | 0.016 s |
| `testEveryGrowingSurfaceHasAFiniteCap` | 纯常量断言 | — | 0.001 s |

套件合计 7/7 绿，0.43 s。预算取实测的 ~50–300 倍：计时抖动、CI 慢机
与 GC 尖峰都不该让守卫变红；而真正的 O(n²)（如 20k 校验走了逐次全表
扫描）会以数量级超标。

行为断言与计时并存，防止「用不设限换速度」：指标环夹到 64、通知环在
120 条负载下**不**修剪（200 上限未触发）、任务存储 50 条全在、备份快照
`itemCount == 8`。

## 3. 覆盖范围与不覆盖范围

覆盖：schema 校验热路径、注册干跑、四个持久化 seam（指标/通知/任务/备份）
的 CPU 与落盘成本、以及全部可增长面常量。

**不覆盖**（如实记录，避免把守卫当基准读）：

- 真实引擎推理延迟（ollama/影子引擎不在测试内运行）。
- Mesh 网络路径（R-40 保持 BLOCKED，无可测的真实网络执行）。
- 跨进程/跨机吞吐（当前测试均为进程内）。
- 长时间浸泡（soak）与内存占用峰值；上限只界复杂度，不界常驻内存。
- 控制台前端渲染性能（无浏览器性能门）。

## 4. 如何验证

```bash
swift test --filter PerformanceBudgetTests
```

## 5. 已知边界

- 上限是**常量契约**：改常量必须同时改本表与测试，否则
  `testEveryGrowingSurfaceHasAFiniteCap` 变红——这是有意的。
- 预算值偏保守；一台上代 Intel Mac 仍应全绿，但未经该硬件实测
  （本机为 Apple Silicon）。
