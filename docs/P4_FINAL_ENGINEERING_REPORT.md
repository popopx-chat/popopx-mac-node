# P4 Final Engineering Report — Productization & Large-Scale Feature Expansion

日期：2026-12-08（ROUND_P4_1 审计修复与工作区收口后修订）
范围：P4-00 → P4-12（阶段 B–I）+ ROUND_P4_1（R2–R5 修复），P4 归档为 `p4-productization` 分支的本地提交；本轮增量仍在工作树。
CI：**基线已绿，增量未验证**。P3.1 基线 `3286603` 在 CI Run **47943578564**（macOS 15 / Apple Silicon）为 **success**：**954 executed / 1 skipped / 0 failures**（2026-12-08 经 `gh run view --log` 复核）。`p4-productization` 的 4 个本地 P4 提交与本轮 R2–R5 增量**未推送**，其 CI 状态为 NOT VERIFIED（R-12 只对增量成立）。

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
| 12 | Security | **PARTIAL** | 20 点审计 18 PASS / 2 PARTIAL（提示注入扫描、CSP `unsafe-inline`）；ROUND_P4_1 复核（R3/R4/R5）无新增 FAIL，见 §15；无第三方渗透（P4-12） |
| 13 | Regression Quality | PASS | 全量 **1271/0**，RC=0（ROUND_P4_1 后）；恒等式 1242 + 29 − 0 = 1271（R3 +7、R4 +6、R5 +9、R2 +7）；P4 归档时 1242/0；路由钉 60 不变 |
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
- **ROUND_P4_1 修复后全量：Executed 1271 tests, with 0 failures（0 unexpected），
  RC=0，19.2 s**（2026-12-08，`swift test`，日志 `/tmp/ppx-full-final.log`）。
- 数量恒等式：**954（P3.1 基线）+ 288（P4 新增）− 0（删除）= 1242**；
  ROUND_P4_1：**1242 + 29（R3 7 + R4 6 + R5 9 + R2 7）− 0 = 1271**。
  增量轨迹：988 → 1034 → 1074 → 1099 → 1143 → 1166 → 1223 → 1242 → 1271。
- 契约钉点：路由 60（GodsEyeViewTests / MacNodeContractTests）、
  `ModuleErrorTaxonomyTests.pinnedCensus` 89 → **90**（新增
  `AgentApprovalStoreError` 并按 `.securityViolation` 分类）、
  step-3 刷新字面量（含 fetchKnowledge/fetchMetrics/fetchWorkflows/fetchEngineHistory）。
- 阶段 I 新增：DeveloperPlatformTests 12/12、PerformanceBudgetTests 7/7。
- CI 复核（2026-12-08）：Run **47943578564** success，headSha `3286603`
  （P3.1 基线），954 executed / 1 skipped / 0 failures；p4 增量未推送。
- 测试级别：全部为进程内/本机；跨进程仅限本机 socket 探针（R4 含真实
  loopback HTTP 边界探针）；**无跨机、无真机**。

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
8. CI：P3.1 基线已绿（Run 47943578564，954/1 skipped/0）；p4 增量未推送、
   未验证（R-12 只对增量成立）。

## 11. 风险登记

| 风险 | 等级 | 说明/缓解 |
| --- | --- | --- |
| R-12 CI 阻塞 | 中（降级） | 基线已绿：Run 47943578564 success（954 executed / 1 skipped / 0 failures，headSha `3286603`）；`p4-productization` 增量未推送、CI NOT VERIFIED，推送后须全量复测 |
| R-36 插件执行 | 阻断项 | 保持 BLOCKED；执行对每种信任等级都拒绝；解封需独立设计 |
| R-40 Mesh 真实执行 | 阻断项 | `UnavailableMeshTransport` 原位；mode=1 全拒；独立验收后才可解封 |
| 提示注入 | 中 | 围栏+不自动执行+人工批准；无主动检测；审批 UI 呈现是最后防线 |
| CSP unsafe-inline | 中 | 渲染纪律（无字符串→标记赋值）是真实执行点；控制台改动须同级审查 |
| UI 未浏览器验证 | 中 | 面板逻辑有 JS 级测试断言，未做真实点击路径 |
| 真机/跨机未验证 | 中 | 无第二台 Mac/无 iOS 客户端证据；不得以进程内双端冒充分布式 |
| 未推送增量 | 中 | P4 阶段已按用户裁决归档为 `p4-productization` 的 4 个本地提交；本轮 R2–R5 增量仍在工作树，未提交也未推送，丢失即整体丢失；推送须等用户最终裁决 |
| R-55..R-57（ROUND_P4_1 新增） | 低/中 | 控制台安全审计写失败只计数（R-55）；Upgrade 检测为头令牌启发式（R-56）；密钥托管是元数据审计（R-57）——详见 `docs/UPGRADE_RISK_REGISTER.md` |
| 非第三方审计 | 低 | 审计深度受限于自证；对外发布前建议独立复核 |

