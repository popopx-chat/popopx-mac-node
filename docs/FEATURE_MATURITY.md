# FEATURE_MATURITY — 功能成熟度矩阵（Sprint 0 基线）

- 日期：2026-12-13
- 基线：`main` @ `cb454ef`（tag `v1.0.3` 冻结）；本轮工作分支 `feat/p0-p2-maturity-sync-v1.1-prep`，本分支全量运行 **executed 1527 / failures 0**（2026-12-13，macOS 27 arm64）
- 证据标签：**源码确认** / **测试确认** / **仅文档**
- 成熟度分级（本文档统一口径）：
  - **L4 真实外部联调**：有真实外部组件（真机/真守护进程/真模型/真媒体工具）参与的成功记录。
  - **L3 主机单元/集成测试**：`swift test` 内可重复验证，无真实外部组件。
  - **L2 源码实现**：代码路径完整、有 guard/错误分类，但没有行为测试锁定。
  - **L1 骨架/受限**：接口在、路径存在，但关键能力被显式禁用或只覆盖部分场景。
  - **L0 未实现**：不存在。

> 铁律：L3 不允许包装成 L4；任何「真实 E2E / 硬件基准」声明必须有本机实测记录支撑。

## 1. 十个业务引擎

| 引擎 | 核心动作 | 成熟度 | 边界与说明 | 证据 |
| --- | --- | --- | --- | --- |
| `shadow_cos` 影子首席幕僚 | brief / negotiation prompts | **L3** | 依赖 Ollama；无模型时返回 `modelRefusal` 而非降级；真实模型效果未基准化 | **源码确认 + 测试确认** |
| `zero_trust_warroom` 零信任暗室 | GOP 水印 assign/embed/trace/registry | **L3（媒体）** | 语义是**视频水印/泄露溯源**，不是运行时安全策略点；需要真实 ffmpeg 的嵌入/解出链路只做过参数级与计划级测试 | **源码确认 + 测试确认**；真实 ffmpeg 水印往返 **未实证** |
| `zerotrace_studio` 零痕脱敏 | scrub / anchor / shred | **L3** | `shredSecurely` 已改为 `O_NOFOLLOW`+`fstat`+`lstat` 复核（拒绝符号链接，unlink 前验 inode/dev）；`resolveInput` 已做符号链接解析并按受保护根拒绝 | **源码确认 + 测试确认**（`PathContainmentTests`）；APFS CoW/SSD 重映射导致的物理残留 **无硬件取证**，见 F-02 说明 |
| `solo_autopilot` 一人公司流水线 | 脚本→LTX 渲染→响度归一 | **L3** | 固定管线；当前**没有**「LLM 自拟能力清单」表面（Sprint 2 新增 Planner 以只读方式解析计划+能力白名单）；重型渲染走 `ENGRenderGate` | **源码确认 + 测试确认** |
| `edge_compute_mesh` 边缘算力 | P3 offer/accept/execute/poll/settle | **L3** | 跨机真机矩阵只在 P3.1 文档范围；远程插件传输 BLOCKED（R-40/R-36），不伪造 | **源码确认**；跨机 **仅文档** |
| `morning_tv` 早间电视台 | 播报合成（Ollama+TTS+ffmpeg） | **L3** | 真实 TTS/ffmpeg 输出未在本审计中复跑 | **源码确认 + 测试确认** |
| `phantom_sentinel` 哨兵 | 确定性闭锁（剪贴板/卸载卷/锁屏/Webhook） | **L3** | 一次性 HMAC 审批（`OneShotApprovalGate`）；无模型参与；是**执行器**，不采集遥测（Sprint 2 新增事件采集器） | **源码确认 + 测试确认** |
| `chrono_ark` 数字方舟 | seal/unseal/heartbeat/check | **L3** | 加密归档；路径经 `resolveInput` | **源码确认 + 测试确认** |
| `health_sentinel` 健康哨兵 | PDF/图片解析 + 双耳节拍 WAV | **L3** | Vision/PDFKit 真实文件解析在测试里用小样本；未做大规模真实病历基准 | **源码确认 + 测试确认** |
| `creator_paywall_hub` 付费频道 | 票据校验/发放/领取 | **L3** | 本地账本；无链上/外部支付对账 | **源码确认 + 测试确认** |

## 2. Edge Compute Mesh（P3 契约面）

| 能力 | 成熟度 | 边界 |
| --- | --- | --- |
| offer / accept / execute / poll / settle 全链 | **L3** | 状态机与沙箱由测试锁定；跨 Mac 真机只到 P3.1 记录 |
| lease / capability / approval | **L3** | 审批绑定 lease/参数摘要；SQLite 审批账本（ROUND_P4_1 R3） |
| 远程插件传输 | **L1（BLOCKED）** | R-36/R-40 未解除前保持拒绝，不提供伪通道 |
| 真机跨网 | **仅文档** | P3.1 历史记录；本次审计不重跑 |

