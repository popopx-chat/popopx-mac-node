# SECURITY_AUDIT — 本地进程边界、设备配对、HMAC 审批与 PAP 缺口（Sprint 0 基线）

- 日期：2026-12-11
- 基线：`main` @ `581a6c9`，`swift test` 1301 / 0 failures（本机实测）
- 证据标签：**源码确认** / **测试确认** / **仅文档**
- 本文档分两部分：**§1–§6 基线事实（只读，不倒写）**；**§7 修复追踪（Sprint 1 起滚动更新）**。

---

## 1. 进程与端口边界总览

| 组件 | 位置 | 信任级别 | 事实 |
| --- | --- | --- | --- |
| 节点主进程（菜单栏 App + actor 图） | 本机用户会话 | 自身可信；输入一律视为不可信 | `PopopxMacNodeApp` 组装全部 actor；无特权 helper、无 root 守护进程 | **源码确认** |
| Web Console 监听器 | `127.0.0.1:18920` | 回环但非可信（本机任意进程/浏览器可访问） | `NWListener` 校验接口地址必须是回环，否则拒启；HTTP+SSE；无 WebSocket | **源码确认**：`LocalWebConsoleServer.start()` 的 loopback guard；**测试确认**：`ConsoleWebSocketBoundaryTests` |
| Chat 守护进程控制 WS | `127.0.0.1:5225` | **守护进程无任何认证**（外部二进制设计事实） | 节点是 socket 的**客户端**；`ws://` 明文；协议帧 `{"corrId":"1","cmd":"/_connect 1"}`；节点侧准入=配对白名单 | **源码确认**：`MacNodePopopxBridge` 顶部 Wire facts；daemon 源码不在本仓库 → **仅文档**（按桥接注释） |
| Ollama | `127.0.0.1:11434` | 本机服务，无鉴权 | 节点只发往固定回环地址；`ENGNet` 拒绝公网目标 | **源码确认** |
| 出站 HTTPS | 白名单 | 对端不可信 | https 强制（回环 http 例外）；更新清单固定主机+拒绝重定向；Webhook HMAC、默认关闭 | **源码确认** |

**无局域网/公网监听；无 mDNS/Bonjour 广播。** 全仓检索 `NWBrowser`/`NetService`/`Bonjour` 为 0。**源码确认**。

## 2. Web Console 鉴权链（基线已达标项）

1. **传输面**：仅回环监听；Host 必须为回环 authority（`127.0.0.1`/`localhost`/`[::1]` + 数字端口），
   Origin（若存在）必须是回环 origin —— 抗 DNS rebinding。**源码确认** + **测试确认**。
2. **凭证**：进程级 24 字节随机 token；`X-PPX-Token` 头或 `?t=` 查询参数；常量时间比较
   （`Digest.matches`）；token 只在内存与受保护的 localhost 入口使用，**不写日志**。**源码确认**。
3. **浏览器会话**：一次性交换码（sha256 存储、300 s、用后即焚）→ HttpOnly 会话 cookie（12 h）
   → 变更请求必须带 `X-PPX-CSRF` 同步器令牌（cookie 会话绑定；bearer 头/查询豁免）。**源码确认** + **测试确认**：`ConsoleCSRFTests`。
4. **节流**：认证失败 5 次免费，此后 2^(n-5) 秒指数退避、封顶 60 s。**源码确认**。
5. **页面**：CSP nonce（`__PPX_NONCE__` 注入，无 `unsafe-inline`）。**源码确认** + **测试确认**：`ConsoleCSPNonceTests`。
6. **方法纪律**：GET/HEAD 只读白名单；POST 做变更；**无 OPTIONS**（不开 CORS 面）。**源码确认**。
7. **审计**：安全事件写 `logs/console-security.jsonl`。**源码确认**。

**结论**：Console 基线在 Sprint 0 已满足 P0 的核心要求（token、Origin/Host、CSRF、常量时间、回环强制）；
Sprint 1 的工作是**核验 + 回归锁定 + 文档化**，不是重写。

## 3. 手机配对与命令准入（SMP 桥）

