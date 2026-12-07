# P3 Cross-Node Test Matrix — 12 场景验收

> 验收日期：2026-12-08。依据独立验收任务 §3：12 个真实跨节点场景，逐个给出
> 前置条件 / 步骤 / 期望 / 实测 / 证据 / 是否真实跨进程或跨设备 / 残余风险。
> 测试层级定义见 `P3_INDEPENDENT_ACCEPTANCE.md` §2。
>
> **全局事实：当前环境没有第二台可用 Mac，也没有 SMP 承载适配器，
> 因此「真实跨进程」与「真实跨 Mac」两列对全部 12 个场景一律为 BLOCKED。
> 本矩阵用 Mock/Mock 替身替代跨机传输了吗？没有——传输替身
> `DirectMeshTransport` 只是把同进程内的两个完整节点栈直连，属
> In-process Integration；它不冒充任何网络行为。**

## 总览

| # | 场景 | 模型内结论 | 测试层级 | 真实跨进程 | 真实跨 Mac |
| --- | --- | --- | --- | --- | --- |
| 1 | 配对 + 低风险任务 | 已验证（签名全链 + 终态回执） | In-process Integration | BLOCKED | BLOCKED |
| 2 | 未配对节点请求被拒 | 已验证（伪签心跳 / 未受信名源） | In-process Integration + Unit | BLOCKED | BLOCKED |
| 3 | 租约撤销后请求被拒 | 已验证（立即拒绝 + 节点级联 API） | In-process Integration | BLOCKED | BLOCKED |
| 4 | 重复派发 | 已验证（同 key 同 digest 去重回执） | In-process Integration | BLOCKED | BLOCKED |
| 5 | ACK 丢失 | 已验证（indeterminate + 键化重派完成） | In-process Integration | BLOCKED | BLOCKED |
| 6 | 分区 | 已验证（传输不可达 → indeterminate → 盲重试拒绝） | In-process Integration | BLOCKED | BLOCKED |
| 7 | 目标执行中重启 | **NOT VERIFIED**（仅代码推演：fail-closed） | 无测试 | BLOCKED | BLOCKED |
| 8 | 源节点回执前重启 | 已验证（重启降级 + 重试=新尝试） | In-process（模拟重启） | BLOCKED | BLOCKED |
| 9 | Capability 被撤销 | PARTIAL（管线层覆盖；mesh 线上未单测） | Unit / In-process | BLOCKED | BLOCKED |
| 10 | Approval 过期 | PARTIAL（审批门/恢复覆盖；mesh 线上未单测过期） | Unit / In-process | BLOCKED | BLOCKED |
| 11 | 预算不足 | PARTIAL（协议边界 + 超时已验证；目标预算耗尽未单测） | Unit + In-process | BLOCKED | BLOCKED |
| 12 | 签名/摘要/版本错误 | 已验证（伪造/篡改/版本/异钥全拒） | In-process + Unit | BLOCKED | BLOCKED |

**合计：模型内完全验证 8/12，部分验证 3/12，未验证 1/12；真实跨进程 0/12；
真实跨 Mac 0/12。**

## 1. 配对 + 低风险任务

- **前置**：双方各持 Ed25519 身份与账本；Mode 3 已按短语确认；主机端机主
  见过访客指纹；远程租约已签发（scope 绑定 source/target/tool/engine/capabilityVersion）；
  目标端 P2 管线就绪。
- **步骤**：请求→挑战→证明→`approve(operator, fingerprintSeen)`→凭据→
  `adoptPairing`→`markTrusted`；派发低风险任务（readOnly 工具）。
- **期望**：签名应答 `succeeded` + 回执（taskID/executionID/receiptID 与绑定一致）；
  源端账本落终态。
- **实测**：通过。`testFullPairingBothSidesRecordTheSamePeer`（配对）；
  `testATrustedSourceRunsTheWholeP2ChainAndGetsASignedAnswer`、
  `testDispatchRunsTheTargetAndRecordsTheTerminalOutcome`（任务）。
- **层级**：In-process Integration（真实签名/账本/门链；唯一替身为终端引擎
  `FakeAgentEngine`）。**真实跨进程/跨 Mac：BLOCKED（R-40/R-51）。**
- **残余风险**：mesh 未装配（R-51）；无加密传输（R-40/R-54）。

## 2. 未配对节点请求被拒

