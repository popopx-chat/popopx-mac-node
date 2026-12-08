# P4 Final Engineering Report — Productization & Large-Scale Feature Expansion

日期：2026-12-08
范围：P4-00 → P4-12（阶段 B–I），全部改动在**工作树内、未提交**（任务书 §21）。
CI：**NOT VERIFIED**（R-12）——本报告所有测试/审计结论均来自本地 `swift test`。

**本报告不使用单一总分。** 两个安全面保持 BLOCKED（插件执行 R-36、
Mesh 真实网络执行 R-40），两个审计点如实为 PARTIAL（提示注入扫描、CSP），
它们不会被总体统计掩盖。

---

## 1. 十五类最终裁决

| # | 类别 | 裁决 | 依据（摘要） |
| --- | --- | --- | --- |
| 1 | Agent Workspace | PASS | 管理面 + Task Center + Approval Inbox + 模板；全走 AgentTask/ApprovalGate 原语（P4-01） |
| 2 | Workflow Automation | PASS | DAG 校验、checkpoint/resume、复用同一执行管线；无任意 Swift/Shell 步骤（P4-02） |
| 3 | Engine Productization | PASS | 十引擎 Manifest/工具/收据/错误分类/取消/超时全接通；收据 512 环、内容自由（P4-03） |
| 4 | Local Web Console | PASS | 13 页面/面板对账；CSRF 同步令牌；诚实安装/撤销应答（P4-05；浏览器点击验证为 PARTIAL，见 §12） |
| 5 | Knowledge & Memory | PASS | 本地 TF·IDF 检索（无网络/无嵌入）、PDF 导入、上限与隔离齐备（P4-04；注入防护为 PARTIAL，见 §12） |
| 6 | iPhone Control | **PARTIAL** | Mac 侧 8 个动作真实存在并 fail-closed；iOS 客户端不在本仓库，真机互通 **NOT VERIFIED**（P4-06） |
| 7 | Notifications | **PARTIAL** | 通知环/五态/桥接/面板/路由齐备；真实 GUI 投递依赖用户授权，未在 GUI 中验证（P4-07） |
| 8 | Persistence & Recovery | PASS | 备份 13 项目录、7 类排除、先验后写、重启恢复两条路径（P4-08） |
| 9 | Observability | PASS | 5 计数器 + 64 采样环 + 60 s 仪表 + `/api/metrics/control` + step-3 面板 + 诊断行（P4-09） |
| 10 | Developer Platform | PASS | 目录投影 + 干跑（同一注册检查集，零写入）+ 60 号路由；无 register/enable/invoke 动词（P4-10） |
| 11 | Performance | PASS | 7 项预算/上限门全绿，实测 0.001–0.148 s/项；真实推理与跨机不在覆盖内（P4-11） |
| 12 | Security | **PARTIAL** | 20 点审计 18 PASS / 2 PARTIAL（提示注入扫描、CSP `unsafe-inline`）；无第三方渗透（P4-12） |
| 13 | Regression Quality | PASS | 全量 **1242/0**，RC=0；恒等式 954 + 288 − 0 = 1242；路由钉 60（本地） |
| 14 | Documentation | PASS | 14+ 份 P4 文档，全部从测量/源码派生；已知边界逐份具名 |
| 15 | Production Readiness | **PARTIAL** | 本地可用；CI 未验证、跨机/真机未验证、两个安全 PARTIAL ⇒ 不具备对外发布条件 |

## 2. 已完成的实际功能与真实生产调用路径

