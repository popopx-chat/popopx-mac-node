# P4-00 基线审计

日期：2026-12-08
基线 commit：`3286603a5cb11e836aa3f7e31b8cfec0fac2e747`（P3.1 收口）
工作区：clean（审计开始时）
测试基线：**954/0**（P3.1 收官实测，见 `UPGRADE_IMPLEMENTATION_PLAN.md` 末节）
构建基线：`swift build --build-tests` exit 0；`swift build`（App）exit 0
CI：**NOT VERIFIED**（R-12；run 47943578564 在审计时排队，未取到结论）

> 与任务书基线的差异：任务书以 `f0c73e0` 为起点，实际 tip 为 `3286603`。
> 二者之间是已授权的 P3.1 收口提交（33 项测试、MeshRuntime 装配、签名取消帧、
> TOFU 修复）。本审计全部以工作区实测 `3286603` 为准。

## 0. 审计方法与证据级别

四路独立普查（引擎、Console/API、持久化、Agent 管线）加逐条复核。证据分为：

- **【路径】**：从生产入口（App 组合根、电话 `NODE_CMD`、Console HTTP）顺着调用链
  读到了底层实现——这是本文的主要证据形式。
- **【代码】**：逐行读实现或跑现有测试，但没有从生产入口端到端驱动。
- **【零命】**：全仓普查为 0 命中（给出搜索形态），只能证明「未见」，不能证明
  「不存在于运行产物」。
- 类名、README 与既有文档不作为「能力存在」的证据；只用于对照声明。

行号按本次普查实测；若行号漂移，以函数名为准。

---

## 1. 十个引擎的实际能力（Q1）

十个引擎不是十个类型，而是 `TenBusinessEngines` actor 上的 extension；统一经
`dispatch`（`Engines/TenBusinessEngines.swift:529`）路由。公共入口只有
`execute(NodeCommand)`（`:253`）、`invoke(_:action:payload:)`（`:400`）与
`TenBusinessEngineHandle`（`Engines/EngineProtocol/TenBusinessEngineHandle.swift:25`）。

| 引擎 | 动作入口【路径】 | 真实工作（决定性证据） | 生产调用面 |
|---|---|---|---|
| shadow_cos | `shadowBriefing` / `shadowNegotiation`（ShadowCOS.swift:63/180） | 本地模型 `ENGOllama.generate`（:112）+ 文件写出（:146） | Console `/api/engine/invoke`、电话 `NODE_CMD`、tool `engine.shadow_cos.briefing` |
| zero_trust_warroom | `warroomAssign/Embed/Trace/Registry`（Warroom:83/165/391/139） | 真实的 ffprobe 关键帧 + `ENGGopWatermark.plan`（:230/:247） | 同上 |
| zerotrace_studio | `studioProcess/Strip/Anchor/Shred`（ZeroTraceStudio:63/230/276/323） | FFmpeg 清洗 + Vision OCR（:121）+ 安全粉碎（:129） | 同上 |
| solo_autopilot | `soloPipeline/soloScript`（SoloAutopilot:62/207） | 本地模型（:76）→ LTX 渲染（:119）→ 音频归一（:156）；重任务路由 mesh（:109） | 同上 |
| edge_compute_mesh | `meshStatusResult/Accept/Poll/Sharing/Settle`（Mesh:94/147/326/414/464） | 沙箱内真实 `ffprobe`（:521）；settle 只是本地积分记账（:469-474），无支付网络 | 同上 + Console 面板（见 §4） |
| morning_tv | `morningBroadcast/Digest/Schedule`（MorningTV:67/265/315） | RSS/行情 HTTP（:128）→ 本地模型（:153）→ FFmpeg 拼接（:208） | 同上；`scheduled` 分支**无仓库内定时器**（见 §2） |
| phantom_sentinel | `performSentinelLockdown/sentinelStatus`（PhantomSentinel:78/392） | 真实剪贴板（:188）、`diskutil` 卸载（:503）、webhook POST（:528）；App 审批核销直调（App:2290） | 同上 + 字面 `🔒`/`lock_all` 与 Console 演练 |
| chrono_ark | `arkSeal/List/Unseal/Heartbeat/Check/Reveal`（ChronoArk:105/345/378/518/569/306） | `ditto` 加密归档（:123）+ CryptoKit 密封（:202）+ 保险库账本 | 同上 |
| health_sentinel | `healthRead/healthBinaural`（HealthSentinel:70/172） | PDFKit 光栅化（:93）+ Vision OCR（:111）+ WAV 写出（:200） | 同上 |
| creator_paywall_hub | `paywallVerify/Deliver/Claim/Status`（Paywall:77/200/284/366） | Ed25519 验签（:117）+ JSON 账本（:454） | 同上 |

