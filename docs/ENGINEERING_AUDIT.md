# ENGINEERING_AUDIT — popopx-mac-node 源码与安全现状审计（Sprint 0）

- 日期：2026-12-11
- 基线：`main` @ `581a6c9`（Merge PR #2 `feat/pap-worker`），工作树 clean
- 基线测试：`swift test` → **Executed 1301 tests, with 0 failures**（本机实测，2026-12-11）
- 审计执笔：首席 macOS / Swift 架构师（AI Agent Runtime）[0.1.12]
- 证据标签：
  - **源码确认**：已通过 `Sources/` 实际代码确认（附符号/文件）
  - **测试确认**：已通过 `Tests/` 中既有测试或本次审计实跑确认
  - **仅文档**：只有文档/注释描述，未在本次审计中取得源码或测试证据

> 规则：本文件只记录 **基线 `581a6c9` 时点** 的事实。Sprint 1/2/3 之后的变更
> 会在 `docs/SECURITY_AUDIT.md` 的「修复追踪」与最终交付报告中另行记录，
> 不在本文件里倒写历史。

---

## 1. 仓库与构建形态

| 项 | 事实 | 证据 |
| --- | --- | --- |
| 语言/工具链 | Swift tools 5.10，`swiftLanguageVersions: [.v5]`，平台 macOS ≥ 14 | **源码确认**：`Package.swift` |
| 产品 | 库 `PopopxMacNode` + 可执行 `PopopxMacNodeApp` + 测试 target | **源码确认**：`Package.swift` |
| 链接框架 | Foundation, Network, CryptoKit, CoreImage, AppKit, ServiceManagement, EventKit, UserNotifications；exe 增 SwiftUI | **源码确认**：`Package.swift:23-45` |
| 版本标识 | `NodeVersion.current = 1.0.3`；`schemaRevision = 3` | **源码确认**：`Models/MacNodeModels.swift`（`NodeVersion`） |
| 打包脚本 | `Scripts/build_dmg.sh`（默认 `DEFAULT_VERSION="1.0.3"`，`--emit-app` 未签名 .app）、`Scripts/build-release.sh` | **源码确认**：`Scripts/build_dmg.sh:37`、`Scripts/build-release.sh` |
| CI 门禁 | `.github/workflows/ci.yml`：`swift build --build-tests` → `build_dmg.sh --emit-app` → `swift test` 计数门 **≥1301 / 0 failures** | **源码确认**：`.github/workflows/ci.yml` |
| 发布工作流 | 仅 `v*` tag 或 workflow_dispatch 触发（`release.yml`），与 CI 解耦 | **仅文档**：ci.yml 头注释（本次未逐行读取 release.yml 全文） |
| 分支/标签 | `main` 581a6c9；tag `p3.1` 原位（37b5bda） | **测试确认**：`git log` / 项目记忆交叉核对 |

## 2. 模块四 · 十个业务引擎（运行形态）

一个 actor `TenBusinessEngines` 持有全部引擎状态与共享管线；每个引擎的实现是
该 actor 的一个 extension 文件；`dispatch` 是唯一路由表。

