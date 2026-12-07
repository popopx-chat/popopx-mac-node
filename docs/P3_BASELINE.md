# P3 Baseline — Edge Compute Mesh 实施前审计

> 依据 upprompt1207.md P3 指令「实施前完整审计」。本文件记录 2026-12-08
> 重新读取代码后的真实基线，不采用任何未复读的文档断言。
> 复读的文件：AgentLeaseManager.swift、EngineScheduler、ComputeManager、
> CommandGateway、AgentCapability.swift、ToolRegistry.swift、AgentApproval.swift、
> AgentTask.swift、Idempotency.swift、Gateway 认证路径、Security Audit、
> HardenedSandbox、NodeHealth、LocalWebConsoleServer。

## 1. 现有能力清单（十项检查的结论）

| # | 检查项 | 现状 | 结论 |
| --- | --- | --- | --- |
| 1 | Lease 能否绑定远程节点 | `AgentLeaseRecord` 只有 `engines: [EngineKind]` 引擎级 allowlist + `source`/`agentName` 字符串；无源/目标节点字段 | **不能**。P3-04 需扩展 |
| 2 | Capability 能否绑定目标节点 | `CapabilityGrant` 绑定 `deviceFingerprint` + `leaseID`；无节点维度 | **不能**。远程任务需扩展请求上下文 |
| 3 | ApprovalReceipt 是否支持远程任务上下文 | `AgentApprovalContext` 绑定 agent/device/lease/tool/engine/paramDigest/capVersion/risk/sideEffect——全部为本地语义 | **部分**。digest 机制可复用，节点维度需由协议层另行绑定 |
| 4 | AgentTask 是否支持远程执行状态 | 十状态机全部本地语义；无「已派发/远程不确定」状态 | **不能**。远程态由 MeshDispatchLedger 单独承载 |
| 5 | Idempotency 是否仅限单节点 | `DeduplicationStore` 是单进程持久账本（256 条上限），文档明确不宣称分布式 exactly-once | **是**。P3-07 需要跨节点派发账本 + 目标节点独立去重 |
| 6 | 消息通信是否支持可靠任务确认 | 现有 SMP 命令/回执是命令面（command.authenticated 门 + acceptedCommands 记账），无任务级 Dispatch/Ack/Status | **不能**。需版本化远程任务协议 |
| 7 | Gateway 是否有节点级认证 | 有发送方公钥白名单（`senderPublicKey`）与 `command.authenticated` 门；这是「联系人/发送方」级，不是节点身份体系 | **部分**。P3-01/02 建立独立节点身份 |
| 8 | SMP/XFTP 能承载哪些任务数据 | SMP 消息面适合控制消息（有大小限制）；XFTP 文件传输面未接入任务语义 | 控制面可承载签名信封；**实网传输接线不在本轮可验证范围**（单机仓库） |
| 9 | 远程结果如何做完整性验证 | 本地结果有 `resultDigest`（ExecutionReceipt）；跨节点无签名响应 | **不能**。需对响应信封签名 + digest 绑定请求 |
| 10 | 取消能否跨进程传播 | P1-02 已实现 bridge `cancel_execution` 直达（同机跨进程）与控制台取消；跨 Mac 无通道 | **部分**（同机）。P3 需协议级取消 |

## 2. 可复用的既有机制（P1/P2 资产）

- **加固账本** `AgentJSONLedger`：0600/0700、O_NOFOLLOW、O_EXLOCK、原子写+fsync、
  损坏隔离 `.corrupt-<ts>`、新 schema 只读。P3 全部持久化沿用。
- **Ed25519**：`MacNodePopopxBridge` 已用 `Curve25519.Signing` 管理节点配对密钥
  （`pairing/node.key`，0600，0600 种子）；P3 节点身份使用同一密码学原语，
  但**独立的 Mesh 身份密钥**（用途分离，不与 bridge 联系人密钥混用）。
- **Digest / TextKit**：`Digest.sha256Hex`、`Digest.matches`、`TextKit.base64URL`、
  `TextKit.randomBytes`、`TextKit.fingerprint` 已存在（P0/P2 使用）。
- **P2 执行链**：ToolRegistry.prepare（schema 子集 + 载荷预算）、
  CapabilityEvaluator（14 门）、AgentApprovalGate（一次性 HMAC 回执）、
  DeduplicationStore（键级去重 + ExecutionReceipt）、AgentTaskStore、EngineScheduler。
  P3 目标节点**必须重新执行**这条链（P3-12），远程请求不得携带
  `authorized=true` 之类的布尔通行证。
- **SMP 发送方认证**：bridge 对命令强制 `command.authenticated`；P3 控制消息
  将要求节点签名信封，两者独立。

## 3. 基线数字（2026-12-08 定稿）

- 全量测试：**791**，0 failures（class-level `Executed 791 tests, with 0 failures`）。
- 构建：`swift build --build-tests` 与 App 目标 exit 0。
- 路由钉：ConsoleRoute.all = 44（MacNodeContractTests 87 项、GodsEyeViewTests 20 项）。
- 未提交 Git commit（按指令）；CI 未跑（既有容量阻塞）。

## 4. 基线缺口 → P3 任务映射

| 缺口 | P3 任务 |
| --- | --- |
| 无独立节点身份/长期密钥/轮换/撤销 | P3-01 |
| 无配对协议（发现≠信任；挑战/过期/重放防护） | P3-02 |
| 无节点注册表/心跳认证/离线判定 | P3-03 |
| Lease 无源/目标节点绑定与时钟偏差策略 | P3-04 |
| 无远程节点选择/派发/失败恢复 | P3-05 |
| 无版本化签名任务协议/重放防护/结果完整性 | P3-06 |
| 无跨节点派发账本/确认/不确定态 | P3-07 |
| 无 Checkpoint/恢复前重授权 | P3-08 |
| 无远程数据分类/传输最小化策略 | P3-09 |
| 无节点级健康/负载/成功率关联 | P3-10 |
| 跨节点审计无哈希链与容量管理 | P3-11 |
| 远程执行未强制重跑本地门链 | P3-12 |

## 5. 边界声明（审计即约束）

- 单机仓库无法真实验证跨 Mac 网络路径；P3 的实现单元是**完整双节点模型**
  （两个独立身份/账本/授权域在同一进程内经真实签名信封互通），真实 SMP
  传输接线如实标 PARTIAL。
- 默认运行模式 Mode 1（Discovery Only）；Mode 3 需要显式机主动作且全部门通过。
- P2-06 插件执行保持 BLOCKED，Mesh 不提供任何绕过。