- 十个引擎的 34 个动作方法在 `Engines/` 之外**零直接调用**（【零命】`Sources/`
  排除 `Engines/` 与 `Tests/`）；全部经 `dispatch` 进入。电话路径：
  `MacNodePopopxBridge` 只铸造 `NodeCommand`，App `:640` 调 `engines.execute`。
  Console 路径：facade → `invokeEngine`（App:3582-3588）→ engine handle。
- `EngineCapabilityCatalog.spec`（`EngineProtocol/NodeEngineProtocol.swift:242-301`）
  为每个引擎声明动作；App `:1144-1176` 自动注册 **35 个** `engine.<kind>.<action>` 工具。
- 引擎实现**不依赖 mock/fixture**（【零命】`fixture|mock|stub|notImplemented|TODO|FIXME|placeholder|fake`，
  `Engines/` 内 0 命中；无 `throw notImplemented`；无静态结果数组）。
- 主文件 `TenBusinessEngines.swift`（940 行）只剩 actor 与共享 plumbing，无引擎逻辑；
  per-engine 文件都在 SPM target 内编译且只被 `dispatch` 调用。
- **但**「真实实现」不等于「在 App 进程里端到端验证过」：App 目标没有测试靶（R-33），
  引擎行为证据来自库测试与人工运行。

## 2. 只有模型/接口、没有生产入口的能力（Q2）

| 能力 | 现状 | 证据 |
|---|---|---|
| Agent 注册与授权（registerAgent / issueGrant / revokeGrant） | 只有库 API 与测试调用；`Sources/` 内除 `AgentCapability.swift` 自身外**零构造** `AgentRecord`/`CapabilityGrant` | AgentCapability.swift:542/604/670；全仓 grep `registerAgent|issueGrant|AgentRecord\(|CapabilityGrant\(` 仅本文件命中 |
| Agent 生产执行 | 管线已装配（App:1125-1201），但所有生产 invoke 在 capability 门即被拒：`agentUnknown` | `AgentExecutionPipeline.swift:378`；无生产 Agent 记录 |
| `/api/agent/invoke`、`/api/agent/approval` | 路由存在、有测试层 E2E（`WebConsoleBindTests.swift:1518` 用测试 facade + 预置 grant），**生产不可用** | MacNodeModels.swift:5016/5020；App:3987-4001 |
| PluginRegistry / IntegrationContract | 无 App 装配（App 目标 0 命中）；插件执行按 R-36 恒拒绝 | `Sources/PopopxMacNodeApp` grep 0；P2-06 BLOCKED |
| MeshCheckpointStore | 只在测试构造，无生产实例 | `CheckpointRecoveryTests.swift:144` |
| P3 Edge Compute Mesh | 3 条路由已装配，但传输是 `UnavailableMeshTransport`（显式失败），默认 Mode 1 | App:1214-1255（:1230） |
| `morning_tv`「按计划投递」 | `scheduled` 动作存在，但仓库内无定时器调用；`tick()` 只驱动 watchdog/设备目录/IM 轮询 | Sources 普查 0 调用；App:459 仅注释、App:459-484 为 tick 实际内容 |
| iPhone 客户端 | 仓库内**没有** iPhone 代码（macOS-only 包、无 xcodeproj/UIKit）；只有 Mac 侧配对与 `NODE_CMD` 协议 | `Package.swift:4-6`；`MacNodePopopxBridge.swift:444-456`、`:677-681` |

## 3. 有 API、没有 Console UI 的路由（Q3）

`ConsoleRoute.all` 47 条（MacNodeModels.swift:5065-5079），全部有服务端处理分支
（46 个 switch case + 首页；无声明未实现）。其中 **10 条没有任何 SPA 引用**
（【零命】`ROUTE.*` 调用与路径字面量）：

`/api/health`、`/api/pairing/rotate`、`/api/engine/cancel`、`/api/config/export`、
`/api/config/import`、`/api/mesh/status`、`/api/mesh/control`、`/api/mesh/dispatch`、
`/api/agent/invoke`、`/api/agent/approval`。

另有 3 条 UI 调用不在 `ConsoleRoute` 声明内（声明漂移，但功能存在）：
`/v1/tools/{mcp,home,caldav}/status` → `PrivacyToolRoute`（`PrivacyToolEngine.swift:166-181`）。
`/v1/tools/calendar/*`、`workspace/*` 中的 proposals/summarize 也没有 UI 引用。

