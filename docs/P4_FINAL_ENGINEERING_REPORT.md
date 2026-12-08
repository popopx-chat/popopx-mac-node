# P4 Final Engineering Report — Productization & Large-Scale Feature Expansion

日期：2026-12-08（ROUND_P4_2 RC 收口后修订）
范围：P4-00 → P4-12（阶段 B–I）+ ROUND_P4_1（R2–R5）+ ROUND_P4_2（CSP nonce、R-55 告警、CI 打包与计数门禁），全部落在 `p4-productization` 分支；`main` 与 tag `p3.1`（`3286603`）未动。
CI：**分层验证，各有其 Run**。P3.1 基线 `3286603` → Run **47943578564** success（954 executed / 1 skipped / 0 failures）；P4 增量（含 ROUND_P4_1）`57aa0ed` → Run **47984176647** success（1271 executed / 1 skipped / 0 failures，10/10 步骤）；ROUND_P4_2 增量 `b09bdfb` → Run **48016181460** success（1279 executed / 1 skipped / 0 failures，11/11 步骤，含 `.app` 打包与计数 ≥1279 门禁；首轮 Run 48015690789 红于 CI 工具链类型检查预算，见 §16.3）。三者不可互相冒充：每个 Run 只证明它自己的 headSha。

**本报告不使用单一总分。** 两个安全面保持 BLOCKED（插件执行 R-36、
Mesh 真实网络执行 R-40），一个审计点如实为 PARTIAL（提示注入扫描），
它们不会被总体统计掩盖。CSP 的 PARTIAL 已于 ROUND_P4_2 收紧为 per-response
nonce 并移出 PARTIAL（§9、§16）。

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
| 12 | Security | **PARTIAL** | 20 点审计 **19 PASS / 1 PARTIAL / 0 FAIL**：提示注入扫描仍 PARTIAL；CSP 于 ROUND_P4_2 收紧为 per-response nonce（响应头无 `unsafe-inline`、脚本/样式 nonce 严格匹配，单测钉死），见 `docs/P4_SECURITY_AUDIT.md` §24；无第三方渗透（P4-12） |
| 13 | Regression Quality | PASS | 全量 **1279/0**（ROUND_P4_2 后，本机）；恒等式 1271 + 8（CSP 5 + 审计告警 3）− 0 = 1279；ROUND_P4_1 后 1271/0、P4 归档时 1242/0；路由钉 60 不变 |
| 14 | Documentation | PASS | 15+ 份 P4 文档，全部从测量/源码派生；已知边界逐份具名 |
| 15 | Production Readiness | **PARTIAL** | 本地可用；增量 CI 已验证（Run 47984176647 与 48016181460）；真机/跨机未验证、提示注入 PARTIAL、两个安全面 BLOCKED ⇒ 不具备对外发布条件 |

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
- **ROUND_P4_2 收口后全量：Executed 1279 tests, with 0 failures（0 unexpected），
  RC=0**（2026-12-08，`swift test`，日志 `/tmp/ppx-p42-full.log`）。
- 数量恒等式：**954（P3.1 基线）+ 288（P4 新增）− 0（删除）= 1242**；
  ROUND_P4_1：**1242 + 29（R3 7 + R4 6 + R5 9 + R2 7）− 0 = 1271**；
  ROUND_P4_2：**1271 + 8（CSP nonce 5 + 安全审计告警 3）− 0 = 1279**。
  增量轨迹：988 → 1034 → 1074 → 1099 → 1143 → 1166 → 1223 → 1242 → 1271 → 1279。
- 契约钉点：路由 60（GodsEyeViewTests / MacNodeContractTests）、
  `ModuleErrorTaxonomyTests.pinnedCensus` 89 → **90**（新增
  `AgentApprovalStoreError` 并按 `.securityViolation` 分类）、
  step-3 刷新字面量（含 fetchKnowledge/fetchMetrics/fetchWorkflows/fetchEngineHistory）。
