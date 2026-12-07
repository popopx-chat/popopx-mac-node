# P3 Independent Acceptance — Edge Compute Mesh

> 验收日期：2026-12-08。性质：**独立工程验收**（不扩展功能，只审查真实生产代码、
> 重跑证据、补登风险、修正文档与代码不一致处）。
> 状态枚举：PASS / PARTIAL / BLOCKED / NOT VERIFIED。**PARTIAL、BLOCKED、
> NOT VERIFIED 不得记作 DONE。**
> 证据口径：本文件中每个「已验证」结论都必须同时有（a）生产源码位置
> （文件:行号 + 行为），（b）本轮 2026-12-08 02:04–02:06 的真实构建/测试输出。
> 测试名称本身不构成实现证据；文档描述不替代代码阅读。

## 0. 结论摘要

| 维度 | 结论 | 一句话依据 |
| --- | --- | --- |
| Code Quality | **PASS** | 13 个 Mesh 源文件逐一审查；无占位实现、无空接口、安全路径无吞错；所有拒绝有结构化错误与签名 |
| Test Quality | **PASS** | 130 项 P3 测试全部为「真实组件 + 进程内集成」；唯一 Fake 是终端引擎执行；无安全门 Mock；本轮复跑 130/0、全量 921/0 |
| Security Readiness | **PARTIAL** | 五道门链与 P2 全链在代码层完整；缺口：leaseToken 不在签名体（依赖尚不存在的加密传输，R-54）、配对访客端无 host 指纹人工确认（R-50）、心跳 protocolVersion 不校验（R-49）、决策审计覆盖不全（R-53）、撤销无实时推送（R-52） |
| Distributed Reliability | **BLOCKED** | 12 个跨节点场景全部只在单进程双节点模型内验证；**0/12 执行过真实跨进程/跨 Mac**；线上无 cancel 帧（R-41）；真实 SMP 承载不存在（R-40） |
| Operational Readiness | **PARTIAL** | Mesh 子系统**未被装配进 App**（R-51：Sources 除 `Mesh/` 外 0 引用）；无 console 路由/UI；`/api/health` 无 mesh 快照；`MESH_OPERATIONS.md` 运行手册存在但无运行实体 |
| Production Readiness（对 mesh 能力） | **BLOCKED** | 运行时不可达 + 无真实分布式验证 + 无加密传输；默认 Mode 1 下对既有产品零影响（921/0 无回归） |

**中心发现（本轮新增）**：P3 是一个**库级完备、测试完备、但未接线进运行时**的
子系统。`grep` 全 `Sources/`（排除 `Mesh/` 目录本身）对
`NodeIdentityManager(`、`NodePairingManager(`、`NodeRegistry(`、
`MeshScheduler(`、`MeshTargetExecutor(`、`MeshAuditLog(`、`MeshModeGate(`、
`MeshRecoveryCoordinator(` 的构造调用均为 0 命中；`issueRemote(`、
`revokePeer(`、`revokeForNode(` 无生产调用者；`ConsoleRoute.all` 44 条
无 mesh 路由（钉 44 未动）。因此 mesh 的**运行时可达性 = NOT VERIFIED**，
任何「跨 Mac 网格已可用」的表述都不成立（登记 R-51）。

## 1. 验收环境与证据（本轮实测）

| 项 | 结果 | 证据 |
| --- | --- | --- |
| 基线 | HEAD `f0c73e0`，P0→P3 全部改动在一个未提交工作树中 | `git log --oneline -1`；`git status` 显示既有大工作树 |
| 构建（库+测试） | exit 0，`Build complete!` | `swift build --build-tests`，2026-12-08 02:04 |
| 构建（App 目标） | exit 0，`Build complete!` | `swift build`（全量测试之后执行） |
| P3 专项 12 套件 | **130 / 130**，0 failures | `Executed 130 tests, with 0 failures (0 unexpected) in 1.532 (1.538) seconds`，02:04:58 |
| 全量 | **921 / 921**，0 failures，`Test Suite 'All tests' passed` | `Executed 921 tests, with 0 failures (0 unexpected) in 20.394 (20.436) seconds`，02:05 |
| P1 健康套件在场 | `NodeHealthMonitorTests` passed | 全量日志 02:05:34 行 |
| README 双语锁步 | passed | `MacNodeContractTests.testTheTwoReadmeLanguagesStayInLockstep` passed |
| 测试类/文件唯一性（R-48 门） | 77 个测试文件 / 75 个 XCTestCase 类，**无重名类、无重名文件** | 本轮脚本普查（`class ... : XCTestCase` 与 basename 归并） |
| 路由钉 | 44 | `MacNodeContractTests` 在 921 全量内通过 |
| CI | **NOT VERIFIED** | 工作树未提交且本阶段禁止推送（任务 §9），CI 无法对未推送代码运行；既有 R-12（macOS-arm64 容量取消）仍是外部阻塞 |

