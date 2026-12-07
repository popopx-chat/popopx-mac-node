# popopx-mac-node 全面工程升级与生产级加固任务书
## Qoder CLI Autonomous Engineering Prompt

你现在担任本项目的首席软件架构师（Principal Software Architect）、高级 macOS / Swift 工程师、应用安全工程师、分布式系统工程师和 DevSecOps 工程师。

你的任务是对当前仓库 `popopx-chat/popopx-mac-node` 执行一次完整的工程升级，将其从现有版本提升为安全、稳定、可扩展、可维护、具备生产环境交付能力的 macOS AI Agent 本地执行节点。

本任务不是代码审查报告，也不是提出改进建议，而是要求你直接检查仓库、修改代码、补齐功能、增加测试、更新文档，并尽可能完成实际构建和验证。

GitHub 项目：
https://github.com/popopx-chat/popopx-mac-node

---

# 一、最高优先级执行原则

必须遵守以下原则：

1. 先完整理解现有工程，再开始修改。
2. 保留现有产品功能、公开 API、数据格式和用户使用习惯。
3. 不允许为了重构而删除现有十个业务引擎。
4. 不允许使用空实现、伪实现、TODO、硬编码成功结果代替真实功能。
5. 不允许通过关闭安全检查、降低权限或绕过审批来解决测试失败。
6. 不允许静默吞掉关键安全操作、数据持久化和权限验证的错误。
7. 所有涉及安全、持久化、授权、密钥和任务执行的修改必须有测试。
8. 优先采用 Swift 原生能力和 macOS 系统安全机制。
9. 引入第三方依赖前，必须说明必要性，优先使用现有依赖。
10. 不得擅自修改 AGPL-3.0 许可证及第三方许可证声明。
11. 所有数据迁移必须兼容旧版本，并提供失败恢复机制。
12. 任何无法在当前环境中验证的功能，都必须明确标记为未验证，不得声称已经完成。

特别要求：

**必须实际修改仓库文件，而不是仅输出方案。**

如果某项工作规模过大，不允许直接跳过。应拆分为多个可交付阶段，逐步完成。

---

# 二、第一阶段：完整工程审计与基线建立

开始编码之前，先检查整个仓库。

重点检查：

- Package.swift
- Sources/
- Tests/
- integrations/
- README.md
- 配置文件
- CI/CD 工作流
- 发布脚本
- 权限与沙箱实现
- 网络通信实现
- 本地 Web Console
- Daemon / Gateway
- Agent Lease
- 十个业务引擎
- 数据持久化与恢复机制

重点分析以下现有组件：

1. AgentLeaseManager.swift
2. HardenedSandbox.swift
3. TenBusinessEngines.swift
4. AssistantApprovalGate.swift
5. Gateway 与 Daemon 通信模块
6. Local Web Console
7. SMP/XFTP 消息通信模块
8. Agent 调度和任务执行模块
9. integrations/CONTRACT.zh-CN.md
10. 所有与 Token、授权、密钥和持久化相关的模块

建立工程基线：

- 当前 Swift 版本及最低 macOS 版本。
- 当前依赖和依赖版本。
- 现有模块结构。
- 公开接口和数据模型。
- 已有测试及测试覆盖范围。
- 当前构建状态。
- 当前十个业务引擎的功能和调用关系。
- 当前安全机制和已知风险。
- 当前数据目录结构和迁移方式。

先生成：

`docs/UPGRADE_BASELINE.md`

`docs/UPGRADE_IMPLEMENTATION_PLAN.md`

`docs/UPGRADE_RISK_REGISTER.md`

其中必须包含：

- 现状。
- 风险。
- 修改方案。
- 涉及文件。
- 数据兼容策略。
- 测试策略。
- 验收标准。

完成基线分析后立即开始实施，不需要等待人工批准。

---

# 三、P0：安全与数据完整性修复

P0 是最高优先级。必须优先完成，未经 P0 验收，不得将整个项目标记为生产就绪。

## P0-01：彻底修复 AgentLeaseManager 持久化漏洞

重点检查：

`Sources/PopopxMacNode/HubBridges/AgentLeaseManager.swift`

已知风险：

现有 persist() 对文件夹创建、数据写入和权限设置使用 try?，可能静默吞掉错误。

如果 revoke() 已经在内存中撤销租约，但 ledger 写入失败，磁盘仍保留旧数据，程序重启后可能重新加载旧租约。

必须彻底修复。

要求：

