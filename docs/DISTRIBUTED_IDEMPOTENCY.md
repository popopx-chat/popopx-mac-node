# Distributed Idempotency — P3-07

> 代码：`Sources/PopopxMacNode/Mesh/MeshTaskLedger.swift`（源端）、
> `Agent/DeduplicationStore.swift`（目标端，P2-07）
> 测试：`Tests/PopopxMacNodeTests/DistributedIdempotencyTests.swift`（6/6 绿，2026-12-08）

## 1. 词汇与立场

- `atMostOnce`：无幂等键的不安全副作用，**绝不重试**；
- `atLeastOnce`：安全操作可在可重试失败后以同键重试；
- `effectivelyOnce`：幂等键 + 源端账本 + 目标端去重存储，重派返回同一
  成果，不产生第二个副作用。

本系统**不宣称分布式 exactly-once**：目标执行与回执写入之间存在崩溃
窗口，该窗口如实进入 `indeterminate`。任何文档/接口不得声称
「绝对 exactly-once」。

## 2. 源端派发账本（`MeshTaskLedger`）

七状态 `MeshDispatchState`：

```
queued ──markDispatched──▶ dispatched ──complete──▶ succeeded | failed | rejected | cancelled
queued | dispatched ──markIndeterminate──▶ indeterminate ──beginRetryAttempt──▶ dispatched …
queued ──cancel──▶ cancelled
dispatched ──cancel──▶ indeterminate（目标可能仍在跑，不宣称已停止）
indeterminate ──cancel──▶ 不变（诚实保持）
```

规则：

- **写前** `begin` 在 transport 之前落盘（queued），崩溃也有账可查；
- `duplicateRequest`：同 requestID 二次 begin 拒绝；
- 终态无出边；`complete` 只接受终态值且只允许从 dispatched 迁移；
- **重启语义**：加载时任何非终态记录（queued/dispatched）一律降为
  `indeterminate`，detail 注明重启前状态——源端不假装知道目标做了什么，
  也不自动重放；
- 持久化走 `AgentJSONLedger`（schema 1、原子写、0600/0700、损坏隔离、
  未来 schema 只读拒写，`ledgerReadOnly`）；
- 记录只持久化载荷**摘要**（inputDigest），不持久化载荷本身与租约令牌。

## 3. 重派的资格由调度器判定（`retryIndeterminate`）

- 必须 `indeterminate`；原派发必须有幂等键（否则 `blindRetryRefused`）；
- capabilityVersion 不变、载荷 sha256 与原 inputDigest 相等
  （`retryMismatch`）；
- 目标仍 trusted；模式仍 ≥3；载荷再过数据策略扫描；
- 通过后同 requestID `beginRetryAttempt`（attempts+1），目标端凭
  idempotencyKey 去重。

## 4. 目标端去重（P2-07 复用）

`DeduplicationStore.begin` 返回 unkeyed / fresh / duplicateInFlight /
duplicateCompleted / duplicateFailedRefused；载荷冲突（同键不同摘要）
`conflictingPayload` 拒绝。完成态重放返回原回执（`deduplicated: true`，
不重发结果字节，只回 digest）——源端验证器接受这种形态（回执 + 非空
resultDigest），且仍要求目标签名。

## 5. 崩溃/分区矩阵

| 场景 | 源端记录 | 语义 |
| --- | --- | --- |
| 写前崩溃 | 无记录 / queued | 从未发出或不确定，重启降 indeterminate |
| 发送后目标完成、回执前崩溃 | dispatched→重启 indeterminate | 目标端已有完成回执；键化重派得到 deduplicated 应答 |
| 传输失败/超时 | indeterminate | 目标可能仍在跑；只可键化重派 |
| 应答验证失败（伪签/错绑） | indeterminate | 伪造答案不能成为「成功」 |
| 重启 | 全部非终态 → indeterminate | 不自动重放 |

## 6. 被攻击时（DistributedIdempotencyTests 覆盖）

- 写前语义：begin 先于发送；同 requestID 并发重复 begin 拒绝；
- 非法迁移拒绝（终态无出边、complete 非终态值拒绝）；
- 取消只在可证处声明（queued→cancelled；dispatched→indeterminate）；
- 重试=同一记录的新尝试（attempts 递增，requestID 不变）；
- 重启把所有非终态记录降为 indeterminate；
- 账本未来 schema → 只读拒写；损坏隔离字节保留（账本纪律测试族）。
- 端到端（MeshSchedulerTests/MeshSecurityTests）：无键盲重试拒绝、
  换载荷/换 capabilityVersion 重试拒绝、目标去重应答仍须签名。