计数恒等式本轮再次成立：**791（P2 基线）+ 130（P3 新增）= 921**，
其中 791 含 P1-07 恢复的 14 项 `NodeHealthMonitorTests`。

## 2. 测试层级定义与本次验收的边界

| 层级 | 定义 | 本仓库现状 |
| --- | --- | --- |
| Unit Test | 单类型/纯逻辑，无真实 I/O | 大量存在（如 `MeshCrypto` 辅助、账本状态机） |
| Mock Test | 用替身替换被测安全组件 | **P3 安全路径中不存在**。`FakeAgentEngine` 仅替换「终端引擎执行」这一最外层副作用；签名、配对、租约、审批、幂等、审计全部为真实实现 |
| In-process Integration Test | 同进程内两个完整节点栈经真实签名报文交互 | **P3 的主体**：`DirectMeshTransport`（`MeshScheduler.swift:26`）把 `MeshTargetExecutor` 与 `MeshScheduler` 直连；双身份、双账本、全部门链真实 |
| 真实跨进程测试 | 两个 OS 进程经真实 IPC/网络交互 | **不存在**。无 SMP 承载适配器、无跨进程沙盒模型 |
| 真实跨 Mac 测试 | 两台物理/虚拟 Mac 经网络交互 | **不存在**（本环境无第二台设备；R-40） |

本轮所有「已验证」仅指前三个层级；**任何涉及第四、五层级的结论一律为
BLOCKED**（见 `P3_CROSS_NODE_TEST_MATRIX.md`）。

## 3. 领域逐项验收（对 brief §2）

### 3.1 Node Identity

| 检查点 | 结论 | 生产代码证据 |
| --- | --- | --- |
| 密码学实现 | 真 Ed25519（CryptoKit `Curve25519.Signing`），无自研曲线 | `Mesh/MeshCrypto.swift`；`Mesh/NodeIdentity.swift` |
| 私钥存储 | 32 字节 seed，0600 文件 + 0700 目录 + `O_NOFOLLOW` + temp→fsync→rename→dir fsync | `MeshCrypto.MeshKeyFileStore`（readSeed/writeSeed） |
| 是否使用 Keychain/Secure Enclave | **否**。如实登记（R-46）；不宣称硬件隔离 | 同上 |
| Node ID 稳定性 | `identity.json` 持久化；`nodeIDPattern ^[a-z0-9][a-z0-9-]{7,63}$`；替换身份会换 nodeID 且 keyVersion 继续上升 | `NodeIdentity.swift` |
| keyVersion / 轮换 | 单调递增；轮换时旧 seed 删除、旧版本入 retired ring | `NodeIdentityManager.rotateKey` |
| 撤销粘性 / 旧钥复活 | `revoked` 无出边；配对记录 `revokedKeyVersions` 使旧版本永不可回 | `NodeIdentity.swift`；`NodePairing.swift:456-537`；有测试 |
| 签名/身份/版本验证位置 | 配对证明、心跳、租约绑定、任务信封、应答信封全部验签并核对 keyVersion | 见 §3.2–§3.4 各条 |
| 心跳协议版本 | **只记录不校验**：`applyHeartbeat`（`NodeRegistry.swift:364`）按 unknown→revoked→unpaired→keyVersion→签名 顺序拒绝，`protocolVersion` 任意值均被接受 | 本轮新发现，登记 R-49（S4） |
| 测试密钥/硬编码私钥/弱随机 | 生产与测试均无字面量密钥；身份由 `SecRandomCopyBytes` 生成；`TextKit.randomBytes` 的兜底是 `SystemRandomNumberGenerator`（Apple 平台 CSPRNG） | `MeshCrypto.randomBytes`；`MacNodeModels.swift` `TextKit` |

