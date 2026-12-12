# POST-RUNTIME INTEGRATION AUDIT — 生产接线与安全闭环审计

- 日期：2026-12-12
- 分支：`feat/runtime-production-wiring`（自 `main @ 5ad95593a6054a9e6dd3a200cbe21a5201046c03` 新建）
- 基线：`swift test` 1353 / 0 failures（main 合并 tip，2026-12-11 CI 实测）；tag `v1.0.3` 冻结
- 性质：Sprint 0 式只读审计。**§1–§5 为基线时点事实（冻结）**；§6 为整改追踪表，随本轮实现回填。

> 证据标签（沿用既有口径，本文档扩展为四列）：
>
> | 标签 | 含义 |
> | --- | --- |
> | **源码存在** | 代码路径完整、有 guard/错误分类 |
> | **单元测试覆盖** | 宿主 `swift test` 内有行为断言 |
> | **生产组合根已接线** | `PopopxMacNodeApp.buildStack()` → `NodeConsole.start()` 装配链上真实可达 |
> | **真实外部验证** | 有真实手机 / 真实 Mac 对端 / 真实模型 / 真实媒体工具的联调记录 |
>
> 铁律：前三列任一为 ✅ 都不等于第四列。

---

## 1. 审计方法

1. 全仓 grep 了 `ExecutionTaskRuntime|ZeroTrustDecisionPoint|SentinelEventCollector|SoloAutopilotPlanner|SoloExecutionPipeline` 的引用面：基线时点**只有测试引用**，生产组合根零引用（本轮要解决的核心事实）。
2. 逐条检查任务入口：`NodeConsole.route`（`PopopxMacNodeApp.swift:558`，终点 `:741 engines.execute`）、console drawer 路由（终点 `:3928`）、`invokeEngine`（`:3934`）、`cancelEngineExecution`（`:3970`）、`agentInvoke`（`:4371`）、`applyApprovalControl`（`:4434`）、PAP worker、MCP/隐私工具、`MeshRuntime`。
3. 按 `FEATURE_MATURITY.md` 的 L0–L4 口径标注成熟度；本审计只在有测试名或源码位置支撑时标 ✅。

## 2. 四证据矩阵 — 新 Runtime 五件套

| 能力 | 源码存在 | 单元测试覆盖 | 生产组合根已接线 | 真实外部验证 | 备注 |
| --- | --- | --- | --- | --- | --- |
| `ExecutionTaskRuntime`（12 态状态机） | ✅ | ✅ `ExecutionTaskRuntimeTests` 12 项 | ❌ | ❌ | 基线时点无任何生产引用；`NodeConsole` 装配链不构造它 |
| `ZeroTrustDecisionPoint` | ✅ | ✅ `ZeroTrustDecisionPointTests` 13 项 | ❌ | ❌ | 策略固定注入、无运行期更新 API；组合根未构造 |
| `SentinelEventCollector` | ✅ | ✅（`SoloPipelineTests` 4 项 + 隐式） | ❌ | ❌ | **发现 P0 缺陷**：`SentinelRule.standard` 含 `kind: "*"` 通配规则，`decide()` 的 `first(where:)` 受规则顺序影响，通配可先于精确规则命中；带标准规则时 severity 回退分支对未知 kind 永不执行（见 §4-F1） |
| `SoloAutopilotPlanner` | ✅ | ✅ `SoloPipelineTests` | ❌ | ❌ | 只读解析 + 能力白名单，设计如此 |
| `SoloExecutionPipeline` | ✅ | ✅ `SoloPipelineTests` 12 项 | ❌ | ❌ | 身份门只校验 `deviceID` 非空（弱校验，见 §4-F2）；步骤执行器为注入面，生产无装配 |
| `VerifiedExecutionPrincipal`（本轮新增） | ❌（基线不存在） | ❌ | ❌ | ❌ | 需求见简报阶段一(2) |

## 3. 四证据矩阵 — 生产任务入口（旧链路）