## 4. 缺少用户配置的功能（Q4）

| 功能 | 缺什么 | 证据 |
|---|---|---|
| Agent 管理 | 无注册/授权/撤销的 UI 与路由——生产上根本无法签发 capability | §2；ConsoleRoute 无对应条目 |
| 审批收件箱 | 有路由（POST 决定），无列表 UI、无待办入口 | R-34；`/api/agent/approval` 无 UI 引用 |
| 引擎取消 | 有 `/api/engine/cancel`，无按钮 | §3 |
| 配置导入/导出 | 路由已接线（仅 POST、bearer+回环），SPA 无控件 | R-21 |
| P3 Mesh | settings 有 `mesh` 键；3 条路由无 UI；Console「mesh」面板展示的是 **edge_compute_mesh 悬赏**（`snap.mesh`，S:4905-4921），不是 P3 网格 | S:1332-1334、S:4907-4921 |
| morning_tv 定时 | 无 UI 设置执行时刻/无定时器；「按计划」只有动作没有调度 | §2 |
| 审批参数 | 有效期 300 s、队列 32 硬编码，不可配置 | AgentApproval.swift:264/303 |
| Capability 预算 | 模型存在，但 `runsInLastHour` 无生产产出方（见 §10） | AgentCapability.swift:396 |
| 已有面板 | 引擎开关、sentinel、ark、隐私桥、hub 桥、算力、设备/策略在步骤 3–5 有真实表单（S:1322-2071） | 普查表 |

## 5. 无法恢复的任务/状态（Q5）

| 状态 | 重启后行为 | 恢复路径 | 证据 |
|---|---|---|---|
| AgentTask `queued/running` | 原样载入，**无对账**；`running` 永远 `running` | 无（设计上「恢复策略归调用方」，但没有调用方） | AgentTask.swift:132-144；`activeTasks()` 无生产读者 |
| 幂等 `inFlight` | `begin` 永远回答 `duplicateInFlight` | **无**——init 只加载，不重分类 | Idempotency.swift:298-303/349-351 |
| Scheduler 非终态记录 | 跳过 | 无；且 Agent 管线的 scheduler **不落 history**（无 `historyURL`） | EngineScheduler.swift:157-200；App:1131-1136 |
| 审批/一次性票据/助手审批 | 全部消失（内存态） | 设计决定（R-32）：旧批准不得回放 | AgentApproval.swift:274-278；OneShotApprovalGate.swift:217 |
| 算力作业 | 分类为 resumable/needsConfirmation/replayForbidden 后清空，不自动重放 | 交操作员 | ComputeManager.swift:216-235 |
| Mesh 派发 | 非终态 → `indeterminate` 并落盘；撤销 outbox 重启补投 | 有 | MeshTaskLedger.swift:116-147；MeshRuntime.swift:497/989-1017 |
| 配对挑战 / Console 会话 | 内存态，消失 | 重新发起 | NodePairing.swift:254；LocalWebConsoleServer.swift:8873-8896 |

结论：**AgentTask 与幂等 inFlight 是两处真实的恢复缺口**；算力与 Mesh 的降级是
有意的诚实兜底。

## 6. 依赖模拟数据的引擎（Q6）

**没有。** 【零命】`Engines/` 内 `fixture|mock|stub|notImplemented|TODO|FIXME|placeholder|fake`
全部 0 命中（唯一命中是 `NodeEngineProtocol.swift:150` 的散文字样）。没有静态 JSON
冒充结果，没有空实现。测试替身只存在于 `Tests/`（如 `FakeAgentEngine`），且只替换
终端引擎执行，不替换安全门。

## 7. 没有持久化的数据（Q7）

- **未持久化（重启即失）**：Agent 管线 scheduler 记录（无 history 文件）；
  `NodeSnapshot.recentResults`（MacNodeModels.swift:3123，内存环形）；
  三个审批门的待办/回执；一次性票据；管线/mesh/租约在途集合；Console 会话与
  限流计数；配对挑战。
- **已持久化**：Agent 五本账（tools/capabilities/idempotency/tasks/leases）、
  Mesh 六本（identity/pairing/nodes/dispatch/audit/revocations）、scheduler、
  compute 回执 + inflight 日志、privacy 账本、pairing devices、settings、
  updates、discover、gateway 请求审计、assistant SQLite、node.log、outbox。
  机制见 `AgentLedgerSupport.swift:201-317`（O_EXLOCK、0600、fsync、renameat、目录 fsync）。