**裁决：节点身份 = PASS（以 0600 文件为存储边界）；「Keychain 管理」= PARTIAL（如实不存在）**。

### 3.2 Node Pairing

| 检查点 | 结论 | 证据 |
| --- | --- | --- |
| 流程 | request → challenge → proof → 机主批准（operator + fingerprintSeen）→ credential | `NodePairing.swift`（approve 在 `:460`，指纹门 `:477`） |
| 双端人工确认 | **主机端**：机主核对指纹并命名 operator。**访客端**：`accept()`（`:332`）只做密码学校验，访客操作员不与主机指纹做带外比对 → TOFU | 本轮新发现，登记 R-50（S3） |
| challenge 过期 | sessionTTL 300 s；过期 proof 拒绝 | `testProofAfterChallengeExpiryIsRefused` |
| 重放 | 持久化 consumed requestID（上限 128）；跨重启不可重放 | `testApprovedRequestCannotBeReplayedEvenAcrossRestart` |
| MITM / 指纹替换 | `fingerprintSeen` 与实际公钥指纹不等即拒 | `testMITMSubstitutedKeyCannotPassTheFingerprintGate` |
| 身份替换 / 旧钥 | 活跃配对下旧 keyVersion 拒；撤销后须先轮换才能重配对 | `testStaleKeyVersionAgainstAnActivePairingIsRefused`、`testRevokedPeerMustRotateBeforeRePairingAndOldKeyNeverReturns` |
| 配对 ≠ 任务授权 | 凭据无任何执行字段；任务另需远程租约 + capability + P2 全链 | `NodeCredential` 字段集；`MeshTargetExecutor` 门链 |
| 解除配对后拒绝新任务 | registry `revoked` 后调度器/执行器拒绝（有测试）；但 `revokePeer` 不会自动级联 registry/leases，**无生产调用者**执行级联 | `NodePairing.swift:537`、`AgentLeaseManager.swift:729`；登记 R-52 |
| 重新配对 = 新信任 | `adoptPairing` → `markTrusted(operator)` 必须重新发生；不存在自动恢复 | `NodeRegistry.swift`；`testFullPairingBothSidesRecordTheSamePeer` |

**裁决：PARTIAL**（访客端确认缺失 R-50；撤销级联需调用方手工编排 R-52）。

### 3.3 Remote Lease / Capability / Approval

| 检查点 | 结论 | 证据 |
| --- | --- | --- |
| 目标端独立重验十项 | Mode 3 实时 → 本机信任 → 协议验证 → 远程租约 → P2 全链（capability/tool/engine/审批/幂等/预算/超时）| `MeshTargetExecutor.swift:65` 起五道门；`authorizeRemote`（`AgentLeaseManager.swift:607`）有序校验 scope/有效期/skew/撤销/目标匹配/engine/tool/capabilityVersion/设备指纹 |
| 是否信任源端 `authorized=true` | **不存在布尔通行证**。请求只携带可重验材料；目标端从签名与本地状态重新推导授权（不变量 3） | `RemoteTaskProtocol.swift` 字段集无布尔授权位 |
| 租约生命周期 | 撤销/过期/冻结/not-yet-valid/skew 边界全部拒绝；本地 console 令牌不可跨网 | `RemoteLeaseTests` 9/9（含 `testLocalLeaseCannotAuthorizeRemoteExecution`） |
| 节点级撤销级联 | `revokeForNode` 作用于该节点全部租约；**无生产调用者**（与 R-51 同源） | `AgentLeaseManager.swift:729`；`testRevokeForNodeCascadesToEveryLeaseThatNamesIt` |
| R-32 审批门 | 进程内状态：重启后 pending 审批与回执全部消失（**不可能重启回放**）；`usedReceipts.insert` 在所有检查通过之后（actor 内原子一次性消耗）；过期/撤销/绑定不匹配拒绝 | `AgentApproval.swift`（redeem 顺序注释）；`CheckpointRecoveryTests.testARestartDestroysPendingApprovals`；`testApprovalMustStillExistMatchAndBeUnexpired` |
| 敏感工具在目标端停住 | 审批策略按工具风险解析；mesh 测试证明敏感工具停在目标审批门 | `testSensitiveToolsStopAtTheTargetsApprovalGate` |