| 入口 | 装配位置 | 终局校验 | 是否经过新 Runtime | 是否经过 ZeroTrust PDP | 备注 |
| --- | --- | --- | --- | --- | --- |
| 手机 `NODE_CMD` 引擎命令 | `MacNodePopopxBridge.continueIncoming` → `incomingCommands()` → `NodeConsole.route` `:741` | `command.authenticated`（桥接白名单盖章）+ 引擎内 `guard command.authenticated` + 哨兵按活体白名单二审 | ❌ | ❌ | 白名单=配对设备；撤销即时生效（哨兵路径） |
| 确定性闭锁 `🔒/LOCK_ALL` | `SBCommandCodec.lockTrigger` 直达 `phantom_sentinel`，不经模型 | `SentinelLockdownPolicy`（authenticated + allowlisted） | ❌ | ❌ | 语义特殊：闭锁是执行器动作，**不得**被 PDP 延迟 |
| Console 引擎 invoke | `NodeConsole.invokeEngine` `:3934` → `TenBusinessEngineHandle.execute(origin: .localConsole)` | loopback + bearer token / CSRF | ❌ | ❌ | 操作者通道 |
| Console drawer 命令 | `:3928 engines.execute(command)` | 同手机链路（`NodeCommand` 自带 authenticated） | ❌ | ❌ | |
| 引擎取消 | `cancelEngineExecution` `:3970` → 引擎登记表 | 执行 ID | ❌ | ❌ | 取消语义见 §4-F5 |
| Agent 调用 | `agentInvoke` `:4371` → `AgentExecutionPipeline.invoke`（13 步链） | lease → capability → approval → idempotency → scheduler → engine | ❌（`AgentTaskStore` 自有 10 态账本） | ❌ | 双状态账本：`AgentTaskStore` vs `ExecutionTaskRuntime`（见 §4-F3） |
| Agent 审批 | `applyApprovalControl` `:4434` + `AgentApprovalGate`（SQLite，boot 失效） | 审批收据绑定请求摘要 | ❌ | ❌ | |
| PAP v1 任务 | `configurePAP()` `:1562` → `PAPWorker` 执行器（LLM/摘要/媒体） | Ed25519 信封 + digest-only | ❌ | ❌ | 跨产品契约，不在 mac 节点内收敛权限 |
| MCP / 隐私工具 `/v1/tools/*` | `PrivacyToolEngine` + 独立审批账本 | 一次性授权收据 | ❌ | ❌ | 独立体系，本轮只登记不迁移 |
| Mesh 派发 | `MeshRuntime.assemble`（`:1491`）→ `UnavailableMeshTransport` | 无物理传输 | ❌ | ❌ | 诚实标记「未连接 / 不可用」，不得伪造 L4 |
| 十个业务引擎 | `TenBusinessEngines.runRegistered`（tracked 派发） | `NodeCommand.authenticated` / origin | ❌ | ❌ | 引擎 ID 与 wire contract 冻结 |

结论：基线时点**没有任何生产入口经过新 Runtime 五件套**；新能力全部处于 L3「宿主测试绿、生产未接线」状态，与 `RUNTIME_UPGRADE_FINAL_REPORT.md` §7「Pipeline 生产接线 未接线 / 引擎任务迁移 未迁移」一致。

## 4. 发现清单（按简报阶段映射）