- **纪律不一致**：`PrivacyProposalLedger.persist` 只有 `.atomic`，无 fsync/O_EXLOCK，
  写失败只计数不抛错（PrivacyProposalLedger.swift:745-763）；与加固账本标准不同级。

## 8. 重复实现（Q8）

- **账本读取样板 ×4**：`readPaywallLedger`（Paywall:454）、`readLockdownLedger`
  （PhantomSentinel:568）、`readVaultLedger`（ChronoArk:574）、`meshLedger`
  （EdgeComputeMesh:690）是同一形态的 `readJSON(...) ?? []`。
- **helper 放错文件**：`ocrText/rasterizePDF` 在 ZeroTraceStudio（:439/:477），
  被 HealthSentinel 使用；`renderWithLTX/studioRenderAnchor/studioNarrate` 在
  SoloAutopilot（:305/:449/:389），被 ZeroTrace/MorningTV/EdgeComputeMesh 使用；
  `concatVideo/hashRate/nodeSalt` 在 PhantomSentinel（:581/:595/:605），被
  ChronoArk/MorningTV/EdgeComputeMesh 使用。
- **两种「缺字段」写法**：`missingField` 包装（TenBusinessEngines.swift:883）6 处，
  直接 `ENGPayload.missing` 13 处。
- **三套审批门**：`AgentApprovalGate`、`OneShotApprovalGate`、`AssistantApprovalGate`，
  都是内存态 HMAC 门；P4 必须复用而不是再引入第四套。
- **两套密钥介质**：Keychain（`HubSecrets.swift:65,116-205`）与 `vault/` 下 0600
  文件（`ApprovalKeyFile.swift:38-39`）；审批密钥属后者。
- **多种原子写实现**：加固账本 vs `.atomic`-only（Privacy/Updates/Discover）。
- **引擎间直调**：paywall → warroom registry（Paywall:229）、solo → mesh
  （SoloAutopilot:109）——是有意复用，但耦合隐藏在被调引擎文件里。

## 9. 没有审计记录的功能（Q9）

| 面 | 是否有审计 | 证据 |
|---|---|---|
| 电话/SMP 命令 | 有：`RequestAuditLog` 行（commandId/service/action/authenticated/载荷摘要），写失败广播警告 | App:488-511；RequestAuditLog.swift:84-100 |
| Console 发起的变更请求 | **无统一审计**：Console 服务器不写 RequestAuditLog | `LocalWebConsoleServer.swift` grep `requestAudit` 0 命中 |
| settings 保存 | 只有 revision/updatedAt，无审计事件 | NodeConfiguration；`Core/` grep 0 |
| 引擎直连调用（Console/电话） | 电话有命令身份行（不含结果）；Console 无行；两者都**不产 ExecutionReceipt** | App:640/3561；回执只在 agent/compute 账本 |
| pairing revoke | 固定 `{ok:true}`，无结果核验、无审计行 | S:9430；M:4437 |
| 隐私提案 | 有（隐私账本 audit） | PrivacyProposalLedger |
| Mesh 决策 | 有哈希链（R-45：可检测不可阻止） | MeshAuditLog |
| Capability 变更 | 有审计事件（但生产无调用方） | AgentCapability.swift:706 |
| 算力作业 | 有回执账本 + inflight 日志 | ComputeReceiptLedger |
| 助手/网关请求 | 有（SQLite / JSONL） | AssistantAuditStore；RequestAuditLog |

P4 收口前需要补的三类：Console 变更审计、settings 变更审计、直连引擎调用的
执行回执（只记身份与结果，不记内容）。

## 10. 权限边界不清晰的功能（Q10）

1. **两条执行路径并存**：
   (a) 直连引擎——电话（App:640）与 Console（App:3582-3588）只验证「是谁」，
   不经过 capability/lease/tool/审批门；`phantom_sentinel` 只靠引擎内部门链
   与电话审批自保。
   (b) `AgentExecutionPipeline`——工具→租约→task 身份→capability→prepare→
   幂等预探→审批→去重→调度→引擎（AgentExecutionPipeline.swift:303-618），
   门序完整但**生产不可达**（无 Agent 记录）。
   任务书的「统一安全边界」目前是**目标态**，不是现状。
2. **预算规则失效**：`runsInLastHour` 无生产产出方，evaluator 恒收 0
   （AgentCapability.swift:396；全仓只有结构体默认值与 evaluator 引用）。
3. **bestGrant 文案漂移（P4-F13，已收口）**：基线时注释说「most recent unrevoked」，
   实现取最后一条不筛撤销（:727-729），多 grant 时最新已撤销会遮蔽更早的未撤销；
   已改为只取未撤销 grant，且无有效授权时仍由 evaluator 以 `grantRevoked`
   fail-closed 拒绝。见 §14。
