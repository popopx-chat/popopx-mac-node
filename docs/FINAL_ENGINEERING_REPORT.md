# FINAL_ENGINEERING_REPORT — P2 Agent 生态阶段验收

> 依据 upprompt1207.md 与 P2 指令（13 部分）。本报告只记录**实测**结果：
> 每一条计数均出自 2026-12-08 的定稿全量运行与专项过滤运行；未验证的部分
> 明确标注。状态枚举 DONE / PARTIAL / BLOCKED / NOT DONE。

## 1. P2 任务总览

| 任务 | 状态 | 证据 |
| --- | --- | --- |
| P2-01 Capability 系统（能力/授权/evaluator） | **DONE** | `Agent/AgentCapability.swift`；AgentCapabilityEvaluationTests 14/14 |
| P2-02 ToolRegistry | **DONE** | `Agent/ToolRegistry.swift`；ToolRegistryTests 8/8 |
| P2-03 统一审批门 | **DONE** | `Agent/AgentApproval.swift`；AgentApprovalGateTests 10/10 + AgentPipelineTests 6 个审批用例 |
| P2-04 AgentTask 生命周期 | **DONE** | `Agent/AgentTask.swift`；AgentTaskLifecycleTests 7/7 |
| P2-05 版本化 Integration Contract | **DONE** | `Agent/IntegrationContract.swift` + CONTRACT.md/CONTRACT.zh-CN.md §0；IntegrationVersioningTests 7/7 |
| P2-06 插件安全 | **BLOCKED（执行层）** / DONE（注册、验证、撤销、审计子层） | `Agent/PluginRegistry.swift`；PluginSecurityTests 5/5；`executionVerdict` 对全部信任级恒拒——隔离缺口如实记录于 `docs/P2_PLUGIN_SECURITY_ASSESSMENT.md` |
| P2-07 幂等 / 回执 / 重试 + 13 链接管线 | **DONE** | `Agent/Idempotency.swift` + `Agent/AgentExecutionPipeline.swift`；AgentPipelineTests 23/23 + HTTP 路由 E2E 3/3 |

生产接线（DONE，App 侧为编译验证——见 §5 未验证项）：

- 两条路由 `/api/agent/invoke`（lease 认证、POST-only）与 `/api/agent/approval`（console 认证、POST-only），路由钉 42→44（MacNodeContractTests、GodsEyeViewTests 两处同步）；
- `NodeConsoleFacade` 新增 `agentInvoke` / `agentApprovalControl`，默认实现为诚实拒绝（`.engineUnavailable` / 拒绝报告），`NodeConsole` 真实实现；
- App 组合根装配真实 `AgentExecutionPipeline`（ToolRegistry / AgentCapabilityRegistry / AgentApprovalGate / DeduplicationStore / AgentTaskStore / AgentLeaseManager / EngineScheduler），内置工具目录按 `EngineCapabilityCatalog` 每动作一个工具；
- 错误→HTTP 状态映射：400（输入）/ 403（安全拒绝）/ 409（不安全重试、调度冲突）/ 502（引擎故障）/ 503（无管线），有专项测试。

## 2. 测试计数（真实测量）

| 指标 | 数值 | 来源 |
| --- | --- | --- |
| 原有测试（P2 前基线） | **714** | 计划测试记录 `Executed 714 tests, with 0 failures` |
| 新增测试（P2） | **77** | 7 个专项套件 74（14+8+10+7+7+5+23）+ 路由 E2E 3 = 77；714+77=791 ✓ |
| 全部测试 | **791** | 定稿全量运行 |
| 通过 | **791** | class-level `Executed 791 tests, with 0 failures (0 unexpected) in 13.376 (13.412) seconds` |
| 失败 | **0** | 同上 |
| 跳过 | 0（本机运行无 skip；CI 环境的既有 1 skip 与 P2 无关） | — |
| 构建状态 | `swift build --build-tests` 与 `swift build`（App 目标）exit 0，0 warnings | P2 接线完成时实测 |

P2 专项套件逐一（定稿全量运行内逐 suite 台账）：

| 套件 | 数量 | 结果 |
| --- | --- | --- |
| AgentCapabilityEvaluationTests | 14 | 0 failures |
| ToolRegistryTests | 8 | 0 failures |
| AgentApprovalGateTests | 10 | 0 failures |
| AgentTaskLifecycleTests | 7 | 0 failures |
| IntegrationVersioningTests | 7 | 0 failures |
| PluginSecurityTests | 5 | 0 failures |
| AgentPipelineTests | 23 | 0 failures |
| WebConsoleBindTests（含路由 E2E 3 项） | 30 | 0 failures |
| IntegrationsContractTests（双语 §0 后） | 11 | 0 failures |
| MacNodeContractTests（路由钉 44） | 87 | 0 failures |

P2 期间唯一一次全量红点及处置：首轮全量 791 tests / 1 failure——
`IntegrationsContractTests.testTheIntegrationContractStaysBilingual` 断言
CONTRACT 双语各有 10 个二级标题，而 P2-05 刻意新增 §0 版本头使其变为 11。
按「移动验收钉子、不回退功能变更」原则把钉更新为 11 并注明原因，过滤复跑
11/0，定稿全量 791/0。