| ID | 发现 | 证据 | 严重度 | 对应阶段 |
| --- | --- | --- | --- | --- |
| F1 | `SentinelRule.standard` 以 `"*"` 规则兜底，`decide()` 用 `first(where: { $0.kind == event.kind \|\| $0.kind == "*" })`：自定义规则表只要把通配放前面就使精确规则失效；标准表下未知 critical 永不触发 `BLOCK_OPERATION`，severity 回退是死代码 | 源码确认（`SentinelEventCollector.swift:81,191`）；现有测试只覆盖 `rules: []` 裸回退，未覆盖「精确 vs 通配优先级」 | P0 | 一(1) |
| F2 | `SoloExecutionPipeline` 身份门仅 `guard !deviceID.isEmpty`；任何非空字符串（含伪造设备名）可通过 identity gate，与「已验证配对会话」无关 | 源码确认（`SoloExecutionPipeline.swift:139`） | P0 | 一(2) |
| F3 | 双任务账本：`AgentTaskStore`（10 态，agentInvoke 写）与 `ExecutionTaskRuntime`（12 态，无人写）并存，控制台 Task Center 读旧账本；无兼容适配器、无唯一权威 | 源码确认（`configureAgentPipeline` `:1230`；`/api/agent/tasks` 读 `AgentTaskStore`） | P0 | 二(1) |
| F4 | 五件套未进组合根：`NodeConsole.start()` 不构造 `ExecutionTaskRuntime`/PDP/collector/pipeline；console 无运行时状态视图 | grep 零生产引用 | P0 | 二(1)/三(3) |
| F5 | 取消语义不可观测：`Shell` 只有 SIGTERM（无宽限期后 SIGKILL 升级）、无退出状态分相记录；Ollama/MLX 走进程内推理，无物理中断能力声明；无 `cancellationRequested/executionStopping/executionTerminated/cancellationFailed` 四相区分 | 源码确认（`MacNodeModels.swift` Shell/CancellationBox/TimeoutWatchdog） | P0 | 二(2) |
| F6 | `sentinel.webhookSecret` 明文存于 `settings.json`；同仓已有 Keychain 通道（hub/godsEye/assistant 凭据均走 Keychain），唯独该密钥例外 | 源码确认（`TenBusinessEngines+PhantomSentinel.swift` 读取 `config.webhookSecret`；`NodeConfiguration.sensitivePaths` 不含它） | P1 | 三(2) |
| F7 | 引擎动作面不支持 Solo 步骤能力：`solo_autopilot` 只有 `run`/`script` 两个动作；`normalize_audio`/`package_clip`/`read_workspace_file` 无可调用的独立引擎动作 | 源码确认（`TenBusinessEngines+SoloAutopilot.swift` dispatch 表） | P1 | 三(1) |
| F8 | `MeshRuntime` 装配 `UnavailableMeshTransport`；无任何已认证 Mac↔Mac 传输 | 源码确认（`configureMeshRuntime` `:1491`） | 按简报保持 | 四(1) |
| F9 | 控制台状态卡均为真实快照（health/mesh/scheduler），但**没有** Runtime/PDP/Sentinel 运行时视图；`ConsoleRoute.all` 无 runtime 状态路由（pin 65） | 源码确认（`ConsoleRoute` + health 路由） | P1 | 三(3) |
| F10 | 错误分类门（`ModuleErrorTaxonomyTests`）对新增 Error 枚举有钉死普查表；新枚举必须同步登记，否则门红 | 源码确认 | 门禁 | 全程 |

## 5. 冻结的语义边界（不得混淆）

| 名称 | 真实语义 | 本轮动作 |
| --- | --- | --- |
| `zero_trust_warroom` | GOP 视频水印 / 泄露溯源引擎，保留 Engine ID 与 wire contract | 只接线，不改语义 |
| `ZeroTrustDecisionPoint` | 节点级运行时权限决策点 | 接入组合根 |
| `phantom_sentinel` | 确定性物理闭锁执行器（一次性 HMAC 审批） | 保持闭锁直连语义，不引入 PDP 延迟 |
| `SentinelEventCollector` | 结构化安全事件采集与审计 | 修复规则优先级；接生产 |
| `AgentExecutionPipeline` / `AgentTaskStore` / `EngineScheduler` | P2 Agent 执行链与账本 | 保留接口；加兼容适配器，`ExecutionTaskRuntime` 为统一权威 |

## 6. 整改追踪（实现轮回填）

