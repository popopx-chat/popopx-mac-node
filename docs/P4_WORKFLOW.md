# P4-02 Workflow Engine — 交付记录

日期：2026-12-08
基线：P4-01 后 988/0（`3286603` + P4-01 本地改动），全量现阶段 1034/0。
状态：**DONE（本地三绿）**；未提交（任务书 §21）；CI **NOT VERIFIED**（R-12）。

本阶段交付「工作流引擎」P4-02：工作流定义（校验、拓扑、按时区调度）、
运行记录（检查点持久化）、手动/定时触发、审批挂起与恢复、取消与超时。
执行全部走既有 `AgentExecutionPipeline`（能力评估 → 审批门 → ToolRegistry →
Scheduler），步骤 = 已注册工具 + JSON 参数，**没有第二套任务状态机**，
**不存在把任意 Swift/Shell 文本当步骤执行的路径**。

核心设计裁决：**触发器只会创建 `awaitingIdentity` 运行，从不代持租约令牌**。
定时到达（含补跑）时刻没有任何凭据，运行停住并计入报告；真正执行必须由
Owner 在控制调用中现场提供 agentId + 设备指纹 + 租约令牌，三者缺一即 400。
这使「无人值守的定时执行」在本设计中不可达 —— 这是安全边界 1/4/6 的直接
结果，不是缺陷；P4 全程 local-only，不做后台自动执行。

## 1. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Workflow/WorkflowModels.swift` | 新增 DTO：`WorkflowMissedRunPolicy`（skip/runOnce）、`WorkflowSchedule`、`WorkflowStepDefinition`（toolID + `[String: JSONValue]` 参数 + dependsOn + timeout 1–3600 s）、`WorkflowDefinition`（含服务端管理字段 `lastFiredDay`/`lastTriggeredAt`）、`WorkflowRunRecord`（绝不携带租约令牌）、`WorkflowControlRequest/Report`。 |
| `Sources/PopopxMacNode/Workflow/WorkflowValidation.swift` | 新增校验：id 字符集/长度、时区可解析、调度边界（hour 0–23、minute 0–59、weekdays ⊆ 1…7 且去重）、步骤 1–20、步骤 id 1–24 且唯一、toolID ∈ 实时 `ToolRegistry`、依赖存在/无自环/无环；`topologicalOrder`（稳定 Kahn，环 → nil）。上限：24 个定义。 |
| `Sources/PopopxMacNode/Workflow/WorkflowSchedule.swift` | 新增本地时间调度数学：`localDay`、`occurrence`（Foundation 解析 DST 缺口）、`missedDays`（61 天有界、按 weekday 过滤）、`evaluate`（当日 `lastFiredDay` 书签、新建定义不补创建前的触发、runOnce 才补跑且只补今天之前的错过日）。 |
| `Sources/PopopxMacNode/Workflow/WorkflowStore.swift` | 新增 `WorkflowStoreError` + `public actor WorkflowStore`：两份加固账本（定义/运行，schema_version 信封、损坏隔离、0600+fsync+renameat）；保存保留服务端字段；`markFired`；运行上限 128（满额时先修整最旧**已结算**运行，无可修整则拒绝）。 |
| `Sources/PopopxMacNode/Workflow/WorkflowCoordinator.swift` | 新增 `public actor WorkflowCoordinator`：verb 控制面（list/save/delete/run/resume/cancel）、`boot()`（滞留 running/waitingApproval → interrupted）、`tick(now:)`（调度只在书签推进前创建运行）、逐步执行（拓扑序、检查点跳过已成功步骤、requestID=`run.step.aN`）、审批挂起/现场恢复、超时（协调器侧竞速 + `requestRemoteCancellation`）与取消（活运行远程取消，未启动直接终态）。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `AppPaths` 增加 workflows 目录与两份文件；`ConsoleRoute.workflowControl = "/api/workflow/control"`（进入 `all`）；`NodeConsoleFacade.workflowControl` 协议方法 + 不可用默认实现。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | JS ROUTE 常量 + 分发分支：verb 白名单、每 verb 必填 id、身份三元组全有或全无（部分提供 → 400）、长度钳制（id ≤ 80、指纹/令牌 ≤ 128）、`limit` 钳 1…64。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 组合根：`WorkflowStore`（AppPaths）+ `WorkflowCoordinator` 装配，`await boot()`；60 s ticker（创建运行才发 hub notice）；facade 薄委托（非 list 变更发 hub notice）。 |
| `Tests/PopopxMacNodeTests/WorkflowTests.swift` | 新增 46 项测试（见 §6；端点 19086–19089）。 |
| `Tests/PopopxMacNodeTests/MacNodeContractTests.swift` | 路由钉 51→52（注释同步 P4-02）。 |
| `Tests/PopopxMacNodeTests/GodsEyeViewTests.swift` | `ConsoleRoute.all` 含 workflowControl 断言；计数钉 52。 |
| `Tests/PopopxMacNodeTests/ModuleErrorTaxonomyTests.swift` | 错误枚举普查 +1（`WorkflowStoreError`），钉 86。 |