**裁决：PASS**（在进程内集成层面；审批内存态是设计约束 R-32，方向保守）。

### 3.4 Remote Task Protocol

| 检查点 | 结论 | 证据 |
| --- | --- | --- |
| 版本化 | `protocolVersion == 1`；未知版本拒绝 | `RemoteTaskProtocol.validate`（`:354`/`:405`）；`testUnsupportedProtocolVersionIsRefused` |
| 绑定完整性 | 签名体覆盖 taskID/executionID/source/target/agent/device/leaseID/capabilityVersion/tool/engine/schema/payloadDigest/timeout/maxOutput/deadline/issuedAt/idempotencyKey | `RemoteTaskProtocol.swift` signingBody 构造 |
| 摘要与签名 | payload sha256 摘要入签名体；篡改/异钥/异 keyVersion 拒绝 | `testATamperedPayloadIsCaughtByTheDigest`、`testKeyVersionMismatchAndForeignKeySignaturesAreRefused` |
| 大小与时间界 | payload ≤ 1 MiB、output ≤ 4 MiB、timeout ≤ 3600 s、重放窗 ±120 s、deadline 过期拒绝 | `testPayloadCapIsEnforced`、`testResourceBudgetOutsideProtocolBoundsIsRefused`、`testReplayWindowIsTwoSidedAroundTheClock` |
| 反序列化边界 | 载荷只按 `JSONValue` 解码；无任意对象反序列化、无代码执行通道 | `payloadObject`（`testPayloadObjectAcceptsExactlyOneJSONObject`） |
| 应答校验 | 必须回显本请求对与 inputDigest；成功必须带 receipt 与正确 resultDigest；失败必须带结构化 code | `RemoteTaskProtocolTests` 18/18 |
| leaseToken 与签名体 | `leaseToken` **刻意不入签名体**，注释假设它走「加密传输」——而加密传输当前不存在（R-40） | `RemoteTaskProtocol.swift` 注释；`testSignedRequestRoundtripVerifiesAndTheLeaseTokenStaysOutOfTheSigningBody`；登记 R-54 |

**裁决：PARTIAL**（协议本体 PASS；`leaseToken` 的机密性依赖尚未落地的加密传输，属跨阶段依赖）。

### 3.5 Distributed Idempotency

| 检查点 | 结论 | 证据 |
| --- | --- | --- |
| 两侧持久化 | 源端 `MeshTaskLedger`（七状态、写前 begin）；目标端 `DeduplicationStore`（begin 即落盘） | `MeshTaskLedger.swift`；`Idempotency.swift`（`begin` 持久化 `inFlight`） |
| 重复派发 | 同 key 同 digest：inFlight → `duplicateInFlight` 拒绝；completed → 回放回执 | `Idempotency.begin`（`:344-368`）；`testAnIdempotentReplayIsDeduplicatedAndStillSigned` |
| ACK 丢失 | 无可信应答一律 `indeterminate`；键化重派条件：indeterminate + key 在场 + capabilityVersion 相同 + digest 相同 + 目标仍受信 | `MeshScheduler.retryIndeterminate`（`:307`）；`testTransportFailureIsIndeterminateAndAKeyedRetryCanFinish` |
| 目标成功、源端无回执 | 重派到达目标时命中 `completed` 回执（`deduplicated=true`，带 digest 不带 payload） | `testADeduplicatedReplayCarriesADigestButNoPayload` |
| 分区盲重试 | 非幂等派发禁止重试；不安全副作用永不重试（构造性拒绝） | `testBlindRetryOfANonIdempotentDispatchIsRefused`；`permitsRetry` |
| 同 key 跨节点语义 | **按目标节点隔离**：每个目标节点的 dedup 账本独立；同一 key 在 A、B 两节点互不相干，无全局唯一性 | `DeduplicationStore` 为单账本实现；`docs/DISTRIBUTED_IDEMPOTENCY.md` |
| 保留与清理 | 条目/回执上限各 256；被逐出的 key 答 `unknownKey` **拒绝**而非重跑 | `Idempotency.swift:263-264`、`:389-408` |
| 目标重启于执行中（代码推演） | `inFlight` 条目已持久化 → 重启后同 key 重派被判 `duplicateInFlight` **永久拒绝**（fail-closed，不重复副作用，但同 key 无法再完成，需新 key） | `Idempotency.begin:350-352`；**无该场景的测试**（矩阵场景 7 标 NOT VERIFIED） |
| 保证语义映射 | 无 key：不安全副作用至少不重试（at-most-once 方向）；有 key：`failed` 且可重试 → 新尝试（at-least-once 方向），`completed` → 回执重放；目标端 dedup + 回执提供 effectively-once（仅限去重保留窗口内）；**全仓无 exactly-once 肯定性声称** | `Idempotency.swift` 头注释；`docs/IDEMPOTENCY_AND_RELIABLE_EXECUTION.md`、`docs/DISTRIBUTED_IDEMPOTENCY.md` |
| exactly-once 声称 | **无任何肯定性声称**；全部文档为否定式（「不宣称……」） | 全仓 grep 复核 |