| 功能 | 生产调用路径 |
| --- | --- |
| P4-01 工作区/任务中心/审批收件箱 | 控制台 `/api/agent/tasks`、`/api/agent/templates`、`/api/agent/approval` → facade → `AgentTaskStore` / ApprovalGate；手机 `NODE_CMD::control::tasks.list`、`approvals.list|decide` → `PhoneControlHandler` → 同一服务（决定归属 `by:"phone"`） |
| P4-02 工作流 | `/api/workflow/control` → `WorkflowCoordinator`（definitions/runs 账本）→ `AgentExecutionPipeline`（同一 Capability/审批/lease 链）；ticker 驱动到期运行 |
| P4-03 十引擎产品化 | 控制台 `/api/engine/invoke|cancel|toggle`、手机 `engine.history`、agent 工具 `engine.<kind>.<action>` → `TenBusinessEngines` → 执行收据（`/api/engine/history`，512 环）；`morningScheduledTick` 已接入 App tick |
| P4-04 知识库 | `/api/knowledge/control`（8 动词）+ `/api/knowledge/upload` → `KnowledgeStore`（`knowledge/documents.json`）；控制台 step-3 面板；检索为本地 TF·IDF，命中恒带 `trust:"untrusted"` |
| P4-05 控制台 2.0 | 内嵌单文档 SPA（60 条 `/api` 路由 + `/`），环回 + bearer 或 HttpOnly cookie + `X-PPX-CSRF` |
| P4-06 手机控制（Mac 侧） | 既有 SMP 桥 `NODE_CMD::control::{action}` → `PhoneControlHandler`（8 动作、动作白名单、身份 all-or-nothing）→ 控制台同源服务 |
| P4-07 通知 | `/api/notifications/control`（7 动词）→ `NodeNotificationCenter`（`notifications.json`，200 环，五态）；ConsoleEventHub tap → `SystemNotificationDeliverer` → 系统通知；step-5 面板 |
| P4-08 备份/恢复 | `/api/backup/control|create` → `NodeBackupService`（`backups/backup-*.json`，20 快照/32 MiB 单项/128 MiB 总量）；恢复需 confirm、先验后写、`requiresRestart` |
| P4-09 指标 | `/api/metrics/control` → `NodeMetricsCenter`（`metrics.json`，5 计数/64 采样）；写入缝：`AgentTaskStore.create/transition`、`WorkflowCoordinator.execute`、`TenBusinessEngines.recordExecution`；step-3 7 统计面板 |
| P4-10 开发者平台 | `/api/dev/tools`（`list`/`verify`）→ `DeveloperToolCatalog` → `ToolRegistry.registrationIssues` 干跑；内置工具按 `EngineCapabilityCatalog` 启动时进程内注册 |
| P4-11 性能门 | `PerformanceBudgetTests`：有限上限常量断言 + 6 个计时预算 |
| P4-12 安全审计 | `docs/P4_SECURITY_AUDIT.md` 20 点裁决 |

## 3. 新增 / 修改文件

新增源码模块（`Sources/PopopxMacNode/`）：`Workspace/`、`Workflow/`、`Knowledge/`、
`PhoneControl/`、`Notifications/`、`Backup/`、`Metrics/`、`Developer/`、
`Agent/AgentTaskTemplates.swift`、`Core/HardenedFileWrite.swift`、
`Engines/EngineProtocol/EngineExecutionLedger.swift`、`Engines/Support/` 下的
共享助手（ENGMediaText/ENGStudioFlow/ENGVideoChain，字节级迁移）、
App 侧 `Sources/PopopxMacNodeApp/SystemNotificationDeliverer.swift`。

修改（24 个已跟踪文件）：`Agent/AgentExecutionPipeline.swift`、`Agent/AgentTask.swift`、
`Agent/Idempotency.swift`、`Agent/ToolRegistry.swift`、`Core/MacNodePopopxBridge.swift`、
`Engines/TenBusinessEngines.swift`（仅接线，未堆业务逻辑）、五个引擎文件、
`Errors/NodeErrorTaxonomy.swift`（86→87）、`Models/MacNodeModels.swift`、
`PrivacyBridges/PrivacyProposalLedger.swift`、`WebConsole/ConsoleTranslations.swift`、
`WebConsole/LocalWebConsoleServer.swift`、`PopopxMacNodeApp/PopopxMacNodeApp.swift`、
5 个测试文件（钉点/契约）与 `docs/UPGRADE_IMPLEMENTATION_PLAN.md`。

新增测试文件 20 个（`Tests/PopopxMacNodeTests/`）：AgentWorkspaceTests、
WorkflowTests、EngineProductizationTests、KnowledgeStoreTests、KnowledgeControlTests、
KnowledgePanelTests、KnowledgeRoutesTests、ConsoleCSRFTests、ConsoleReceiptsPanelTests、
ConsoleBackupPanelTests、ConsoleRevokeAckTests、InstallAckTests、PhoneControlTests、
NotificationCenterTests、NodeBackupServiceTests、RecoveryOnBootTests、
NodeMetricsCenterTests、PhaseHConsoleRoutesTests、DeveloperPlatformTests、
PerformanceBudgetTests（按 git status，合计 51 个未跟踪路径含 16 份 P4 文档）。

## 4. API 清单

- **60 条 SPA `/api` 路由**（`ConsoleRoute.all`，钉点 60）：快照/事件、安装、配对
  （rotate/QR/revoke/generate）、设置、引擎（toggle/invoke/cancel/history）、命令、
  健康、隐私、Hub、发现、更新、GodsEye、助手、watchdog/model/compute/delistd/cctvql/im/
  devices/policy、agent（lease/invoke/approval/registry/grant/tasks/templates）、
  workflow/control、knowledge/control + upload、hardware/bench、config export/import、
  notifications/control、backup/control + create、metrics/control、dev/tools、
  mesh（status/control/dispatch）。