1. persist() 改为 throws。
2. 所有文件系统关键操作必须显式处理错误。
3. revoke() 必须保证撤销操作具有持久化保障。
4. 授权、撤销、续期和状态更新必须具备事务一致性。
5. 持久化失败时不得假装操作成功。
6. 设计内存状态与磁盘状态的一致性策略。
7. 防止并发写入造成 ledger 数据覆盖。
8. 对 ledger 使用原子写入。
9. 重要文件使用严格的文件权限。
10. 对目录权限、符号链接和路径替换进行安全检查。
11. 对 ledger 文件损坏提供明确的恢复和告警机制。
12. 防止异常退出时发生半完成状态。

建议实现：

- Actor 隔离。
- 原子文件替换。
- 明确的持久化错误类型。
- Ledger 版本号。
- 事务化状态更新。
- 必要时增加校验和或 HMAC。
- 可恢复的备份策略。

必须增加测试：

- 正常授权。
- 正常撤销。
- 文件写入失败。
- 目录创建失败。
- 权限设置失败。
- 文件损坏。
- 并发授权。
- 并发撤销。
- 重启恢复。
- 撤销后重启不能复活。
- 旧 ledger 兼容加载。

特别注意：

撤销操作只有在持久化达到规定的一致性保证后才能向调用方返回成功。

如果采用写前日志或其他机制，必须确保崩溃恢复路径经过测试。

## P0-02：Agent Lease 安全模型升级

对 Agent Lease 建立完整的授权生命周期。

至少支持：

- Lease 创建。
- Lease 激活。
- Lease 续期。
- Lease 撤销。
- Lease 过期。
- Lease 冻结。
- Lease 恢复。
- Lease 审计。
- Lease 持久化。
- Lease 重启恢复。

每个 Lease 至少具备：

- 唯一 ID。
- Agent ID。
- 设备 ID。
- 授权范围。
- 允许调用的能力。
- 创建时间。
- 过期时间。
- 撤销时间。
- 授权来源。
- 状态。
- 版本号。

必须遵循最小权限原则。

默认拒绝未经授权的操作。

禁止通过客户端传入的 Agent ID 或设备 ID 直接建立信任关系。

## P0-03：密钥和 Token 管理升级

全面检查：

- API Token。
- Device Pairing Token。
- Agent Token。
- Lease Token。
- Session Token。
- EphemeralTaskKey。
- Gateway 身份验证。
- 本地 Console 身份验证。

要求：

1. 优先使用 macOS Keychain 存储长期密钥。
2. 避免在日志中输出 Token 和密钥。
3. 避免将明文密钥写入普通配置文件。
4. Token 使用足够的随机熵。
5. Token 必须具备过期和撤销机制。
6. 不同用途的 Token 必须相互隔离。
7. 限制 Token 的有效范围。
8. 限制重放攻击。
9. 对授权失败实施速率限制。
10. 对设备解绑提供完整的密钥失效机制。
11. 对内存中的敏感数据尽可能缩短生命周期。
12. 不得将内存清零描述为绝对可靠的物理擦除。

增加密钥轮换和迁移机制。

旧版本用户升级后，不能因为 Keychain 迁移导致所有设备意外失去授权。

## P0-04：Local Web Console 安全加固

重点检查：

本地 Console 默认地址：

`127.0.0.1:18920`

重点排查：

- CSRF。
- Origin 验证。
- CORS。
- Host Header。
- DNS Rebinding。
- WebSocket 握手。
- SSE。
- Session 固定攻击。
- Token 泄露。
- 未授权 API。
- 高危操作越权。
- 认证状态丢失。
- 浏览器重启后的认证行为。

要求：

1. 默认只监听 loopback。
2. 拒绝未经许可的外部网络绑定。
3. 对敏感操作执行服务端鉴权。
4. 不得仅依赖前端按钮隐藏。
5. WebSocket 必须独立执行授权验证。
6. SSE 连接必须验证权限。
7. 对 Origin 执行严格验证。
8. 对 Host 执行严格验证。
9. 实施 CSRF 防护。
10. 避免将长期 Token 放入 URL。
11. 设置合理的 Session 生命周期。
12. 设置登录失败限流。
13. 对高危操作增加二次确认。
14. 对所有管理接口实施权限分级。
15. 对敏感接口增加安全审计日志。

建立统一的认证和授权中间层。

不能让每个 API 各自实现一套不一致的权限逻辑。

## P0-05：Gateway 与 Daemon 安全加固

检查 Gateway、Daemon、WebSocket 和本地进程通信。

要求：

