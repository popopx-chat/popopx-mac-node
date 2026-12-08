# P4-01 Agent Workspace — 交付记录

日期：2026-12-08
基线：`3286603`（P3.1），全量 954/0。
状态：**DONE（本地三绿）**；未提交（任务书 §21）；CI **NOT VERIFIED**（R-12）。

本阶段把 P2 的 Agent 管线接到生产面：Agent 注册与生命周期、能力授权签发/吊销、
任务中心、审批收件箱、10 个任务模板，以及控制台「Agent 工作台」面板。
所有执行仍走既有 `AgentExecutionPipeline` 的 13 道门，没有第二套状态机，
没有页面侧的回执或令牌留存。

## 1. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Workspace/AgentWorkspaceService.swift` | 新增 actor：registry/grant 控制、任务中心投影、模板目录过滤。组合既有 `AgentCapabilityRegistry`/`ToolRegistry`/`AgentTaskStore`，从不评估能力、从不执行。 |
| `Sources/PopopxMacNode/Agent/AgentTaskTemplates.swift` | 新增 `AgentTaskCatalog`：恰好 10 个模板（数据，不是权限）。 |
| `Sources/PopopxMacNode/Agent/AgentTask.swift` | `AgentTaskStore.runsInLastHour(agentID:excludingRequestID:now:)`：按持久化任务记录的滚动小时窗计数（P4-F03）。 |
| `Sources/PopopxMacNode/Agent/AgentExecutionPipeline.swift` | 能力评估传入真实 `runsInLastHour`，排除调用方自己的 requestID（审批重放不重复消耗预算）。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | 4 条路由常量 + DTO（`AgentRegistryEntry`、`AgentGrantEntry`、`AgentTaskEntry`、`AgentTaskTemplate` 及请求/报告）+ `NodeConsoleFacade` 四个方法（含 `.unavailable` 默认）。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | 4 个路由分发分支（字段边界全部在路由内钳制）；工作台面板 markup、JS、i18n（77 个新 key × zh/en）。 |
| `Sources/PopopxMacNode/WebConsole/ConsoleTranslations.swift` | pt-BR / ko / ar 三个目录各 +77 行，与英文基表逐 key 对齐。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 组合根：`AgentWorkspaceService` 装配；facade 四个方法薄委托；非 list 变更向 hub 发布通知。 |
| `Tests/PopopxMacNodeTests/AgentWorkspaceTests.swift` | 新增 34 项测试（见 §6）。 |
| `Tests/PopopxMacNodeTests/MacNodeContractTests.swift` | 路由钉 47→51（注释同步）。 |
| `Tests/PopopxMacNodeTests/GodsEyeViewTests.swift` | 页面包含 4 条新路由断言 + `ConsoleRoute.all.count == 51`。 |

## 2. 路由面（全部 POST-only、bearer + 回环）

| 路由 | verb | 说明 |
| --- | --- | --- |
| `POST /api/agent/registry` | `list` / `register` / `suspend` / `activate` / `revoke` | 每次变更走 registry 的审计写路径（source `console`）；`register` 需 1–80 字符 id 与 name。 |
| `POST /api/agent/grant` | `list` / `issue` / `revoke` | `issue` 校验引擎 ∈ `EngineKind`、工具 ∈ 实时 `ToolRegistry`，且工具声明的引擎必须已被授权；高风险工具自动进入 `requiresOwnerApprovalFor`。 |
| `POST /api/agent/tasks` | `list`（其余 verb → 400） | 只读投影；`limit` 钳制 1…`AgentTaskStore.taskLimit`。 |
| `POST /api/agent/templates` | （无 body） | 返回与实时注册工具相交的模板目录。 |

回执面沿用既有 `POST /api/agent/approval`（list/approve/deny）；执行面沿用
`POST /api/agent/invoke`。新路由均无 GET 语义，`allows()` 默认拒绝非 POST。

## 3. 安全边界映射（P4_SECURITY_BOUNDARIES 14 条）

1. **默认拒绝未授权**：四条路由 401（匿名）、405（GET）、400（编造 verb）均有测试。
2. **发现设备 ≠ 信任设备**：注册只是台账记录；可执行性只来自 grant。
3. **注册 Tool ≠ 允许执行**：grant 的工具白名单 + 引擎白名单由服务端复核。
4. **Agent 不能自我扩权**：签发/吊销只有 Console（Owner）路径；Agent 无写面。
5. **高风险必须过审批**：`descriptor.risk.requiresOwnerApproval` 在签发时写入
   `requiresOwnerApprovalFor`；评估器对 operation/tool 命中即产生审批待办。
6. **审批核销再验证**：批准只登记服务端一次性回执（300 s）；页面只持有 requestId，
   回执由管线在重放时核销（绑定/参数/版本/租约逐项复核）。UI 不置「已批准」。
7–14. 无任意代码执行、无 Mock 伪装、发送成功 ≠ 执行成功（模板执行回报
   `waitingApproval`/`completed`/幂等重放三种真实结局）、不声明 exactly-once、
   不记录令牌/私钥/敏感内容；P2-06 插件与 P3 mesh 网络执行保持 BLOCKED。

## 4. P4-F03 关闭（预算规则接真实计数）

- 旧状：`CapabilityRequest.runsInLastHour` 无生产方，`maxRunsPerHour` 结构性失效。
- 现：`AgentTaskStore.runsInLastHour` 从持久化任务记录统计滚动 1 小时窗，
  每次能力评估实时传入；排除调用方自身 requestID —— 同一 requestID 的
  审批重放不重复消耗预算，其余调用正常计数。