## 3. 平台能力（非引擎）

| 能力 | 成熟度 | 说明 | 证据 |
| --- | --- | --- | --- |
| Web Console（18920） | **L3** | Token/CSRF/Host/Origin/节流/CSP nonce；SSE 事件流；`ConsoleCSPNonceTests` 等 | **源码确认 + 测试确认** |
| 手机配对与命令桥（SMP/5225） | **L3** | 白名单设备准入；一次性 15 分钟邀请；`PPXNODE1-…` 签名 | **源码确认 + 测试确认**；真机配对 **仅文档** |
| PAP v1 Worker | **L3** | 签名/摘要/时间窗/注册 allowlist/内容无关回调；`message_id` 去重与回调 outbox **已持久化**（`AgentJSONLedger`，fail-closed），回调重投不重跑任务；独立验收脚本 `Scripts/verify_pap_interop.sh`（`--self-check` + `--mode local` / `--mode registered`，回环真实回调）覆盖信封/摘要/回调验签/明文缺席/篡改/去重/未钉扎发送方；**2026-12-12 `--self-check` 与 `--mode local` 均 PASS**（逐项记录见 `docs/PAP_WORKER.md` §11）；跨产品互通仍 **BLOCKED**，解除须逐条满足 `docs/PAP_WORKER.md` §9 | **源码确认 + 测试确认**（`PAPWorkerTests` + `PAPDurabilityTests` 7 项）；脚本自证与本地回环 **已跑**，真实对端 **未见证**；回调语义为 at-least-once，**非 exactly-once** |
| Agent Task 生命周期 | **L3** | `AgentTaskStore` 10 态 + `AgentApprovalGate` + `EngineScheduler`；自本轮起 `agentInvoke` 先经统一运行时 submit 再包住 P2 pipeline（单向镜像），`AgentTaskStore` 保留为 P2 内部记录 | **源码确认 + 测试确认** |
| 统一引擎任务状态机 | **L3（生产已接线）** | `ExecutionTaskRuntime` 12 态状态机；本轮起 `NodeExecutionCoordinator` 为唯一漏斗，手机 `NODE_CMD`、Console invoke/抽屉、HTTP Console、Agent、PAP、Solo 全部经它执行，统一运行时为权威。真机手机 / 真 Mac 对端联调仍**未见证**，不标 L4 | **源码确认 + 测试确认**（`ExecutionTaskRuntimeTests` 12 项 + `NodeExecutionCoordinatorTests`） |
| 零信任策略决策点（节点级） | **L3（生产已接线）** | `ZeroTrustDecisionPoint`：默认拒绝策略、一次性 HMAC 凭证（task+device+operation+resource+expiry+nonce 绑定）、nonce/吊销持久化跨重启、只读账本 fail-closed；本轮由 `NodeExecutionCoordinator` 在每次引擎执行前调用；`zero_trust_warroom` 水印引擎语义不变 | **源码确认 + 测试确认**（`ZeroTrustDecisionPointTests` 13 项） |
| 哨兵结构化事件采集 | **L3（生产已接线）** | `SentinelEventCollector`：规则匹配**精确 kind 优先、与规则顺序无关**（本轮修复通配吞没）；高风险引擎准入先落 `operation_admitted` 审计行，审计不可写即拒绝执行；锁闭令执行前预检审计账本可写，写失败拒绝触发 | **源码确认 + 测试确认**（`SentinelRulePrecedenceTests` + `NodeExecutionCoordinatorTests` + `SentinelLockdownTests`） |
| Solo 能力计划解析与生产执行 | **L3（执行器已接真实动作）** | `SoloAutopilotPlanner`（只读解析+能力白名单）+ `SoloExecutionPipeline`（会话身份→授权→逐步骤凭证→哨兵停链）+ `SoloProductionStepExecutor`：工作区真实读取、`solo_autopilot` 脚本/渲染动作、真实 ffmpeg loudnorm、真实 `ditto` 打包；缺工具显式拒绝不伪造成功 | **源码确认 + 测试确认**（`SoloPipelineTests` + `SoloProductionExecutorTests`） |
| 已验证执行主体（VerifiedExecutionPrincipal） | **L3（生产已接线）** | 注册挑战（Ed25519 验签）→ 会话（TTL、能力集合、撤销即时生效）→ operator 会话（能力上限由组合根明示注入）；Solo 每步复验、协调器逐任务校验；空字符串设备名不再能通过身份门 | **源码确认 + 测试确认**（`VerifiedPrincipalTests`） |
| 哨兵 Webhook 密钥托管 | **L3** | `sentinel.webhookSecret` 迁移进 Keychain（写后读回验证成功才清空文档值；volatile/未打包运行保留文档值，回滚安全）；签名解析顺序 文档值 → Keychain | **源码确认 + 测试确认**（`SentinelWebhookSecretTests`，含本地回环 HMAC 端到端） |
| 取消语义（四相 + 硬升级） | **L3** | `Shell` SIGTERM → 宽限 → SIGKILL，退出状态分相；运行时四相 `cancellation_requested / execution_stopping / execution_terminated / cancellation_failed`；Ollama/MLX 进程内推理不可物理中断时 `engineMayKeepRunning = true` 如实上报 | **源码确认 + 测试确认**（`EngineCancellationTests`） |
| 控制台运行时状态视图 | **L3** | 「统一执行运行时」卡：taskID、engine·action、可信 deviceID、origin、state、审批计数、取消真实相位、运行槽位与审计计数；数据全部来自 `/api/runtime/status`，逐任务 CPU/内存未采样时如实声明不显示；状态、取消相位与审批计数各配一句用户向解释（zh/en + 三语目录），模型阶梯改称「引擎模型准入阶梯（逐任务）」并注明不等于机器内存档 | **源码确认 + 测试确认**（`RuntimeConsolePanelTests` + `ExecutionRuntimeRoutesTests` + `ConsoleLocalizationTests`） |
| 签名在线自动更新（Sparkle 2 + Runtime Drain Guard） | **L3（框架已接入；线上发布更新未验证）** | Sparkle 2.10.1 仅链接 App 可执行目标；`SUFeedURL`/`SUPublicEDKey` 构建期注入 Info.plist，Ed25519 验签是唯一更新路径（http、无签名、未配置/不匹配公钥一律拒绝）；`UpdateDrainGuard` 在存在非终态执行任务时强制延迟安装（强制安装需机主显式确认且先写审计，审计不可写则不放行）；检查/下载/验签拒绝/延迟安装事件写入 `SentinelEventCollector`；三档策略 `manual`（默认）/`security_only`/`auto` 持久化于 updates 文档；发布 CI 生成签名 `appcast.xml` + `SHA256SUMS`（私钥缺失时安全跳过并告警）。**真实签名公证发布包的线上更新尚未验证** | **源码确认 + 测试确认**（`SparkleUpdatePolicyTests` + `UpdateDrainGuardTests` + `SparkleUpdateRoutesTests` + `SparkleConsolePanelTests`）；真实远端更新 **仅框架级**，未见证 |
| 开箱即用首次引导（零命令行） | **L3（本机已实现；干净 Mac 首启未见证）** | `FirstRunBootstrap` 首启即把 Ed25519 节点种子写入 macOS Keychain（未打包运行降级为 `pairing/node.key` 并在状态载荷里如实告警）；`ConsolePortSelector` 以真实回环 bind 探测，首选端口被占时在 preferred…+19 内回退，全部失败如实报占用；`NodeHardwareProfiler` 读取芯片/内存/磁盘并按 ≤16 / 17–31 / ≥32 GB 给出三档建议；5 项零下载能力与 3 个可选模型包分列，模型包只有机主确认后才下载；原生三步 SwiftUI 引导可跳过、可从菜单栏重开；配对 URI `popopx://node/<id>?fp=…` 严格解析并渲染原生 QR；Web 控制台首卡与原生窗口共用同一状态载荷；身份种子与网格 HKDF 盐拆分为两个文件，身份迁移不再改写历史回程密文的盐。守护进程步骤由 `DaemonInstallGuide` 单一事实源驱动：未安装时一键复制「固定 tag v1.2.0 + SHA-256 校验」安装命令或打开安装指引，已安装未运行时展示真实路径与「重新检测」。**打包 `.dmg` 在干净 Mac 上的真实首次启动未在本轮见证** | **源码确认 + 测试确认**（`OutOfTheBoxOnboardingTests` 39 项：身份托管/端口回退/三档矩阵/URI 与 QR/引导持久化/两条只读路由；`DaemonInstallGuideTests` 5 项 + `MacNodeContractTests` 跨 README/控制台/TSV 锁步）；干净 Mac 首启 **未见证** |