- 阶段 I 新增：DeveloperPlatformTests 12/12、PerformanceBudgetTests 7/7。
- CI 复核（分层，各有其 Run）：Run **47943578564** success，headSha `3286603`
  （P3.1 基线），954 executed / 1 skipped / 0 failures；Run **47984176647**
  success，headSha `57aa0ed`（P4 增量，含 ROUND_P4_1），1271 executed /
  1 skipped / 0 failures，10/10 步骤；ROUND_P4_2 的 Run **48016181460** success，
  headSha `b09bdfb`，1279 executed / 1 skipped / 0 failures，11/11 步骤（§16）。
  （CI 上的 1 项 skip 为长期存在的 CI-only 跳过，本地为 0。）
- 测试级别：全部为进程内/本机；跨进程仅限本机 socket 探针（R4 含真实
  loopback HTTP 边界探针；ROUND_P4_2 的 CSP/审计告警测试同样以真实 HTTP
  响应取证）；**无跨机、无真机**。

## 8. 性能结果

见 `docs/P4_PERFORMANCE.md`：8 MiB body 上限等 12 个有限上限常量断言；6 项计时
预算实测 0.016–0.148 s（预算为实测 ~50–300 倍）。不覆盖真实引擎推理、mesh 网络、
soak、内存峰值。

## 9. 安全审计结果

见 `docs/P4_SECURITY_AUDIT.md`：20 点 **19 PASS / 1 PARTIAL / 0 FAIL**
（ROUND_P4_2 后；§24 再复核）。唯一的 PARTIAL 是提示注入扫描
（仅围栏+不自动执行+人工批准）。CSP 已从 PARTIAL 收紧：每响应 nonce +
`script-src-attr`/`style-src-attr 'none'`，响应中不存在 `unsafe-inline`
（§16、审计 §20/§24）。BLOCKED 项保持：插件执行（R-36）、Mesh 真实网络执行（R-40）。
审计为源码+测试精读，非第三方渗透/模糊测试。

## 10. 未完成事项（明确边界）

1. 浏览器五态/点击验证：Phase H 三个新面板、P4-10（无 UI）未做真实浏览器操作。
2. 真实 GUI 通知投递依赖系统授权，未在 GUI 中验证。
3. iOS 客户端与真机互通：客户端不在本仓库，NOT VERIFIED。
4. 知识工具步骤接入 Agent/Workflow：为避免伪造引擎，明确未做（PARTIAL）。
5. 提示注入主动检测：未实现（PARTIAL）。
6. ~~CSP 收紧到 nonce~~：**ROUND_P4_2 已关闭**——per-response nonce、
   内联处理器全部迁到 `data-ppx-*` 委托缝、响应中无 `unsafe-inline`（§16）。
7. Mesh 真实网络执行与插件执行：BLOCKED，本阶段不解封。
8. CI：分层验证完成——P3.1 基线 Run 47943578564（954/1 skipped/0）、
   P4 增量 Run 47984176647（1271/1 skipped/0，10/10 步骤）、ROUND_P4_2
   Run 48016181460（1279/1 skipped/0，11/11 步骤，见 §16）；
   macOS `.app` 产物构建在本轮 CI 与本机各验证一次。仍未验证：真机 SMP 联调、
   GUI 通知点击、跨 Mac Mesh、插件沙箱、Developer ID 签名/公证（NOT RUN）。

## 11. 风险登记

| 风险 | 等级 | 说明/缓解 |
| --- | --- | --- |
| R-12 CI 阻塞 | 已缓解 | 分层验证：P3.1 基线 Run 47943578564 success（954/1 skipped/0，headSha `3286603`）；P4 增量 Run 47984176647 success（1271/1 skipped/0，headSha `57aa0ed`）；ROUND_P4_2 Run 48016181460 success（1279/1 skipped/0，headSha `b09bdfb`，11/11 步骤）。`ci.yml` 现在也带 `.app` 打包与计数门禁，防止「空跑绿」 |
| R-36 插件执行 | 阻断项 | 保持 BLOCKED；执行对每种信任等级都拒绝；解封需独立设计 |
| R-40 Mesh 真实执行 | 阻断项 | `UnavailableMeshTransport` 原位；mode=1 全拒；独立验收后才可解封 |
| 提示注入 | 中 | 围栏+不自动执行+人工批准；无主动检测；审批 UI 呈现是最后防线 |
| UI 未浏览器验证 | 中 | 面板逻辑有 JS 级测试断言，未做真实点击路径 |
| 真机/跨机未验证 | 中 | 无第二台 Mac/无 iOS 客户端证据；不得以进程内双端冒充分布式 |
| R-56..R-57（沿用） | 低 | Upgrade 检测为头令牌启发式（R-56）；密钥托管是元数据审计（R-57）——详见 `docs/UPGRADE_RISK_REGISTER.md`；R-55 已于 ROUND_P4_2 关闭（健康探针 + 控制台告警） |
| 非第三方审计 | 低 | 审计深度受限于自证；对外发布前建议独立复核 |