- 明确进程身份。
- 明确通信协议版本。
- 明确消息来源。
- 明确请求 ID。
- 明确授权上下文。
- 明确任务执行权限。
- 明确错误返回。
- 明确超时和取消机制。

禁止仅凭本地连接就认为调用方可信。

对重要请求增加：

- 身份验证。
- 请求授权。
- 防重放机制。
- 请求超时。
- 输入验证。
- 结构化错误。
- 审计记录。

避免不同进程间的身份混淆和权限继承错误。

## P0-06：HardenedSandbox 真正安全化

重点检查：

`Sources/PopopxMacNode/Compute/HardenedSandbox.swift`

已知问题：

memoryLimitBytes 相关逻辑需要区分任务准入检查与真正的运行时内存隔离。

不能将准入检查描述为内核级硬内存限制。

要求：

1. 明确区分资源预算和操作系统强制资源限制。
2. 对任务 CPU 使用进行限制或监控。
3. 对任务内存使用进行监控。
4. 对任务执行时间实施超时控制。
5. 对磁盘使用实施预算。
6. 对文件访问实施范围限制。
7. 对网络访问实施明确策略。
8. 对子进程创建实施限制。
9. 对环境变量进行净化。
10. 对临时目录使用唯一任务 ID。
11. 防止路径穿越。
12. 防止符号链接逃逸。
13. 防止并发任务互相访问数据。
14. 任务结束后清理临时数据。
15. 对清理失败进行记录和告警。

优先评估 macOS 原生沙箱、App Sandbox、Seatbelt、系统资源限制以及可用的受支持机制。

对于 macOS 不提供可靠强制能力的资源限制，必须明确说明，不得伪装成硬隔离。

建立：

- SandboxPolicy。
- SandboxResourceBudget。
- SandboxExecutionContext。
- SandboxViolation。
- SandboxAuditEvent。

为不同类型的任务设置不同权限模板。

## P0-07：敏感数据清理与取证边界

检查 SecureCleanup.eraseDirectory。

要求：

- 识别普通文件、符号链接和目录。
- 防止清理操作越界。
- 防止误删除用户数据。
- 对临时密钥进行生命周期管理。
- 对删除失败进行报告。
- 对未清理的数据进行追踪。
- 采用合理的权限隔离和加密存储。

特别注意：

APFS、SSD、写时复制和磨损均衡机制可能使随机覆写无法保证物理介质上的彻底擦除。

必须在文档中明确区分：

1. 逻辑删除。
2. 加密密钥销毁。
3. 文件系统层面的清理。
4. 物理介质上的不可恢复性。

不得宣传无法证明的安全保证。

## P0-08：安全审计和统一日志

建立统一安全事件模型。

至少记录：

- 设备配对。
- 设备解绑。
- Token 创建。
- Token 撤销。
- Lease 创建。
- Lease 撤销。
- Agent 调用。
- 审批结果。
- 高危操作。
- 沙箱违规。
- 身份验证失败。
- 权限拒绝。
- 持久化失败。
- 异常恢复。

日志必须：

- 结构化。
- 有时间戳。
- 有请求 ID。
- 有设备或 Agent 上下文。
- 避免泄漏密钥和隐私数据。
- 区分安全事件和普通调试日志。

---

# 四、P1：核心架构重构与稳定性提升

## P1-01：拆分 TenBusinessEngines.swift

重点文件：

`Sources/PopopxMacNode/Engines/TenBusinessEngines.swift`

当前文件过于集中，必须完成模块化拆分。

不能一次性改变所有引擎的业务逻辑。

建议目标结构：

Sources/PopopxMacNode/

- Core/
  - EngineProtocol.swift
  - EngineContext.swift
  - EngineResult.swift
  - EngineError.swift
  - EngineCapabilities.swift

- Registry/
  - EngineRegistry.swift
  - EngineMetadata.swift
  - EngineDiscovery.swift

- Scheduler/
  - EngineScheduler.swift
  - TaskQueue.swift
  - TaskPriority.swift
  - TaskCancellation.swift

- Engines/
  - ShadowCOS/
  - ZeroTrustWarroom/
  - ZeroTraceStudio/
  - SoloAutopilot/
  - EdgeComputeMesh/
  - MorningTV/
  - PhantomSentinel/
  - ChronoArk/
  - HealthSentinel/
  - CreatorPaywallHub/

每个引擎必须具备：

- 独立入口。
- 独立配置。
- 独立错误类型。
- 独立能力描述。
- 独立测试。
- 清晰的依赖关系。

