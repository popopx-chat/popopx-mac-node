# P4 产品架构 — 目标态与复用边界

日期：2026-12-08
依据：`P4_BASELINE_AUDIT.md`（现状）、P4 任务书 §1.2/§1.3、P0–P3.1 既有实现。
本文定义 P4 的目标调用链、模块边界与「必须复用/禁止新建」的组件清单。

## 1. 目标调用链（任务书 §1，逐跳映射到代码）

```
iPhone / Local Web Console
        │  (SMP/XFTP 或 回环 HTTP，身份认证)
        ▼
MacNode API            NodeConsole facade + LocalWebConsoleServer（47 路由）
        ▼
Agent Runtime          AgentExecutionPipeline（唯一编排器）
        ▼
Capability Evaluation  CapabilityEvaluator（14 项有序检查）
        ▼
Approval Gate          AgentApprovalGate（一次性 HMAC 回执）
        ▼
ToolRegistry           35 个 engine.<kind>.<action>（App:1144-1176 注册）
        ▼
EngineScheduler        EngineScheduler / CommandGateway（并发与超时）
        ▼
10 Engines             TenBusinessEngines.dispatch
        ▼
Execution Receipt      DeduplicationStore.finish → ledger/agent-idempotency.json
        ▼
Audit / History / Notifications
```

现状差距（审计 §10）：直连引擎路径（App:640、App:3582-3588）只验证身份，
不经过 Capability/Approval；Agent 路径门序完整但生产不可达（无 Agent 记录）。
**P4 的架构任务是把入口收敛到上图，而不是另建一套。**

## 2. 参与者模型（两种 principal，一张门链）

| Principal | 身份凭据 | 授权模型 | 审批要求 |
|---|---|---|---|
| 机主（Owner） | Console 每次启动随机 token / 一次性交换码 Cookie；iPhone 配对公钥白名单 | 全路由（现有）→ P4 后按页面/动作收窄 | 高风险动作（破坏性/物理副作用）必须一次性审批 |
| Agent / Workflow | `AgentRecord` + `CapabilityGrant`（设备指纹、租约绑定、版本、文件/网络范围、操作/引擎/工具白名单、预算） | 默认拒绝，operator 签发 | `requiresOwnerApproval` 或策略要求时 |

两条原则：

1. **Owner 的直连动作不是「已统一」，而是「已认证」**。P4 必须给直连的
   高风险动作套上与 Agent 相同的审批门（`phantom_sentinel` 已有引擎内部门链，
   保留；新增动作一律走审批）。
2. **Agent 不能自我扩权**：注册/签发/撤销只能来自 Console 界面（P4-01），
   每次变更写审计；Agent 自身无 `registerAgent/issueGrant` 调用面。

## 3. 复用清单（禁止重建）

| 组件 | 位置 | P4 用法 |
|---|---|---|
| `AgentExecutionPipeline` | Agent/AgentExecutionPipeline.swift:221 | 所有 Agent/Workflow 步骤的唯一执行器；不新增第二套门链 |
| `CapabilityEvaluator` / `CapabilityRegistry` | Agent/AgentCapability.swift:341/475 | 授权判定与账本；补 `runsInLastHour` 产出方 |
| `AgentApprovalGate` | Agent/AgentApproval.swift:261 | 审批唯一实现；UI 只传递提案/决定，服务端重新核验 |
| `ToolRegistry` | Agent/ToolRegistry.swift:413 | 工具唯一注册表；Workflow 步骤只能引用已注册工具 ID |
| `EngineScheduler` / `CommandGateway` | Scheduler/ | 并发/超时/记录；Workflow 每步复用 engine 执行，不新建调度器 |
| `AgentTask` + `AgentTaskStore` | Agent/AgentTask.swift:28/118 | 任务的唯一状态机；Workflow 每步对应一个 AgentTask |
| `DeduplicationStore` + `ExecutionReceipt` | Agent/Idempotency.swift | 回执与幂等唯一账本 |
| `RequestAuditLog` | Core/RequestAuditLog.swift | 请求身份审计；P4 扩展到 Console 变更 |
| `EngineCapabilityCatalog` | Engines/EngineProtocol/NodeEngineProtocol.swift:242 | 引擎动作/工具/风险声明的唯一目录 |
| `SettingsStore` / `NodeConfiguration` | Models/MacNodeModels.swift:3658 | 唯一配置面；P4 新键走同一 schema_version |
| `NodeHealth` / `HealthSnapshot` | Health/NodeHealth.swift | 健康投影；P4-09 扩指标，不做第二套健康源 |
| `MeshRuntime` | Mesh/MeshRuntime.swift | 仅 Discovery/管理；传输保持 `UnavailableMeshTransport` |