**裁决：PASS（单目标节点语义，含崩溃窗口的诚实边界）；分布式语义如实为「per-target、非全局」**。

### 3.6 Cancellation / Revocation / Recovery

| 检查点 | 结论 | 证据 |
| --- | --- | --- |
| 租约撤销阻止新任务 | PASS（目标端重验时拒绝） | `testARevokedRemoteLeaseIsRefusedImmediately` |
| 在飞任务取消 | 账本层：queued→cancelled；dispatched→indeterminate「the target may still be running」 | `MeshTaskLedger.cancel:273`；`MeshScheduler.cancel:408`；`testCancelOfAnIndeterminateDispatchStaysHonest` |
| 目标确认停止 | **不存在**：无线上 cancel 帧、无目标端停止回执（R-41） | 同上 |
| 不确定态如实上报 | 一等状态 + `MeshHealth` 快照「最老不确定记录年龄」 | `MeshHealth.swift`；`NodeHealthTests` 2/2 |
| 重启恢复 | 源端非终态一律降 indeterminate；合法恢复须走 `MeshRecoveryCoordinator.evaluate`（`:411`）重跑 mode/新鲜度/事实/信任/租约/capability/审批存在性 | `MeshTaskLedger.init` 降级逻辑；`CheckpointRecoveryTests` 14/14 |
| 检查点不含密钥 | 头部注释 + 字段审查：不写 lease token、不写审批回执、不写秘密材料；状态 ≤64 KiB；只保留参数摘要 | `CheckpointStore.swift:5-10`；seal 用 purpose-separated HMAC（非身份签名钥） |
| 进程内存迁移声称 | 不存在任何内存镜像/热迁移机制；状态是调用方提供的受限 JSON | 同上 |
| 撤销传播 | 无推送通道：节点/租约/密钥的撤销靠各端**下一次本地验证**生效；对端须自行重验或重新配对（R-52） | `NodeRegistry`/`AgentLeaseManager` 本地状态机 |

**裁决：PARTIAL**（恢复与撤销的本地语义 PASS；线上取消与停止确认 BLOCKED/R-41；传播无推送 R-52）。

## 4. 关键发现清单（本轮新增，均已在风险册登记）

| # | 发现 | 等级 | 登记 |
| --- | --- | --- | --- |
| 1 | **Mesh 未装配进 App**：除 `Mesh/` 与 `Tests/` 外 0 构造引用；无 console 路由/UI；`/api/health` 无 mesh 快照 → 运行时不可达 | S2 | R-51 |
| 2 | 心跳 `protocolVersion` 只记录不校验（签名与 keyVersion 才是实际门，影响面小） | S4 | R-49 |
| 3 | 配对访客端无 host 指纹人工确认（TOFU 直到带外比对；主机端确认完整） | S3 | R-50 |
| 4 | 撤销/轮换无实时传播；`revokePeer`/`revokeForNode` 无生产调用者，级联需调用方手工编排 | S3 | R-52 |
| 5 | Mesh 审计链只覆盖 dispatch/recovery 11 种事件；配对批准、信任迁移、Mode 升级、身份轮换/撤销**不入链** | S3 | R-53 |
| 6 | `leaseToken` 不在签名体，机密性依赖「加密传输」——该传输不存在（依赖 R-40 同批落地） | S3 | R-54 |
| 7 | 文档与代码不一致：`P3_THREAT_MODEL.md` T-20 原写「cancel 经传输级到达目标」，与 `MeshTaskLedger.cancel` 的诚实降级矛盾 | 文档缺陷 | 本轮已更正，见 §9 |