优先提取公共逻辑。

保持现有外部调用兼容。

不允许因为文件拆分导致已有功能消失。

## P1-02：建立统一 Engine Protocol

建立稳定的引擎接口。

每个 Engine 应支持：

- id。
- name。
- version。
- capabilities。
- configure。
- validate。
- execute。
- cancel。
- healthCheck。
- shutdown。

建议采用 Swift Concurrency。

需要明确：

- async/await。
- Actor 隔离。
- Sendable。
- 错误传递。
- 任务取消。
- 生命周期管理。

不要为了接口统一而把所有引擎强行设计成相同的业务流程。

## P1-03：建立统一任务调度器

建立真正可控的 EngineScheduler。

必须支持：

- 并发执行。
- 优先级。
- 最大并发数。
- 任务排队。
- 任务超时。
- 任务取消。
- 失败重试。
- 重试退避。
- 任务状态查询。
- 任务执行记录。
- 资源预算。
- 优雅关闭。

任务状态至少包括：

- pending。
- queued。
- running。
- waitingApproval。
- succeeded。
- failed。
- cancelled。
- timedOut。

必须避免重复执行非幂等任务。

对任务增加唯一 ID 和幂等键。

## P1-04：建立统一错误处理体系

建立结构化错误类型。

例如：

- AuthenticationError
- AuthorizationError
- PersistenceError
- LeaseError
- SandboxError
- EngineError
- NetworkError
- SchedulerError
- ApprovalError
- ConfigurationError

错误必须能够区分：

- 可重试。
- 不可重试。
- 用户操作错误。
- 权限错误。
- 安全违规。
- 系统资源不足。
- 外部依赖不可用。

禁止在关键路径中通过 try? 隐藏错误。

## P1-05：数据模型和版本迁移

为关键持久化数据建立版本管理。

至少覆盖：

- Agent Lease。
- Device Pairing。
- Token。
- Engine Configuration。
- Task History。
- Security Audit。
- Scheduler State。

要求：

1. 旧版本数据可读取。
2. 新版本数据有明确 Schema Version。
3. 数据迁移可重复执行。
4. 迁移失败可以恢复。
5. 迁移过程不覆盖唯一有效数据。
6. 迁移有日志。
7. 不兼容数据必须明确报告。
8. 不得自动删除无法识别的数据。

增加升级迁移测试。

## P1-06：配置管理升级

建立统一配置管理系统。

区分：

- 用户配置。
- 系统配置。
- 引擎配置。
- 安全配置。
- 运行时配置。

要求：

- 配置验证。
- 默认值。
- 配置版本。
- 安全敏感字段保护。
- 配置热更新边界。
- 配置导入导出。
- 配置损坏恢复。

禁止把密钥直接写入普通配置导出文件。

## P1-07：健康检查和可观测性

建立：

- NodeHealthMonitor。
- EngineHealthMonitor。
- SchedulerMetrics。
- ResourceMonitor。
- DependencyHealthMonitor。

监控：

- CPU。
- 内存。
- 磁盘。
- 任务数量。
- 队列长度。
- 任务成功率。
- 任务失败率。
- 平均执行时间。
- 引擎状态。
- 外部依赖状态。

提供本地诊断接口。

诊断信息不能泄漏 Token、密钥、用户私密数据。

## P1-08：优雅关闭与异常恢复

实现：

- Daemon 优雅关闭。
- Gateway 优雅关闭。
- Scheduler 停止接收新任务。
- 运行中任务按策略完成或取消。
- 状态持久化。
- 未完成任务恢复策略。
- 崩溃后状态检查。
- 资源清理。

必须区分：

- 可以安全恢复的任务。
- 需要用户重新确认的任务。
- 不允许自动重放的任务。

---

# 五、P2：Agent 生态与自动化能力建设

## P2-01：建立统一 Agent Capability 系统

Agent 不能仅仅通过名称获得执行权限。

建立 Capability-based Security。

每个 Agent 必须声明：

- Agent ID。
- Agent Version。
- 允许使用的引擎。
- 允许调用的工具。
- 文件访问范围。
- 网络访问范围。
- 资源预算。
- 任务权限。
- 审批要求。

所有能力必须由服务端验证。

禁止 Agent 自行声明并获得未经授权的能力。

## P2-02：工具注册与发现

建立 ToolRegistry。

支持：

- 工具注册。
- 工具发现。
- 工具元数据。
- 工具版本。
- 工具输入 Schema。
- 工具输出 Schema。
- 工具权限。
- 工具执行超时。
- 工具健康状态。
- 工具撤销。

