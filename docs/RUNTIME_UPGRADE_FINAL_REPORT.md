# FINAL ENGINEERING REPORT — Secure, Observable, Extensible Personal AI Execution Runtime

- 日期：2026-12-11
- 角色：首席 macOS / Swift 架构师（AI Agent Runtime）与安全负责人 [0.1.12]
- 基线：`main` @ `581a6c9`（PR #2 合并 tip，`swift test` 1301/0）；tag `p3.1` 原位未动
- 交付节奏：Sprint 0 审计 → P0 安全基线（Sprint 1）→ P1 统一 Runtime + 引擎联动（Sprint 2）→ 自动化测试与版本对齐（Sprint 3）
- 证据标签沿用 Sprint 0 口径：**源码确认** / **测试确认** / **仅文档**；本报告所有结论均可按文件与测试名复核。

> 红线复核：未执行 `git reset` / `git clean` / 历史改写 / `git push` / Release 创建；
> 工作区既有未提交与未跟踪文件原样保留；本地优先与零公网端口暴露未变（console 仅
> `127.0.0.1:18920`、Chat WS 仅 `127.0.0.1:5225`，未引入局域网扫描 / mDNS / Bonjour）。

---

## 1. 执行摘要

| 阶段 | 内容 | 结果 |
| --- | --- | --- |
| Sprint 0 | `docs/ENGINEERING_AUDIT.md`、`docs/FEATURE_MATURITY.md`、`docs/SECURITY_AUDIT.md`（逐结论带证据标签；审计文档按自定规则冻结在基线时点） | 完成 |
| Sprint 1 (P0) | F-01 路径/符号链接逃逸、F-02 shred 跟随链接、F-03 PAP 去重持久化、F-04 回调 Outbox | 4 项全部修复并测试锁定 |
| Sprint 2 (P1/P2) | `ExecutionTaskRuntime` 12 态统一状态机；Zero Trust PDP；Sentinel 事件采集；Solo 计划解析与闭链流水线 | 5 个节点级新服务，37 项新测试 |
| Sprint 3 | 测试矩阵 ①②③④、版本/构建脚本对齐、门禁抬升 | 全部落地 |

- 全量 `swift test`：**Executed 1353 tests, with 0 failures**（本机实测，exit 0，2026-12-11）
- 新增测试 52 项：PAPDurabilityTests 7 + PathContainmentTests 8 + ExecutionTaskRuntimeTests 12 + ZeroTrustDecisionPointTests 13 + SoloPipelineTests 12（1301 → 1353）
- CI 计数门：1301 → 1316（Sprint 1）→ **1353**（Sprint 2，本次）
- 既有十个业务引擎的对外接口（`execute` / `invoke` / `dispatch` / `runRegistered`）**未改签名**；路由钉（route pin 65）不变——本轮未新增 console 路由
- `NodeErrorTaxonomyTests` 门禁：4 个新错误枚举全部登记入钉死普查表并配 6 条类别抽样

## 2. Sprint 0 — 三份审计文档

| 文档 | 性质 | 与后续阶段的关系 |
| --- | --- | --- |
| `docs/ENGINEERING_AUDIT.md` | 基线 `581a6c9` 时点的源码事实（模块地图、执行路径、持久化面、错误分类） | 按文件头自定规则**冻结**，不倒写 Sprint 1+ 变更 |
| `docs/FEATURE_MATURITY.md` | 十个引擎 + 平台能力的 L0–L3 成熟度表，逐项标注证据 | Sprint 1/2 完成后滚动更新（含「成熟度变更记录」） |
| `docs/SECURITY_AUDIT.md` | 威胁面与 F-01…F-07 发现清单 + §7 修复追踪 | Sprint 1/2 修复状态逐项回填 |

