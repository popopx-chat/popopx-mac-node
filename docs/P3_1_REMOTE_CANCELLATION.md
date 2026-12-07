# P3.1 — Remote Cancellation（R-41）

日期：2026-12-08
状态：**签名取消协议 PASS（进程内 + 单元）**；真实网络取消 BLOCKED（无传输，R-40）；
未确认即「未确认」，任何层级都不把账本状态改写当作「目标已停止」。

---

## 1. 线协议（`Sources/PopopxMacNode/Mesh/MeshCancelProtocol.swift`，版本 1）

| 报文 | 关键字段 | 签名 |
|---|---|---|
| `MeshCancelRequest` | cancelID（`cancel-…`）、requestID、taskID、executionID?、sourceNodeID、targetNodeID、reason、issuedAt、deadlineAt | 源端身份签名 |
| `MeshCancelAcknowledgement` | cancelID、requestID、taskID、sourceNodeID、targetNodeID、receivedAt | 目标端签名 |
| `MeshTaskStopped` | 上述绑定 + executionID、stoppedAt、detail | 目标端签名 |
| `MeshCancellationRejected` | 绑定 + reason（如 `ownershipMismatch`）、issuedAt | 目标端签名 |
| `MeshCancellationUnknown` | 绑定 + detail（无法判定） | 目标端签名 |

- 重放窗口 120 秒；`deadlineAt` 独立生效。
- 每个回包（ack 与三种结果之一）**各自签名**，签名体覆盖全部绑定字段。
- 源端只接受**配对密钥**（registry 中 trusted 的 key + keyVersion）签出的回答；
  任何字段与请求不一致 → `answerMismatch`，签名坏 → `badSignature`。

## 2. 目标端校验顺序（先本地、后信任）

`MeshCancelValidator.validate(request:…)` 依次拒绝：

1. `unsupportedVersion` → 2. `targetMismatch` → 3. `malformedField` →
4. `outsideReplayWindow` → 5. `deadlineExpired` → 6. `keyVersionMismatch` →
7. `badSignature`。

通过后进入 `MeshTargetExecutor.handleCancel`：按 requestID/executionID 查
in-flight 记录，ownership 不匹配 → `rejected`；命中则调用
`AgentExecutionPipeline.requestRemoteCancellation`：

- 任务在飞（引擎已启动）→ `leaseRevoked(taskID:)`，引擎收到协作式取消；
- 任务尚未启动 → `cancelledBeforeStart` 标记，启动前退出；
- 返回 `MeshTaskStopped`（真实执行 ID 与停止时间）才算「已停止」。

## 3. 源端语义（`MeshRuntime.cancel` → `MeshScheduler.requestRemoteCancel`）

| 目标回答/情形 | 源端结论 | 账本 |
|---|---|---|
| 本地取消（同进程已完成前发现） | `cancelledLocally` | 记 cancelled |
| 签名的 `TaskStopped` | `cancelled` | 记 cancelled |
| 签名的 `CancellationRejected` | `rejected` | 不动终态，理由入审计 |
| 签名的 `CancellationUnknown` | `unknown` | 不动终态 |
| 传输失败/超时/无回答 | `unconfirmed` | **不改写**为 cancelled |
| requestID 不存在 | `MeshSchedulerError.cancelRefused` | 无变化 |
| 请求已终态 | `alreadySettled` | 无变化 |

审计：`cancellationRequested` / `cancellationConfirmed` / `cancellationRefused` /
`cancellationUnknown` 四类事件；审计链仅追加。

**R-41 的禁止项**：`MeshTaskLedger` 的 cancelled 终态只在拿到签名 `TaskStopped`
（目标声明它真的停了）或本地确认后写入；仅改账本状态的路径不存在。

## 4. 测试证据

`Tests/PopopxMacNodeTests/MeshCancelProtocolTests.swift`（9 项，全绿）：

- 合法签名请求通过目标端校验（正控制）；
- 重放窗口与 deadline 双重拒绝（`outsideReplayWindow` / `deadlineExpired`）；
- 签名后改 taskID → `badSignature`；错目标 → `targetMismatch`；
- 密钥轮换后旧 keyVersion → `keyVersionMismatch(expected: 1, offered: 2)`；
- 三种回答形状（stopped/rejected/unknown）全部通过源端绑定校验；
- ack 指向别的 task → `answerMismatch`；`TaskStopped` 指向别的 execution →
  `answerMismatch`；未配对密钥签名 → `badSignature`。

`MeshRuntimeTests.testRemoteCancelStopsTheTargetLocallyAndTheSourceSaysCancelled`
（运行时 E2E，真实签名信封）：

- 目标引擎设 1.5s 延迟，派发进入 `.dispatched` 后调用 `runtime.cancel`；
- 源端得到 `cancelled` + cancelID；**目标端 in-flight 清空**（本地真的停了）；
- 源端账本终态 `.cancelled`，**不是** `succeeded`。

既有 P3 测试继续覆盖不确定性语义（`testCancelOfAnIndeterminateDispatchStaysHonest`
等，MeshSchedulerTests 11 项全绿）。

## 5. 边界与残余

| 项 | 状态 |
|---|---|
| 本地真实停止（进程内双运行时） | **PASS** |
| 取消信封的签名/绑定/重放/版本 | **PASS（9 项协议测试）** |
| 真实网络上的取消往返 | **BLOCKED**（无传输，R-40） |
| App 内驱动力 | **NOT VERIFIED**（App 无测试靶，R-33 模式；App 装配为 `UnavailableMeshTransport`，cancel 会显式失败） |
| exactly-once 声明 | **无**——不做该声明；`unconfirmed` 如实呈现 |

不宣称「远程取消生产可用」：进程内真实停止 ≠ 网络往返可用。
