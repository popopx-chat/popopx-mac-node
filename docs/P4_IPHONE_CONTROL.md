# P4-06 iPhone 控制（Mac 侧）— 交付记录与协议

日期：2026-12-08
基线：P4-04 后 1143/0；本阶段新增 23 项测试，现全量 **1166/0**
（`swift build` / `swift build --build-tests` / `swift test` 三绿）。
状态：**Mac 侧 DONE（本地三绿）**；iOS 客户端不在本仓库——外部依赖与真机
验证一律 **NOT VERIFIED**（未取得设备证据前不得声称互通）；未提交；
CI **NOT VERIFIED**（R-12）。

本阶段在既有 `NODE_CMD` 通道上增加 `control` 命名空间，让配对手机对
任务中心 / Agent 审批 / 引擎历史 / 本地工作流做操作控制。授权面完全复用：
短信道仍是 SMP，入站门仍是配对设备白名单（`activeDevice(for:)` +
一次性邀请 `claimInvitation(for:)`），命令仍走同一条审计（`RequestAuditLog`）
与网关队列（`CommandGateway`）。手机只能**裁决**节点自己提出的审批请求，
永远不能替自己发起；审批回执从不过线，执行器在进程内按 requestID 兑换。

## 1. 协议：`::popopx_sys::NODE_CMD::control::{action}::{json}`

- `serviceId = "control"`（`PhoneControlCommand.serviceID`）。
- `action` 为下表的点分动词，大小写与空白折叠（trim + lowercased）。
- `payload` 为 JSON 对象；空字符串视作 `{}`；非对象 JSON 拒绝。
- 应答走既有回传通道（`NodeSignaling.deliver(result, to: "control")`），
  卡片为 `CommandResult`（`cardLabel = "POPOPX 节点控制 / node control"`，
  `engine = shadow_cos` 仅为卡片归属，与引擎路由无关），
  `metrics.source = "phone"`。

| action | payload 字段 | 语义 | 上限 / 规则 |
| --- | --- | --- | --- |
| `tasks.list` | `limit?`, `agentId?` | P4-01 任务中心（只读） | limit 夹取 1…256（缺省 50）；agentId ≤80 |
| `approvals.list` | — | 待决审批列表 | 前 20 行进卡片体 |
| `approvals.decide` | `requestId`, `verb` = `approve`/`approved`/`deny`/`denied` | 裁决一条**节点提出**的审批 | requestId 必填 ≤80；回执不出节点 |
| `engine.history` | `limit?` | P4-03 执行回执（只读） | limit 夹取 1…512（缺省 20） |
| `workflow.list` | `limit?` | P4-02 定义与最近运行（只读） | limit 夹取 1…64（缺省 20） |
| `workflow.run` | `workflowId`, 身份三件套? | 手动运行一个已保存定义 | workflowId 必填 ≤80 |
| `workflow.resume` | `runId`, 身份三件套? | 续跑 awaitingIdentity/interrupted/waitingApproval | runId 必填 ≤80 |
| `workflow.cancel` | `runId` | 取消未结算运行 | runId 必填 ≤80 |

**执行身份三件套** = `agentId` + `deviceFingerprint` + `leaseToken`，
与 console 路由同一规则：**全有或全无**（全空 = 以 `awaitingIdentity`
落账，等控制台补身份；部分提供 = 拒绝——静默无租约执行正是要挡住的方向）。
长度上限 80 / 128 / 128。

**明确不在手机侧**：
- `workflow.save` / `workflow.delete`（定义撰写与删除留在控制台：完整定义要
  对照实时工具注册表校验，不适合聊天气泡传输）。
- 审批的**发起**（手机只能裁决节点管线/工作流自己提出的请求）。
- 引擎调用本身不存在于 `control`——它本来就以各自 `serviceId` 走
  `NODE_CMD`（`engines.execute`）并经全部 capability/approval 门；
  `control` 只补只读历史。
- 任务中心没有任何变更动词（任务状态只由管线生命周期写入）。

## 2. 安全性质（逐条对应任务书 §5）

1. **默认拒绝**：`command.authenticated == false` 在任何服务调用之前拒绝
   （`PhoneControlTests.testUnauthenticatedCommandIsRefusedBeforeAnyService`，
   计数桩证明 0 次调用）。入站门本身在桥内：未配对来源在
   `acceptIncoming` 即被丢弃，从不进入路由。
