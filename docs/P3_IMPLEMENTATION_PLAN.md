# P3 Implementation Plan — Edge Compute Mesh

> 依据 upprompt1207.md「十七、实施阶段」。状态枚举 DONE / PARTIAL / BLOCKED / NOT DONE。
> 只有在编译 + 针对性测试 + 真实计数之后才可标 DONE。最后更新：2026-12-08。

## 阶段与任务

| 阶段 | 任务 | 内容 | 状态 |
| --- | --- | --- | --- |
| A | 基线/架构/威胁 | P3_BASELINE / P3_ARCHITECTURE / P3_THREAT_MODEL / 本计划 | DONE（2026-12-08，基于复读代码） |
| B | P3-01 Node Identity | Ed25519 节点身份、0600 密钥文件、keyVersion、轮换、撤销、验证失败记录 | DONE（NodeIdentityTests 10/10；`Mesh/NodeIdentity.swift`） |
| B | P3-02 Node Pairing | 请求→挑战→证明→机主批准→凭据；过期/重放/指纹核对/重配对 | DONE（NodePairingTests 16/16；`Mesh/NodePairing.swift`） |
| C | P3-03 Node Registry | discovered/paired/trusted/suspended/revoked/offline；签名心跳；离线不撤销 | DONE（NodeRegistryTests 12/12；`Mesh/NodeRegistry.swift`） |
| C | P3-04 Remote Lease | AgentLeaseManager 扩展：source/target/tool/engine 绑定 + skew 容忍 + 节点级联撤销 | DONE（RemoteLeaseTests 9/9；`AgentLeaseManager` 扩展 `issueRemote`/`authorizeRemote`） |
| D | P3-06 Remote Protocol | 版本化签名信封、验证管线、结果完整性、结构化错误 | DONE（RemoteTaskProtocolTests 18/18；`Mesh/RemoteTaskProtocol.swift`） |
| D | P3-05 MeshScheduler | 模式门、选择策略、派发/确认/超时/取消/故障转移/恢复 | DONE（MeshSchedulerTests 11/11；线上 cancel 帧 PARTIAL，见最终报告 §11-2） |
| E | P3-07 Reliable Delivery | Dispatch 账本、不确定态、幂等重派、跨重启恢复 | DONE（DistributedIdempotencyTests 6/6；`Mesh/MeshTaskLedger.swift`） |
| E | P3-08 Checkpoint | 版本化 + HMAC 完整性 + 恢复前重授权 | DONE（CheckpointRecoveryTests 14/14；`Mesh/CheckpointStore.swift`） |
| F | P3-09 Remote Data Security | 分类、四档策略、传输守卫 | DONE（RemoteDataSecurityTests 9/9；`Mesh/RemoteDataPolicy.swift`） |
| F | P3-10 Node Health | 可用性/失败历史/任务指标 | DONE（NodeHealthTests 2/2；`Mesh/MeshHealth.swift`） |
| F | P3-11 Mesh Audit | 哈希链审计、容量管理 | DONE（MeshAuditTests 8/8；`Mesh/MeshAuditLog.swift`） |
| F | P3-12 Execution Boundary | 目标节点本地门链重验（P2 全复用） | DONE（MeshSecurityTests 15/15 双节点全链；`Mesh/MeshTargetExecutor.swift`） |
| G | 集成/故障注入 | 双节点全链、分区、崩溃、恢复 | DONE（单进程双节点模型）；真实 SMP 承载接线 PARTIAL（未接线，如实记录） |

## 测试套件映射（指令第十六节）

实际套件名与 brief 的对应：`MeshNodeHealthTests` → `NodeHealthTests`（沿用后者名称）。注意：该命名与 P1-07 既有同名文件冲突，P3 创建套件时曾整文件覆盖 P1 的 14 项健康测试；已于文档收尾轮从会话转录重建为 `NodeHealthMonitorTests`（14/14）并复绿，详见 `P3_FINAL_ENGINEERING_REPORT.md` §8。其余同名。

| 套件 | 实际计数（2026-12-08） | 覆盖类别（≥28） |
| --- | --- | --- |
| NodeIdentityTests | 10 | 密钥轮换、撤销、旧钥拒绝、失败记录 |
| NodePairingTests | 16 | 未配对拒绝、签名无效、重放、过期、MITM 指纹、节点身份替换 |
| NodeRegistryTests | 12 | 伪签更新、离线判定、恢复需重认证 |
| RemoteLeaseTests | 9 | Lease 过期/撤销/目标不匹配/时钟偏差/节点撤销级联 |
| MeshSchedulerTests | 11 | 选择、敏感本地、离线不派发、取消传播、超时、故障转移 |
| RemoteTaskProtocolTests | 18 | 版本、目标、唯一 ID、重放、schema、摘要、结果完整性 |
| DistributedIdempotencyTests | 6 | 重复派发、重复回执、分区不确定、禁盲目重试 |
| CheckpointRecoveryTests | 14 | 损坏、版本不兼容、恢复重授权 |
| RemoteDataSecurityTests | 9 | 密钥/家目录禁传、策略档位、越权路径 |
| NodeHealthTests | 2 | 指标关联、在线定义、最老不确定记录年龄 |
| MeshAuditTests | 8 | 篡改检测、断链冻结、显式轮换、容量上限 |
| MeshSecurityTests | 15 | 权限放大、篡改审计链、撤销后新任务拒绝、集成拒绝矩阵 |

P3 专项合计 130/130 绿；模块全量 921/0 绿（2026-12-08；含 P1-07 恢复的 NodeHealthMonitorTests 14 项）。

## 依赖顺序（不可跳跃）

```
MeshCrypto → NodeIdentity → NodePairing → NodeRegistry
           → RemoteLease（AgentLeaseManager 扩展）
           → RemoteTaskProtocol → MeshTargetExecutor → MeshTaskLedger
           → MeshScheduler → CheckpointStore
           → RemoteDataPolicy / MeshHealth / MeshAuditLog
           → 集成测试（双节点全链 + 故障注入）
```

## 验收标准（「二十」逐项）

P3-01..12 各自以「代码 + 专属测试 + 真实结果」判定；跨机器实网传输、
SMP 承载接线、Console UI 等平台外事项在最终报告如实标 PARTIAL/BLOCKED。
Mode 默认 1；Mode 3 无自动升级路径。

## 关键不变量（任何改动不得违反）

1. 发现、配对、信任、执行是四个独立台阶，没有捷径边。
2. 目标节点永远本地重验授权；不存在「源节点已批准」直通。
3. 远程请求不得携带布尔授权通行证；只能携带可重验的凭据材料。
4. 不安全副作用永不盲目重试；网络不确定 → indeterminate。
5. 撤销粘性；旧 keyVersion 不可复活；心跳超时只降可用性、不自动撤销。
6. 全部跨节点状态持久化走加固账本纪律；审计哈希链可验证。
7. P1/P2 行为不回退：既有 791 基线保持绿（P3 收官全量 921/0 = 791 + 130）。
