# P4 功能路线图 — Productization & Large-Scale Feature Expansion

日期：2026-12-08
基线：`3286603`（P3.1），全量 954/0。任务书：P4 §1–§22。
审计输入：`P4_BASELINE_AUDIT.md`（P4-F01…F14）。
架构约束：`P4_PRODUCT_ARCHITECTURE.md`。
安全边界：`P4_SECURITY_BOUNDARIES.md`。

## 0. 全局规则（每阶段强制）

1. **计数恒等式**：`954 + 新增 − 明确删除 = 当前全量`；不得覆盖既有测试文件、
   不得删除失败用例、不得放宽断言；测试类名全模块唯一（R-48 门）。
2. **三道门**：`swift build --build-tests`、`swift build`（App）、`swift test`
   全部 exit 0；warnings 不高于基线（0 新警告）。
3. **每个新路由**：未授权 401/403 测试、方法限制测试、回环/Host/Origin 测试。
4. **每个新页面**：加载/空/错误/权限/执行/取消态；只用真实 API；无假按钮。
5. **每个新账本**：schema_version、原子写 + fsync、损坏隔离、未来版本只读、
   跨重启测试。
6. **每个新错误**：进入 `ModuleErrorTaxonomyTests` 的枚举普查与分类样本表。
7. **文档锁步**：README（en/zh-CN）与 `UPGRADE_IMPLEMENTATION_PLAN.md`、
   `UPGRADE_RISK_REGISTER.md` 同阶段更新；新 R 编号登记 P4 发现。
8. **CI**：本地三绿为交付门槛；CI 结论在 R-12 解除前一律写 **NOT VERIFIED**。
9. **不进 Git**：P4 全程不提交 commit（任务书 §21）。
10. **措辞纪律**：进程内 ≠ 跨机；库级 ≠ 运行时；发送成功 ≠ 执行成功；
    永不写 exactly-once。

阶段完成顺序与依赖：

```
P4-00 审计 ──► B P4-01 Agent Workspace ──► C P4-02 Workflow ──► E P4-05 Console 2.0
     │                 │                          │
     ├──► D P4-03 引擎产品化（可与 B/C 并行，但模板依赖 B 的授权面）
     ├──► F P4-04 知识库（依赖 C 的执行面）
     ├──► G P4-06 iPhone（Mac 侧，依赖 B 的授权面）
     └──► H P4-07/08/09（通知/备份/可观测，横切）
I P4-10/11/12（开发平台/性能/安全审计）在功能面收口后执行
```

---

## B · P4-01 Agent Workspace（Agent 管理 + 任务中心 + 审批收件箱 + 10 模板）

**目标**：让 P2 的 Agent 管线在生产可用；所有 Agent 操作有 UI、有审计、有授权。

交付：

1. **Agent 管理**：`registerAgent/suspend/revoke`、`issueGrant/revokeGrant` 的
   Console 路由 + 页面。路由仅 POST、bearer+回环、写审计（新审计事件
   `agent.registered|grant.issued|grant.revoked|agent.suspended`）。
2. **任务中心**：读 `AgentTaskStore`（`allTasks/recent/task(requestID:)`），
   显示状态、时间线、失败原因、回执摘要；不提供「修改状态」按钮。
3. **审批收件箱**：列 `AgentApprovalGate` 待办；批准/拒绝走既有
   `POST /api/agent/approval`；服务端在核销时重新校验（绑定/参数/版本/租约）；
   UI 不得直接置「已批准」。
4. **10 个模板**（每模板 = 一个注册工具 + 安全默认参数 + 明确风险级别）：
   `shadow_cos.briefing`、`morning_tv.digest`、`zerotrace_studio.strip`、
   `zero_trust_warroom.trace`、`solo_autopilot.script`、`health_sentinel.binaural`、
   `chrono_ark.list`、`creator_paywall_hub.status`、`edge_compute_mesh.status`、
   `phantom_sentinel.status`。模板只填表单，执行仍走管线；`lockdown` 不提供模板。
5. **补 P4-F03**：为 `runsInLastHour` 提供真实计数器（按 agent+tool 的滚动小时窗，
   存于 capability 账本或独立加固账本），传入 `CapabilityRequest`。