**禁止**：新的 Capability/Approval/Task/Scheduler/Audit 框架；新的任务状态机；
把业务逻辑继续写进 `TenBusinessEngines.swift`（该文件只保留 actor 与 plumbing）。

## 4. 模块布局（P4 新增目录）

```
Sources/PopopxMacNode/
  Workspace/     # P4-01：Agent 管理、任务中心、审批收件箱、模板
  Workflow/      # P4-02：定义、DAG 校验、协调器、检查点
  Knowledge/     # P4-04：本地知识库与检索
  Metrics/       # P4-09：计数器与快照
  Backup/        # P4-08：备份清单、恢复、擦除
Sources/PopopxMacNodeApp/   # 仅装配与菜单栏，不承载业务逻辑
Tests/PopopxMacNodeTests/   # 每模块独立测试文件（不得覆盖既有文件）
```

引擎相关改动留在 `Engines/` 的 per-engine 文件；共享 helper 收敛到
`Engines/Support/`（修正审计 §8 的错位）。

## 5. Workflow 与 AgentTask 的兼容规则（P4-02）

- `WorkflowDefinition`（声明）与 `WorkflowRun`（编排记录）是新类型；**步骤执行
  必须创建一个 AgentTask 并经 `AgentExecutionPipeline.invoke` 运行**，不得直接
  调引擎、不得绕过 capability/审批/去重。
- `WorkflowRun` 的状态映射到既有终态语义：`succeeded/failed/cancelled/timedOut`；
  步骤级状态以 AgentTask 为准，WorkflowRun 只聚合。
- 调度：定义中的时间触发由一个协调器（actor）发起；每步仍用 `EngineScheduler`
  执行。禁止另建并发执行器。
- 步骤只能引用 `ToolRegistry` 中已注册的工具 ID；参数是数据，不是代码；
  不允许任意 Swift/Shell 文本（任务书 §1.3）。
- 检查点：每步终态后持久化 `WorkflowRun` 快照（复用加固账本纪律）；恢复必须
  重新过 capability/审批（沿用 R-42 的「恢复=重授权」原则）。
- 时区：定义携带 IANA 时区；以当地时间的日历规则计算下一次触发，DST 前后
  有测试（春季跳过、秋季重复）。

## 6. 数据模型新增（P4 全期）

| 类型 | 用途 | 持久化 |
|---|---|---|
| `AgentRecord`/`CapabilityGrant`（既有） | Agent 授权 | `ledger/agent-capabilities.json` |
| `WorkflowDefinition` | 步骤/依赖/触发/时区 | `workflows/definitions.json`（新，schema_version） |
| `WorkflowRun` | 编排聚合与检查点 | `workflows/runs.json`（新，加固账本） |
| `KnowledgeCollection`/`Document` | 本地知识 | `knowledge/`（新，P4-04） |
| `NotificationRecord` | 本地通知历史 | `notifications.json`（新，P4-07） |
| `MetricSnapshot` | 计数器快照 | `metrics/snapshots.json`（新，P4-09） |
| `BackupManifest` | 备份清单与哈希 | 备份目录内（P4-08） |

