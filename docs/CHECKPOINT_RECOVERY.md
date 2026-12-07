# Checkpoint & Recovery — P3-08

> 代码：`Sources/PopopxMacNode/Mesh/CheckpointStore.swift`
> 测试：`Tests/PopopxMacNodeTests/CheckpointRecoveryTests.swift`（14/14 绿，2026-12-08）

## 1. 检查点（`MeshCheckpoint`，`currentVersion = 1`）

任务级进度快照：版本、task/request、source/target、agent/device、lease、
tool/engine、capabilityVersion、parameterDigest、approvalRequestID?、
step（1–80 字符）、sequence（单调）、state（`JSONValue` 对象，≤64 KiB）、
createdAt/updatedAt、checksum（HMAC-SHA256）。

- HMAC 密钥：检查点目录下**独立密钥文件**（`keyFileURL()`，0600/0700、
  O_NOFOLLOW、temp+fsync+rename）——与节点签名钥、审批钥用途分离；
- `computedBody` 覆盖全部身份事实 + stateDigest（规范化 JSON 摘要）+
  时间戳；校验失败 = `checkpointInvalid`（篡改可检测）；
- `save` 拒绝改变任务身份事实（「a checkpoint cannot change the task it
  belongs to」）；sequence 必须比上一条大；createdAt 保留；
- 账本纪律同其余加固账本（schema 1、未来 schema `versionUnsupported`/
  只读拒写、损坏隔离、持久化失败时内存回滚）；
- `checkpoint(taskID:)` 区分 `checkpointMissing` 与 `checkpointInvalid`。

**HMAC 证明的是作者与完整性，不是授权。** 恢复必须重新跑完整授权链。

## 2. 恢复请求（`MeshRecoveryRequest`）

taskID、leaseToken（**现场出示，不持久化**）、agentID、deviceFingerprint、
parameterDigest、approvalRequestID?。

## 3. 恢复评估（`MeshRecoveryCoordinator.evaluate`，按序）

1. 模式 ≥ `controlledRemoteExecution` → 否则 `modeInsufficient`；
2. 检查点存在且 HMAC 有效（缺失/无效各自拒绝）；
3. 新鲜度：`now − updatedAt ≤ resumeWindowSeconds`（默认 3600 s）且
   `updatedAt ≤ now + 120 s` → 否则 `checkpointStale`；
4. 请求事实与检查点全等（agent/device/parameterDigest）→ `factMismatch`；
5. 目标节点在当前注册表中仍 `isTrusted` → 否则 `nodeUntrusted`；
6. engineID 可解析；
7. **本机** `leases.authorizeRemote(token:source:target:tool:engine:)`
   重新验证（撤销/过期/作用域）→ `leaseRefused`；
8. capability evaluator 以 `capabilityVersionSeen: checkpoint.capabilityVersion`
   重跑 → 版本不一致 `capabilityChanged`；拒绝 `capabilityRefused`；
9. 审批：若 evaluator 要求审批或检查点引用过审批 ID，则必须存在待决/已决
   记录、绑定事实（agent/device/lease/tool/engine/parameterDigest/
   capabilityVersion）与检查点一致、且 `receipt(forRequest:)` 存在且未过期
   → 否则 `approvalRequired` / `approvalRefused`。

**审批的兑换（redeem）刻意留给执行管线**：恢复协调器只验证「批准仍然
有效且绑定一致」，消费一次性回执是执行动作，不是恢复动作。审批门是
内存态的——进程重启后审批全部失效，恢复因此要求重新提案（测试
「restart destroys approvals」钉死此语义）。

每个决策进审计：`recoveryResumed` / `recoveryRefused`（detail 带拒绝
原因）；审计失败经 `reportedAuditError()` 暴露。

## 4. 为什么不是「读检查点就继续」

检查点可能由旧授权世界写下：租约可能已撤销、capability 版本可能已变、
目标可能被撤销、审批可能过期或绑定到别的事实。恢复因此是**重授权 +
从记录进度继续**，而不是信任文件内容。HMAC 只挡篡改，不挡合法的旧授权。

## 5. 被攻击时（CheckpointRecoveryTests 覆盖）

- 篡改 step（HMAC 失败）→ 新 store 拒绝加载、协调器 `checkpointInvalid`；
- 更高格式版本 → `versionUnsupported`/拒绝；
- 身份事实被替换 → `factMismatch`；
- 模式降级 → `modeInsufficient`；租约撤销 → `leaseRefused`；
- capability v2 授权 → `capabilityChanged`；授权撤销 → `capabilityRefused`；
- 目标撤销 → `nodeUntrusted`；超恢复窗口 → `checkpointStale`；
- 审批未绑定 → `approvalRequired`；待决 → `approvalRefused`；批准且绑定
  一致 → `resumable`；批准但事实不同 → 拒绝；回执过期 → 拒绝；
- 进程重启后审批失效 → 拒绝（不回放旧批准）；
- 未来 schema 账本 → `storeWarning` + 写入 `ledgerReadOnly`；
- 租约令牌不出现在检查点文件字节中；密钥文件权限 0600。