| # | EngineKind raw | 中文名 | 实现文件 | 事实要点 | 证据 |
| --- | --- | --- | --- | --- | --- |
| 1 | `shadow_cos` | 影子首席幕僚 | `Engines/ShadowCOS/` | 简报 / 谈判提示词；走本地 Ollama；工作区文件引用走 `resolveInput` | **源码确认** |
| 2 | `zero_trust_warroom` | 零信任微团队暗室 | `Engines/ZeroTrustWarroom/` | **实际是 GOP 关键帧水印注入与泄露溯源引擎**（ffmpeg 流拷贝切片+concat；`ENGGopWatermark`），不是运行时安全策略决策点 | **源码确认**：`TenBusinessEngines+ZeroTrustWarroom.swift` |
| 3 | `zerotrace_studio` | 零痕视觉脱敏工作台 | `Engines/ZeroTraceStudio/` | 媒体元数据清除、锚定、`shred`（覆写+unlink）；`shredSecurely` 当前跟随符号链接（本次 Sprint 1 修复目标） | **源码确认**：`shredSecurely` |
| 4 | `solo_autopilot` | 一人公司全自动流水线 | `Engines/SoloAutopilot/` | 固定管线：脚本（Ollama）→ LTX-2.5 MLX 渲染 → 48 kHz 归一化；无 LLM 自拟 Capability 的表面 | **源码确认**：`soloPipeline` |
| 5 | `edge_compute_mesh` | 边缘算力共享节点 | `Engines/EdgeComputeMesh/` | P3 契约（offer/accept/execute/poll/settle + 沙箱 + 哈希链）；远程插件传输保持 BLOCKED（R-40/R-36），不伪造 | **源码确认** + P3 文档 |
| 6 | `morning_tv` | 私人定制早间电视台 | `Engines/MorningTV/` | 本地播报合成（Ollama 文稿 + TTS/ffmpeg 流程），feed 解析器 `ENGFeedParser` | **源码确认** |
| 7 | `phantom_sentinel` | 物理空间哨兵 | `Engines/PhantomSentinel/` | **确定性闭锁状态机**：引擎开关→配对白名单→冷却→一次性 HMAC 审批→剪贴板/卸载卷/锁屏/Webhook；无模型参与；回执写 `ledger/lockdown.json`。**不是**通用遥测/异常事件采集器（Sprint 2 新增采集器） | **源码确认**：`performSentinelLockdown` |
| 8 | `chrono_ark` | 时光数字方舟 | `Engines/ChronoArk/` | 本地加密归档（seal/unseal/heartbeat/check），路径经 `resolveInput` | **源码确认** |
| 9 | `health_sentinel` | 零泄露私人健康哨兵 | `Engines/HealthSentinel/` | 本地 PDF/图片解析（Vision/PDFKit/NaturalLanguage），双耳节拍 WAV 合成 | **源码确认** |
| 10 | `creator_paywall_hub` | 大 V 防盗版付费频道管家 | `Engines/CreatorPaywallHub/` | 本地票据账本（`ledger/paywall.json`）校验/发放/领取 | **源码确认** |

共享支撑（`Engines/Support/`）：`ENGRenderGate`（内存准入闸，heavy/light 配额 +
投影可用内存采样）、`ENGOllama`（127.0.0.1:11434 客户端）、`ENGFFmpeg`（绝对路径探针 +
参数数组调用）、`ENGFiles`、`ENGNet`（目标 allowlist + 回环拒绝）、`ENGGopWatermark`、
`ENGStudioFlow`、`ENGWav`、`ENGHashChain` 等。**源码确认**。

引擎协议层（P1-02）：`NodeEngineProtocol` + `TenBusinessEngineHandle` 为每个引擎提供
identity/capabilities/validate/health/cancel；handle 一律委托到同一 `invoke` 入口，
不另开业务路径。**源码确认**。路由表与能力表的漂移由 `EngineProtocolTests` 解析
`dispatch` 源码对齐。**测试确认**（P4 记录：`EngineProtocolTests`）。

## 3. 端口与网络边界（本次审计的硬事实）