## 12. 部署限制

- Local-Only：控制台仅环回监听；无入站公网面。
- 运行环境：macOS 14+（构建目标），Apple Silicon 本机实测；Intel 未实测。
- 插件执行与 Mesh 真实网络执行不可用（BLOCKED）；Mesh 仅发现状态。
- sensitive/destructive 工具需要所有者审批；审批一次性、带有效期与绑定范围。
- 更新安装要求签名清单 + 网络策略 + 显式决定；恢复备份需 confirm 且重启生效。
- 该构建（p4 增量 + ROUND_P4_1）未推送、未打 tag、增量的 CI 未验证；
  不得作为发布产物分发。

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
8. **CI 是否经过真实验证？** 基线：是——P3.1（headSha `3286603`）Run 47943578564
   success，954 executed / 1 skipped / 0 failures（2026-12-08 复核）。
   `p4-productization` 增量：否——未推送，R-12 只对增量成立，不声称通过。

## 15. ROUND_P4_1 审计修复（R2–R5）

本轮在 `p4-productization`（基线 `5f301d1`）之上修复审计发现，全部本地验证；
**未推送、未触碰 `main`/`master`/`stable`/Tag `p3.1`**。

### R3 — 审批持久化与安全失效（DONE）

- 新账本 `ledger/agent-approvals.sqlite3`（`Agent/AgentApprovalStore.swift`）：SQLite3
  （同 `AssistantAuditStore` 模式），0600 文件 / 0700 目录、属主校验、symlink 拒开、
  `PRAGMA user_version` 未来版本只读；表：requests / receipts / audit，双上限剪枝。
- 启动失效：`bootInvalidation` 单事务把遗留 `pending` 全部标 `invalidated`
  （reason 「process restart」）、未消费回执全部 `invalidatedAt`，并落
  `bootInvalidate` 审计行；**绝不自动批准/恢复任何旧审批或回执**。
- 跨重启非复用：同 requestId 再提案 → `duplicateRequest`；新提案铸新记录/新回执，
  回执 ID ≠ 旧回执。`propose`/`decide` 在账本不可用（symlink/异属主/未来 schema）
  时 fail-closed（`ledgerReadOnly`）。
- 历史可查：请求行携带 taskID、参数摘要、capabilityVersion、时间戳；兑换消费
  `consumedAt` 持久化；App 在启动失效计数 > 0 时广播 `.system` 警告事件。
- 证据：`AgentApprovalPersistenceTests` 7/7（跨重启非复用、boot 审计落盘、历史字段、
  消费落盘、0600/0700、symlink 拒绝、未来 schema 只读）；既有
  `AgentApprovalGateTests`/`AgentCapabilityEvaluationTests` 无回归。

### R4 — 本地 WebSocket 威胁边界（DONE，含如实偏差）

- 普查结论：节点**没有** WS 服务端。唯一长连接入站通道是 SSE（`/api/events`）；
  全仓唯一 `ws://` 是**外部 popopx-chat daemon** 的客户端连接（本仓库不入站，
  见 `MacNodePopopxBridge.swift:28–64`）。因此交付面 = 路由前拒绝一切 Upgrade +
  落盘审计行 + SSE fail-closed 三连测试，而不是发明一个 WS 端点。
- 实现：`WEBHTTPRequest.isUpgradeRequest`（`Upgrade` 头或 `Connection` 含
  `upgrade` 令牌）；路由器在 `assertLocalAuthority` 之后、任何 method/path 分发
  之前拒绝——未认证 401（走同一认证失败计价）并记
  `wsUpgradeRefused-unauthorized`；已认证 400（`websocketUnsupported`，
  文案指明 SSE 才是节点通道）并记 `wsUpgradeRefused-noEndpoint`。