关键审计事实（影响后续设计）：
- `zero_trust_warroom` 引擎实为 **GOP 水印/泄露溯源**，不是运行时策略点（源码确认）→ Sprint 2 的策略点必须是**新节点级服务**，不能冒充引擎既有语义。
- `solo_autopilot` 无 LLM 自拟能力清单表面（源码确认）→ Planner 以**只读解析 + 能力白名单**方式新增，LLM 输出只能提供计划文本。
- `phantom_sentinel` 是确定性闭锁执行器（一次性 HMAC 审批），**不采集遥测** → 事件采集器作为新服务补位。

## 3. Sprint 1（P0 安全基线）— F-01…F-04 修复

| ID | 修复 | 关键实现点 | 锁定测试 |
| --- | --- | --- | --- |
| F-01 | 输入路径穿越/符号链接逃逸 | `resolveInput` 先 `resolvingSymlinksInPath()`，再逐组件拒绝 sealed/vault/sandboxes/pairing 受保护根；返回解析后 URL；`AppPaths.isContained` 注释改为「仅词法检查」 | `PathContainmentTests`（3 拒绝 + 2 放行 + 兄弟前缀不误伤） |
| F-02 | `shredSecurely` 跟随链接破坏目标 | `open(O_WRONLY\|O_NOFOLLOW\|O_NONBLOCK\|O_CLOEXEC)` + `fstat` 常规文件校验 + `pwrite` 覆写 + `fsync`，unlink 前 `lstat` 复核 inode/dev；FIFO 不阻塞 | `PathContainmentTests`（链接被拒且目标字节不变；硬链接见证覆写后 unlink；FIFO 不挂起） |
| F-03 | PAP `message_id` 去重仅内存 512 条 | 新 `PAPMessageLedger`（`pap-messages.json`，`AgentJSONLedger` 0700/0600）**写前落盘**；只读/不可写 fail-closed → `stateUnavailable`（HTTP 503 经 facade）；24h 保留期 | `PAPDurabilityTests`：重启后重放拒绝（对照组无账本会二次执行）、未来 schema 拒绝执行、0600 权限 |
| F-04 | 回调单发即弃 | 新 `PAPCallbackOutbox`（`pap-callbacks.json`）**先入队再 POST**；指数退避（默认 5 次 / ≈60 min）重投时重签 `issued_at`；**绝不重跑任务**；超预算计入 `abandoned` | `PAPDurabilityTests`：失败入队→重投成功、重启恢复、预算耗尽计数 |

诚实边界：回调语义为 **at-least-once**，不是 exactly-once；`PAPTaskResult` 维持 digest-only，不因重投扩大数据面。

## 4. Sprint 2（P1/P2）— 统一 Runtime 与三引擎联动

### 4.1 `ExecutionTaskRuntime`（新，`Sources/PopopxMacNode/Execution/ExecutionTaskRuntime.swift`）

- 12 态统一状态机：`created → queued → awaitingIdentity / awaitingAuthorization / awaitingApproval → ready → running → completed / failed / cancelling / cancelled / expired`；`mayTransition` 只允许合法迁移，非法迁移抛 `ExecutionTaskError`。
- 三道门按规范顺序（identity → authorization → approval）满足，乱序拒绝（`gateNotExpected`）；未就绪启动拒绝（`notReady`）。
- 取消传播：`cancel` 触发子 `Task` 协作取消；宽限期后 `tick` **硬取消**结算（操作忽略取消也收敛到 `cancelled`）；迟到完成不能改写终态。
- 截止期：等待类状态过期 → `expired`；running 过期 → cancelling → cancelled（"deadline exceeded"）。
- 准入：接入既有 `ENGRenderGate.reserve(weight:memoryGB:)`，拒绝 → `failed` + `gateRefused`。
- 持久化：`execution-tasks.json`（`AgentJSONLedger`）；boot 时未决任务对账为 `failed`（"process restarted"）。
- 边界：**未替换** `AgentTaskStore` / 引擎 `runRegistered`；二者并存，本轮不做迁移（避免破坏十个引擎既有可用接口）。

### 4.2 `ZeroTrustDecisionPoint`（新，`Sources/PopopxMacNode/Policy/ZeroTrustDecisionPoint.swift`）