## 5. 架构审计（对 brief §4）

| 审计项 | 结论 | 说明 |
| --- | --- | --- |
| Composition Root 可测试性 | PARTIAL | App 组合根（`PopopxMacNodeApp.swift` 的 `configureAgentPipeline`）只装配 P2；**P3 mesh 完全未装配**（R-51）；App 目标无测试靶（R-33 已知模式），P2 装配失败会显式暴露（`.system` 警告/503），mesh 则直接不存在 |
| MeshScheduler 与 EngineScheduler 是否混杂 | PASS | `MeshScheduler` 只做远程编排（选点/签名/传输/账本）；本地引擎只由 `EngineScheduler` 在目标端 P2 管线内执行；`Sources/PopopxMacNode/Mesh/` 对 `EngineScheduler` 0 引用；唯一远程执行入口是 `MeshTargetExecutor`（`MeshTargetExecutor.swift:35`，构造注入 `AgentExecutionPipeline`） |
| 统一安全边界是否被绕过 | PASS（代码层） | 远程执行只有一条漏斗：Mode 门→信任→协议→租约→P2 全链；未发现第二执行器或旁路开关。但运行时未接线（R-51），「漏斗存在」≠「漏斗启用」 |
| CommandGateway 串行阻塞 | 不适用/无交互 | mesh 未注册任何 bridge 命令（无线上承载），与 P1 的串行路由（R-29 已解决）无交叉 |
| NodeHealthMonitor 真实性 | PASS（既有）/mesh 缺失 | `/api/health` 已接真实磁盘采样（`LocalWebConsoleServer.swift:9356`）；**无 mesh 健康快照出口**（R-51），`MeshHealthSnapshot` 仅在库内可读 |
| 关键决策审计 | PARTIAL | 派发/恢复审计完整（哈希链、fail-closed、容量 4096）；配对批准、`markTrusted`、Mode 2/3 升级、身份轮换/撤销均无哈希链事件（R-53） |
| 日志中是否含秘密/令牌 | PASS（代码审阅） | `Sources/PopopxMacNode/Mesh/` 无 `print/NSLog/os_log` 调用；租约只持久化 token 哈希（`testIssueRemotePersistsTheScopeAndNeverTheToken`）；审计 detail 由状态机生成（原因/ID），不含 token |
| Console 对节点/远程任务的可见性 | NOT VERIFIED（如实为缺失） | 44 条路由无 mesh；远程任务状态只能在库账本中读；已登记（R-51），不虚构接口 |

## 6. 回归验收（对 brief §5）

- 全量 921/0、P3 专项 130/0、`NodeHealthMonitorTests` 14 项在场且通过（本轮
  02:05:34 套件行）；
- 计数与两份工程报告一致（791 + 130 = 921 精确成立）；
- 无同名测试文件/类（本轮普查 0 重名，R-48 的缓解门持续成立）；
- README 双语锁步测试通过（段数钉 12 为 P3 新增章节的合法移动）；
- 路由钉 44 在两处测试通过，P1/P2 行为不回退（全量即证据）；
- `swift build`（App）exit 0；
- CI：**NOT VERIFIED**——未提交、禁止推送（任务 §9），且历史 macOS-arm64
  容量取消（R-12）是外部阻塞。不在本轮声称「CI 绿」。

## 7. 风险登记对照（对 brief §6）