- 入站命令只经 SMP 队列到达；`acceptIncoming` 解析 contactId → 活跃设备判定 →
  一次性 15 分钟邀请 `claimInvitation` → `continueIncoming` 才允许 `NODE_CMD`。
  **源码确认**：`MacNodePopopxBridge`；**测试确认**：配对/桥接测试套件。
- 配对邀请是签名载荷 `PPXNODE1-…`（Ed25519），过期/错签/重放拒绝。**源码确认 + 测试确认**。
- 未配对/畸形入站只记录**哈希**，不落明文。**源码确认**。
- 节点回传走 `signaling.deliver` + 磁盘 outbox。**源码确认**。
- 命令分发进入 `TenBusinessEngines.execute` 时 `authenticated: true` 是第二道闸。**源码确认**。

## 4. 一次性 HMAC 审批（OneShotApprovalGate）

- 回执 = HMAC-SHA256(`"oneshot.v1|id|kind|target|digest|expiryEpoch"`)，base64url 前 32 字符；
  消费即作废（consume-once），进程内存储、pending 上限 32、到期自动过期。**源码确认** + **测试确认**。
- 哨兵闭锁用它绑定 `kind/target/digest`（操作对象 + 参数摘要）。**源码确认**。
- **基线缺口**：审批 nonce 只存内存（重启后待审批即为不存在——失败关闭，可接受；
  Sprint 2 零信任决策点将需要**持久化 nonce 账本**以支撑跨重启的一次性语义）。

## 5. 语义偏差（必须诚实记录）

| 外部审阅预期 | 仓库内实际 | 处理决定 |
| --- | --- | --- |
| Zero Trust Warroom = 运行时安全策略决策点 | GOP 关键帧水印/泄露溯源引擎（媒体） | **不改引擎线缆**；Sprint 2 新增节点级 `ZeroTrustDecisionPoint` 服务 |
| Phantom Sentinel = 通用遥测/异常事件采集 | 确定性闭锁执行器（无模型） | Sprint 2 新增 `SentinelEventCollector`（结构化事件+策略+审计），闭锁仍走既有确定性漏斗 |
| Solo Autopilot = LLM 自拟能力并执行 | 固定「脚本→渲染→归一化」管线 | Sprint 2 新增**只读** `SoloPlanParser`（计划+能力清单白名单校验，无自我提权） |

## 6. 确认缺陷清单（基线）

| ID | 缺陷 | 影响 | 证据 |
| --- | --- | --- | --- |
| F-01 | `resolveInput` 只做 `standardizedFileURL` 前缀检查，**不解析符号链接**；受保护前缀（sealed/vault/sandboxes/pairing）可被外部指向其中的符号链接绕过 | 引擎读/写受保护目录（路径穿越/符号链接逃逸） | **源码确认**：`TenBusinessEngines.resolveInput`、`AppPaths.isContained` 注释与实际不符 |
| F-02 | `shredSecurely` 用 `FileHandle(forWritingTo:)` **跟随符号链接**覆写，然后 `removeItem`；对指向受保护文件的链接会破坏目标 | 受保护数据被覆写/删除 | **源码确认**：`TenBusinessEngines+ZeroTraceStudio.shredSecurely` |
| F-03 | PAP `message_id` 去重仅内存 512 条 FIFO | 重启后重放窗口内的消息可被**再次执行** | **源码确认**：`PAPWorker.processedOrder/processedSet`；现有 `duplicateMessage` 测试只覆盖进程内 |
| F-04 | PAP 回调单次投递（5 s），失败只计数；无重试/无持久化 | 回调丢失；对端无法区分「节点未执行」与「节点执行了但回调丢了」 | **源码确认**：`PAPWorker.deliverCallback` |
| F-05 | Homebrew 安装命令用 `/bin/bash -c <固定字面量>` | 无用户输入插值，属**接受例外**；Sprint 1 复核字面量不含变量 | **源码确认**：`HardwareProfilerAndInstaller.swift:722`；审计结论：保留，注释声明 |
| F-06 | Gateway 之外无「统一任务状态机」：`AgentTaskStore`（10 态）与引擎 `runRegistered` 并存 | 缺少 created→…→expired 的统一状态与取消传播（Sprint 2 目标） | **源码确认** |
| F-07 | 无节点级零信任策略、无哨兵事件采集、无 Solo 计划解析 | Sprint 2 目标（新增服务，不动引擎接口） | **源码确认** |

