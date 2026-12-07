# UPGRADE_BASELINE — popopx-mac-node 工程基线（2026-12-07）

> 本文件是全面升级任务（upprompt1207.md）阶段 A 的交付物，记录审计当时
> 的真实工程状态。所有数字均由命令实测，不引用既有记忆或摘要。

## 1. 仓库与工具链

| 项目 | 实测值 |
| --- | --- |
| HEAD | `f0c73e0`（v1.0.3 / build 5） |
| Swift tools | `// swift-tools-version:5.10`，`swiftLanguageVersions: [.v5]` |
| 最低 macOS | `.macOS(.v14)` |
| 第三方 SPM 依赖 | **无**。仅系统框架：Foundation / Network / CryptoKit / CoreImage / AppKit / ServiceManagement / EventKit / UserNotifications / SQLite3 / SwiftUI |
| 构建基线 | `swift build --build-tests` 通过（exit 0，审计日实测） |
| 测试基线 | 26 个测试文件、**522 个 `func test`**；本地全量 `swift test` 是唯一权威计数 |
| CI | `.github/workflows/ci.yml`：macos-15，`swift build --build-tests` + `swift test`；`release.yml`：Developer ID 签名 + 公证 + DMG/ZIP + SHA256SUMS，五类 secrets 缺一即失败，不发布 ad-hoc 资产 |

## 2. 模块结构（实际目录）

```
Sources/PopopxMacNode/
  Assistant/        派单助手：ApprovalGate、AuditStore(SQLite)、Mail/CalDAV/语音/看门狗
  CalendarNegotiation/  日程协商引擎（Policy/Frames/Writer）
  Compute/          ComputeManager/Worker、HardenedSandbox、Profiles、Benchmark、Deliverable
  Core/             MacNodePopopxBridge（SMP/command）、OneShotApprovalGate、HardwareProfiler
  DeviceRegistry/   设备能力注册与组合
  Discover/         发现中心
  Engines/          TenBusinessEngines.swift(7316 行)、ICalendarDocument、SentinelLockdownPolicy
  Execution/        ExecutionWorkspace（文件动词牢笼）、SecureCleanup
  GodsEyeView/      只读 MCP 观察桥
  HubBridges/       AgentLeaseManager、MQTT、MCP、CalDAV、SmartHome、CctvQL、Delistd、
                    ExternalIM、EdgeBoundary、HubSecrets(Keychain)
  Models/           MacNodeModels.swift（NodeWire、EngineKind、AppPaths、NodeJSON、TextKit）
  Operations/       Doctor、ModelExperience、SystemWatchdog
  Pairing/          OpaquePairingCodec
  Policy/           ResourcePolicyCenter
  PrivacyBridges/   隐私工具引擎、提案账本、WorkspaceSandbox、EventKit 可用性
  Updates/          更新中心（签名校验、URLSession 传输）
  WebConsole/       LocalWebConsoleServer(10977 行，含内嵌单文档 UI)、ConsoleGlass、凭据文件
Sources/PopopxMacNodeApp/   SwiftUI 菜单栏宿主 + headless CLI 模式
Tests/PopopxMacNodeTests/   26 个 XCTest 文件
integrations/       CONTRACT.md / CONTRACT.zh-CN.md（route 契约）、linger-skill、openclaw-skill
```

> 实施后注记（2026-12-07，P1-01 阶段 1）：`Engines/` 现为
> `TenBusinessEngines.swift`（5426 行，actor 主体逐字节未变）+ `Engines/Support/`
> 12 个共享支持文件（ENGRenderGate / ENGSysMemory / ENGPayload / ENGFiles / ENGOllama /
> ENGFFmpeg / ENGGopWatermark / ENGHashChain / ENGWav / ENGIndicator / ENGFeedParser / ENGNet）。
> 上表为变更前基线。

十个业务引擎（`EngineKind`）保持不变：shadow_cos、zero_trust_warroom、zerotrace_studio、
solo_autopilot、edge_compute_mesh、morning_tv、phantom_sentinel、chrono_ark、
health_sentinel、creator_paywall_hub。全部由单一 actor `TenBusinessEngines` 承载，
`ENGRenderGate` 实施「并发锁防爆内存」准入（非内核级硬限制）。

## 3. 现有公开接口与数据模型（基线）

- `AgentLeaseManager`（actor）：`issue / authorize / revoke / revokeAll / snapshot / control`；
  lease = 随机 256-bit bearer token，ledger 只存 SHA-256 摘要 + 指纹；
  `ledger/agent-leases.json`，记录上限 64，TTL 300 s – 7 d。
- `AgentLeaseInvocationTracker`：吊销时取消该租约的在飞调用。
- Console 路由（`ConsoleRoute`）：loopback `127.0.0.1:18920`；bearer 头/查询参数 +
  一次性兑换码换 HttpOnly 会话 cookie（SameSite=Strict）。