| 端口 | 绑定 | 用途 | 鉴权 | 证据 |
| --- | --- | --- | --- | --- |
| `127.0.0.1:18920` | 仅回环（`NWListener` 强制 `isLoopback`，非回环拒启） | 本地 Web Console（HTTP + SSE，无 WebSocket） | `X-PPX-Token`（常量时间比较，24 字节随机，进程级）/ `?t=` / 一次性交换码换 HttpOnly 会话 cookie + `X-PPX-CSRF` 同步器令牌；Host/Origin 必须为回环 authority；认证失败指数退避（5 次免费，2^(n-5) 秒，封顶 60 s）；无 OPTIONS | **源码确认**：`LocalWebConsoleServer.swift`（`admit`/`requireCSRFIfCookieBound`/`assertLocalAuthority`/`isLoopbackAuthority`/`isLoopbackOrigin`/`refused` 节流）；**测试确认**：`ConsoleWebSocketBoundaryTests`、`ConsoleCSRFTests`、`ConsoleCSPNonceTests` |
| `127.0.0.1:5225` | 仅回环（聊天守护进程 `popopx-chat --chat-server-port`） | POPOPX Chat 本地控制 WebSocket（`ws://` 明文，**守护进程无任何认证**） | 无（外部守护进程的设计事实）；节点是该 socket 的**客户端**；真正的准入在桥接 actor 的配对白名单 | **源码确认**：`Core/MacNodePopopxBridge.swift` 顶部 Wire facts/Threat model；`MacNodeModels.swift`（`NodeWire.popopxControlPort`）；**仅文档**：`runLocalTCPServer(Just "127.0.0.1")` 的 Haskell 源码（本仓库不含，按桥接注释记录） |
| `127.0.0.1:11434` | 仅回环 | 本地 Ollama 推理 | 无（Ollama 自身）；节点只发往固定回环地址；`ENGNet` 拒绝公网目标 | **源码确认**：`ENGOllama.host`、`Inkling2MiniAdapter.defaultOllamaEndpoint`、`ENGNet` |
| 出站 HTTPS | 按白名单 | PAP 回调/注册、更新清单、Webhook（默认关闭）、iMIP/SMTP 等 | https 强制（回环 http 例外）；Webhook 带 HMAC；更新清单只认 https:443 + 固定主机、拒绝重定向 | **源码确认**：`PAPWorker.httpsOrLoopbackURL`、`upManifestNote`（控制台文案与路由）、`postLockdownWebhook` |

**结论**：不存在监听局域网/公网的入站端口；无 mDNS/Bonjour 广播代码（全仓 `NWBrowser`
/`NetService`/`Bonjour` 检索为 0）。**源码确认**。

## 4. 通信与跨产品契约

| 通道 | 形态 | 证据 |
| --- | --- | --- |
| 手机 ↔ 节点 | 端到端加密 SMP 队列（POPOPX Chat daemon）；节点只见到联系人 id，命令必须来自白名单设备 | **源码确认**：`MacNodePopopxBridge.acceptIncoming`；**测试确认**：桥接/配对相关测试套件 |
| 节点 ↔ 手机结果回传 | `signaling.deliver(...)` + 磁盘 outbox（桥接层） | **源码确认**：`MacNodePopopxBridge` |
| PAP v1（Suite/Bot Studio → 节点） | `pap_version="1.0"`；`field=value` Ed25519 签名体（非 JSON）；Payload SHA-256；±120 s 时间窗；本地直达（bearer + 自签）与注册中继（发送方指纹 allowlist）双通道；回调为 `output_sha256/output_bytes/output_characters` + 白名单元数据 | **源码确认**：`PAP/PAPProtocol.swift`、`PAP/PAPWorker.swift`；**测试确认**：`PAPWorkerTests`（16）、`PAPConsoleRoutesTests`（6） |
| Edge Compute Mesh | P3 `RemoteTaskProtocol`/lease/capability/approval 全链；跨机真机验证只到 P3.1 记录的范围 | **源码确认** + `docs/P3_*.md`；**仅文档**：跨 Mac 真机矩阵的历史结论 |

## 5. External 依赖清单

| 依赖 | 用途 | 缺失时行为 | 证据 |
| --- | --- | --- | --- |
| `popopx-chat` 守护进程（外部二进制） | SMP 端到端加密信道、配对邀请、文件收发 | 桥接状态 `impaired`，控制台提示；无本地命令入口 | **源码确认**：`MacNodePopopxBridge.launchDaemon`（`Process.executableURL` 绝对路径 + 参数数组） |
| Ollama（`127.0.0.1:11434`） | 本地 LLM 推理（简报、脚本、播报等） | 引擎返回 `modelRefusal`（依赖不可用类），不静默降级 | **源码确认**：`ENGOllama`、`modelRefusal` |
| `ffmpeg`/`ffprobe` | 媒体切片/合成/归一化/水印 | 引擎返回 `ffmpegMissing`（依赖不可用），不伪造产物 | **源码确认**：`ENGFFmpeg.probe`、各引擎 guard |
| `python3` | ZeroTrace Studio 的辅助流程（`ENGStudioFlow`） | 流程失败并返回结构化错误 | **源码确认**：`ENGStudioFlow` |
| `/usr/bin/pmset`、`CGSession` | 哨兵锁屏/显示器睡眠 | 步骤 outcome 标注 unavailable，闭锁其余步骤照常 | **源码确认**：`performSentinelLockdown` ④ |
| Homebrew 安装命令 | wizard 一键安装（用户显式点击） | 安装失败日志回显 | **源码确认**：`HardwareProfilerAndInstaller.swift:722`（`/bin/bash -c` 固定字面量；无用户输入插值 —— Sprint 1 审计保留项） |
| SwiftPM 外部包 | **无第三方包依赖** | — | **源码确认**：`Package.swift`（无 `dependencies:`） |