6. **补 P4-F05 的可见性部分**：任务中心显示重启残留的非终态任务并标注
   「needs attention」（恢复策略仍在 P4-08）。

验收：

- 生产路径：Console 注册 Agent → 签发 grant → 模板执行 → 审批 → 任务完成 →
  回执可在任务中心查到；测试用真实 `AgentExecutionPipeline`（沿用
  `WebConsoleBindTests.PipelineRouteFacade` 模式，不 mock 安全门）。
- 负控制：未授权 401；无 grant 403（`agentUnknown`/`grantMissing`）；
  跨 agent/超范围/超预算拒绝；审批过期/重放拒绝。
- 测试新增目标：≥ 30 项（agent 管理 8、任务中心 6、审批 8、模板 8）。
- 不新增第二套任务状态机；`AgentTask` 状态集不变。

## C · P4-02 Local Automation Workflow

**目标**：本地 DAG 工作流，步骤限定为注册工具，带检查点与调度。

交付：

1. `WorkflowDefinition` JSON schema：`id/name/timezone/trigger(steps[])`；
   步骤 `{id, toolID, params, dependsOn[], timeoutSeconds, approval?}`；
   DAG 校验（环、未知工具、重复 id、步数上限）。
2. `WorkflowCoordinator` actor：按依赖拓扑执行；每步创建 AgentTask 并经管线；
   失败/取消/超时传播到 run；取消调用引擎取消路径（`/api/engine/cancel` 的
   服务端实现）。
3. 持久化：`workflows/definitions.json`、`workflows/runs.json`（加固账本）；
   每步终态后写检查点；恢复时必须重新过 capability/审批（R-42 原则）。
4. 调度：时间触发仅支持 IANA 时区 + 本地日历语义；DST 测试（春季跳过、
   秋季重复）；停机错过的触发按策略 `skip|runOnce`（用户可选）。
5. 禁止：任意 Swift/Shell 步骤；步骤不得引用未注册工具；不得直接调引擎。

验收：

- 单元：DAG 校验、拓扑序、环拒绝、未知工具拒绝；时区/DST；检查点恢复重授权。
- 集成：真实管线 + 真实工具（测试种子）；两步 DAG 成功；中途失败 → run=failed
  且已完成步骤回执保留；取消 → 运行步骤取消、后续步骤 cancelled。
- 测试新增目标：≥ 28 项。
- 文档：`P4_WORKFLOW.md`（新）。

## D · P4-03 十个引擎产品化（每引擎独立验收）

**目标**：每个引擎具备 Manifest/Capability/Tools/Schemas/Config/Lifecycle/
Budget/Timeout/Cancellation/Error Taxonomy/Audit/History/tests/UI/docs。
`edge_compute_mesh` 保持 Discovery Only（`UnavailableMeshTransport`）。

每引擎验收清单（缺一不可）：

1. 动作目录与 `EngineCapabilityCatalog` 一致；风险级别与审批标记正确；
2. 超时、取消、错误分类（已有 63 case 分类表的引擎补齐新动作）；
3. 执行回执或审计行（直连调用也要有身份+结果，不记内容）；
4. 历史可查（至少最近 N 次的时间/结果/耗时）；
5. Console 面板（P4-05 页面内）与设置键（如缺）；
6. 单元 + 集成测试；至少一条失败路径；
7. 文档章节更新（README 引擎表逐项核对）。

优先修复：`morning_tv` 的真实定时器（P4-F09）、`privacy` 账本纪律（P4-F10）、
共享 helper 归位（P4-F12）。`phantom_sentinel` 保持「永不经 LLM」与引擎内部门链。

验收：十份逐引擎清单全绿；测试新增目标：≥ 40 项；无一次「批量改名式」重构
改变 wire 值（路由/动作字符串/工具 ID 逐字节不变）。

## E · P4-05 Console 2.0（13 页）

13 页：Overview、Agents、Tasks、Approvals、Workflows、Engines、Knowledge、
Devices/Pairing、Mesh（Discovery Only）、Health/Metrics、Logs/Audit、Settings、
Backup/Diagnostics。

交付：

1. 每页只接真实路由；空/错误/执行/取消态齐全；无死按钮（所有 `onclick`
   有实现）。