- `NodeConsoleFacade` 协议：Console 只能经 facade 触达节点能力。
- `AssistantApprovalGate` + `PrivacyProposalLedger`：写操作提案 + 人工审批回执。
- `integrations/CONTRACT.zh-CN.md`：手机↔节点的 route/command 契约（外部兼容面）。

## 4. 现有安全机制（审计确认存在且已测试的部分）

- **Console**：`NWListener` 仅 loopback（`requiredInterfaceType = .loopback` +
  literal 校验 + 逐连接复检）；全部 API/SSE 统一 `authorized()` 门；CSP、
  X-Frame-Options: DENY、nosniff、no-referrer；origin-form 请求行强制；
  `Content-Length` 一致性校验（拒绝请求走私）；无 CORS 响应头（跨源 JS 读不到）。
- **Secret 存储**：`HubSecrets` 仅 Keychain（bundled app）或进程内存（裸可执行/测试），
  无明文文件回退；`ConsoleCredentialFile` 0600。
- **沙箱/清理**：`SecureCleanup` 不跟随符号链接、`O_NOFOLLOW` + fstat + dev/ino
  钉扎防换靶、覆盖失败有布尔返回；文档明确 APFS/SSD 不保证物理不可恢复。
- **出站边界**：`EdgeBoundary` 正向白名单（loopback/私有网段/.local），不解析外部域名。
- **审批**：敏感写操作 = 提案 + 回执，`OneShotApprovalGate` 一次性批准。

## 5. 已知缺口（与 upprompt1207.md 对应的实测确认）

| 编号 | 缺口 | 证据 |
| --- | --- | --- |
| P0-01 | `AgentLeaseManager.persist()` 全部使用 `try?`（目录创建/写入/chmod 三处），`revoke()` 在 ledger 写失败后仍返回成功；重启可复活已吊销租约；无原子写落盘保证之外的失败面（无 fsync/锁/合并）；加载损坏文件静默返回 `[]` 并会在下次写时覆盖 | AgentLeaseManager.swift:403-420 |
| P0-02 | Lease 生命周期缺 冻结/恢复/续期/审计事件/版本号/授权来源；状态机仅 active/expired/revoked | 同上，`state(at:)` |
| P0-03 | 令牌以 `ppxlease-` + 32B CSPRNG 存在，摘要存储 ✓；但无 401 限流、无集中 Token 生命周期报告 | Console `authorized()` 无失败计数 |
| P0-04 | Console 认证/Origin 边界基本达标；缺 登录失败限流、缺显式 Origin/Host 拒绝断言型测试覆盖（逻辑上同源已由 SameSite+无 CORS 覆盖） | LocalWebConsoleServer.swift:9915-9926 |
| P0-05 | Gateway=loopback console + SMP 入口；命令需配对签名（`command.authenticated`）；缺统一的请求 ID/防重放显式记录 | MacNodePopopxBridge / App handleLeaseCommand |
| P0-06 | `HardenedSandboxLimits` 已注明「Policy, not a measurement」；缺逐任务 CPU/内存运行期监控（现在只有准入熔断与运行时限） | HardenedSandbox.swift:369-379 |
| P0-07 | `SecureCleanupOutcome` 只有 `removed: Bool`，覆写失败（`_ = overwrite(entry)`）不计数不报告 | SecureCleanup.swift:62-71 |
| P0-08 | `AssistantAuditStore`（SQLite、脱敏、上限 500）存在并被审批/调度使用；Lease 操作只落 console/phone 的 headline，不写入统一审计 | 见 App handleLeaseCommand |

## 6. 数据目录与迁移方式（基线）

- 根目录：`~/Library/Application Support/PopopxMacNode/`（`AppPaths`），
  `ledger/agent-leases.json`、`ledger/assistant.sqlite3`、`console-token`（headless）。
- 迁移：**无 schema 版本机制**。`AgentLeaseRecord` 用合成 Codable，新增字段即破坏旧文件加载。
- 兼容策略目标（P0-01/P1-05）：账本加 `schema_version` 信封、旧裸数组格式可读、
  未知新版本拒写（不覆盖）、损坏文件隔离到 `.corrupt-<ts>` 而非删除。

## 7. 测试基线（审计日）

- `swift build --build-tests`：通过（实测）。
- 既有测试覆盖：AgentLease(10)、HardenedSandbox(9)、ConsoleBind(20)、PairingConsole(7)、
  Governance(16)、PrivacyBridge(29)、MacNodeContract(87) 等，共 522 个测试函数。
- 全量 `swift test` 计数以本次会话实测为准，记录于 `UPGRADE_IMPLEMENTATION_PLAN.md`。
