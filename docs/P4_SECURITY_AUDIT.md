# P4-12 Security Audit — 20 点审计记录

日期：2026-12-08
方法：源码精读 + 现有测试证据引用 + 子进程/线面普查（非第三方渗透、非模糊测试）。
状态：本地审计 **DONE**；ROUND_P4_1 复核见 §23（R3/R4/R5，无新增 FAIL）；
CI：P3.1 基线 Run 47943578564 **success**（954 executed / 1 skipped / 0 failures，
headSha `3286603`）；p4 增量未推送、CI NOT VERIFIED（R-12 只对增量成立）。

## 0. 裁决总表

| # | 审计点 | 裁决 |
| --- | --- | --- |
| 1 | 默认拒绝未授权操作 | PASS |
| 2 | 发现设备 ≠ 信任设备 | PASS |
| 3 | 注册 Tool ≠ 允许执行 | PASS |
| 4 | Agent 不能自行扩大 Capability | PASS |
| 5 | 高风险操作必经 ApprovalGate | PASS |
| 6 | 审批有效期 / 一次性消费 / 重放 | PASS |
| 7 | 审批权限范围与绑定 | PASS |
| 8 | 远程请求不能绕过本地授权 | PASS |
| 9 | 不允许任意代码执行 | PASS（线面封闭；内部 Shell.run 普查见 §9） |
| 10 | 不允许 Mock 伪装生产 | PASS |
| 11 | 网络发送成功 ≠ 任务执行成功；不声称 exactly-once | PASS |
| 12 | 不记录私钥 / 长期 Token / 敏感用户内容 | PASS |
| 13 | 密钥路径与沙箱 | PASS |
| 14 | CSRF | PASS |
| 15 | 备份排除 | PASS |
| 16 | 工作流注入面 | PASS |
| 17 | 提示注入 / 不可信内容 | **PARTIAL** |
| 18 | P2-06 插件执行 BLOCKED | PASS（保持封锁） |
| 19 | Mesh 真实网络执行 BLOCKED（R-40） | PASS（保持封锁） |
| 20 | CSP | **PARTIAL** |

18 PASS / 2 PARTIAL / 0 FAIL。两个 PARTIAL 都有具名缓解与残余风险
（§17、§20），不是敞开的洞；但也不把它们说成 PASS。

## 1. 默认拒绝未授权操作 — PASS

`AgentCapabilityEvaluationTests.testDefaultDenyForUnknownAgentAndMissingGrantThenAllowsADeclaredEngine`
证明未知 agent、缺 grant 均拒绝，只有显式授权后才放行；
`testUndeclaredEngineToolAndOperationAreEachDenied` 逐项拒绝未声明的
引擎/工具/操作。`testSuspendedAndRevokedAgentsAreDeniedAndRevocationIsTerminal`
证明撤销是终态。控制台每个 `/api/*` 未认证 401（各路由套件与
`ConsoleCSRFTests` 覆证）；mesh 侧见 §8。

## 2. 发现设备 ≠ 信任设备 — PASS

配对需要本机持有者确认，TOFU 不自动升级信任：
`MeshPairingTofuTests`、`NodePairingTests`、`OpaquePairingTests`、
`PairingDeviceLedgerTests`（两段式撤销，撤销不回滚）。
`MeshSecurityTests.testAnUntrustedSourceIsRefusedEvenWithAValidSignature`
证明**有效签名**也不够——来源未信任即拒。

## 3. 注册 Tool ≠ 允许执行 — PASS

工具注册表只回答「是否存在、参数是否合法」，从不回答「调用者是否被
允许」（`ToolRegistry.prepare` 无调用者概念；执行链的授权在
Capability 评估与 Approval Gate）。
`DeveloperToolCatalogTests.testVerifyWritesNothingAndRegistrationStillWorks`
另证明干跑零写入；`DeveloperToolRoutesTests.testNoVerbCanRegisterOrExecute`
证明 `/api/dev/tools` 线上没有 register/enable/invoke 动词（400 在
facade 之前）。

## 4. Agent 不能自行扩大 Capability — PASS