## 12. 部署限制

- Local-Only：控制台仅环回监听；无入站公网面。
- 运行环境：macOS 14+（构建目标），Apple Silicon 本机实测；Intel 未实测。
- 插件执行与 Mesh 真实网络执行不可用（BLOCKED）；Mesh 仅发现状态。
- sensitive/destructive 工具需要所有者审批；审批一次性、带有效期与绑定范围。
- 更新安装要求签名清单 + 网络策略 + 显式决定；恢复备份需 confirm 且重启生效。
- **产品运行边界（定时工作流）**：定时触发只创建 `awaitingIdentity` 运行记录，
  不直接执行。运行推进需 Operator/Owner 提供有效 Agent、设备指纹与租约令牌；
  节点设计上不持有长期无人值守后台凭据，因此「无人值守定时执行」不是本产品的
  能力主张。
- 该构建（p4 分支）的增量已经 CI 验证（Run 47984176647 与 48016181460，见 §16）；
  但两个安全面 BLOCKED、提示注入 PARTIAL、真机/跨机未验证，仍不得作为对外
  发布产物分发；`main` 与 tag `p3.1` 未被本轮触碰。

## 13. 用户现在可以真实使用的范围

在**本机**上，通过控制台（或手机桥，若已有外部 iOS 客户端）：管理 Agent 与任务、
在收件箱里裁决审批、定义并运行/恢复/取消工作流、调用十个引擎并查看执行回执、
导入知识库并做本地检索、生成配对 QR 与撤销设备、接收本地通知记录、创建/校验/
恢复/清除备份、查看健康与指标、用开发者目录列出与干跑工具描述符。
所有写操作仍受 Capability/审批/lease 链约束。

## 14. 最终八问

1. **哪些功能已经可以真实使用？** §13 所列，全部为本地真实路径（见 §2 的调用链）。
2. **哪些功能仍然是 PARTIAL？** 手机控制 Mac 侧（iOS 客户端缺位）、通知的真实 GUI
   投递、知识工具步骤接入、提示注入扫描、浏览器点击验证。（CSP 已于 ROUND_P4_2
   收紧，不再 PARTIAL。）
3. **哪些功能仍然 BLOCKED？** 插件执行（R-36）、Mesh 真实网络执行（R-40）。
4. **是否适合有限内部试运行？** 适合——限单机、限已知操作者、接受真机/跨机
   未验证的前提；不适合多人共享或对外暴露。
5. **是否具备对外发布条件？** 不具备——真机/跨机未验证、提示注入 PARTIAL
   未收紧、两个安全面 BLOCKED、无独立验收；CI 已不再是缺口（§16）。
6. **Mesh 是否仍然 BLOCKED？** 是。`UnavailableMeshTransport` 原位，真实网络执行
   未解封（R-40）。
7. **插件执行是否仍然 BLOCKED？** 是。P2-06/R-36 未解封；目录面只返回元数据。
8. **CI 是否经过真实验证？** 是，分层各有其 Run——P3.1（`3286603`）Run
   47943578564 success（954/1 skipped/0）；P4 增量（`57aa0ed`）Run 47984176647
   success（1271/1 skipped/0）；ROUND_P4_2 Run 48016181460 success
   （1279/1 skipped/0，见 §16，含 `.app` 打包与计数门禁）。
   仍未验证的边界见 §10-8（真机、GUI 通知、跨 Mac、插件沙箱、签名/公证）。

## 15. ROUND_P4_1 审计修复（R2–R5）

