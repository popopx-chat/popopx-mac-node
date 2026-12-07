# Remote Task Protocol — P3-06

> 代码：`Sources/PopopxMacNode/Mesh/RemoteTaskProtocol.swift`、
> `Sources/PopopxMacNode/Mesh/MeshTargetExecutor.swift`
> 测试：`Tests/PopopxMacNodeTests/RemoteTaskProtocolTests.swift`（18/18 绿，2026-12-08）、
> `Tests/PopopxMacNodeTests/MeshSecurityTests.swift`（15/15 绿，双节点全链）

## 1. 报文（`version = 1`）

`RemoteTaskRequest`：protocolVersion、requestID（`rtask-<uuid>`）、taskID、
executionID、sourceNodeID、targetNodeID、agentID、deviceFingerprint、
leaseID、leaseToken、capabilityVersion、toolID、engineID、
inputSchemaVersion、payload（**不透明 JSON 文本**，≤1 MiB）、inputDigest
（sha256(payload)）、resourceBudget、deadlineAt、issuedAt、
idempotencyKey?、signature。

`RemoteTaskResponse`：protocolVersion、requestID/taskID/executionID/
targetNodeID 四元绑定、status（accepted/succeeded/failed/rejected/
cancelled/indeterminate）、inputDigest 回显、resultPayload?、resultDigest?、
receipt?、errorCode?、errorDetail?、issuedAt、signature。

协议边界：payload ≤1,048,576 B、输出 ≤4,194,304 B、单任务超时 ≤3,600 s、
重放窗口 ±120 s（`replayWindowSeconds`）。
**不反序列化任何 Swift 对象**：载荷只经 `JSONValue` 解析为数据
（`payloadObject`），执行由受控工具/引擎完成。

## 2. 目标端验证（`RemoteTaskValidator.validate(request:...)`）

签名公钥来自**目标自己的配对记录**（`NodeRegistry.record`），绝不来自请求：

1. 协议版本（`unsupportedVersion`）；
2. targetNodeID == 本机（`targetMismatch`）；
3. 身份字段非空、requestID ≤80（`malformedField`）；
4. `|now − issuedAt| ≤ 120 s`（`outsideReplayWindow`）；
5. `now < deadlineAt`（`deadlineExpired`）；
6. 资源预算在协议边界内、payload ≤1 MiB（`resourceBudgetInvalid`）；
7. `sha256(payload) == inputDigest`（`digestMismatch`）；
8. `signature.keyVersion == 配对记录 keyVersion`（`keyVersionMismatch`）；
9. Ed25519 验证（`badSignature`）。

## 3. 目标端门链（`MeshTargetExecutor.execute`，五道独立门）

1. **Mode 3 实时检查**（降级在下一个请求即生效）→ `.modeDenied`；
2. **本机注册表信任**：源节点记录存在且 `isTrusted` → `.nodeNotTrusted`；
3. 协议验证（§2）→ `.protocolRejected`；
4. 远程租约本地验证 `authorizeRemote` → `.leaseRefused`；
5. 载荷解析（非 JSON 对象 → `.payloadRejected`）+ **完整 P2 管线**：
   另一遍 lease → capability evaluator → 工具 prepare → 审批策略 →
   幂等 → 任务 store → 调度 → 引擎 → 回执。
   管线拒绝按「授权形态 vs 执行形态」映射：capability/approval/tool/
   lease → `.rejected`；引擎失败/超时 → `.failed`；取消 → `.cancelled`。

**每个拒绝都是目标签名过的结构化应答**（仅当身份已不可签时才抛
`responseUnsigned`，由调度器按 indeterminate 处理）——拒绝也可归因。
文件里不存在 `authorized = true` 之类布尔捷径。

## 4. 源端验证（`validate(response:against:...)`）

版本、四元绑定全等、inputDigest 回显相等；succeeded 必须带回执，且
非去重复制时 `resultDigest == sha256(resultPayload)`（去重复制只要求
digest 非空）；failed/rejected 必须带 errorCode；应答签名版本与目标配对
记录相等并验证签名。任何一项失败 → 源端 indeterminate（不是成功）。

## 5. 传输

`MeshTransport` 协议 + `DirectMeshTransport`（进程内直连闭包）。
双节点验证模型：两个完整独立的节点栈（各自身份、注册表、租约、
capability、审批、工具、去重、账本、检查点、审计）经真实签名的
`RemoteTaskRequest/Response` 互通——签名、摘要、重放防护、时钟与
状态机全部是生产实现；只有「线缆」是进程内。

真实 SMP 承载接线**不在本仓库**（PARTIAL，见最终报告）：跨机器时
需要一个把 `RemoteTaskRequest` 作为受控命令载荷搬运的适配器，且它
不得绕过上述任何一跳校验。

## 6. 被攻击时（RemoteTaskProtocolTests + MeshSecurityTests 覆盖）

- 协议版本、目标不符、字段畸形、预算越界、载荷超限；
- 重放窗口外拒绝；deadline 过期拒绝；
- 载荷/摘要被改（digestMismatch）；签名无效；keyVersion 不匹配；
- 应答错绑 requestID/taskID/executionID、结果摘要不符、无回执成功、
  无 errorCode 失败 → 全部拒绝；
- 双节点端到端：伪造签名在租约/引擎之前被拒、过时请求窗口拒绝、
  过期 deadline 拒绝、本地控制台租约令牌跨网拒绝、已撤销远程租约
  立即拒绝、未信任源拒绝、Mode 1 全拒且引擎零触达、Mode 降级即时生效、
  敏感工具在目标审批门停住、未知工具被目标本地注册表拒绝、引擎失败
  以签名 `.failed` 返回、幂等重放去重且仍签名、目标身份被撤销后拒绝
  无法签名（`responseUnsigned`）。