## 4. 成熟度变更记录

| 日期 | 项 | 旧 → 新 | 依据 |
| --- | --- | --- | --- |
| 2026-12-11 | （基线） | — | 本文件即基线 |
| 2026-12-11 | 统一引擎任务状态机 | L1 → **L3（节点级新 Runtime）** | `ExecutionTaskRuntimeTests` 12 项；引擎接口未替换，并存 |
| 2026-12-11 | 零信任策略决策点（节点级） | L0 → **L3** | `ZeroTrustDecisionPointTests` 13 项 |
| 2026-12-11 | 哨兵结构化事件采集 | L0 → **L3** | `SentinelEventCollector` 用例随 `SoloPipelineTests` |
| 2026-12-11 | Solo 能力计划解析（只读） | L0 → **L3** | `SoloPipelineTests` 12 项；执行器注入面未接生产引擎 |
| 2026-12-12 | 统一引擎任务状态机 | L3（未接线）→ **L3（生产已接线）** | `NodeExecutionCoordinator` 唯一漏斗 + `ExecutionRuntimeRoutesTests`；真实外部联调仍未见证 |
| 2026-12-12 | 零信任策略决策点 / 哨兵采集 | L3（未接线）→ **L3（生产已接线）** | 协调器逐任务调用；哨兵精确规则优先 + 审计 fail-closed（`SentinelRulePrecedenceTests`） |
| 2026-12-12 | Solo 执行器 | 注入面未接生产 → **真实动作** | `SoloProductionStepExecutor` + `SoloProductionExecutorTests` |
| 2026-12-12 | 已验证执行主体 | L0 → **L3（生产已接线）** | `VerifiedPrincipalTests`；Solo 每步复验、空字符串身份门移除非空即过的弱点 |
| 2026-12-12 | 取消语义 | 单层 SIGTERM → **四相 + SIGTERM/宽限/SIGKILL** | `EngineCancellationTests`；推理不可中断时如实标注 |
| 2026-12-12 | 哨兵 Webhook 密钥 | 明文 settings.json → **Keychain（回滚安全）** | `SentinelWebhookSecretTests` |
| 2026-12-12 | 控制台运行时视图 | 无 → **L3** | `RuntimeConsolePanelTests`；数据来自 `/api/runtime/status`，无 mock |
| 2026-12-12 | 签名在线自动更新（Sparkle 2 + Drain Guard） | 无 → **L3（框架已接入；线上发布更新未验证）** | `SparkleUpdatePolicyTests` + `UpdateDrainGuardTests` + `SparkleUpdateRoutesTests` + `SparkleConsolePanelTests`；发布 CI 缺私钥安全跳过；真实签名公证包线上更新未验证 |
| 2026-12-12 | 开箱即用首次引导（零命令行） | 无 → **L3（本机已实现；干净 Mac 首启未见证）** | `OutOfTheBoxOnboardingTests` 39 项；路由 pin 72→74；Keychain 身份 + 端口回退 + 三档硬件建议 + 配对 URI/QR + 引导持久化 |
| 2026-12-12 | 守护进程安装排障 | 纯文案提示 → **`DaemonInstallGuide` 单一事实源 + 一键复制/打开指引** | `DaemonInstallGuideTests` 5 项手写常量锁 + `MacNodeContractTests` 校验 README×2/控制台内联/3 份 TSV 同源同摘要；上游 v1.2.0 无 `SHA256SUMS.txt` 资产，文档按钉扎 tag 原始脚本 + 本机实测摘要生成校验行 |
| 2026-12-12 | PAP 独立联调验收 | 无 → **`Scripts/verify_pap_interop.sh`（自证与本地回环已跑；真实对端未见证）** | 脚本内 Swift/CryptoKit 助手为签名与 canonical JSON 的 oracle；`--self-check` 钉 canonical 摘要与 RFC 8032 公钥/验签（CryptoKit Ed25519 签名为随机化，不能钉签名字节）；`--mode local/registered` 需真实控制台，不纳入默认 CI |
| 2026-12-13 | 控制台运行时可读性 | 原始状态字符串 → **用户向一句话解释 + 准入语义标注** | `RuntimeConsolePanelTests` 锚点/键普查扩展；`ConsoleLocalizationTests` 锁三语覆盖；阶梯改称引擎准入带并注明≠机器内存档 |
| 2026-12-13 | PAP 本地回环验收 | 脚本存在 → **`--self-check` + `--mode local` 均 PASS（2026-12-12 UTC）** | 逐项 PASS 行与日期见 `docs/PAP_WORKER.md` §11；跨产品仍 BLOCKED |
| 2026-12-13 | 安装源唯一化普查 | README/控制台/TSV 已同源 → **全仓 shipped 文档守卫** | `MacNodeContractTests.testShippedDocumentsKeepThePinnedInstallAndTheThreeTierVocabulary` 扫描 README×2/CHANGELOG/`docs/*.md`：无可变分支安装链接、无「低于 48 GB」旧档表述、三档词表在场 |