本轮在 `p4-productization`（基线 `5f301d1`）之上修复审计发现，全部本地验证
（1271/0）；随后已推送 `57aa0ed`，Branch CI Run **47984176647** success
（1271 executed / 1 skipped / 0 failures），`main`/`master`/`stable`/Tag
`p3.1` 全程未被触碰。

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

### ROUND_P4_2 局限（如实）

- 浏览器真实点击路径仍未验证（CSP 测试读的是真实 HTTP 字节，但不是真人点击）；
- 定时工作流边界（见 §12）按原样陈述，不提供无人值守能力；
- R-56（Upgrade 启发式）与 R-57（密钥元数据审计）未改变，仍按风险册记录。

## 16. ROUND_P4_2 RC 收口（CSP nonce / R-55 告警 / CI 打包门禁）

起点 `57aa0ed`（ROUND_P4_1 的全绿归档），全部改动落在 `p4-productization`；
`main`、`master`、`stable` 与 tag `p3.1`（`3286603`）未被触碰。

### 16.1 CSP nonce 加固（`unsafe-inline` 彻底移除）

- 策略：`LocalWebConsoleServer.securityPolicy(nonce:)` 每响应生成
  `script-src 'self' 'nonce-<128bit base64url>'` 与同值 `style-src`；
  `script-src-attr 'none'`、`style-src-attr 'none'` 让任何回退的内联属性
  成为硬 CSP 违规；无 `unsafe-inline`、无 `unsafe-eval`。
- 页面本体仍是单一静态字节串（`WEBConsoleHTML.document`），无资产路由：
  `<script nonce="__PPX_NONCE__">` 与 `<style nonce="__PPX_NONCE__">`
  在响应期被同一值替换，头部与标签同源铸造、不可能失配。
- 全部 104 处内联处理器迁移到封闭语法委托缝：99 个
  `data-ppx-click`、5 个 `data-ppx-change`、59 个 `data-ppx-style`；
  文档级 click/change 委托 + `ppxRun` 解释器（参数仅
  `this` / `this.value` / `true` / `false` / 整数 / 单引号串）；样式经
  CSSOM `cssText` 注入。就绪文档中内联 `on*=` 与 ` style="` 均为 0，
  `javascript:` 为 0。
- 证据：`ConsoleCSPNonceTests` 5 项（策略无 `unsafe-inline`、头部 nonce 与
  `<script nonce>`/`<style nonce>` 严格相等且全页仅两处 nonce 属性、每响应
  nonce 新鲜且 base64url、就绪标记无内联处理器/样式且表达式全部落在封闭
  语法内、委托与告警运行时字面量在场）；`MacNodeContractTests` 的 PPX 导出
  普查改钉 `data-ppx-*` 缝并断言旧内联拼写不得回归。

### 16.2 R-55 操作员可见告警（审计写失败不再静默）

- `RequestAuditLog.failureCount/lastError` 抬升为控制面文档：
  `/api/health` 新增 `consoleSecurity {failures,lastError,state}`
  （`state=degraded` 从第一次失败起；未装配审计时为 nil 而非伪造 ok）。
- 控制台顶部降级横幅 `#sec-alert`：`watchSecurityAudit()` 读取
  `health.consoleSecurity`，失败 > 0 时提示检查磁盘与权限
  （`logs/console-security.jsonl`）；`secAlert`/`secAlertHint` 已入
  zh-Hans/en 基表与 pt-BR/ko/ar 目录。
- 诊断面板新增探针 `console_security_audit`（`LiveIntegrationDoctor`）：
  写入失败 → failed 且 detail 指明磁盘/权限；无审计面 → skipped；
  App 通过 `NodeConsole.attachConsoleServer` 弱桥读取服务器计数器。
- 证据：`ConsoleSecurityAuditAlertTests` 3 项——毒化审计目录 + 真实
  Upgrade 拒绝 → health `state="degraded"`、failures ≥ 1、探针 failed；
  可写目录对照 → 行真实落盘、`state="ok"`；未装配面 → 块省略、探针 skipped。

### 16.3 CI 门禁补齐（`ci.yml` 落地；临时 `branch-ci.yml` 已于 PR 前删除）

- 新增真实打包步骤：`Scripts/build_dmg.sh --single-arch arm64 --emit-app`
  组装未签名 `.app` 并断言可执行文件存在（签名/公证仍归 release.yml）。