- 判别性测试：无审批时第二跑 `capabilityDenied(.budgetExhausted)`；
  `maxRunsPerHour=1` 下「等待审批 → 批准 → 同一 requestID 重放」成功完成。
- 口径说明（与路线图措辞的差异）：预算按 **agent** 统计其全部已授权工具，
  而不是 agent+tool 分桶 —— `AgentResourceBudget` 的语义就是每 grant（每 agent）
  的每小时上限，按 agent 计数与之对齐且更保守；没有新增独立账本。

## 5. P4-F05 可见性部分

任务中心对「本进程启动前创建、仍未终态」的任务标注 `needsAttention`
（`AgentTaskEntry(record:bootAt:)`）。恢复策略（自动判定/人工收口流程）仍属 P4-08，
本阶段不自动改任何任务状态。

## 6. 测试（新增 34，恒等式 954 + 34 = 988）

`AgentWorkspaceTests`（真实 registry/tool store/task store/pipeline/approval gate，
仅引擎为既有 `FakeAgentEngine`）：

- 模板（8）：恰好 10 个；id/tool 唯一；全部绑定 35 工具目录中的已注册工具；
  无 destructive/lockdown 绑定；风险级别与工具分类一致；目录按可用工具过滤；
  必填参数非空；中英标题/摘要齐全。
- Agent 管理（8）：注册；重复注册拒绝；暂停/恢复/吊销状态机；未知引擎/未注册工具
  拒绝；工具缺引擎声明拒绝；暂停 agent 的 grant 拒绝。
- 任务中心（6）：新近在后；agent 过滤；limit 钳制；变更 verb 拒绝；
  `needsAttention` 工厂（boot 前 running/waitingApproval 标注、boot 后不标、
  succeeded 不标）；完成记录携带 approvalRequestID/executionID/finishedAt。
- 预算（8）：滚动窗跨 `TestClock` 推进；排除自身 request；跨 reload 生效；
  管线内预算拒绝；审批重放不重复耗尽；签发的高风险工具进入审批清单且
  capabilityVersion 递增；只读 grant 不强制审批；吊销后执行被拒。
- 路由（4）：四条 401；GET 405；编造 verb 400；端口 19084 全链路 E2E
  （模板 10 → 注册 → 签发（7 次/时 + 审批清单）→ invoke 挂起 → 既有审批路由
  批准 → 同 requestID 重放 completed → 任务中心显示 succeeded/needsAttention=false）。

页面侧门（既有机制覆盖新代码）：`testConsoleScriptParsesAsJavaScript`
（node --check 整个内联脚本，含全部新 JS）、
`testConsoleCatalogCoversEveryReferencedKey`（新 key 全部声明）、
`testInlineConsoleHandlersExistOnTheExportedObject`（`PPX.wsRefresh/wsRegister/wsIssueGrant`）、
`testConsoleRoutesAreUniqueAndWellFormed`（ROUTE 字面量 ⊆ `ConsoleRoute.all`，钉 51）。
`ConsoleLocalizationTests` 5 项全绿（三目录各 1123 行，逐 key 对齐、脚本检查、
占位符/技术词保留）。

## 7. 控制台面板（Agent 工作台）

- 位置：Step 3 面板流，Agent 租约卡之后；渲染挂入 `renderStep5()`。
- 状态：懒加载（badge `—`）→ 就绪/待审批 badge；各区空态；错误走 toast；
  所有按钮只调真实路由，无假按钮。
- 执行身份：Agent / 设备指纹 / 租约令牌（password 输入，只在内存表单，不写
  localStorage，不随快照传输）；缺失时执行按钮给出提示而不是假装成功。
- 模板行：仅渲染必填参数输入；风险标签按目录数据；执行结果三种真实结局
  （进入审批队列 / 完成 + taskId / 幂等重放）分别提示。
- 工具勾选来源 = 模板目录 ∩ 实时 registry（页面的可见窗口）；勾选工具自动勾选
  其声明的引擎（服务端仍复核）；不在模板目录中的工具只能经 API 授权。

## 8. 验证记录（2026-12-08）

| 门 | 结果 |
| --- | --- |
| `swift build --build-tests` | RC=0，Build complete |
| `swift build`（App） | RC=0，Build complete，0 warnings |
| `swift test` | RC=0，`Executed 988 tests, with 0 failures (0 unexpected)` |
| `node --check`（内联脚本独立复检） | RC=0 |
| i18n 声明/引用普查（离线复刻） | missing = [] |

## 9. 明确未验证 / 遗留

- **CI：NOT VERIFIED**（R-12；本地三绿是唯一证据）。
- **无浏览器级点击验证**：`PopopxMacNodeApp` 无测试 target（R-33），面板行为
  由路由 E2E + JS 语法门 + i18n/导出普查覆盖；真实浏览器交互未在本阶段执行。
- App facade 四个委托方法只参与编译（无直接单测）；业务逻辑全部在库内
  `AgentWorkspaceService`，已被 34 项测试覆盖。
- 审计事件：变更经 registry/ledger 审计写路径（source `console`）并发布 hub
  通知；未新增独立的类型化审计事件枚举（与路线图措辞的差异，如后续需要
  专门事件流归入 P4-09 可观测性）。
- 恢复策略（needsAttention 之后怎么办）在 P4-08。
- README（en/zh-CN）面向发布口径，P4 全程 local-only，锁步更新在阶段收口时
  统一执行（本阶段只更新本文件与 `UPGRADE_IMPLEMENTATION_PLAN.md` 头注）。