grant 的版本号由注册表分配，陈旧绑定被拒
（`testCapabilityVersionIsAssignedByTheRegistryAndStaleBindingsDeny`）；
文件/网络 scope 按前缀与主机检查，通配主机在签发时即被拒
（`testFileAndNetworkScopesArePrefixAndHostCheckedAndWildcardHostIsRefusedAtIssue`）；
载荷/运行预算超限拒绝（`testPayloadAndRunBudgetsDenyWhenExceeded`）。
grant 的持久化变更只经注册表且入审计
（`testGrantsSurviveARestartAndAuditRecordsTheMutations`）。

## 5. 高风险操作必经 ApprovalGate — PASS

`AgentApprovalGateTests` 全程：审批通过与兑换都是一次性的
（`testApproveThenRedeemIsOneShot`），被拒审批不可兑换
（`testDeniedApprovalCannotBeRedeemed`）。
`SentinelLockdownTests.testIrreversibleStepsExecuteZeroTimesWithoutApproval`
与 `testUnapprovedClaimIsRefusedAndNothingRuns` 证明不可逆步骤在无审批时
执行零次；`testMissingGateStillDefersAndReportsWhy` 证明缺少 gate 时
fail-closed 而不是放行。

## 6. 审批有效期 / 一次性消费 / 重放 — PASS

- 有效期在决策与兑换两处都按时钟检查：
  `testExpiredApprovalsAreRefusedAtDecisionAndRedemption`。
- 兑换后重放被拒且入审计：`testReplayAfterRedemptionIsRefusedAndAudited`。
- 被拒审批不可兑换（§5）。防重放同样存在于 mesh 请求面：
  `MeshSecurityTests.testStaleRequestsAreRefusedByTheReplayWindow`、
  `testAnExpiredDeadlineIsRefused`。

## 7. 审批权限范围与绑定 — PASS

审批绑定到参数与字段位置：参数替换
（`testParameterSubstitutionIsRefused`）与绑定字段搬移
（`testBindingFieldMoveIsRefused`）都被拒；能力变更使既有审批失效
（`testCapabilityChangeInvalidatesApproval`）；兑换时被撤销的 agent/lease
被拒（`testRevokedAgentOrLeaseAtRedemptionIsRefused`）。Sentinel 侧审批
同样绑定目标与配置摘要（`SentinelLockdownTests.testApprovalTargetAndDigestBindTheConfiguredSteps`、
`testEditingConfigAfterApprovalInvalidatesTheReceipt`、
`testForgedReceiptOnAnApprovedCardIsRefusedBeforeAnyStep`）。

## 8. 远程请求不能绕过本地授权 — PASS

Mesh 链：签名校验在最前（`testAForgedSignatureIsRefusedBeforeAnyLeaseOrEngineWork`），
信任/暂停/撤销即阻断新任务
（`testSuspendingOrRevokingTheSourceStopsNewTasks`）；本地 lease token
不能跨 mesh 使用（`testALocalLeaseTokenCannotCrossTheMesh`）；已撤销的
远程 lease 立即失效（`testARevokedRemoteLeaseIsRefusedImmediately`）；
sensitive 工具停**目标机**的审批门
（`testSensitiveToolsStopAtTheTargetsApprovalGate`）；未知工具由目标机
本地注册表拒绝（`testAnUnknownToolIsRefusedByTheTargetLocalRegistry`）。
mode=1 拒绝一切请求且不触引擎，降级在下一请求即生效
（`testModeOneRefusesEveryRequestAndNeverTouchesTheEngine`、
`testDowngradingTheModeTakesEffectOnTheVeryNextRequest`）。

## 9. 不允许任意代码执行 — PASS

- **线面**：控制台文本命令走 `NodeConsole.parse(wire:)` 的封闭语法
  （具名 service/action），不是 shell 文本透传
  （`PopopxMacNodeApp.swift:3749` 的 `submitWireCommand`）。
- **工作流**：步骤必须引用已注册工具，未知工具被拒（§16）。
- **子进程普查**：全仓 `Process()` 共 5 处——`HardwareProfilerAndInstaller.swift:1021`
  （ollama 常驻子进程，带超时与 terminate）、`MacNodePopopxBridge.swift:1798`
  （daemon 启动，带端口与 stderr 环）、`GodsEyeViewManager.swift:121`
  （daemon 启动）、`MacNodeModels.swift:4027`（通用 `Shell.run`，
  带取消盒与看门狗）、`MCPLinks.swift:106`（MCP host 子进程，管道、
  固定可执行与参数）。均以**参数向量**启动，不是拼接字符串过 shell；
  `HardwareProfilerAndInstaller.swift:719` 的注释明确记录了这个纪律。