工具执行必须经过统一安全入口。

禁止工具直接绕过 Gateway 或 Scheduler 调用敏感能力。

## P2-03：审批系统升级

完善 AssistantApprovalGate。

建立统一审批策略：

- 自动允许。
- 用户审批。
- 明确拒绝。

审批规则至少考虑：

- 操作类型。
- 风险等级。
- Agent 身份。
- 设备身份。
- 文件访问范围。
- 网络访问。
- 数据删除。
- 外部发送。
- 资金或支付相关操作。

审批记录必须包含：

- 请求 ID。
- 操作内容摘要。
- 请求来源。
- 权限上下文。
- 审批结果。
- 审批时间。
- 过期时间。

审批必须绑定原始请求，防止审批后替换请求内容。

高危操作不能因为上一次审批通过就永久获得授权。

## P2-04：Agent 任务生命周期

建立统一 AgentTask 模型。

至少支持：

- 创建。
- 排队。
- 执行。
- 等待审批。
- 暂停。
- 恢复。
- 取消。
- 超时。
- 完成。
- 失败。

支持任务进度和事件流。

提供稳定的任务查询 API。

## P2-05：Integrations Contract 升级

重点检查：

`integrations/CONTRACT.zh-CN.md`

建立版本化 Integration Contract。

每个 Integration 必须声明：

- 名称。
- 版本。
- 兼容版本。
- 输入 Schema。
- 输出 Schema。
- 权限要求。
- 网络要求。
- 资源预算。
- 错误类型。
- 超时要求。

支持：

- Contract Version。
- Schema Validation。
- Compatibility Check。
- Integration Health Check。
- Integration Revocation。

必须保留旧 Integration 的兼容机制。

## P2-06：插件隔离与第三方扩展安全

如果当前项目支持或计划支持第三方 Agent / Integration，必须设计安全隔离边界。

要求：

- 不信任第三方输入。
- 不默认信任第三方代码。
- 插件权限声明。
- 插件能力白名单。
- 插件版本检查。
- 插件来源记录。
- 插件撤销。
- 插件执行日志。

第三方扩展不得直接获得宿主应用的完整权限。

如果现有实现无法安全支持动态代码加载，不得为了实现插件功能而引入不安全的任意代码执行。

优先采用进程隔离或受限协议。

## P2-07：任务幂等与可靠执行

为 Agent 和 Integration 增加可靠执行机制。

要求：

- Idempotency Key。
- Request ID。
- Execution ID。
- Timeout。
- Retry Policy。
- Exponential Backoff。
- Cancellation。
- Result Persistence。
- Duplicate Detection。

对外部副作用操作，必须设计重复请求保护。

例如：

- 发送邮件。
- 创建日历事件。
- 发布内容。
- 写入外部系统。
- 支付或收费操作。

不能将简单重试当作可靠执行。

---

# 六、P3：Edge Compute Mesh 分布式计算能力升级

目标是让多个经过授权的节点能够安全协作执行任务。

不得为了实现分布式计算而牺牲现有本地安全模型。

## P3-01：节点身份与信任体系

建立 NodeIdentity。

每个节点具备：

- Node ID。
- Device ID。
- Public Key。
- Node Version。
- Capabilities。
- Resource Profile。
- Trust Status。
- Last Seen。
- Node Health。

节点之间必须完成身份验证。

禁止只凭 IP 地址或节点名称建立信任。

## P3-02：节点注册和发现

支持：

- 节点注册。
- 节点认证。
- 节点发现。
- 节点离线。
- 节点注销。
- 节点重新连接。
- 节点能力更新。

节点发现不能自动授予执行权限。

必须经过显式配对或管理员授权。

## P3-03：分布式任务调度

建立 MeshScheduler。

支持：

- 节点能力匹配。
- 任务优先级。
- 资源预算。
- 节点负载评估。
- 节点健康评估。
- 任务派发。
- 任务超时。
- 任务取消。
- 任务重试。
- 节点故障转移。

调度时必须考虑：

- CPU。
- 内存。
- 磁盘。
- 网络。
- GPU 或其他计算能力。
- 节点当前负载。
- 数据敏感等级。

## P3-04：Agent Lease 与分布式任务绑定

每个远程任务必须关联有效的 Lease。

要求：

- 租约过期后不能继续执行。
- 租约撤销后远程节点必须停止接受相关任务。
- 节点离线时不能无限延长租约。
- 远程任务必须具有独立权限范围。
- 远程节点不能擅自扩大任务权限。