## 2. 路由面（POST-only、bearer + 回环）

| 路由 | verb | 说明 |
| --- | --- | --- |
| `POST /api/workflow/control` | `list` | 定义 + 近期运行投影；`limit` 钳 1…64。 |
| | `save` | 用实时 `ToolRegistry` 校验定义；问题随报告返回（`validation`），不落库。 |
| | `delete` | 删除定义；既有运行记录保留（历史不可篡改）。 |
| | `run` | 手动触发：创建运行；身份完整则立即执行，否则停 `awaitingIdentity`。 |
| | `resume` | 仅 `awaitingIdentity`/`interrupted`/`waitingApproval` 可恢复；已结算 → `ok:false`。身份必须现场提供。 |
| | `cancel` | 活运行 → 远程取消当前 requestID；等待审批 → 逐步骤远程取消；未启动 → 直接终态。 |

401（匿名）、405（GET）、400（编造 verb/部分身份/超长字段）均有测试。
页面侧无新 UI（P4-05 的 Workflows 页将消费此路由）。

## 3. 安全边界映射（P4_SECURITY_BOUNDARIES 14 条）

1. **默认拒绝未授权**：路由 401/405/400 测试齐备；coordinador 无任何匿名入口。
2. **发现设备 ≠ 信任设备**：定义与调度不携带任何信任；执行身份每次现场三件套。
3. **注册 Tool ≠ 允许执行**：步骤 toolID 必须已注册（保存时 + 管线执行时双重），
   能力评估与审批仍由管线逐次执行。
4. **Agent 不能自我扩权**：工作流只能**受限地组合**既有已授权工具；步骤参数是
   JSON 而不是代码，管线对每步单独做能力/预算/审批评估。
5. **高风险必须过审批**：敏感/破坏性工具步骤按既有规则挂起 `waitingApproval`；
   多步多审批是真实语义（测试：两次挂起、两次批准）。
6. **审批核销再验证**：活动中的恢复**复用同一 requestID** 走既有审批回执核销
   （绑定/参数/版本/租约逐项复核）；重启后（`interrupted`）恢复**换新 requestID**
   （attempt+1），能力+审批重新评估（R-42）。
7. **远程请求不能绕过本地授权**：令牌只在控制调用内存在，身份不完整即 400；
   定时器无凭据可代持。
8. **无任意代码执行**：步骤 = 工具 id + JSON 参数；非法 toolID/依赖/环在保存时拒绝，
   管线在运行时再拒。
9. **无 Mock 假接口**：执行、审批、取消、超时全部走真实管线；超时由协调器侧
   竞速 + 远程取消真实实现，测试注入 100 ms sleeper 驱动。
10. **发送成功 ≠ 执行成功**：运行状态如实投影 completed/waitingApproval/
    deduplicated 结局；步骤回执来自管线，不合成「成功」。
11. **不声称 exactly-once**：恢复按检查点跳过已成功步骤，但不承诺恰一次
    （崩溃窗口内的重放语义与 R-42 一致）。
12. **不记录私钥/长期令牌/敏感内容**：持久化文档只有定义与运行记录；
    `leaseToken` 仅出现在控制调用入参（grep 验证：Store/Models 文档字段无 token）。
13. **P2-06 插件执行**：未触碰，保持 BLOCKED。
14. **Mesh 真实网络执行**：未触碰，保持 BLOCKED（R-40）。

## 4. 调度语义（以 Foundation 实测钉死）

- 契约 = **每个本地日至多一次触发**，由持久化 `lastFiredDay` 书签保证；
  tick 风暴不可能铸造重复运行（书签在同一事务内推进）。
- 春季前跳（America/Los_Angeles 2026-03-08 02:30 不存在）：Foundation 解析为
  03:30 本地（10:30Z）并触发一次；10:45Z 不再触发（同日书签）。测试以
  `createdAt` 早于当日 occurrence 消除「新建定义跳过」规则的影响。
- 秋季回拨（2026-11-01 01:30 出现两次）：08:45Z（第一次 01:30 PDT）触发；
  09:30Z（第二次 01:30 PST）同日被书签挡住。契约成立。
- 补跑仅对 `runOnce` 且只针对**今天之前**错过的日子；`scheduledFor` 取最近的
  匹配日（14 天回溯，覆盖全部 weekday 形态）；`missedDays` 61 天上限。