- **`Shell.run(` 共 33 个调用点**：16 集中在 ENGFFmpeg/ENGStudioFlow 等
  引擎支持代码、10 在安装器、其余分散于各引擎；全部为代码内固定串，
  无任何线面把远程文本插值进命令。
- 残余：升级安装按设计会执行**签名+摘要验证过**的安装包
  （`UpdateCenterTests.testAnApprovedDecisionVerifiesTheBytesBeforeTheInstallerRuns`、
  `testADigestMismatchDropsTheOfferAndNeverInstalls`）——这是产品功能，
  不是注入面。内部 `Shell.run` 是代码级原语：新调用点不得插值远程文本。

## 10. 不允许 Mock 伪装生产 — PASS

`UnavailableMeshTransport` 仍在（R-40，见 §19）；插件执行对**每一种**
信任等级都拒绝（§18）；没有假引擎路由；P4-10 目录面只返回元数据，
明确不是执行入口。P4-04 知识工具步骤未接入——为避免伪造引擎，
该集成被明确记录为 PARTIAL/不做（`P4_DEVELOPER_PLATFORM.md` §7）。

## 11. 执行语义诚实 — PASS

- 网络/签名成功 ≠ 执行成功：mesh 引擎失败以**签名过的 failed status**
  回来（`MeshSecurityTests.testAnEngineFailureComesBackAsASignedFailedStatus`）；
  重启后非终态记录变 `indeterminate` 而非 `failed`
  （`MeshTaskLedger.swift:8` 注释与 `testARestartTurnsEveryNonTerminalRecordIndeterminate`）。
- 幂等措辞：`Idempotency.swift:13–42` 把有键保证只写成
  「deduplicated on the idempotency key within this node」；
  `effectivelyOnce` 全文不出现 exactly-once 的等价宣称
  （`P4_DEVELOPER_PLATFORM.md` §5 保证表同口径）。

## 12. 不记录私钥 / 长期 Token / 敏感用户内容 — PASS

- 请求审计行只存 `payloadHash`，不存载荷本身，文件 0600、目录 0700，
  symlink 拒写（`RequestAuditLog.swift:24–31`、`:52–53`；
  `RequestAuditLogTests.testTheFileAndItsDirectoryAreOwnerOnly`、
  `testASymlinkedAuditFileIsRefusedAndCounted`）。
- 通知记录没有 payload 字段（`NodeNotificationModels.swift:71–97`），
  `NodeNotificationCenter.swift:10` 注释明说不留未脱敏副本。
- 开发者目录视图不含审计流水与参数值（`P4_DEVELOPER_PLATFORM.md` §1）。
- console-token 每次启动现签、0600 落盘，且在任何日志中不出现；
  bearer 只走请求头。

## 13. 密钥路径与沙箱 — PASS

`HardenedSandboxTests` 10 项：每任务独立 0700 单元与净化环境
（`testEachTaskGetsItsOwn0700CellAndSanitisedEnvironment`）、环境变量
清洗会剥掉凭据形状（`testEnvironmentSanitiserStripsCredentialShapes`）、
关闭时清空单元并零化密钥（`testCloseEmptiesTheCellZeroizesTheKeyAndSignsAVerifiableProof`、
`testEphemeralKeyRejectsWrongMaterialAndZeroizesIdempotently`）、
symlink 清理不伤目标（`testCloseErasesASymlinkInsideTheCellWithoutTouchingItsTarget`）、
证据不能跨任务复用（`testAProofFromOneTaskDoesNotVerifyUnderAnother`）。
密钥材料本身被备份排除（§15）。

## 14. CSRF — PASS

`ConsoleCSRFTests` 6 项：cookie 变更缺 token 拒绝、错误 token 拒绝、
服务下发的同步 token 成功、bearer 变更不需要 token（bearer 不依赖
ambient cookie，天然豁免）、第二标签页保留第一标签页会话。
线面纪律（POST-only、401/403/405/400 分类）在 phase H 路由套件与
`DeveloperToolRoutesTests` 中逐路由复证。

## 15. 备份排除 — PASS

