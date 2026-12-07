# Mesh Operations — P3-10 Node Health / P3-11 Mesh Audit / P3-12 Execution Boundary

> 代码：`Sources/PopopxMacNode/Mesh/MeshHealth.swift`、`Mesh/MeshAuditLog.swift`、
> `Mesh/MeshTargetExecutor.swift`
> 测试：`NodeHealthTests`（2/2）、`MeshAuditTests`（8/8）、`MeshSecurityTests`（15/15），
> 全部 2026-12-08 绿

## 1. Node Health（P3-10）

`MeshHealthCollector.snapshot()` 只读快照：

- `nodeID?`（未装配身份时如实为 nil）、`mode`、`recordedAt`；
- `nodes`：total / trusted / online / revoked。**online 定义** =
  `!isRevoked && (health == .healthy || .degraded)`——只有签名心跳自报健康
  才算在线，unknown/offline 不计可达；
- `ledger`：七状态计数 + `resolvedCount` +
  `oldestIndeterminateAt`（最老未决不确定记录的 createdAt——交付停止
  可确认时操作员最该盯的数字）；
- `warnings`：账本/持久化告警（如 ledgerWarning）。

快照是「本节点作为 mesh 成员是否健康」的诚实镜像，不修饰、不外推。

## 2. Mesh Audit（P3-11）

`MeshAuditLog`：JSONL 哈希链，每行 `MeshAuditEntry`（sequence、at、kind、
subject、detail、previousHash、hash）；hash = sha256(canonical body，
域标签 `mesh-audit.v1`)，第一条 previousHash = `genesis`。

事件种类：dispatchRecorded / dispatchSucceeded / dispatchFailed /
dispatchRejected / dispatchCancelled / dispatchIndeterminate /
dispatchRefused / retryAttempted / dataPolicyRefused / recoveryResumed /
recoveryRefused。调度器在派发生命周期与每个安全拒绝处写，恢复协调器在
每个恢复决策处写。

纪律：

- `append` 在链断（`chainBroken`）或到达上限（`full`，4,096 条）时
  **fail-closed**——冻结追加而不是继续写可疑数据；
- `verify()` → `.valid(count:)` 或 `.broken(sequence:reason:)`（报在确切
  被改的行）；
- 只有显式 `rotate(keeping:)` 才能从断链恢复：保留尾部 N 条并**重新
  锚定**（首条 previousHash 不再是 genesis）——轮换是操作员动作，不是
  自动修复；
- 文件 0600、原子整写、写失败回滚；加载时损坏行进入 `loadWarningText()`；
- 调度器/协调器的审计失败不重写业务结果，但经 `reportedAuditError()` /
  `reportedAuditError()` 暴露。

## 3. Execution Boundary（P3-12）

目标端五道独立门（`MeshTargetExecutor`，详见 `REMOTE_TASK_PROTOCOL.md` §3）：
Mode 3 实时检查 → 本机注册表信任 → 协议验证（源配对钥）→ 远程租约本地
验证 → 完整 P2 管线（capability/审批/工具/幂等/调度/引擎/回执）。
没有布尔授权捷径；每个拒绝都是签名过的结构化应答。**P2-06 插件执行
保持 BLOCKED**：mesh 不提供任何动态加载通道，执行入口只经受控工具。

## 4. 操作员运行手册

**进入远程执行（一次性、显式）**

1. Mode 2：对端机主在本地核对指纹批准配对；本端 `adoptPairing` 后停在
   `paired`；
2. 本端机主 `markTrusted(nodeID:operator:)`——这是唯一把对端变成可执行
   的步骤；
3. 目标节点 `issueRemote(...)` 签发点名租约（source/target/tool/engine/
   capabilityVersion 绑定）；
4. 两端 `setMode(.controlledRemoteExecution, operator:, acknowledgement:)`
   必须逐字输入 `I-ENABLE-REMOTE-EXECUTION`——没有自动升级路径；
5. 派发。每次派发重跑全部门链，模式降级下一个请求即生效。

**撤销（按严重度）**

- 暂停节点：`registry.suspend` → 新派发目标选择排除；
- 撤销节点：`registry.revokeNode`（粘性，无出边；旧钥重配对永久拒绝）→
  目标端 trust 门拒绝其所有请求；
- 撤销租约：`leases.revoke(id:)` → `authorizeRemote` 立即拒绝；
- 撤销 agent capability：grant 撤销 → 目标端 evaluator `capabilityRefused`；
- 轮换本机节点钥：`rotateKey()` → 对端钉旧 keyVersion，升级需重配对。

**故障排查顺序**

1. `MeshHealthCollector.snapshot()`：mode 是否符合预期？online 是否掉？
   `oldestIndeterminateAt` 是否在变老？warnings 是否在报账本问题？
2. `MeshScheduler.reportedLedgerError()` / `reportedAuditError()`；
3. `ledger.indeterminateRecords()` 逐条看 detail；只对带幂等键的记录执行
   `retryIndeterminate`（同载荷、同 capabilityVersion）；
4. `MeshAuditLog.verify()`——链断即冻结，调查后 `rotate(keeping:)` 重新
   锚定并把断链事实写进操作记录。

## 5. 诚实边界（与最终报告一致）

- 真实 SMP 承载**未接线**：验证模型是单进程双节点 + 进程内直连
  （PARTIAL）；签名/摘要/重放/状态机是生产实现。
- 取消**没有线上 cancel 帧**：源端 `cancel` 只做账本层诚实降级
  （dispatched → indeterminate），目标可能仍在运行（PARTIAL）。
- P2-06 插件执行保持 BLOCKED；mesh 无插件加载路径。
- 不宣称分布式 exactly-once；不宣称加密传输=可信执行环境；不宣称已
  root 对端的防护。