| 风险 | 等级 | 阻断发布？ | 本轮验收结论（状态 / 证据 / 修复指向） |
| --- | --- | --- | --- |
| R-32 审批内存态 | S3 | 否（设计约束） | 已核实：重启不可回放（回执集消失）、一次性消耗在全部检查之后且原子、过期/撤销/绑定拒绝有测试；保守方向无误；维持文档化 |
| R-48 同名测试覆盖 | S3 | 否（已修复） | 已修复且本轮普查无重名（77 文件/75 类）；「全量计数 = 基线 + 新增」对账式继续有效 |
| App Composition Root 可测试性 | S3→S2 | 是（mesh） | R-33 维持（P2 装配无测试靶）；升级为 R-51：P3 mesh **根本没有装配**，问题从「无测试靶」变为「运行时不存在」 |
| Console Agent UI 缺失 | S3 | 否（证据补全项） | R-34 维持；mesh 连路由都没有（R-51），修复与装配同批 |
| P2-06 插件执行 BLOCKED | S2（若误读） | 否（保持 BLOCKED 即安全） | 维持：`PluginRegistry.executionVerdict` 恒拒未改动，本轮未降低任何限制 |
| 单节点 vs 跨节点幂等 | S3 | 否（边界已文档化） | R-38 已更新：P3 交付 per-target 语义；同 key 跨目标节点相互独立；inFlight 崩溃窗口「同 key 永拒」；不宣称 exactly-once |
| 真实跨 Mac 缺失 | S2 | 是 | R-40 维持并强化：不仅「未接线」，是「未装配 + 无适配器」；矩阵真实跨机 0/12 |
| CI 未验证 | S3 | 是 | R-12 维持：未提交 + 禁止推送；本轮如实 NOT VERIFIED；恢复后以 CI 宿主机复验 921/0 |
| 撤销传播 / 停止确认 | S3 | 是 | R-52（无推送、级联无生产调用者）+ R-41（无线上 cancel、无停止确认）；修复：传输接线时加 push/短周期拉取 + cancel 帧 |
| 密钥轮换/撤销传播 | S3 | 是 | R-52：本地立即生效；对端在下次验证时生效；无实时通道；旧钥不可复活由 `revokedKeyVersions` 构造性保证；修复同 R-52 |

## 8. 本轮修复与补证（不扩展功能）

1. **更正 `docs/P3_THREAT_MODEL.md` T-20**：删除「cancel 经传输级到达目标」
   的过时表述，改为与 `MeshTaskLedger.cancel` 一致的诚实描述（dispatched
   取消→indeterminate，目标可能仍在执行；线上 cancel 帧未实现，R-41）。
2. **风险册新增 R-49..R-54 并更新 R-38/R-33 的验收注记**（见风险册）。
3. **新增三份验收文档**：本文件、`P3_CROSS_NODE_TEST_MATRIX.md`、
   `P3_PRODUCTION_READINESS.md`；更新 P3 最终报告、实施计划、总验收报告
   各一节验收增量。
4. **未改任何产品代码、未动任何测试、未降低任何安全约束、未提交 Git。**

## 9. 明确未验证项（不得表述为已完成）

| 未验证项 | 状态 | 理由 |
| --- | --- | --- |
| mesh 在真实运行时的任何行为 | NOT VERIFIED | 未装配进 App（R-51） |
| 真实跨进程派发 | BLOCKED | 无 SMP 承载适配器（R-40） |
| 真实跨 Mac E2E | BLOCKED | 本环境无第二台 Mac（任务 §3 允许并要求的如实标记） |
| 目标执行中重启 | NOT VERIFIED | 仅完成代码推演（fail-closed 永久拒绝同 key），无测试、无真进程 kill 验证 |
| 线上取消/停止确认 | BLOCKED | 协议无 cancel 帧（R-41） |
| CI 全绿 | NOT VERIFIED | 未提交、禁止推送（任务 §9）+ R-12 |
| Keychain/Secure Enclave 密钥 | 不存在（PARTIAL 结论） | 设计为 0600 文件（R-46），文档不得宣称硬件隔离 |

## 10. 最终结论

六个维度的裁决与「能否进入 P4 / 能否内部试运行 / 能否对外发布 / 阻断项」
见 `docs/P3_PRODUCTION_READINESS.md`（本文件的结论部分不重复计分，
避免单一总分掩盖阻断项）。