| ID | 状态 | 落点 |
| --- | --- | --- |
| F1 | 完成 | `SentinelEventCollector.decide` 改为精确 kind 优先、规则序无关；`"*"` 通配不再先于精确规则命中，severity 回退只在无精确规则时生效。新增 `SentinelRulePrecedenceTests`（精确/通配顺序、未知 critical 显式 BLOCK_OPERATION）。 |
| F2 | 完成 | `VerifiedExecutionPrincipal` + `VerifiedPrincipalRegistry`（注册挑战、Ed25519 验签、会话 TTL、撤销即时生效、operator 会话能力上限）。`SoloExecutionPipeline.run` 改收 `VerifiedPrincipalSession`，每个步骤执行前复验会话——中途撤销立即停链；非空字符串不再能通过身份门。`VerifiedPrincipalTests` 新增，`SoloPipelineTests` 随之迁移。 |
| F3 | 完成 | `NodeExecutionCoordinator` 成为唯一漏斗：VerifiedExecutionPrincipal → Capability → ZeroTrustDecisionPoint → approval → ToolRegistry → EngineScheduler → engine → SentinelEventCollector。手机 `NODE_CMD`、Console invoke/抽屉、HTTP Console、Agent、PAP、Solo 全部经它执行；`agentInvoke` 走 `mirroredAgentInvoke`——先 `ExecutionTaskRuntime.submit` 再包住 P2 pipeline，统一运行时为权威，`AgentTaskStore` 保留为 P2 内部记录（单向镜像，无双向写）。`NodeExecutionCoordinatorTests` 覆盖身份/PDP/审批/取消/审计门。 |
| F4 | 完成 | `PopopxMacNodeApp.buildStack()` 装配 principal registry、PDP、sentinel collector、`ExecutionTaskRuntime`、coordinator；`NodeConsole` 全部引擎路径经漏斗。新增 `GET /api/runtime/status`、`POST /api/runtime/cancel`、`POST /api/runtime/solo`；`ConsoleRoute` pin 65→68。`ExecutionRuntimeRoutesTests` 覆盖 token 门、方法纪律、decode-before-facade 与 DTO 逐字段拷贝。 |
| F5 | 完成 | `Shell` 取消改为 SIGTERM → 宽限 → SIGKILL（`kill(pid, SIGKILL)`），退出状态扫描 SIGTERM/SIGKILL 可分相；`ExecutionCancellationPhase` 四相（`cancellation_requested` / `execution_stopping` / `execution_terminated` / `cancellation_failed`）。Ollama/MLX 进程内推理无法物理中断时 `engineMayKeepRunning = true` 如实上报，不伪造已停止。`EngineCancellationTests` 扩展。 |
| F6 | 完成 | `SentinelWebhookSecret` 迁移契约：Keychain 写后读回验证成功才清空 `settings.json`；volatile/未打包运行保留文档值并删除易失副本（回滚安全）；解析顺序 文档值 → Keychain。`SentinelWebhookSecretTests` 含本地回环 WebhookCatcher 的 HMAC 端到端验证（迁移后的密钥才是签名所用的密钥）。 |
| F7 | 完成 | `SoloProductionStepExecutor`：`read_workspace_file`（真实读取+摘要）、`generate_script` / `render_video`（经引擎既有动作）、`normalize_audio`（真实 ffmpeg loudnorm）、`package_clip`（真实 `ditto -c -k`）。缺工具/失败/无产物一律显式拒绝，不伪造成功；工作区包含与残留回收由执行器复验。`SoloProductionExecutorTests`。 |
| F8 | 保持 | `UnavailableMeshTransport` 原样保留；控制台 mesh 卡与文档如实标「未连接 / 不可用」（L2/L3 就绪、传输待真实双机），不伪造 L4。 |
| F9 | 完成 | 控制台新增「统一执行运行时」卡：taskID、engine·action（能力）、可信 deviceID、origin、state、审批计数与取消真实相位（`engineMayKeepRunning` 明示）、stateCounts/decision/principal counters（资源占用=运行槽位；逐任务 CPU/内存未采样，卡片如实声明不显示）、sentinelEventCount 审计摘要。数据全部来自 `/api/runtime/status`，无 mock。`RuntimeConsolePanelTests`（面板锚点、路由绑定、委托语法、`t()` 键普查）。 |
| F10 | 完成 | 新错误枚举登记 `ModuleErrorTaxonomyTests` 普查表：`SoloExecutionRefusal`、`CoordinatorRefusal`、`PrincipalRefusal`（`ZeroTrustRefusal` 既有）；持久化扫描表同步新增三行源码位置。门绿。 |

## 7. 诚实边界声明

- 本审计全部结论来自源码与宿主测试，不含真实双机 / 真机手机联调。
- 基线 `1353/0` 为 CI 与本地实测；本轮新增测试后的计数以交付报告为准。
- 本文件 §1–§5 冻结在审计时点；实现差异只回填 §6，不回写历史结论。