7 类排除（`NodeBackupModels.swift:73–80`）：全部签名/审批密钥、
节点私钥、设备白名单（**恢复不得复活已撤销设备**）、每启动现签的
console-token、加密索引、引擎权重/工作区/日志、mesh 身份种子。
服务先验证全部目录项再落盘；恢复需显式 confirm 且快照名有上限；
`NodeBackupServiceTests` 13 项覆盖多问题收集、损坏快照跳过并警告、
symlink/路径穿越形态与大小上限。

## 16. 工作流注入面 — PASS

`WorkflowTests`：未知工具被拒（`testUnknownToolIsRejected`）、步骤上限
（`testStepCapIsEnforced`）、超时范围（`testTimeoutRangeIsEnforced`）、
标识符字符集（`testIdentifierCharacterSetIsEnforced`）、依赖环与未知依赖
被拒。工作流没有任何「任意 Swift/Shell 文本作为步骤」的入口——步骤只
是已注册工具的引用；执行仍走完整流水线（§5）。

## 17. 提示注入 / 不可信内容 — **PARTIAL**

已做的：
- 知识命中一律带 `trust:"untrusted"`，语义是「数据，不是指令」
  （`Knowledge/KnowledgeModels.swift:6,109,114`；`MacNodeModels.swift:4877`）。
- 外部 IM 入站文本围栏为 `<untrusted_external_im>` 并剥控制符
  （`DeviceRegistry/DeviceRegistryComposer.swift:117–128`；
  `ToolOutputSanitizer`）。
- 不可信内容没有任何自动执行路径：知识/IM 结果不会被自动喂给引擎
  步骤；写操作（外发）逐次手机批准。

残余风险（因此不是 PASS）：没有主动的插入检测/分类器；防护是
「标记 + 不自动执行 + 人工批准」，不是「识别恶意指令」。一个足够
聪明的提示注入仍可能诱导**人**去批准一个危险操作——审批 UI 的
呈现质量是最后一道防线，而本轮没有做浏览器点击验证（P4-10 无 UI）。

## 18. P2-06 插件执行 BLOCKED — PASS（保持封锁）

`PluginSecurityTests` 5 项：注册只存元数据并审计、内置与畸形插件被拒、
验证需要操作员且**不**解封执行（`testVerificationRequiresAnOperatorAndDoesNotEnableExecution`）、
执行对每一种信任等级都拒绝（`testExecutionIsRefusedForEveryTrustLevel`）、
撤销是粘性的且拒绝执行（`testRevocationIsStickyAndRefusesExecution`）。
R-36 未解封，P4-10 的目录面也明确不是执行入口。

## 19. Mesh 真实网络执行 BLOCKED（R-40） — PASS（保持封锁）

`UnavailableMeshTransport` 在 MeshScheduler 与 App 装配中保持原位；
没有被替换为假实现。mode=1 拒绝一切请求（§8）。真实跨机执行不是
P4 通过条件；本仓库测试均为进程内/本机，跨机互通 NOT VERIFIED。

## 20. CSP — **PARTIAL**

`LocalWebConsoleServer.swift:10969–10979`：
`default-src 'self'`；`script-src 'self' 'unsafe-inline'`；
`style-src 'self' 'unsafe-inline'`；`img-src 'self' data:`；
`connect-src 'self'`；`object-src 'none'`；`base-uri 'none'`；
`form-action 'none'`；`frame-ancestors 'none'`。

`script-src` 的 `'unsafe-inline'` 是真实存在的削弱，故不是 PASS。缓解
（`:10954–10968` 注释，本轮复核与实现一致）：页面是**单一静态字节串**，
模板期不接收 Swift/用户/远程值；动态节点全部
`createElement`/`textContent` 构建；全页唯一字符串→标记赋值是
`svgIcon` 内一张固定、无参数的 SVG path 表；127.0.0.1 环回、同源。
收紧到 nonce 需要两个额外资产路由并破坏「单文档、无资产路由」约束，
收益在环回同源模型下接近零。残余风险：若未来有人把远程值拼进
HTML 字符串，`unsafe-inline` 会掩盖这次错误——渲染纪律是本约束的
真实执行点，必须按同等级别审查控制台改动。

## 21. 本轮审计的局限（如实记录）