2. **未知动作拒绝**：动作必须在白名单 8 项内，拒绝时列出支持集合——顺带
   钉住 `workflow.save`/`workflow.delete` 不可达。
3. **审批有效期/一次性/权限范围**由 `AgentApprovalGate` 在兑换时复核
   （approval 绑定 digest + 新鲜 agent/lease 状态 + 一次性消费），本阶段
   未改一处门禁；手机决定的 `by` 归属为 `"phone"`，回执 `decidedBy` 与
   R-53 mesh 审计均为 `decided by phone`。
4. **不记录敏感材料**：卡片 metrics 只含 id / 计数 / 状态，正文不含载荷
   与租约令牌；回执（receipt）从不上线。
5. **不允许通过 Mock 伪装生产**：四类服务在 App 组装时注入的是控制台同款
   实例（`agentWorkspace.taskCenter`、`applyApprovalControl(by:"phone")`、
   `workflowCoordinator.control`、引擎历史账本）；测试里替换为桩是为了
   验证协议，不进入产品路径。

## 3. 复用面（未新增基础设施）

| 面 | 复用 |
| --- | --- |
| 配对 / 设备指纹 / 撤销 | `FilePairingDeviceLedger` + `SBPairedDevice` + `activeDevice(for:)` / `claimInvitation(for:)`（P2 起）、`revokeDevice(publicKey:) -> Bool`（P4-05e 诚实化） |
| 传输 | SMP 通道（Bridge 入站）+ XFTP（收件箱文件），无新增监听端口 |
| 授权记录 | `RequestAuditLog`（命令 id / service / action / 认证位 / 载荷哈希，路由前落盘） |
| 队列 | `CommandGateway`（同 id 去重、并发 1、超时） |
| 审批门 | `AgentApprovalGate`（propose/redeem 语义不变） |
| 工作流 | `WorkflowCoordinator.control`（run/resume/cancel 原语不变） |

## 4. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/PhoneControl/PhoneControlHandler.swift`（新） | `PhoneControlCommand`（serviceID/上限/支持集）、`PhoneControlAction`（8 动词）、`PhoneControlPayload`（网络体）、`PhoneControlHandler`（四族闭包注入；认证与未知动作先拒绝；字段校验、limit 夹取、身份全有或全无；卡片一律复述节点回报，`metrics.source="phone"`）。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 属性 `phoneControl`；`start()` 组装（弱引用四族闭包，节点停止时显式拒绝）；`route()` 在引擎回退之前拦截 `serviceId == "control"`，回传卡片并发布 hub 通知；`agentApprovalControl` 抽为 `applyApprovalControl(_:by:)`——console 传 `"console"`，手机传 `"phone"`，回执 `decidedBy` 与 mesh 审计按面归属。 |
| `Tests/PopopxMacNodeTests/PhoneControlTests.swift`（新，23） | 见 §5。 |

## 5. 测试（23 项，全部在库层，桩只替换四族服务）

- 鉴权/协议拒绝（4）：未认证 0 调用；未知动作含支持集且不含 save/delete；
  非对象 JSON 三种形态；字段类型不符。
- 任务（3）：limit 9999→256 + agentId trim + 卡片行；缺省 50 + needs-attention
  标注；未装配 ≠ 空列表。
- 审批（5）：pending 计数与行；requestId 必填；动词折叠（`Approved`→approve）
  + requestId trim；未知动词拒绝 0 调用；批准/拒绝/门禁原句三种卡片。
- 引擎历史（3）：limit 9999→512；warning/只读/记录行渲染；`.unavailable`
  不是干净历史。
- 工作流（6）：list limit→64 与定义/运行行；run 缺 workflowId；resume/cancel
  缺 runId；身份部分提供 0 调用、完整后逐字段 trim 转发；标识超长拒绝；
  cancel 失败 `cancelled=false` 且复述原句。
- 分派完备（1）：8 个动作各路由到恰一族（1/2/4/1 计数）。
- 恒等式：**1143 + 23 − 0 = 1166**；全量 `Executed 1166 tests, with 0 failures`。

## 6. 未验证（如实记录）

| 项 | 状态 |
| --- | --- |
| iOS 客户端实现（发送 `control` 行、渲染卡片） | **NOT VERIFIED**（代码不在本仓库） |
| 真机互通（配对→发令→回执） | **NOT VERIFIED**（无设备证据；不发「已验证互通」的声明） |
| 跨机 mesh 控制 | **BLOCKED（R-40）**，本阶段 Local-Only |
| CI | **NOT VERIFIED（R-12）** |