- **前置**：目标端注册表无该源节点（或未 trusted）；攻击方持有自己的合法密钥。
- **步骤**：以合法签名但未配对身份派发；另测伪签心跳与未受信名源心跳。
- **期望**：在租约/引擎任何工作之前拒绝；拒绝本身尽量签名。
- **实测**：通过。`testAnUntrustedSourceIsRefusedEvenWithAValidSignature`；
  `NodeRegistryTests`（伪签心跳、离线不撤销）；`testPairingIsRefusedInDiscoveryOnlyMode`。
- **层级**：In-process Integration + Unit。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：无（本地状态机语义完整）。

## 3. 租约撤销后请求被拒

- **前置**：已配对 + 已签发远程租约；目标端收到撤销。
- **步骤**：撤销租约后立即派发；另测 not-yet-valid/skew/scope 不匹配。
- **期望**：撤销无宽限期、立即拒绝；节点级撤销级联到其全部租约。
- **实测**：通过。`testARevokedRemoteLeaseIsRefusedImmediately`；
  `testNotYetValidUnderSkewIsRefusedAndRevocationHasNoGrace`；
  `testRevokeForNodeCascadesToEveryLeaseThatNamesIt`。
- **层级**：In-process Integration。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：撤销无推送、级联无生产调用者（R-52）；「立即」成立的前提是
  目标端已应用撤销。

## 4. 重复派发

- **前置**：带 idempotencyKey 的任务已派出（或已完成）。
- **步骤**：同 key 同 payload 再派；同 key 异 payload 再派。
- **期望**：同 digest → 去重回执（`deduplicated=true`，带 digest 不带 payload）；
  异 digest → 冲突拒绝。
- **实测**：通过。`testAnIdempotentReplayIsDeduplicatedAndStillSigned`
  （mesh 线上）；`testBeginIsWriteAheadAndDuplicateLiveIDsAreRefused`；
  `testADeduplicatedReplayCarriesADigestButNoPayload`。
- **层级**：In-process Integration。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：per-target 语义、256 条保留（R-38）；inFlight 崩溃永久拒绝（见 7）。

## 5. ACK 丢失

- **前置**：目标已执行、应答丢失（传输返回失败/无应答）。
- **步骤**：让传输抛错；源端记录 indeterminate；带同 key 重派。
- **期望**：不确定态如实入账；重派命中目标已完成回执，不再执行第二次。
- **实测**：通过。`testTransportFailureIsIndeterminateAndAKeyedRetryCanFinish`；
  `testAnAnswerSignedByTheWrongKeyIsTreatedAsIndeterminate`。
- **层级**：In-process Integration。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：真实丢包下表现完全未验证（R-40）。

## 6. 分区

- **前置**：两节点互相不可达；一个非幂等派发在飞。
- **步骤**：传输不可达 → 超时/异常；尝试盲重试同派发。
- **期望**：一律 indeterminate；非幂等/无 key 重试构造性拒绝；迟到结果不得
  改写终态。
- **实测**：通过。`testAStalledTransportTimedOutBecomesIndeterminate`；
  `testBlindRetryOfANonIdempotentDispatchIsRefused`；
  `testTheStateMachineRefusesIllegalEdges`。
- **层级**：In-process Integration。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：分区恢复后的对账只有「按 key 重派」一条路；真实网络分区
  未验证。

## 7. 目标节点执行中重启

- **前置**：键化任务已通过目标端 `begin`（`inFlight` 已落盘）、引擎执行中。
- **步骤**：杀死目标进程 → 重派同 key 任务。
- **期望（代码推演）**：重启后账本保留 `inFlight` → 同 key 被判
  `duplicateInFlight` **永久拒绝**（fail-closed：不重复副作用，但同 key 无法
  完成，需新 key）；无 key 任务目标端无记录，源端 retryIndeterminate 因缺
  key 拒绝。
- **实测**：**NOT VERIFIED**。没有任何测试模拟目标进程在执行中被杀；
  仅审查了 `Idempotency.begin` 的 inFlight 分支（`Idempotency.swift:353-356`）与
  `MeshScheduler.retryIndeterminate` 的前置条件。`DistributedIdempotencyTests.testARestartTurnsEveryNonTerminalRecordIndeterminate`
  只覆盖**源端**账本重启。
- **层级**：无（代码推演）。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：同 key 永久 inFlight 是保守但会「卡死」任务的语义，需运营
  手册提示（新 key 重提案）；登记 R-38 注记。

## 8. 源节点回执前重启

- **前置**：任务已派出（dispatched），应答尚未回来。
- **步骤**：重建源端账本对象（进程重启模拟）；重试。
- **期望**：全部非终态降 indeterminate；重试=同记录新尝试；旧 token 不复活。
- **实测**：通过。`testARestartTurnsEveryNonTerminalRecordIndeterminate`；
  `testARetryIsANewAttemptOnTheSameRecord`。