- 基于源码与测试证据的精读，**不是**第三方渗透或模糊测试。
- 无浏览器点击验证（P4-10 无 UI；phase H 面板未做真实浏览器五态）。
- mesh 测试为进程内双端，**不是**分布式验证（跨机 BLOCKED）。
- 未做内存占用、soak、断网/断电等运行期韧性分析。
- CI 只验证了 P3.1 基线（Run 47943578564）；本轮增量的复现命令均为
  本地 `swift test` 过滤器，增量本身 CI NOT VERIFIED（R-12）。

## 22. 如何验证（证据复现）

```bash
swift test --filter AgentCapabilityEvaluationTests
swift test --filter AgentApprovalGateTests
swift test --filter AgentLeaseTests
swift test --filter MeshSecurityTests
swift test --filter HardenedSandboxTests
swift test --filter RequestAuditLogTests
swift test --filter PluginSecurityTests
swift test --filter SentinelLockdownTests
swift test --filter ConsoleCSRFTests
swift test --filter UpdateCenterTests
swift test --filter WorkflowTests
swift test --filter RemoteDataSecurityTests
swift test --filter AgentApprovalPersistenceTests
swift test --filter ConsoleWebSocketBoundaryTests
swift test --filter SecretCustodyTests
swift test --filter WorkspaceInteractionTests
```

## 23. ROUND_P4_1 复核补充（R3/R4/R5）

本轮修复**加强**了既有裁决，未削弱任何一项；总表 18 PASS / 2 PARTIAL / 0 FAIL
不变，"保持封锁"（§18、§19）不变。

### 23.1 审计点 6（审批重放/有效期）— 加强，仍 PASS

R3 把审批门从纯内存升级为**持久账本 + 启动失效**（`AgentApprovalStore`，
SQLite 0600/0700、symlink 拒写、未来 schema 只读）：启动事务把遗留
`pending` 请求与未消费回执全部标 `invalidated`（审计事件 `bootInvalidate`），
跨重启同 id 重提被拒（`duplicateRequest`），新审批必须按当前任务与参数
摘要重新签发；持久化只用于**失效**，从不用于恢复。
`AgentApprovalPersistenceTests` 用同一 store 上的两个门实例钉死
「绝不复用旧回执」方向。这直接扩写了 §6 的防重放保证：不只在进程内
一次性，跨进程生命周期也不可复活。残余：`ledgerReadOnly` 情形下
fail-closed（propose/decide 被拒），拒绝受理是安全方向。

### 23.2 审计点 13（密钥路径与沙箱）— 加强，仍 PASS

R5 新增**只读托管审计**（`SecretCustody`）：对 12 个密钥面（配对/节点
私钥、设备白名单、console-token、7 类 vault 密钥、sealed 目录、mesh
keys）做 stat-only 检查（lstat、`mode & 0o077`、属主、symlink），接入
诊断面板（probe `secret_custody`，`SecretCustodyTests` 9 项）。判定是
元数据级：**不**读取内容、**不**声称静态加密（R-57）；`field.key`
按设计不存在（备份排除密钥类，报告注明）。§13 的沙箱与零化结论不变。

### 23.3 控制面 Upgrade 边界（R4）— 新证据，无裁决变化

普查结论：节点自身**没有** WebSocket 服务端；全仓唯一 `ws://` 是
外部 popopx-chat daemon 作为客户端拨出（不经本节点入站面）。为把
「未来有人加 WS 路由」的默认值钉成拒绝，控制台在所有路由**之前**
对带 `Upgrade` 头的请求一律 400 拒绝（`websocketUnsupported`），并写
`logs/console-security.jsonl`（动作 `wsUpgradeRefused-unauthorized` /
`wsUpgradeRefused-noEndpoint`，写失败计入 `failureCount`）；
`ConsoleWebSocketBoundaryTests` 6 项钉死拒绝、审计与「拒绝先于任何
控制/审批/引擎副作用」。SSE（`/api/events`）保持唯一长连接入站通道，
fail-closed 语义见 §8/§14 既有套件。残余 R-56：Upgrade 判定是
头部令牌启发式，且端点结构性不存在——本项是实现前置约束，不是漏洞。

### 23.4 新增残余风险

R-55（审计写失败只计数不上报 UI）、R-56（Upgrade 启发式）、
R-57（托管审计仅元数据）已登记于 `UPGRADE_RISK_REGISTER.md`。
本轮全量测试：1271 executed / 0 failures（1242 + 29，恒等式成立）。