- **4 条工具端点在钉点之外**（`ConsoleRoute.tools`）：calendar availability/proposals、
  workspace summarize/proposals。
- **手机通道**：`NODE_CMD::control::{tasks.list | approvals.list | approvals.decide |
  engine.history | workflow.list | run | resume | cancel}`（8 动作）。
- 方法纪律：非只读路由 POST-only；未认证 401、CSRF 缺失 403、方法不符 405、
  参数/动词不合法 400；业务拒绝 = HTTP 200 + `ok:false` + `detail`。

## 5. UI 页面清单（内嵌控制台，13 页面/面板）

Overview（step-1）、Agents/Tasks/Approvals（step-4）、Workflows（step-3，P4-05b）、
Engines + 执行回执（step-3，P4-05a）、Knowledge（step-3，P4-04）、
Devices/Pairing（step-2，诚实 revoke P4-05e）、Mesh（仅发现状态，PARTIAL）、
Health/Metrics（step-5 + step-3 P4-09 面板）、Settings（step-5）、
Backup/Diagnostics（step-5，P4-05f）、Notifications（step-5，P4-07）、
隐私桥接（既有）、安装进度（既有，诚实应答 P4-05c）。

## 6. 数据模型清单

| 账本/文件 | 载体 | 特性 |
| --- | --- | --- |
| `agent-tasks.json` | AgentTaskStore | 任务状态机（唯一），256 条上限，进度环 64 |
| `agent-tools.json` | ToolRegistry | 工具目录 + 审计 256/256，版本单调 |
| `workflow/definitions.json`、`workflow/runs.json` | WorkflowStore | DAG 定义 + 运行记录（含 checkpoint） |
| `knowledge/documents.json` | KnowledgeStore | 32 集合/500 文档/8 Mi chars 语料上限 |
| `notifications.json` | NodeNotificationCenter | 200 记录环，无 payload 字段，五态投递 |
| `metrics.json` | NodeMetricsCenter | 5 计数器 + 64 采样 |
| `backups/backup-*.json` | NodeBackupService | 13 项目录、7 类排除、SHA-256 摘要 |
| `agent-scheduler.json` | 指标历史 | F14 诊断行数据源 |
| 执行收据 | EngineExecutionDocument | 512 环，内容自由 13 字段 |

加密/沙箱面：任务单元 0700 + 环境净化 + 临时密钥零化（`HardenedSandboxTests`）；
vault/配对/mesh 密钥、console-token、助手 sqlite 均在备份排除清单。

## 7. 测试结果

- **全量：Executed 1242 tests, with 0 failures（0 unexpected），RC=0，18.8 s**
  （2026-12-08，`swift test`，日志 `/tmp/ppx-p4-final.log`）。
- 数量恒等式：**954（P3.1 基线）+ 288（P4 新增）− 0（删除）= 1242**。
  增量轨迹：988 → 1034 → 1074 → 1099 → 1143 → 1166 → 1223 → 1242
  （+34 / +46 / +40 / +25 / +44 / +23 / +57 / +19）。
- 契约钉点：路由 60（GodsEyeViewTests / MacNodeContractTests）、错误分类 87、
  step-3 刷新字面量（含 fetchKnowledge/fetchMetrics/fetchWorkflows/fetchEngineHistory）。
- 阶段 I 新增：DeveloperPlatformTests 12/12、PerformanceBudgetTests 7/7。
- 测试级别：全部为进程内/本机；跨进程仅限本机 socket 探针；**无跨机、无真机**。

## 8. 性能结果

见 `docs/P4_PERFORMANCE.md`：8 MiB body 上限等 12 个有限上限常量断言；6 项计时
预算实测 0.016–0.148 s（预算为实测 ~50–300 倍）。不覆盖真实引擎推理、mesh 网络、
soak、内存峰值。

## 9. 安全审计结果

见 `docs/P4_SECURITY_AUDIT.md`：20 点 **18 PASS / 2 PARTIAL / 0 FAIL**。
PARTIAL 为提示注入扫描（仅围栏+不自动执行+人工批准）与 CSP
（`script-src 'unsafe-inline'`，缓解：单静态文档、`textContent` 构建、环回同源）。
BLOCKED 项保持：插件执行（R-36）、Mesh 真实网络执行（R-40）。
审计为源码+测试精读，非第三方渗透/模糊测试。