> F-01/F-02 是本次审计发现的**真实 P0**（本地数据破坏面）；F-03/F-04 是简报点名的 PAP 可靠性缺口。

## 7. 修复追踪（Sprint 1 起滚动更新）

| ID | 状态 | 修复摘要 | 验证 |
| --- | --- | --- | --- |
| F-01 | **已修复** | `resolveInput` 先 `resolvingSymlinksInPath` 再按受保护根（sealed/vault/sandboxes/pairing）逐组件拒绝，返回解析后的 URL；`AppPaths.isContained` 注释改注明仅词法检查 | `PathContainmentTests`：符号链接直指/中间目录链接/直接命中均拒绝，`vault2` 前缀兄弟不误伤（已通过测试确认） |
| F-02 | **已修复** | `shredSecurely` 改为 `open(O_WRONLY\|O_NOFOLLOW\|O_NONBLOCK\|O_CLOEXEC)` + `fstat` 常规文件校验 + `pwrite` 覆写 + `fsync`，unlink 前 `lstat` 复核 inode/dev | `PathContainmentTests`：符号链接被拒且目标字节不变、硬链接见证覆写后 unlink、FIFO 不挂起（已通过测试确认） |
| F-03 | **已修复** | `PAPMessageLedger`（`pap-messages.json`，`AgentJSONLedger` 0600/0700）写前落盘；只读/容量满 fail-closed（`stateUnavailable`，HTTP 503）；保留期 24 h（≥3×10⁵ 倍回放窗） | `PAPDurabilityTests`：重启后重放拒绝（对照组无账本会重跑）、未来 schema 拒绝执行、0600 权限（已通过测试确认） |
| F-04 | **已修复** | `PAPCallbackOutbox`（`pap-callbacks.json`）先入队再 POST；指数退避（默认 5 次重试/≈60 min）重签 `issued_at` 重投，绝不重跑任务；超预算计入 `abandoned` | `PAPDurabilityTests`：失败入队→重投、重启恢复、预算耗尽计数（已通过测试确认） |
| F-05 | 保留（接受） | 固定字面量、无插值 | 源码复核 |
| F-06 | **已修复** | 新增节点级 `ExecutionTaskRuntime`：12 态统一状态机（created→queued→awaitingIdentity/Authorization/Approval→ready→running→completed/failed/cancelling/cancelled/expired），非法迁移拒绝、身份/授权/审批三道门、取消传播（宽限后硬取消）、截止期扫描、`ENGRenderGate` 准入、重启对账（未决任务标记 failed）、`execution-tasks.json` 持久化；不改引擎既有 `runRegistered` 接口 | `ExecutionTaskRuntimeTests`（12）：迁移图无死路、门序、取消传播、硬取消宽限、准入拒绝、重启对账（已通过测试确认） |
| F-07 | **已修复** | 新增节点级三服务并闭合成链：`ZeroTrustDecisionPoint`（默认拒绝策略、一次性 HMAC 凭证绑定 task+device+operation+resource+expiry+nonce、nonce/吊销持久化、只读账本 fail-closed）、`SentinelEventCollector`（结构化事件、LOG_ONLY/ALERT/PAUSE_TASK/BLOCK_OPERATION、写前审计落盘）、`SoloAutopilotPlanner`（能力白名单、工作区包含性、≤12 步）、`SoloExecutionPipeline`（计划→身份→授权→逐步骤凭证→哨兵决策停链）；事件类型挂入 `NodeErrorTaxonomy` 门禁 | `ZeroTrustDecisionPointTests`（13：篡改/过期/重放/吊销/只读账本）+ `SoloPipelineTests`（12：自提权/路径穿越/符号链接逃逸拒绝、BLOCK/PAUSE 停链、审计重启存活）+ `ModuleErrorTaxonomyTests` 全绿（已通过测试确认） |
