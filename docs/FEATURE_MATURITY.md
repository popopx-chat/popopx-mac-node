# FEATURE_MATURITY — 功能成熟度矩阵（Sprint 0 基线）

- 日期：2026-12-11
- 基线：`main` @ `581a6c9`，`swift test` 1301 / 0 failures（本机实测）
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
| PAP v1 Worker | **L3** | 签名/摘要/时间窗/注册 allowlist/内容无关回调；`message_id` 去重与回调 outbox **已持久化**（`AgentJSONLedger`，fail-closed），回调重投不重跑任务 | **源码确认 + 测试确认**（`PAPWorkerTests` + `PAPDurabilityTests` 7 项）；回调语义为 at-least-once，**非 exactly-once** |
| Agent Task 生命周期 | **L3** | `AgentTaskStore` 10 态 + `AgentApprovalGate` + `EngineScheduler` | **源码确认 + 测试确认** |
| 统一引擎任务状态机 | **L3（节点级新 Runtime）** | 新增 `ExecutionTaskRuntime` 12 态状态机（含 cancelling/expired）、取消传播+宽限硬取消、截止期、`ENGRenderGate` 准入、重启对账、持久化；**未替换**引擎既有 `AgentTaskStore`/`runRegistered`，两者并存（管线以注入执行器桥接，生产装配未接线） | **源码确认 + 测试确认**（`ExecutionTaskRuntimeTests` 12 项） |
| 零信任策略决策点（节点级） | **L3（节点级新服务）** | 新增 `ZeroTrustDecisionPoint`：默认拒绝策略、一次性 HMAC 凭证（task+device+operation+resource+expiry+nonce 绑定）、nonce/吊销持久化跨重启、只读账本 fail-closed；`zero_trust_warroom` 水印引擎不变 | **源码确认 + 测试确认**（`ZeroTrustDecisionPointTests` 13 项） |
| 哨兵结构化事件采集 | **L3（节点级新服务）** | 新增 `SentinelEventCollector`：严重级+kind→动作规则（LOG_ONLY/ALERT/PAUSE_TASK/BLOCK_OPERATION）、写前审计落盘（重启存活）、不可落盘即拒绝返回 | **源码确认 + 测试确认**（`SoloPipelineTests` 内的 collector 用例） |
| Solo 能力计划解析（只读） | **L3（节点级新服务）** | 新增 `SoloAutopilotPlanner`：JSON 计划解析、能力白名单（5 项）、拒绝绝对路径/`..`/`~`、符号链接解析后工作区包含、受保护根拒绝、≤12 步；`SoloExecutionPipeline` 闭合 计划→身份→授权→逐步骤凭证→哨兵停链 | **源码确认 + 测试确认**（`SoloPipelineTests` 12 项）；步骤执行器为注入面，**未**接真实引擎分发 |

## 4. 成熟度变更记录

| 日期 | 项 | 旧 → 新 | 依据 |
| --- | --- | --- | --- |
| 2026-12-11 | （基线） | — | 本文件即基线 |
| 2026-12-11 | 统一引擎任务状态机 | L1 → **L3（节点级新 Runtime）** | `ExecutionTaskRuntimeTests` 12 项；引擎接口未替换，并存 |
| 2026-12-11 | 零信任策略决策点（节点级） | L0 → **L3** | `ZeroTrustDecisionPointTests` 13 项 |
| 2026-12-11 | 哨兵结构化事件采集 | L0 → **L3** | `SentinelEventCollector` 用例随 `SoloPipelineTests` |
| 2026-12-11 | Solo 能力计划解析（只读） | L0 → **L3** | `SoloPipelineTests` 12 项；执行器注入面未接生产引擎 |