- 新建定义在当天 occurrence 之后创建 → 等明天（`definition.lastFiredDay == nil
  && createdAt > occurrence` → notDue），不补创建之前的触发。

## 5. 检查点 / 恢复（R-42）

- 每个步骤终态立即持久化（`WorkflowStepRecord` 含回执、状态、失败因）。
- `boot()` 一次性：滞留 `running`/`waitingApproval` 的运行 → `interrupted`
  （原因注明恢复需要重新授权），步骤状态原样保留供审计。
- `resume`（interrupted / awaitingIdentity）：从第一个非成功步骤继续，已完成
  步骤带回执跳过；新 requestID（attempt+1）→ 能力/审批/预算重新评估。
- 取消：`cancelled` 运行与未成功步骤全部落 `cancelled`；活请求走
  `requestRemoteCancellation`（调度器 cancel + 引擎 cancel），测试用挂起引擎
  验证真实干预路径。
- 超时：步骤级 `timeoutSeconds`（1–3600）由协调器与 sleeper 竞速，超时即远程
  取消并合成 `executionTimedOut`（即使排水中的 invoke 返回他因，超时定性不丢）。

## 6. 测试（新增 46，恒等式 988 + 46 = 1034）

`WorkflowTests`（真实 registry/tools/task store/approval gate/dedup/pipeline，
引擎为既有 `FakeAgentEngine`；工具 = 目录中的 briefing/negotiation_prompt）：

- 校验（10）：合法定义；缺步骤；未知工具；重复步骤 id；依赖环；自环；未知依赖；
  时区非法；调度越界；weekday 去重。
- 拓扑（2）：稳定 Kahn 顺序（`["a","d","b","c"]` —— 就绪队列按 steps 数组序）；
  环 → nil。
- 调度（10）：当日未到点/到点；书签挡同日；新建定义不补创建前；春季前跳单次触发；
  秋季回拨单次触发；weekday 过滤（周一/周二两个方向）；`missedDays` 计数（=4）；
  runOnce 补跑取最近匹配日；skip 策略不补跑。
- 存储（5）：定义/运行往返；更新保留 createdAt/lastFiredDay/lastTriggeredAt；
  检查点跨 reload；24 上限；128 运行上限时已结算可修整、无已结算则拒。
- 手动执行（8）：两步 E2E（briefing → negotiation_prompt，动作序列留证）；
  执行序 = 拓扑序；步骤失败 → 后续 skipped；审批挂起→批准→恢复→第二个敏感步骤
  再挂起→再批准→succeeded（两次回执核销）；再挂起 attempt 不变；身份不全停
  awaitingIdentity；挂起引擎 + 取消（真实远程取消）；挂起引擎 + 100 ms 超时
  （timedOut 定性）。
- 恢复（3）：boot 滞留 → interrupted；resume 只重跑未完成步骤且 attempt 递增、
  已完成步骤回执保留；已结算 resume 拒绝。
- 调度触发（4）：tick 创建 awaitingIdentity 运行；同日二次 tick 不重复；
  runOnce 补跑 trigger=.missed；书签随成功创建推进。
- 路由（4）：401；GET 405；部分身份 + 编造输入 400；端口 19086–19089 全链路
  往返（list/save/run/resume 真实 HTTP）。

页面/契约门（既有机制覆盖新代码）：ROUTE 字面量 ⊆ `ConsoleRoute.all` 钉 52、
`node --check` 全脚本、错误枚举普查钉 86。本阶段无新 i18n key（无新 UI），
`ConsoleLocalizationTests` 5 项随全量保持绿。

## 7. 验证记录（2026-12-08）

| 门 | 结果 |
| --- | --- |
| `swift build --build-tests` | RC=0，Build complete |
| `swift build` | RC=0，Build complete（新增文件 0 warning） |
| `swift test` | RC=0，`Executed 1034 tests, with 0 failures (0 unexpected)` |
| 令牌落盘普查 | 持久化文档无 `leaseToken` 字段（仅控制入参） |

## 8. 明确未验证 / 遗留

- **CI：NOT VERIFIED**（R-12；本地三绿是唯一证据）。
- **App 60 s ticker 无直接单测**（`PopopxMacNodeApp` 无测试 target，R-33）；
  调度逻辑本体由 `tick(now:)` 的 4 项测试覆盖，App 只是驱动循环。
- **无控制台 UI**：Workflows 页属 P4-05（Console 2.0）；本阶段只有路由。
- **无人值守执行不可达是设计强制的**（awaitingIdentity），不是缺口。
- 运行记录修整策略（128 上限修整最旧已结算）在下游如有审计保留需求归 P4-08/P4-09。
- README（en/zh-CN）锁步更新在 P4 收口统一执行（本阶段只更新本文件与
  `UPGRADE_IMPLEMENTATION_PLAN.md` 头注）。