## 3. P2-07 的 ≥23 测试类别覆盖矩阵

brief 要求通用幂等执行具备 ≥23 个测试类别；实际由 23 个管线测试 + 3 个
路由 E2E 覆盖（类别与测试的对应见 `docs/IDEMPOTENCY_AND_RELIABLE_EXECUTION.md`
的矩阵，要点）：

- 全链与审计；at-most-once（无钥匙不安全副作用）；未知工具先于 lease 拒绝；
  lease 撤销/inactive；未注册 agent；设备指纹不匹配；能力过期；grant 撤销；
  工具撤销与 schema 非法；敏感工具等待审批后同一任务执行；审批拒绝不执行；
  审批过期；回执重放拒绝；参数替换拒绝；能力版本变化使审批失效；带钥匙重放
  返回回执且只执行一次；钥匙载荷冲突拒绝；失败的不安全副作用永不重试；
  在飞钥匙拒绝第二次启动；并发重复请求只执行一次；lease 撤销取消在飞执行
  （取消先于结果竞态）；挂死引擎超时；输出 schema 之外的结果判失败；
  HTTP 端到端（completed 回执任务号/保证、审批 list/approve/deny/重放、
  400/403/409/502/503 状态映射）。

## 4. 交付物清单

新增源代码（9 个）：`Sources/PopopxMacNode/Agent/` 下
AgentCapability.swift、ToolRegistry.swift、AgentApproval.swift、AgentTask.swift、
AgentExecutionPipeline.swift、IntegrationContract.swift、PluginRegistry.swift、
Idempotency.swift、AgentLedgerSupport.swift（共享加固账本封装）。

新增测试（7 个专项文件）：AgentCapabilityEvaluationTests、ToolRegistryTests、
AgentApprovalGateTests、AgentTaskLifecycleTests、IntegrationVersioningTests、
PluginSecurityTests、AgentPipelineTests；WebConsoleBindTests 追加 3 个路由 E2E。

修改：MacNodeModels.swift（2 条路由 + 4 条账本路径 + 3 个 console 模型 +
facade 需求）、LocalWebConsoleServer.swift（handler + 错误映射）、
NodeErrorTaxonomy.swift（新错误分类）、PopopxMacNodeApp.swift（组合根装配 +
facade 实现）、TenBusinessEngineHandle.swift（init 公开化）、
integrations/CONTRACT.md 与 CONTRACT.zh-CN.md（§0 版本头，双语一致）。

新增文档（7 个）：AGENT_CAPABILITIES.md、TOOL_REGISTRY.md、APPROVAL_SYSTEM.md、
AGENT_TASK_LIFECYCLE.md、INTEGRATION_CONTRACT.md、
P2_PLUGIN_SECURITY_ASSESSMENT.md、IDEMPOTENCY_AND_RELIABLE_EXECUTION.md。

## 5. 未执行 / 未验证项（如实）

1. **App 组合根的装配代码无单元测试靶**：`configureAgentPipeline` 与
   `NodeConsole.agentInvoke/agentApprovalControl` 为 App 目标编译验证 + 代码
   路径核对；管线本体与 HTTP 语义由 fake facade 转发真实管线的 3 个 E2E 测试
   覆盖（与 P0-05/P1-08 同类已知模式）。装配失败不会静默：工具注册失败聚合为
   `.system` 警告、无管线时路由回 503。
2. **Console SPA 无 Agent 审批/调用 UI**：审批经 `POST /api/agent/approval`
   可达且语义完整，页面控件未加（brief 未要求 UI）。
3. **P2-06 插件执行未实现（BLOCKED，设计如此）**：隔离条件不足，见评估文档。
4. **CI 未在本次运行**：本机全量绿为准；macOS-arm64 CI 容量问题为既有外部
   阻塞（风险册 R-12），恢复后应补跑。
5. **未 commit**：按指令未经用户明确要求不提交 Git。

## 6. 剩余风险（详见 UPGRADE_RISK_REGISTER.md R-32..R-39）

- R-32 审批门刻意内存态：重启丢 pending 审批，需重新提案（设计决定）。
- R-33 App 装配无测试靶（同上 §5.1）。
- R-34 Console SPA 缺 Agent UI 控件。
- R-35 内置工具风险映射按动作名归类，只读名集需在目录变更时人工复核
  （不安全副作用在解析器层仍有第二道保险）。
- R-36 插件「验证 ≠ 可运行」靠构造性恒拒保证；执行能力本身 BLOCKED。
- R-37 artifactReference 非强摘要校验。
- R-38 幂等为单节点语义：回执 256 上限、崩溃窗口如实、不宣称 exactly-once。
- R-39 跨重启 AgentTask 如实重载但不自动恢复（与 P1-08 策略一致）。

## 7. 结论

P2 的七项任务：六项 DONE（P2-01..05、P2-07），P2-06 的执行层 BLOCKED 且
理由、已交付子层、解封条件全部如实记录。全部新增功能有对应测试，定稿全量
**791 tests, 0 failures**，构建 0 错误 0 警告。P2 达到阶段验收标准。