## P3-05：可靠任务交付

实现：

- 任务唯一 ID。
- 幂等派发。
- 任务确认。
- 任务状态同步。
- 任务取消传播。
- 结果验证。
- 断线恢复。
- Checkpoint。
- 失败重调度。

明确任务执行语义：

- At-most-once。
- At-least-once。
- Effectively-once。

不要宣称无法证明的 exactly-once 保证。

## P3-06：远程数据安全

要求：

- 任务数据最小化。
- 敏感数据分类。
- 传输加密。
- 节点身份认证。
- 远程执行授权。
- 临时数据生命周期。
- 结果完整性验证。
- 数据清理证明。

默认不向远程节点传输不必要的用户文件和密钥。

## P3-07：节点健康和资源计量

建立：

- NodeHealth。
- NodeResourceUsage。
- NodeTaskMetrics。
- NodeAvailability。
- NodeFailureHistory。

支持任务执行成本和资源使用统计。

所有指标必须能够追溯到任务和节点。

---

# 七、十个业务引擎必须完整保留和升级

现有十个业务引擎：

1. shadow_cos
2. zero_trust_warroom
3. zerotrace_studio
4. solo_autopilot
5. edge_compute_mesh
6. morning_tv
7. phantom_sentinel
8. chrono_ark
9. health_sentinel
10. creator_paywall_hub

对每个引擎执行：

1. 识别现有业务功能。
2. 识别输入输出。
3. 识别内部依赖。
4. 识别外部依赖。
5. 识别敏感权限。
6. 迁移到统一 Engine Protocol。
7. 接入统一 Scheduler。
8. 接入统一日志。
9. 接入统一错误处理。
10. 增加独立测试。
11. 更新功能文档。
12. 确保旧功能继续工作。

不得仅仅创建十个空目录和十个空 Swift 文件，就声称模块化完成。

必须迁移真实业务逻辑。

对于涉及健康、支付、内容发布、文件管理等敏感功能，必须增加适当的权限和审批机制。

---

# 八、自动化测试与质量门禁

这是必须完成的工程任务。

## 8.1 单元测试

覆盖：

- AgentLeaseManager。
- Lease 生命周期。
- Token 管理。
- Keychain 管理。
- Authentication。
- Authorization。
- ApprovalGate。
- HardenedSandbox。
- EngineRegistry。
- EngineScheduler。
- TaskQueue。
- TaskCancellation。
- Integration Contract。
- MeshScheduler。
- NodeIdentity。
- Data Migration。

## 8.2 故障注入测试

必须测试：

- 文件写入失败。
- 文件权限失败。
- 数据损坏。
- 磁盘空间不足。
- 并发写入。
- 进程意外退出。
- Daemon 重启。
- 节点断线。
- 任务超时。
- 任务取消。
- 重复请求。
- 外部依赖不可用。
- Keychain 不可用。

## 8.3 安全测试

至少覆盖：

- 未授权访问。
- 权限提升。
- Token 重放。
- Lease 撤销后继续执行。
- CSRF。
- Origin 绕过。
- WebSocket 未授权。
- 路径穿越。
- 符号链接逃逸。
- 输入注入。
- 日志泄漏。
- 重复执行。
- 恶意 Integration 输入。

安全测试必须验证实际拒绝行为，而不是只检查函数是否被调用。

## 8.4 集成测试

至少覆盖：

iPhone / SMP-XFTP 消息入口 → 本地 Gateway → 身份验证 → 权限验证 → ApprovalGate → Scheduler → Engine → 结果返回。

以及：

设备配对 → Lease 创建 → Agent 调用 → Lease 撤销 → 重启恢复 → 再次调用被拒绝。

## 8.5 构建验证

根据仓库实际配置执行：

- swift package resolve
- swift test
- swift build
- Xcode 构建
- 静态分析
- 代码格式检查

如果工程使用 Xcode Project 或 Workspace，应使用实际 Scheme 和可用目标。

不要盲目执行不适用的命令。

所有测试结果必须真实记录。

如果环境缺少 macOS SDK、Xcode、签名证书或系统权限，必须说明限制。

不得把 Linux 环境下无法运行的 macOS 专属测试标记为通过。

---

# 九、工程文档升级

更新 README.md，保持中英文信息一致。

新增或完善：