所有新账本沿用 `AgentJSONLedger` 的加固纪律（O_EXLOCK、0600、fsync、renameat、
损坏隔离、未来 schema 只读）；禁止只用 `.atomic`（审计 §7 的 P4-F10）。

## 7. Console 2.0 架构（P4-05）

- 仍是单文档 + 既有 `ConsoleGlass.generated.swift` 设计资产；不引入前端框架依赖。
- 13 页：Overview、Agents、Tasks、Approvals、Workflows、Engines、Knowledge、
  Devices/Pairing、Mesh（Discovery Only）、Health/Metrics、Logs/Audit、Settings、
  Backup/Diagnostics。每页只调用真实路由；空态/错误态/执行态/取消态必须存在。
- 认证保持：bearer（`X-PPX-Token`）或一次性交换码 Cookie；Host/Origin 回环校验；
  变更仅 POST；P4 增加 CSRF 双提交令牌与 CSP 收紧。
- 修复审计 §9：Console 变更写统一审计；`install/start|cancel`、`pairing/revoke`
  返回真实结果而不是固定 `ok:true`。

## 8. iPhone 控制（P4-06）

- 仓库内没有 iPhone 客户端代码（审计 §2）；P4-06 只交付 **Mac 侧**：
  `NODE_CMD` 处理器、配对/鉴权、SMP/XFTP 复用、协议文档与测试。
- iPhone 绑定到 Mac 的授权：配对公钥白名单 + 设备指纹；远程请求不得绕过本地
  授权（Mesh 目标端已有的「本地重验」原则同样适用）。
- 外部 iOS 客户端不在本仓库，任何「iPhone 端已可用」的表述必须注明依赖外部仓库
  与真机验证（NOT VERIFIED，除非拿到设备证据）。

## 9. 通知、备份、可观测（P4-07/08/09）

- 通知：本地 `UserNotifications`，无远程推送、无云；类别/静音/保留策略；通知内容
  不含密钥、token 或用户敏感内容。
- 备份：清单覆盖全部加固账本与配置；密钥/token/Keychain 条目**排除**；
  恢复前校验哈希与 schema，恢复后可跑 `audit-verify`；擦除按数据类分项。
- 指标：`task_total`、`task_failed`、`task_cancelled`、`workflow_execution_count`、
  `approval_pending`、`scheduler_queue_depth`、`engine_invocation_total` 等；
  数值/枚举/URL 主机名之外不序列化（沿用 NodeHealth 的脱敏约束，R-22）。

## 10. 明确不做 / 保持 BLOCKED

| 项 | 状态 | 依据 |
|---|---|---|
| Mesh 真实网络执行 | BLOCKED（R-40） | 传输不可用；Discovery Only |
| 插件执行 | BLOCKED（R-36） | `PluginRegistry.executionVerdict` 恒拒绝 |
| 任意代码执行（Swift/Shell 步骤） | 永不 | 任务书 §1.2；Workflow 只引用注册工具 |
| exactly-once | 永不宣称 | per-target 语义（R-38） |
| 云账户/遥测/远程推送 | 永不 | 零云边界 |
| 第四套审批/任务/调度框架 | 永不 | §3 复用清单 |

## 11. 架构验收（每个 P4 阶段都要过）

1. 新执行路径的唯一入口是 `AgentExecutionPipeline` 或显式标注的 Owner 直连路径；
2. 所有危险动作经过审批门，审批在服务端重新核验（UI 不能模拟成功）；
3. 所有新状态有终态、取消、超时；所有新错误进入既有分类表；
4. 所有新账本过加固纪律与损坏/未来 schema 测试；
5. 所有新路由有未授权访问测试；所有新页面只有真实数据；
6. `swift build --build-tests` / `swift build` / `swift test` 三绿，计数恒等式成立；
7. 不新增第三方依赖；不改变 P0–P3.1 的安全语义。
