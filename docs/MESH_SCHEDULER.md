# Mesh Scheduler — P3-05

> 代码：`Sources/PopopxMacNode/Mesh/MeshScheduler.swift`
> 测试：`Tests/PopopxMacNodeTests/MeshSchedulerTests.swift`（11/11 绿，2026-12-08）

## 1. 目的

源节点上的派发决策器：模式门 → 数据策略 → 选择/点名目标 → 写前账本 →
签名请求 → 传输（带超时）→ 源端验证目标签名应答 → 账本级终态。
它不执行引擎——执行在目标节点（`MeshTargetExecutor`）。

## 2. 派发管线（`dispatch` → `dispatchInner`）

1. **模式门**：Mode < 3 直接 `modeDenied`（默认 Mode 1，无自动升级）。
2. **P3-09 数据策略**：`RemoteDataPolicy.inspect(tier:targetNodeID:payload:)`，
   违规 → `dataPolicyRefused`（在 registry/账本/传输看到任何东西之前）。
3. **目标解析** `resolveTarget`：
   - 显式点名：记录存在 → `isTrusted` → 非 offline → advertise 该 engine →
     advertise 该 tool，逐项失败为 `targetRefused(reason)`；
   - 否则 `selectNode`：trusted 且在线且 advertise engine+tool，取
     「active+queued 负载」最小，平局按 nodeID 字典序（确定性）；
     无候选 → `noEligibleNode`。
4. 本机身份可用性检查（撤销身份 → `identityUnavailable`）。
5. 载荷编码 + deadline 检查（已过期 → `invalidPlan`）。
6. 铸造 requestID（`rtask-<uuid>`）与 executionID；构建并签名
   `RemoteTaskRequest`（source 签名覆盖全部绑定字段与摘要）。
7. **写前账本** `ledger.begin`（queued）；拒绝 → `invalidPlan`。
8. 审计 `dispatchRecorded`（tool → target, tier）。
9. `attempt`：`markDispatched` → `sendAndRecord`；结果按 outcome 审计
   （succeeded/failed/rejected/cancelled/indeterminate 五类事件）。
10. 传输异常/超时/应答验证失败 → `indeterminate`（**不重发**）。
    应答签名错误、绑定字段不符、摘要不符 → 同样 indeterminate（目标可能
    仍在执行，事实未知）。
11. 目标应答 `accepted`/`indeterminate` → 源端也记 indeterminate。
12. `ledger.complete` 写失败不改变返回给调用方的真实结果，但经
    `reportedLedgerError()` 暴露；停滞的非终态记录在重启后降为
    indeterminate（见 `DISTRIBUTED_IDEMPOTENCY.md`）。

## 3. 超时

`withThrowingTaskGroup` 竞速：`transport.send(request)` vs
`sleep(timeoutSeconds + responseGraceSeconds)`。`responseGraceSeconds` 默认
30 s，是给目标合法运行时间之上留的回报余量；超时即 `.indeterminate`
（「目标可能仍在运行」）。源端取消 transport 协程不代表目标停止。

## 4. 重派（`retryIndeterminate`）

前置（全部类型化拒绝）：模式 ≥ 3；记录存在且为 `indeterminate`；
原派发**必须有幂等键**（否则 `blindRetryRefused`）；capabilityVersion
不变；新载荷 sha256 == 原 inputDigest；载荷再过一遍 P3-09 扫描；engineID
可解析；目标仍 trusted；本机身份可用。通过后 `ledger.beginRetryAttempt`
（attempts+1，同 requestID）→ 审计 `retryAttempted` → 重新签名发送。
**不安全副作用的盲目重试在此被结构性拒绝**。

## 5. 取消（`cancel`）

`ledger.cancel(requestID:)` 只在可证处声明：queued/dispatched/indeterminate
可取消；succeeded/failed/rejected 等终态拒绝；indeterminate 的取消仍是
`cancelled` 状态与「目标可能仍在运行」的 detail 并存——绝不宣称已停止。
当前版本**没有线上 cancel 帧**到目标（见最终报告 PARTIAL）。

## 6. 审计接线

每个安全性决策落 `MeshAuditLog`：`dispatchRecorded`、五类 outcome、
`retryAttempted`、`dispatchCancelled`、`dataPolicyRefused`、
`dispatchRefused`。审计追加失败不重写派发结果，但经
`reportedAuditError()` 暴露——不静默。

## 7. 被攻击时（MeshSchedulerTests 覆盖）

- Mode 1 拒绝派发且账本零记录；
- 无候选节点拒绝且没有任何字节离开本机；
- 显式未信任目标拒绝；
- 传输失败 → indeterminate，且键化重试可完成；
- 无键盲重试拒绝；换载荷/换 capabilityVersion 重试拒绝；
- 目标用错钥签名 → indeterminate（伪造不能成为「成功」）；
- 传输挂起 → 超时 indeterminate；
- indeterminate 的取消保持诚实 detail；迟到成功不能改写终态；
- 选择只挑最少负载且 advertise 工具的 trusted 节点。