- 审计文件：`logs/console-security.jsonl`（`AppPaths.consoleSecurityAuditFile`，
  App 注入 `RequestAuditLog`）。
- 证据：`ConsoleWebSocketBoundaryTests` 6/6（匿名/错 token 401 + 拒绝行 +
  facade 零调用；已认证 400 + 无 101 + 认证审计行；对变更路由的
  Upgrade 形 POST 也到不了 facade；有效 token 的 SSE 仍 200 + `retry: 3000`
  允许对照；匿名 SSE 401 且不污染新日志）。
- 如实记录：拒绝行的写入沿用 `RequestAuditLog` best-effort 语义，失败计入
  `failureCount`（R-55）；检测是头令牌启发式而非协议解析器（R-56）。

### R5 — 敏感密钥与凭据生命周期（DONE）

- `Operations/SecretCustody.swift`：纯 stat 审计（属主/权限/symlink/存在性，
  **从不打开密钥文件**），覆盖 12 个密钥面：pairing/node.key、
  pairing/devices.json、console-token、vault 七个 HMAC 键、vault/sealed/、
  mesh/keys/（目录逐层一层）。违规：symlink、异属主、group/world 位；
  警示：易失钥匙串回退、mesh/node-id 存在但 mesh/keys 无种子。
- `field.key`：**不存在是设计**——备份按排除清单跳过密钥类（
  `NodeBackupModels.swift §7`），报告显式陈述该事实而不是发明一把要检查的钥。
- 接线：`LiveIntegrationDoctor.secretCustodyProbe`（id `secret_custody`）加入
  App `assistantDoctor()` 探针表（紧随钥匙串探针）；detail 只含计数与首个问题，
  可整段贴进缺陷报告。
- 证据：`SecretCustodyTests` 9/9（健康树 ok、0644 → failed、symlink 违规、
  易失回退 warning、mesh 身份无种子一致性、detail 不回显植入内容、
  无 field.key 类、探针同源）。

### R2 — 工作区 ↔ 审批收件箱联动收口（DONE）

- 单一跳转缝：`wsFocusApproval(requestID)` → `PPX.step(4)` → `wsApplyFocus`
  （未加载时把 id 交给首次 `wsRefresh` 完成后再定位，绝不误报「已不在待审批」）；
  命中行加 `is-target` 轮廓高亮并自动清除（3.6 s），请求已裁决则如实 toast
  `wfApprovalGone`。
- 双向链接：审批行显示关联 `taskID`（`wsTaskLink`）；任务行带
  `approvalRequestID` 时给出「去审批」按钮直达收件箱行。
- 工作流：`waitingApproval` 运行从步骤里取 `approvalRequestID` 提供同一跳转
  （`PPX.wfApprove`）；运行行现在展示 `run.failureReason` 与逐步
  `step.failureReason`（结构化失败归因）；`wsAfterMutation` 只在运行面板已加载
  （`S.wfReport`）时刷新之——决定可能释放被停住的步骤。
- 本地化：4 个新键（`wfGoApprove`/`wfApprovalGone`/`wfFailure`/`wsTaskLink`）
  写入 zh-Hans/en 基表 + pt-BR/ko/ar 三份目录；`ConsoleLocalizationTests`
  的键集相等门全绿。
- 证据：`WorkspaceInteractionTests` 7/7（跳转/highlight/任务链接/工作流跳转与
  失败归因/刷新条件/键存在）；另以 `node --check` 对成品页内联脚本
  （631,762 bytes）做语法验证通过（一次性 oracle，不入测试）；路由钉 60 不变，
  单文档架构不变。

### 契约与分类

- 新 `AgentApprovalStoreError`（`.unsafePath`）按 `.securityViolation` 分类；
  `ModuleErrorTaxonomyTests.pinnedCensus` 89 → 90。路由/错误类别钉点其余不变。

### 本轮局限（如实）

- 新跳转未做真实浏览器点击验证（字符串级 + JS 语法级证据）；
- 审批账本的失效是以「启动事务」证成，不是掉电/崩溃注入实验；
- R4 的 401/400 为真实 loopback socket 探针，但 Upgrade 检测是头令牌启发式；
- 所有结论仍为本地证据；增量 CI NOT VERIFIED。

— 报告完 —