4. **单一万能凭据**：Console 每启动随机 token 即全路由权限（无 scope）；电话配对键
   即全 `NODE_CMD` 面。没有按页/按动作的授权粒度。
5. **硬编码安全参数**：审批 300 s、队列 32、gateway 排空 5 s（R-27）、租约默认值等。
6. **Mesh**：Mode 1 默认、传输显式失败——边界清晰且诚实；真实网络维持 BLOCKED（R-40）。

## 11. README 声明与代码对照

- 准确：十个引擎真实实现且可从 Console/电话触达；Console 仅回环 + 每次启动随机
  token；Mesh「PARTIAL/BLOCKED」措辞；插件执行 BLOCKED。
- 不精确：
  - 「delivered on schedule」（morning_tv）——仓库内无定时器；
  - 「all 10 engines executing locally」——经 Console/电话命令路径成立；iOS
    Discover 的端到端链路不在本仓库（无 iPhone 客户端代码）；
  - Roadmap 写「v1.0 (now)」，实际已发 v1.0.3；
  - Console「mesh」面板是 `edge_compute_mesh` 悬赏面板，不是 P3 网格。
- P4 文档与 README 必须沿用「库级/进程内 vs 真实跨机」的分级措辞，禁止回退
  到「网格已可用」。

## 12. 基线计数（P4 全程对账锚点）

| 项 | 值 |
|---|---|
| 全量测试 | 954 / 0 failures（P3.1 收官） |
| 测试文件 | 81（`Tests/PopopxMacNodeTests/*.swift`） |
| Console 路由 | 47（MacNodeModels.swift:5065-5079） |
| 引擎工具 | 35（catalog NodeEngineProtocol.swift:242-301 → App:1144-1176） |
| settings 顶层键 | 29（NodeConfiguration.swift:113-147） |
| 加固账本 | 见 §7 清单 |
| CI | NOT VERIFIED（R-12） |

## 13. 审计发现（交给 P4 各阶段的输入）

| ID | 发现 | 严重度（对 P4 目标） | 去向 |
|---|---|---|---|
| P4-F01 | 直连引擎绕过统一管线（capability/lease/审批） | S2 | P4-01/P4-03/P4-12 |
| P4-F02 | Agent 管理 API 无生产入口，管线生产不可达 | S2 | P4-01 |
| P4-F03 | `runsInLastHour` 预算规则结构性失效 | S3 | P4-01/P4-03 |
| P4-F04 | 幂等 `inFlight` 无恢复，keyed 重试永久阻塞 | S3 | P4-08 |
| P4-F05 | AgentTask 无重启对账，`active` 视图留孤儿 | S3 | P4-01/P4-08 |
| P4-F06 | Console 变更无统一审计；3 端点固定 `ok:true` | S3 | P4-05/P4-09 |
| P4-F07 | 10 条路由无 UI；3 条 UI 路由未声明 | S4 | P4-05 |
| P4-F08 | 无 iPhone 客户端代码（外部依赖） | S3（P4-06 范围） | P4-06 |
| P4-F09 | morning_tv「按计划」无定时器 | S3（声明准确性） | P4-03 |
| P4-F10 | privacy 账本写入纪律弱于账本标准 | S3 | P4-08 |
| P4-F11 | 无全量备份/恢复/擦除（仅配置导出） | S3 | P4-08 |
| P4-F12 | 重复 helper/账本读取/三审批门 | S4 | 各阶段复用约束 |
| P4-F13 | `bestGrant` 注释与实现不符（fail-closed） | S4 | P4-01 |
| P4-F14 | Agent 管线 scheduler 记录不落盘 | S4 | P4-01/P4-09 |

严重度口径：S2 = 阻断 P4 目标架构或形成真实安全缺口；S3 = 功能/证据缺口，
必须在对应阶段闭合；S4 = 维护性问题。上述发现不改变 P0–P3 的既有裁决；
P4 各阶段结束时把已闭合项回填到 `UPGRADE_RISK_REGISTER.md` 的新 R 编号。

## 14. 收口记录

| 项 | 状态 | 收口证据 |
|---|---|---|
| P4-F13 | 已收口（2026-12-16） | `AgentCapabilityRegistry.bestGrant(for:)` 仅返回最新的未撤销授权；无有效授权时评估路径把最新已撤销项交给 evaluator，仍以 `grantRevoked` fail-closed 拒绝。`AgentCapabilityEvaluationTests` 覆盖单条未撤销、早未撤销+新撤销、全部撤销三场景。 |