## 6. 持久化版图（节点自有状态）

| 文件（`~/Library/Application Support/…` 之下） | 内容 | 写入纪律 | 证据 |
| --- | --- | --- | --- |
| `config/settings.json` | 设置文档（schema v1，未来 schema 只读） | `SettingsStore` 原子写 | **源码确认** |
| `ledger/engines.json` | 引擎计数器/忙碌 | `ENGFiles.writeJSON` | **源码确认** |
| `ledger/engine-executions.json` | 内容无关执行回执 | `AgentJSONLedger` | **源码确认** |
| `ledger/lockdown.json` | 闭锁回执（≤200） | `ENGFiles.writeJSON` | **源码确认** |
| `ledger/paywall.json` / `vaults.json` / `mesh_inbox.json` | 业务账本 | `ENGFiles` / `AgentJSONLedger` | **源码确认** |
| 配对身份 `pairing/node.key`（0600）、白名单 | 设备授权 | 硬化写 | **源码确认** |
| `pap/keys` | PAP Ed25519 种子 | `MeshKeyFileStore` | **源码确认** |
| **PAP `message_id` 去重** | **仅内存 512 条 FIFO** | 无持久化 | **源码确认**：`PAPWorker.processedOrder/processedSet` |
| **PAP 回调失败重试** | **无**（单次 5 s，失败只计数） | 无 | **源码确认**：`PAPWorker.deliverCallback` |

## 7. 测试与门禁现状

- 全量：**1301 / 0 failures**（本机 2026-12-11 实测，19.8 s，并行）。**测试确认**。
- 测试目录：`Tests/PopopxMacNodeTests/`（约 90 个测试文件，覆盖引擎契约、Agent 管道、
  Mesh、Console 边界、PAP、审批、沙箱、备份等）。**源码确认**（目录清单）。
- 计数门：CI 固定下限 1301（`ci.yml`）；任何新增测试不降低既有门禁。**源码确认**。
- 已知门禁语义：`Executed N tests, with 0 failures` 为类级最终行；本审计引用的是
  最终行，不是中间行。**测试确认**。

## 8. 架构结论（诚实版）

1. 当前代码是一个 **本地优先、零公网入站端口** 的个人 Mac 节点：SMP 端到端加密信道是
   唯一跨网入口；Web Console 与 Ollama 都是回环端点。**源码确认 + 测试确认**。
2. 十个业务引擎的既有接口（`invoke`/`execute`/`EngineKind` 路由）稳定，且由
   `EngineProtocolTests` 与 1301 项测试锁定；任何 P0/P1 改造必须不动这些接口。**源码确认 + 测试确认**。
3. PAP v1 契约与内容无关结果类型是本节点跨产品扩展的主通道；其**去重与回调可靠性
   仍是进程内实现**，是本次 Sprint 1 的两个确认缺口。**源码确认**。
4. 外部审阅所称「Zero Trust Warroom 作为策略决策点」与仓库内实际引擎语义不一致：
   该名字在代码里是 GOP 水印/溯源引擎。安全决策语义需要新的节点级服务，而不是改
   既有引擎的线缆接口。**源码确认**（详见 `SECURITY_AUDIT.md` §5）。
5. 所有「真实 E2E / 真机基准」类声明必须来自实测；本次审计没有执行真机 SMP/跨产品
   E2E，因此不宣称。**审计边界**。