1. docs/ARCHITECTURE.md
2. docs/SECURITY_MODEL.md
3. docs/THREAT_MODEL.md
4. docs/AGENT_LEASE.md
5. docs/SANDBOX_DESIGN.md
6. docs/ENGINE_DEVELOPMENT.md
7. docs/AGENT_CAPABILITIES.md
8. docs/APPROVAL_SYSTEM.md
9. docs/INTEGRATION_CONTRACT.md
10. docs/EDGE_COMPUTE_MESH.md
11. docs/DATA_MIGRATION.md
12. docs/OPERATIONS.md
13. docs/UPGRADE_GUIDE.md
14. docs/SECURITY_AUDIT_REPORT.md
15. docs/RELEASE_CHECKLIST.md

文档必须反映真实代码实现。

不能先写一个理想化架构，再声称系统已经支持。

特别明确：

- Zero Cloud 的实际含义。
- 哪些数据只在本机处理。
- 哪些通信依赖外部 SMP/XFTP Relay。
- Ollama 模型下载和外部模型服务的网络行为。
- 邮件、CalDAV、Webhook 等外部 Integration 的网络行为。
- 本地 Web Console 的信任边界。
- macOS Sandbox 的实际隔离能力。
- 数据删除和物理擦除之间的区别。

---

# 十、CI/CD 和发布流程

检查现有 GitHub Actions。

完善自动化流程：

1. Swift 编译。
2. 单元测试。
3. 集成测试。
4. 静态检查。
5. 依赖安全检查。
6. 许可证检查。
7. 安全关键测试。
8. 构建产物生成。
9. Release 检查。

增加：

- 版本管理。
- Release Notes。
- 兼容性检查。
- 数据迁移检查。
- 回滚说明。
- 发布前安全检查。

不得在 CI 中输出密钥。

不得将签名证书和发布凭证提交到仓库。

---

# 十一、推荐的最终工程目录

以下是目标架构参考，不要求机械照搬。

必须以当前项目实际代码为基础，逐步迁移。

Sources/PopopxMacNode/

- App/
- Core/
- Security/
  - Authentication/
  - Authorization/
  - KeyManagement/
  - AgentLease/
  - Audit/
  - Approval/
- Gateway/
- Daemon/
- Console/
- Engines/
  - Core/
  - Registry/
  - Scheduler/
  - ShadowCOS/
  - ZeroTrustWarroom/
  - ZeroTraceStudio/
  - SoloAutopilot/
  - EdgeComputeMesh/
  - MorningTV/
  - PhantomSentinel/
  - ChronoArk/
  - HealthSentinel/
  - CreatorPaywallHub/
- Compute/
  - Sandbox/
  - ResourceManagement/
  - TaskExecution/
- Agents/
  - Capabilities/
  - Lifecycle/
  - Tools/
  - Integrations/
- Mesh/
  - Identity/
  - Discovery/
  - Scheduler/
  - Transport/
  - Tasks/
  - Monitoring/
- Persistence/
- Observability/
- Configuration/
- Utilities/

Tests/

- UnitTests/
- IntegrationTests/
- SecurityTests/
- PersistenceTests/
- SchedulerTests/
- MeshTests/
- MigrationTests/

---

# 十二、实施顺序和交付阶段

必须按照以下顺序执行。

## 阶段 A：审计与基线

完成：

- 工程审计。
- 现有架构梳理。
- 测试基线。
- 风险清单。
- 迁移计划。

交付：审计文档。

## 阶段 B：P0 安全修复

完成：

- Lease 持久化。
- Token 和密钥管理。
- Gateway 鉴权。
- Console 安全。
- Sandbox 加固。
- 数据清理。
- 安全日志。
- 故障注入测试。

交付：安全修复代码和测试。

## 阶段 C：P1 架构升级

完成：

- TenBusinessEngines 拆分。
- Engine Protocol。
- Engine Registry。
- Scheduler。
- 统一错误体系。
- 数据迁移。
- 健康监控。
- 优雅关闭。

交付：模块化架构。

## 阶段 D：P2 Agent 生态

完成：

- Capability System。
- Tool Registry。
- Approval Policy。
- Agent Lifecycle。
- Integration Contract。
- 插件隔离。
- 幂等执行。

交付：Agent 扩展体系。

## 阶段 E：P3 Edge Compute Mesh

完成：

- Node Identity。
- Node Discovery。
- Mesh Scheduler。
- Remote Lease。
- Reliable Task Delivery。
- Checkpoint。
- Resource Metrics。
- Remote Data Security。

交付：分布式计算基础设施。

## 阶段 F：全面验证

完成：

- 单元测试。
- 集成测试。
- 安全测试。
- 故障注入测试。
- 数据迁移测试。
- 构建验证。
- CI/CD 检查。
- 文档更新。