2. 安全：CSRF 双提交令牌、CSP 收紧、回环 Host/Origin、变更 POST-only；
   补 `/api/health`、`pairingRotate`、`engineCancel`、`configExport/Import`、
   `agentInvoke/Approval` 的 UI（审计 §3）。
3. 诚实性：`install/start|cancel`、`pairing/revoke` 返回真实结果；失败可见。
4. 审计：Console 变更写统一审计（P4-F06）。
5. i18n：新键三语（zh-Hans/en/zh-Hant 派生）；`testConsoleCatalogCoversEveryReferencedKey`
   持续绿。

验收：13 页逐页核对表；未授权/CSRF 测试；UI 走查（本地浏览器）截图级验证；
测试新增目标：≥ 25 项。

## F · P4-04 Knowledge & Memory

交付：本地知识库（集合/文档/索引）、导入（文件夹/文本/PDF，大小与类型限制）、
检索（关键词 + 向量可选，全本地）、Agent/Workflow 只读引用；不可信内容边界
（提示注入扫描在 P4-12 覆盖）；删除/擦除；测试新增 ≥ 25 项；文档 `P4_KNOWLEDGE.md`。
不做云同步、不做遥测。

## G · P4-06 iPhone 控制（Mac 侧）

交付：`NODE_CMD` 处理器与授权面复用；配对/设备指纹/撤销；SMP/XFTP 复用；
Mac 侧控制端点（任务/审批/引擎/工作流）经 M 端本地授权；协议文档
`P4_IPHONE_CONTROL.md`。iOS 客户端代码不在本仓库——外部依赖与真机验证
一律 **NOT VERIFIED**，除非取得设备证据。测试新增 ≥ 20 项（协议/鉴权）。

## H · P4-07 通知 / P4-08 备份恢复 / P4-09 可观测

- **P4-07**：本地 `UserNotifications`；类别/静音/保留；无远程推送；内容不含敏感
  数据；权限被拒时可见；测试 ≥ 12。
- **P4-08**：备份清单（全账本 + 配置，排除密钥/token/Keychain）；校验哈希与
  schema；恢复 dry-run；分项擦除；修复 P4-F04（inFlight 重分类）与 P4-F05
  （任务对账策略）；测试 ≥ 20。
- **P4-09**：计数器（`task_total/task_failed/task_cancelled/workflow_execution_count/
  approval_pending/scheduler_queue_depth/engine_invocation_total`）、快照持久化、
  诊断报告脱敏（R-22 测试扩展）；测试 ≥ 15。

## I · P4-10 开发平台 / P4-11 性能预算 / P4-12 安全审计

- **P4-10**：开发者文档、SDK 契约、工具注册规范；**插件执行保持 BLOCKED**
  （R-36），只交付注册/验证元数据面。
- **P4-11**：并发/内存/队列上限的基准与回归门槛；长任务压测报告；不得用
  「无上限」换性能。
- **P4-12**：20 点安全审计（含提示注入/不可信内容/审批重放/CSRF/密钥路径/
  日志脱敏/备份排除/工作流注入面）；产出 `P4_SECURITY_AUDIT.md` 与裁决。

## 终局交付（任务书 §19/§22）

14 份 P4 文档 + 更新 README（双语）、`UPGRADE_IMPLEMENTATION_PLAN.md`、
`UPGRADE_RISK_REGISTER.md`、`FINAL_ENGINEERING_REPORT.md`、
`P3_FINAL_ENGINEERING_REPORT.md`；15 类裁决表；8 个问题的直接回答
（可用/PARTIAL/BLOCKED/内部试运行/发布/Mesh/插件/CI）。

## 明确的非目标与阻断项（全程）

| 项 | 处置 |
|---|---|
| Mesh 真实网络执行 | BLOCKED（R-40）；P4 不解除，只保持 Discovery Only |
| 插件执行 | BLOCKED（R-36）；P4-10 不解封 |
| 任意代码/Swift/Shell 步骤 | 禁止 |
| exactly-once | 禁止声称 |
| 云端账户/遥测/远程推送 | 禁止 |
| CI 通过声明 | R-12 解除前一律 NOT VERIFIED |
| Git 提交 | 任务书 §21 明令禁止 |