- **层级**：In-process（**模拟**重启，非真实进程 kill）。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：真实 kill -9 时序（写一半的账本）未验证；加固账本有损坏
  隔离纪律但无栅栏级测试。

## 9. Capability 被撤销

- **前置**：任务执行依赖的 capability/grant 被撤销或版本变化。
- **步骤**：撤销后派发；或恢复检查点时 capability 已变。
- **期望**：目标端 capability evaluator 拒绝；恢复路径拒绝。
- **实测**：**PARTIAL**。`testARevokedGrantRefusesTheResume`、
  `testACapabilityVersionChangeRefusesTheResume`（恢复路径）；
  `AgentPipelineTests` 的 grant 撤销/能力过期（P2 管线层，真实组件）；
  但**没有**「mesh 线上派发在 capability 撤销后的拒绝」这一条独立测试。
- **层级**：Unit + In-process（P2 层）。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：撤销无推送（R-52）；执行发生在撤销应用之前时结果仍有效。

## 10. Approval 过期

- **前置**：敏感工具任务需要审批；审批已过期或被撤销。
- **步骤**：用过期的审批回执执行；或恢复时审批已不存在/不匹配。
- **期望**：`receiptMissing`/过期拒绝；敏感工具停在审批门；重启后旧审批失效。
- **实测**：**PARTIAL**。`testApprovalMustStillExistMatchAndBeUnexpired`、
  `testARestartDestroysPendingApprovals`（恢复路径）；
  `testSensitiveToolsStopAtTheTargetsApprovalGate`（mesh 门链）；
  `AgentApprovalGateTests` 过期/撤销/重放（P2 层）；无 mesh 线上「审批过期」
  的独立用例（过期语义在 P2 门内，mesh 只是穿过）。
- **层级**：Unit + In-process。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：审批内存态（R-32，设计约束）。

## 11. 预算不足

- **前置**：请求的 timeout/output 超出协议边界，或执行预算耗尽。
- **步骤**：提交越界预算；让传输在期限内不返回。
- **期望**：越界在协议层拒绝（`resourceBudgetInvalid`）；超时 → indeterminate；
  目标端引擎预算（`maximumCost`）超限时引擎调度拒绝。
- **实测**：**PARTIAL**。`testResourceBudgetOutsideProtocolBoundsIsRefused`
  （0 超时、超 4 MiB output、超 3600 s 全拒）；
  `testAStalledTransportTimedOutBecomesIndeterminate`（超时路径）；
  目标端「预算耗尽即拒绝」由 P2 `EngineScheduler` 承担（`maximumCost: 16`），
  **mesh 层没有专门的预算耗尽跨节点用例**。
- **层级**：Unit + In-process。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：mesh 预算目前等价于「协议边界 + deadline」，不是运行时计量
  配额（登记为残余）。

## 12. 签名/摘要/版本错误

- **前置**：攻击者伪造或篡改任一信封。
- **步骤**：伪签名、异 key（含异 keyVersion）、篡改 payload、错签应答、
  未知协议版本、过期 deadline、重放窗外的旧请求、本地租约令牌跨网。
- **期望**：全部在租约/引擎之前拒绝；签名无效先于一切。
- **实测**：通过。`RemoteTaskProtocolTests` 18/18（版本/目标/重放/digest/
  应答绑定/结构化错误）；`testAForgedSignatureIsRefusedBeforeAnyLeaseOrEngineWork`；
  `testStaleRequestsAreRefusedByTheReplayWindow`；`testAnExpiredDeadlineIsRefused`；
  `testALocalLeaseTokenCannotCrossTheMesh`。
- **层级**：In-process Integration + Unit。**跨进程/跨 Mac：BLOCKED。**
- **残余风险**：`leaseToken` 不在签名体（R-54，依赖加密传输）。

## 结论

- 单进程双节点模型对「安全拒绝」与「诚实不确定态」的覆盖是扎实的：
  12 个场景中 8 个完全验证、3 个部分、1 个未验证。
- **0 个场景经真实跨进程验证，0 个经真实跨 Mac 验证**——按任务要求如实标记
  BLOCKED，不用 Mock 或单进程模拟冒充分布式验证。
- 若要解锁场景 1–12 的真实层级，最小路径是：
  (1) 把 mesh 装配进运行时（R-51）；(2) 实现 SMP 承载适配器并复用同一验证
  管线（R-40）；(3) 在适配器中提供加密信道（R-54 的依赖）；(4) 落地线上
  cancel 帧（R-41）；(5) 两台 Mac 按本矩阵逐行执行并回填「实测」列。