---

## 8. P3 阶段验收（2026-12-08 追加）

P3 Edge Compute Mesh 已完成（P3-01..P3-12 + 运行模式门），完整验收报告见
专用文档 [`P3_FINAL_ENGINEERING_REPORT.md`](P3_FINAL_ENGINEERING_REPORT.md)
（16 节，含修改/新增文件清单、逐项 DONE/PARTIAL/BLOCKED、≥28 攻击类别
映射、残余风险与发布建议）。与本节直接相关的增量计数：

| 指标 | 数值 | 来源 |
| --- | --- | --- |
| P3 专项套件 | 12 套件，**130** 个测试，0 failures | 2026-12-08 01:52 过滤运行 `Executed 130 tests, with 0 failures (0 unexpected) in 1.513 (1.520) seconds` |
| 全量测试 | **921**，0 failures | 2026-12-08 01:59 `Executed 921 tests, with 0 failures (0 unexpected) in 15.121 (15.161) seconds`；`Test Suite 'All tests' passed` |
| 相对 P2 基线 | 791 → 921（+130：P3 12 套件全部为新增，零净删减） | 791 + 130 = 921 精确成立；P1-07 的 14 项健康测试曾因 P3 同名文件覆盖而短暂丢失（907 = 791 − 14 + 130），已从会话转录逐条重放重建为 `NodeHealthMonitorTests` 并 14/14 复绿 |
| 构建 | `swift build --build-tests` exit 0（`Build complete!`） | 同上 |

P3 期间的如实边界：真实 SMP 承载适配器未接线（PARTIAL）、线缆级取消帧
未实现（PARTIAL）、插件执行保持 BLOCKED、不宣称分布式 exactly-once。
P1/P2 行为零回退（791 基线全绿）。标准发布建议见
`P3_FINAL_ENGINEERING_REPORT.md` §15。

## 9. P3 独立验收（2026-12-08 追加）

P3 已按独立验收任务完成二次审查（不扩展功能，只审代码/重跑证据/补风险）。
本轮实测：`swift build --build-tests` 与 `swift build`（App）exit 0；
专项 130/0（`Executed 130 tests, with 0 failures (0 unexpected) in 1.532
(1.538) seconds`，02:04:58）；全量 921/0（`Executed 921 tests, with 0
failures (0 unexpected) in 20.394 (20.436) seconds`，02:05）；
`NodeHealthMonitorTests` 14 项在场；测试类/文件普查 0 重名（R-48 门成立）。

中心发现：**mesh 未装配进 App**（`Sources/` 除 `Mesh/` 外零构造引用，
44 条路由无 mesh，`/api/health` 无 mesh 快照）→ 运行时可达性 NOT VERIFIED
（R-51）；无 SMP 承载（R-40）与线上 cancel（R-41）；新增 R-49..R-54。

六类裁决：Code Quality PASS；Test Quality PASS；Security Readiness PARTIAL；
Distributed Reliability BLOCKED（12 场景矩阵：模型内 8 完整/3 部分/1 未验证，
真实跨进程与跨 Mac 均 0/12）；Operational Readiness PARTIAL；Production
Readiness（对 mesh）BLOCKED。**P4 可有条件进入；内部试运行限 Mode 1 既有
行为；mesh 不可对外发布**。详见 `docs/P3_INDEPENDENT_ACCEPTANCE.md`、
`docs/P3_CROSS_NODE_TEST_MATRIX.md`、`docs/P3_PRODUCTION_READINESS.md`。
CI 本轮仍为 NOT VERIFIED（未提交 + 禁止推送；R-12）。

## 10. P3.1 收口（2026-12-08 追加）

P3.1 完成 mesh 运行时装配与签名协议收口：`MeshRuntime` Composition Root
单实例装配（共享 App 的 `AgentLeaseManager`/`AgentExecutionPipeline`，
对象同一性有测试）；3 条 console 路由（44→47）+ `/api/health` mesh 快照，
facade 未装配一律 503；签名取消协议 v1（5 种报文、目标真实停止有 E2E）；
撤销/轮换传播（outbox、签名回执、pending、retry、重启补投、keyRotated
两阶段）；配对 TOFU 修复（访客确认主机指纹）；审计扩至 31 种事件；
`leaseTokenDigest` 纳入签名体（R-54）。

测试：新增 4 文件 33 项，**921 + 33 − 0 = 954**，全量
`Executed 954 tests, with 0 failures (0 unexpected) in 20.385 (20.428)
seconds`；`swift build --build-tests` 与 `swift build`（App）exit 0。
两处回归（调度器 `isConnected` 默认值/顺序；`CommandGateway` 竞态断言）
均按机制修复并记录。

裁决：装配/取消/撤销/TOFU/审计在进程内 PASS；**真实传输 R-40 与真实
跨 Mac 0/12 维持 BLOCKED**；App 进程内驱动 NOT VERIFIED（R-33 模式）；
CI NOT VERIFIED（R-12）。mesh 仍不可对外宣称生产可用。