## 10. 未完成事项（明确边界）

1. 浏览器五态/点击验证：Phase H 三个新面板、P4-10（无 UI）未做真实浏览器操作。
2. 真实 GUI 通知投递依赖系统授权，未在 GUI 中验证。
3. iOS 客户端与真机互通：客户端不在本仓库，NOT VERIFIED。
4. 知识工具步骤接入 Agent/Workflow：为避免伪造引擎，明确未做（PARTIAL）。
5. 提示注入主动检测：未实现（PARTIAL）。
6. CSP 收紧到 nonce：未做（受「单文档无资产路由」约束，PARTIAL）。
7. Mesh 真实网络执行与插件执行：BLOCKED，本阶段不解封。
8. CI：全部未验证（R-12）。

## 11. 风险登记

| 风险 | 等级 | 说明/缓解 |
| --- | --- | --- |
| R-12 CI 阻塞 | 高 | 本树从未在 CI 跑过；结论均为本地证据；可随时以 `swift test` 复现 |
| R-36 插件执行 | 阻断项 | 保持 BLOCKED；执行对每种信任等级都拒绝；解封需独立设计 |
| R-40 Mesh 真实执行 | 阻断项 | `UnavailableMeshTransport` 原位；mode=1 全拒；独立验收后才可解封 |
| 提示注入 | 中 | 围栏+不自动执行+人工批准；无主动检测；审批 UI 呈现是最后防线 |
| CSP unsafe-inline | 中 | 渲染纪律（无字符串→标记赋值）是真实执行点；控制台改动须同级审查 |
| UI 未浏览器验证 | 中 | 面板逻辑有 JS 级测试断言，未做真实点击路径 |
| 真机/跨机未验证 | 中 | 无第二台 Mac/无 iOS 客户端证据；不得以进程内双端冒充分布式 |
| 未提交工作树 | 高 | 75 个路径未提交；丢失即整体丢失；按任务书要求不提交 |
| 非第三方审计 | 低 | 审计深度受限于自证；对外发布前建议独立复核 |

## 12. 部署限制

- Local-Only：控制台仅环回监听；无入站公网面。
- 运行环境：macOS 14+（构建目标），Apple Silicon 本机实测；Intel 未实测。
- 插件执行与 Mesh 真实网络执行不可用（BLOCKED）；Mesh 仅发现状态。
- sensitive/destructive 工具需要所有者审批；审批一次性、带有效期与绑定范围。
- 更新安装要求签名清单 + 网络策略 + 显式决定；恢复备份需 confirm 且重启生效。
- 该构建未提交、未打 tag、未经验证性 CI；不得作为发布产物分发。

## 13. 用户现在可以真实使用的范围

在**本机**上，通过控制台（或手机桥，若已有外部 iOS 客户端）：管理 Agent 与任务、
在收件箱里裁决审批、定义并运行/恢复/取消工作流、调用十个引擎并查看执行回执、
导入知识库并做本地检索、生成配对 QR 与撤销设备、接收本地通知记录、创建/校验/
恢复/清除备份、查看健康与指标、用开发者目录列出与干跑工具描述符。
所有写操作仍受 Capability/审批/lease 链约束。

## 14. 最终八问

1. **哪些功能已经可以真实使用？** §13 所列，全部为本地真实路径（见 §2 的调用链）。
2. **哪些功能仍然是 PARTIAL？** 手机控制 Mac 侧（iOS 客户端缺位）、通知的真实 GUI
   投递、知识工具步骤接入、提示注入扫描、CSP、浏览器点击验证。
3. **哪些功能仍然 BLOCKED？** 插件执行（R-36）、Mesh 真实网络执行（R-40）。
4. **是否适合有限内部试运行？** 适合——限单机、限已知操作者、接受 CI 未验证与
   未提交工作树的前提；不适合多人共享或对外暴露。
5. **是否具备对外发布条件？** 不具备——CI 未验证、真机/跨机未验证、两个安全
   PARTIAL 未收紧、无独立验收。
6. **Mesh 是否仍然 BLOCKED？** 是。`UnavailableMeshTransport` 原位，真实网络执行
   未解封（R-40）。
7. **插件执行是否仍然 BLOCKED？** 是。P2-06/R-36 未解封；目录面只返回元数据。
8. **CI 是否经过真实验证？** 否。R-12 阻塞；全部结论来自本地 `swift test`
   （1242/0），CI 状态为 NOT VERIFIED，不声称通过。

— 报告完 —