- 默认拒绝：空策略 = `denyAll`；未知设备/操作/资源一律拒绝；资源前缀按组件边界匹配（`workspace2` 不命中 `workspace`）。
- 一次性凭证：HMAC-SHA256 签名体绑定 `taskID + deviceID + operation + resource + nonce + issued/expires`；`redeem` 顺序：签名（常量时间比较）→ 绑定 → ±5s 时钟偏移 → 过期 → 吊销 → 重放 → 容量 → 落盘；任一失败 fail-closed。
- 持久化：nonce 账本与吊销列表跨重启（`zero-trust.json`，上限 4096 nonce，剪枝过期项）；账本只读/未来 schema → `ledgerUnavailable`。
- 密钥：`zero-trust.key` 经既有 `ApprovalKeyFile` 载入/创建。

### 4.3 `SentinelEventCollector`（新，`Sources/PopopxMacNode/Execution/SentinelEventCollector.swift`）

- 结构化事件（severity + kind + subject + detail）；kind→动作规则表：`integrity_violation` / `path_escape_attempt` / `credential_replay` → BLOCK_OPERATION；`policy_denial` / `auth_failure` / `task_timeout` / `step_failed` / `plan_refused` → ALERT；未知 kind 按严重级回退（critical→block，warning/notice→alert，info→logOnly）。
- 审计账本写前落盘（`sentinel-audit.json`，512 容量）；**不可落盘即抛错**——调用方必须据此拒绝动作，而不是静默降级。

### 4.4 `SoloAutopilotPlanner` + `SoloExecutionPipeline`（新，`Execution/`）

- Planner（只读）：JSON 计划解析；能力白名单 `read_workspace_file / generate_script / render_video / normalize_audio / package_clip`；拒绝空计划、>12 步、绝对路径、`..`、`~`；符号链接解析后必须落在工作区内；受保护根（sealed/vault/sandboxes/pairing）拒绝。
- Pipeline 闭链：`runtime.submit(gates: [.identity, .authorization])` → 身份检查 → 计划解析 → 计划级 `solo.plan` 凭证 authorize+redeem → `runtime.start` 内逐步骤 `solo.<capability>` 凭证 + 执行器回调 → 哨兵决策（block→`blocked`、pause→`paused`、alert→继续）→ 依终态收敛报告。
- 诚实边界：步骤执行器是**注入面**（`SoloStepExecutor`），本轮**未**把管线接入 Console 路由或真实引擎分发；闭链的每一步拒绝/停链语义均有测试锁定，但「生产装配」不在本轮范围。

### 4.5 Sprint 3 测试矩阵对号入座

| 要求 | 测试 |
| --- | --- |
| ① PAPWorker 重启去重 | `PAPDurabilityTests.testReplayAcrossRestartIsRefused…`（含对照组证明无账本会重跑） |
| ② Outbox 离线持久化/恢复且不重跑 | `PAPDurabilityTests`：失败入队→重投；重启恢复重投；`calls` 计数证明任务只执行一次 |
| ③ Zero Trust 篡改/过期/重放/吊销拒绝 | `ZeroTrustDecisionPointTests`（13 项，含跨重启重放与吊销） |
| ④ 路径穿越拦截 + Solo→ZeroTrust→Sentinel 全链 | `PathContainmentTests`（8 项）+ `SoloPipelineTests`（12 项，含自提权、符号链接逃逸、BLOCK/PAUSE 停链、审计重启存活） |

## 5. 版本与构建脚本对齐

| 项 | 值 | 证据 |
| --- | --- | --- |
| `NodeVersion.current` | `1.0.3`（major 1 / minor 0 / patch 3） | **源码确认**：`Models/MacNodeModels.swift:182` |
| `Scripts/build_dmg.sh` 默认 | `DEFAULT_VERSION="1.0.3"`、`DEFAULT_BUILD="5"` | **源码确认**：`Scripts/build_dmg.sh:37-48` |
| README 示例 | `--version 1.0.3 --build 5`（中英一致） | **源码确认**：`README.md:99-102`、`README.zh-CN.md:92-95` |
| 既有 tag | `v1.0.3` 保持原位；本轮**未**创建任何 Release | `git tag` 复核 |

