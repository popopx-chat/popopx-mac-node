# P3 Architecture — Edge Compute Mesh

> 与代码同步的唯一入口：`Sources/PopopxMacNode/Mesh/`。
> 审计基线：`docs/P3_BASELINE.md`；威胁模型：`docs/P3_THREAT_MODEL.md`。

## 1. 信任链（全部通过才可能执行，任何一环缺席即拒绝）

```
发现 (discovered)            —— 只读信息，零权限
  → 配对 (paired)            —— 双向 Ed25519 挑战应答 + 机主指纹确认
  → 信任 (trusted)           —— 机主显式升级；配对不等于信任
  → Agent 身份               —— 与节点身份独立（P2 既有 Agent 注册）
  → Capability grant         —— 引擎/工具/预算/文件/网络 allowlist（P2 evaluator）
  → Remote Lease             —— 目标节点签发，绑定 source/target/agent/tool/engine
  → Approval（按风险）        —— 高风险与 unsafe 副作用必须机主决定（P2 门）
  → 目标节点本地重验          —— 重跑 lease/capability/approval/tool 检查（P3-12）
  → 执行 + 回执 + 审计
```

原则：**传输加密 ≠ 远程环境可信**；远程节点永不自动获得本地节点的信任与权限。

## 2. 模块与职责

| 模块 | 文件 | 职责 |
| --- | --- | --- |
| 加密与签名 | `Mesh/MeshCrypto.swift` | 规范化 JSON、Ed25519 签名/验证、HMAC、指纹、0600 密钥文件 |
| 节点身份 | `Mesh/NodeIdentity.swift` | NodeIdentity、密钥环、轮换、撤销、验证失败记录 |
| 节点配对 | `Mesh/NodePairing.swift` | 请求/挑战/证明/批准/凭据 + 过期、重放、重配对 |
| 节点注册表 | `Mesh/NodeRegistry.swift` | 节点记录、信任状态机、签名心跳、离线判定 |
| 远程租约 | `AgentLeaseManager.swift`（扩展） | RemoteLeaseScope：source/target/tool/engine 绑定、时钟偏差 |
| 远程协议 | `Mesh/RemoteTaskProtocol.swift` | 版本化请求/响应信封、验证管线、签名绑定 |
| 目标执行 | `Mesh/MeshTargetExecutor.swift` | 目标节点本地门链重验 + 引擎执行 + 目标侧去重回执 |
| 派发账本 | `Mesh/MeshTaskLedger.swift` | DispatchRecord/回执/不确定态/跨重启恢复 |
| Mesh 调度 | `Mesh/MeshScheduler.swift` | 模式门、选择策略、派发/确认/超时/取消/故障转移/恢复 |
| Checkpoint | `Mesh/CheckpointStore.swift` | 版本化检查点 + HMAC 完整性 + 恢复前重授权 |
| 数据策略 | `Mesh/RemoteDataPolicy.swift` | 数据分类、四档远程策略、传输守卫 |
| Mesh 健康 | `Mesh/MeshHealth.swift` | 可用性跟踪、失败历史、任务指标 |
| Mesh 审计 | `Mesh/MeshAuditLog.swift` | 哈希链 JSONL、篡改可检测、容量轮换 |

## 3. 运行模式（P3-18）

| 模式 | 允许 | 出口条件 |
| --- | --- | --- |
| Mode 1 Discovery Only（默认） | 发现、查看节点信息 | — |
| Mode 2 Trusted Node Management | 配对、认证、能力查询、Lease 管理 | 机主显式切换 |
| Mode 3 Controlled Remote Execution | 远程派发 | 机主显式切换 + 每次派发的全部门链 |

模式只能由显式动作提升；**没有任何自动升级路径**。模式降级随时允许且立即生效。

## 4. 任务语义（P3-07）

- `atMostOnce`：无钥匙的不安全副作用，绝不重试。
- `atLeastOnce`：安全操作可在可重试失败后重试（同键）。
- `effectivelyOnce`：带幂等键；源端 Dispatch 账本 + 目标端 DeduplicationStore
  双重去重，重复派发返回同一成果，不产生第二个副作用。
- **不宣称分布式 exactly-once**：回执写入前的崩溃窗口如实进入
  `indeterminate`（不确定）状态，只能通过状态查询/结果恢复/人工介入离开，
  绝不盲目重执行不安全任务。

## 5. 单进程双节点验证模型

真实跨 Mac 传输不在本仓库可验证范围。P3 的验证单元是**两个完整独立节点**
（各自 NodeIdentityManager 密钥与账本、NodeRegistry、CapabilityRegistry、
ToolRegistry、ApprovalGate、AgentLeaseManager、DeduplicationStore、
MeshTaskLedger、CheckpointStore、审计日志）经真实签名的
`RemoteTaskRequest/Response` 信封经 `MeshTransport` 闭包互通。签名、摘要、
重放防护、时钟与状态机全部是生产实现；仅「线缆」是进程内直连
（`DirectMeshTransport`）。真实 SMP 承载接线标记 PARTIAL，见最终报告。