- 新增测试计数门禁：解析 `swift test` 输出，最大 `Executed N tests` 必须
  ≥ **1279**，且任何 failure 计数 > 0 即红（`pipefail` 保住 swift test 的 RC）。
- `branch-ci.yml` 只服务 `p4-productization` 的推送验证，**已于 PR 前收口删除**
  （本次清理提交，删除前其头部双语标注「合并回 main 前删除」、风险册 R-12 与
  本节同步在案）；删除后分支推送不再触发 CI，最终 tip 的云端门禁由 PR 触发的
  `ci.yml`（push/PR → main）承担。
- 本轮 CI 实况（不掩盖红）：首轮 Run **48015690789**（headSha `f9747eb`）
  红在 Build tests——macOS-15 的 swiftc 对 302 重定向的五元头数组拼接报
  「unable to type-check this expression in reasonable time」；本机新工具链
  两种写法皆绿，该红只有 CI 的编译预算能看见。拆分为逐条 `append` 后提交
  `b09bdfb`；Run **48016181460** 的首次排队因 macOS-arm64 容量取消
  （`runner_name:""`、`steps:[]`，见 R-12），rerun 后全绿——1279 executed /
  1 skipped / 0 failures，11/11 步骤，打包与门禁步骤均真实执行。

### 16.4 分层证据对照表

| 层 | Commit | CI Run | 结果 |
| --- | --- | --- | --- |
| P3.1 基线（main） | `3286603` | 47943578564 | success · 954 executed / 1 skipped / 0 failures |
| P4 增量（含 ROUND_P4_1） | `57aa0ed` | 47984176647 | success · 1271 executed / 1 skipped / 0 failures · 10/10 步骤 |
| ROUND_P4_2（代码） | `f9747eb` → `b09bdfb` | 48015690789（红）→ **48016181460**（rerun 绿） | success · 1279 executed / 1 skipped / 0 failures · 11/11 步骤（`.app` 打包 + 计数 ≥ 1279 门禁）；首轮红因与修复见 §16.3 |
| ROUND_P4_2（本 §16 补记） | 本提交（仅文档） | 推送后由 Branch CI 全量复跑 | 文档不改变代码；代码证据以 48016181460（headSha `b09bdfb`）为准 |
| macOS `.app` 产物 | 同上 | 同上 + 本机 emit 构建 | CI 与本机各验证一次（未签名；签名/公证 NOT RUN） |

仍未验证的边界（不得由上表冒充）：真实 iPhone 跨端 SMP 联调、macOS GUI
系统通知中心弹窗与点击、真实跨 Mac Mesh 执行（BLOCKED）、插件沙箱执行
（BLOCKED）、Apple Developer ID 签名/公证（NOT RUN）。

### 16.5 PR 前收口复验（工作流清理 + 时钟炸弹修复）

- 删除临时 `branch-ci.yml`（删除前其头部双语标注「合并回 main 前删除」、
  本节与 R-12 同步在案）；`ci.yml` 保持 `.app` 打包与计数 ≥1279 门禁不变。
- 门禁复验抓出**先于本轮的测试时钟炸弹**：`WorkflowTests` 的调度用例给
  `tick(now:)` 喂固定的 2026-12-08T09:00Z 前后时刻，而 `WorkflowStore.save`
  用真实时钟盖 `createdAt`；真实时间越过 09:00Z 后，`evaluate` 的「创建晚于
  今日触发点等待明日」守卫把调度判成 `.notDue`——一例 XCTUnwrap 红、一例
  `first[0]` 越界使测试进程崩溃。2026-12-08 13:36Z 起本地确定性复现
  （单测 20/20 红、类跑 3/3 红）；同日 08:0x–08:5xZ 的两轮全绿与 CI
  48016181460 均在 09:00Z 前，证明缺陷先于本轮、非本轮引入。
- 机制修复（不重试测试、不降断言）：测试 harness 的 `WorkflowStore` 注入
  固定账本时钟（锚 2026-09-21T14:13:20Z，与 `definition()` 默认一致），
  使伪造 tick 时刻永远晚于 `createdAt`；`WorkflowTests` 46/46、全量
  1279/0 复绿。

— 报告完 —