结论：三方（源码 / 脚本默认 / 文档示例）一致；本轮不触发打包与发布。

## 6. 门禁与回归防护

- `ModuleErrorTaxonomyTests`：新枚举 `ExecutionTaskError` / `ZeroTrustRefusal` / `SoloPlanError` / `SentinelError` 登记入钉死普查表；6 条新抽样断言类别（nonRetryable / resourceExhausted / permission / securityViolation 等）。
- CI 计数门 `.github/workflows/ci.yml`：**≥1353 executed / 0 failures**（Sprint 1 曾抬至 1316，本次再抬至 1353）；`.app` 构建步骤不变。
- 本地优先约束复核：本轮新增代码无监听端口、无 mDNS/Bonjour、无局域网扫描；跨产品调度仍只经 PAP v1（Ed25519 `field=value`、Payload SHA-256、±120s 窗口）契约，未改协议形状。

## 7. 未完成 / 真实环境边界（必须如实声明）

| 项 | 状态 | 说明 |
| --- | --- | --- |
| 真实外部联调 / 真机实测 | **未进行** | 本轮全部为单元/宿主测试；PAP 对端、手机配对、跨 Mac 派发均未在真实设备复测 |
| 硬件性能基准 | **无** | 报告中无任何推算性能数字被包装为基准 |
| Pipeline 生产接线 | **未接线** | 执行器为注入面；console 路由未新增（route pin 65 不变） |
| 引擎任务迁移 | **未迁移** | `AgentTaskStore`/`runRegistered` 原样保留；新 Runtime 并存 |
| shred 物理残留 | **无硬件取证** | CoW/SSD 物理擦除不承诺；代码层语义（O_NOFOLLOW + 覆写 + unlink）已测试 |
| 回调语义 | at-least-once | 重投可能重复通知；不重跑任务 |

## 8. 变更文件清单

修改（8）：`.github/workflows/ci.yml`、`Engines/TenBusinessEngines.swift`、`Engines/ZeroTraceStudio/TenBusinessEngines+ZeroTraceStudio.swift`、`Models/MacNodeModels.swift`、`PAP/PAPProtocol.swift`、`PAP/PAPWorker.swift`、`PopopxMacNodeApp/PopopxMacNodeApp.swift`、`Tests/…/ModuleErrorTaxonomyTests.swift`

新增源码（6）：`Execution/ExecutionTaskRuntime.swift`、`Execution/SentinelEventCollector.swift`、`Execution/SoloAutopilotPlanner.swift`、`Execution/SoloExecutionPipeline.swift`、`PAP/PAPPersistence.swift`、`Policy/ZeroTrustDecisionPoint.swift`

新增测试（5）：`PAPDurabilityTests`（7）、`PathContainmentTests`（8）、`ExecutionTaskRuntimeTests`（12）、`ZeroTrustDecisionPointTests`（13）、`SoloPipelineTests`（12）

新增/更新文档（4）：`ENGINEERING_AUDIT.md`（Sprint 0，冻结）、`FEATURE_MATURITY.md`、`SECURITY_AUDIT.md`、本报告

## 9. 结论

- P0 安全基线（F-01…F-04）全部修复且被测试锁定；统一任务状态机、零信任策略点、哨兵事件采集、Solo 计划闭链以**节点级新服务**落地，未推翻重写任何既有引擎接口。
- `swift test` 全量 **1353/0** 通过（本机实测）；CI 计数门已抬至 1353，但本次**未推送**，GitHub Actions 上的门禁执行属于下一次获授权推送后的验证点。

- 所有「已实现 / 已测试 / 未实证」的边界均按标签区分；无虚假基准、无推算性能宣称、无未经授权的推送或发布。