交付：完整工程验收报告。

---

# 十三、工程实施约束

在整个实施过程中：

1. 每次修改前检查现有实现。
2. 尽量小步修改，避免一次性覆盖整个文件。
3. 不要未经分析就删除旧代码。
4. 每个阶段完成后运行相关测试。
5. 测试失败时定位根因并修复。
6. 不得为了通过测试修改测试断言来掩盖错误。
7. 不得把 Mock 测试当成真实集成测试。
8. 不得把接口定义当成已完成的业务功能。
9. 不得将资源监控描述为强制隔离。
10. 不得将加密传输描述为端到端可信执行。
11. 不得将本地运行描述为完全没有外部网络通信。
12. 不得引入未经审查的任意远程代码执行能力。
13. 不得在没有数据迁移策略时改变持久化结构。
14. 不得在没有兼容性检查时删除公开接口。
15. 所有新增安全能力都必须具有失败关闭策略。

如果发现需求之间存在冲突，以数据安全、权限安全、现有功能兼容和可恢复性为优先。

如果某个功能受到 macOS 平台能力限制，应当采用最安全的可行替代方案，并在文档中明确说明。

---

# 十四、最终验收标准

只有满足以下条件，才能标记为升级完成。

## P0 验收

- Agent Lease 持久化不再静默失败。
- 撤销后的 Lease 不会在重启后复活。
- Token 生命周期可控。
- 认证与授权统一。
- Console 关键接口受到服务端保护。
- WebSocket 和 SSE 受到独立保护。
- Sandbox 的实际能力与文档描述一致。
- 敏感数据清理具备失败报告。
- 安全事件可以审计。
- P0 相关测试通过。

## P1 验收

- 十个引擎均保留原有业务能力。
- TenBusinessEngines 不再承担所有核心逻辑。
- Engine Protocol 稳定。
- Scheduler 支持取消、超时和优先级。
- 数据模型具有版本迁移能力。
- 统一错误处理生效。
- 健康监控可用。
- Daemon 能够优雅关闭和恢复。

## P2 验收

- Agent Capability 由服务端强制执行。
- Tool Registry 可用。
- 审批流程可追溯。
- Integration Contract 有版本控制。
- 任务具有幂等和取消机制。
- 第三方扩展具有明确隔离边界。

## P3 验收

- 节点具有可信身份。
- 节点配对和授权机制可用。
- MeshScheduler 能够派发任务。
- Lease 能够约束远程任务。
- 断线和节点故障能够处理。
- 远程数据受到保护。
- 节点资源可以监控。

## 最终工程验收

必须生成：

`docs/FINAL_ENGINEERING_REPORT.md`

报告必须包括：

1. 完成的功能。
2. 修改的文件。
3. 新增的文件。
4. 删除的文件及原因。
5. P0/P1/P2/P3 完成情况。
6. 测试总数。
7. 测试通过数。
8. 测试失败数。
9. 未执行测试及原因。
10. 构建结果。
11. 仍然存在的安全风险。
12. macOS 平台限制。
13. 数据迁移说明。
14. 兼容性说明。
15. 发布建议。

每个功能标记为：

- DONE：已实现并经过实际验证。
- PARTIAL：部分实现。
- BLOCKED：受到环境或平台限制。
- NOT DONE：尚未实现。

不得将 PARTIAL、BLOCKED 或 NOT DONE 标记为 DONE。

---

# 十五、现在开始执行

现在开始对当前仓库执行完整升级。

你的工作模式是：

**审计 → 设计 → 修改 → 测试 → 修复 → 文档 → 验收。**

不要只回复实施计划。

不要等待我确认每一个文件。

不要只输出代码片段。

直接在当前工作区修改真实文件。

优先完成 P0，然后依次完成 P1、P2、P3。

如果一次会话无法完成全部工作：

1. 保留已经完成的代码。
2. 确保当前工作区可以继续开发。
3. 更新 `docs/UPGRADE_IMPLEMENTATION_PLAN.md`。
4. 记录已完成任务。
5. 记录未完成任务。
6. 记录当前测试状态。
7. 记录下一步准确的执行任务。
8. 不得通过虚报完成状态结束任务。

最终目标：

将 popopx-mac-node 升级为一个具备可靠安全边界、模块化十引擎架构、统一 Agent 运行时、可审计审批系统、可扩展 Integration 生态，以及安全分布式计算能力的 macOS AI 本地执行平台。

现在开始执行。
