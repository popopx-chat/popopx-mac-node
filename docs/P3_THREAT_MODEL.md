# P3 Threat Model — Edge Compute Mesh

> 对应指令「最高安全原则」1–15 与 P3-02/06/11 的防攻击要求。
> 每条威胁必须映射到真实代码与测试；没有测试支撑的缓解不在此宣称。

## 0. 最高原则（与代码的对应）

| 原则 | 落地 |
| --- | --- |
| 远程节点永不自动获得信任/权限 | 配对需机主批准；信任需机主升级；执行需 lease+capability+approval 全链 |
| 发现 ≠ 配对 | `NodeRegistry.observe` 只写 `discovered`，无任何执行/信任迁移边 |
| 配对 ≠ 授权 | NodeCredential 只表述信任；无执行字段；执行必须 RemoteLease |
| 节点身份 ≠ Agent 身份 | NodeIdentity（Ed25519 节点钥）与 Agent 注册/授权完全分离 |
| 远程 Agent 必须有有效 Lease | 目标节点 `authorizeRemote` 本地验证；缺 lease 即拒 |
| 远程任务必须过 CapabilityEvaluator | 目标节点重跑 14 门 evaluator（P3-12） |
| 高风险必须过 ApprovalGate | 风险≥sensitive 或 unsafe 副作用 → 目标端要求机主批准 |
| 远程不得扩大权限 | 请求只能收窄：lease scope ∩ capability；任何超集字段即拒绝 |
| 撤销后停止新任务 | 节点撤销 → 派发拒绝 + 相关 lease 批量撤销 |
| 取消/超时/状态恢复 | 协议级 cancel/status + Dispatch 账本不确定态 |
| 不用 IP 建信任 | 身份只认公钥+keyVersion；IP/主机名不在任何信任判断中 |
| 不绕过 P2-06 BLOCKED | Mesh 执行入口只走 ToolRegistry/EngineScheduler；无插件加载路径 |
| 不执行任意未授权代码 | 协议仅传输受控 Schema 数据；无 Swift 对象反序列化执行 |
| 加密传输 ≠ 环境可信 | 文档与代码均不把传输当授权；目标端全量重验 |
| 不宣称无法证明的 exactly-once | 语义文档化；不确定态是一等状态 |

## 1. 威胁清单与缓解

| ID | 威胁 | 等级 | 缓解（代码） | 测试 |
| --- | --- | --- | --- | --- |
| T-01 | 中间人替换配对公钥 | S1 | 挑战应答签名 + 机主核对双端指纹（approve 必须给出看到的指纹且与请求钥一致） | NodePairingTests: MITM/指纹不符拒绝 |
| T-02 | 配对请求重放 | S1 | 消费式 requestID + nonce + 硬过期（默认 300 s）；重放返回 typed refusal | NodePairingTests: 重放/过期拒绝 |
| T-03 | 未确认自动信任 | S1 | 状态机不存在 discovered→paired 的边；approve 必须携带机主主体名 | NodePairingTests: 无批准无凭据 |
| T-04 | 节点身份替换 / 旧钥复活 | S1 | 配对记录钉 publicKey+keyVersion；轮换后旧 keyVersion 拒绝；撤销粘性；重配对需新 keyVersion | NodeIdentityTests / NodePairingTests |
| T-05 | 伪造节点状态更新 | S2 | 心跳/负载/能力更新必须为节点签名信封，用注册表内公钥验证 | NodeRegistryTests: 伪签拒绝 |
| T-06 | 远程请求重放 | S1 | requestID 去重 + issuedAt 新鲜窗口（±120 s）+ 目标绑定 + deadline | RemoteTaskProtocolTests / DistributedIdempotencyTests |
| T-07 | 请求发错目标 / 越权目标 | S1 | targetNodeID 必须等于本机；源不在 trusted/paired 即拒 | RemoteTaskProtocolTests |
| T-08 | 参数被篡改 | S1 | inputDigest=sha256(规范化载荷)；验证失败即拒；schema 子集校验 | RemoteTaskProtocolTests |
| T-09 | 结果被篡改 / 伪响应 | S1 | 响应由目标节点签名；绑定 requestID/taskID/executionID + resultDigest | RemoteTaskProtocolTests: 摘要不匹配拒绝 |
| T-10 | 权限放大（mesh 捷径） | S1 | 目标端重跑 lease/capability/approval/tool；协议无 `authorized` 布尔；lease scope 只能收窄 | MeshSecurityTests / RemoteLeaseTests |
| T-11 | 时钟偏差绕过过期 | S2 | 显式 skew 容忍（默认 30 s）：`now < expiresAt + skew` 且 `now + skew ≥ createdAt` | RemoteLeaseTests |
| T-12 | 撤销传播延迟 | S2 | 目标本地验证为准；节点撤销级联撤销其相关 lease（显式 API `revokeForNode`，无自动推送与生产调用者，见 R-52）；过期上限兜底 | RemoteLeaseTests / MeshSecurityTests |
| T-13 | 网络分区下盲目重执行 | S1 | 不安全副作用无键不重试；已派发未确认 → `indeterminate`，只能 status/人工恢复 | DistributedIdempotencyTests |
| T-14 | 重复派发产生双副作用 | S1 | 幂等键 + 请求摘要（冲突拒绝）+ 目标端 DeduplicationStore | DistributedIdempotencyTests |
| T-15 | 伪造/篡改审计 | S2 | 哈希链（prevDigest+digest）+ HMAC 不适用（跨节点可验证性优先用 sha256 链）+ 容量轮换 | MeshSecurityTests: 篡改检测 |
| T-16 | Checkpoint 篡改/降级绕过安全策略 | S1 | HMAC-SHA256 完整性 + checkpointVersion 下限 + 恢复前重验 lease/capability/approval | CheckpointRecoveryTests |
| T-17 | 数据过度外传（密钥/家目录） | S1 | RemoteDataGuard：禁止私钥长期 token、家目录根路径；策略四档；大小上限 | RemoteDataSecurityTests |
| T-18 | 未配对/已撤销节点派发 | S1 | 调度器提交前置校验：trusted + 未撤销 + 在线；否则拒绝 | MeshSchedulerTests / MeshSecurityTests |
| T-19 | 敏感任务误派远程 | S1 | TaskSensitivity 默认 localOnly；四档策略；不因空闲资源升级 | MeshSchedulerTests |
| T-20 | 取消未传播/迟到成功 | S2 | **无线上 cancel 帧（R-41）**：queued 取消 → cancelled；dispatched 取消只诚实降级为 indeterminate（目标可能仍在执行）；取消须经传输级 frame 实现前，不宣称目标已停止；任何情况下迟到结果不得改写终态 | MeshSchedulerTests / DistributedIdempotencyTests |

## 2. 明确不在此模型内的东西（诚实边界）

- 目标节点被完全入侵后的行为（本地密钥被读走）：Mesh 的防护是撤销/轮换，
  不是硬件级隔离；不宣称能阻止已 root 的对端。
- 传输层窃听：签名验证保完整性，机密性依赖部署的加密通道；文档不宣称
  「加密传输 = 可信执行环境」。
- 跨节点的物理时钟一致性：只做显式 skew 容忍，不做分布式时钟同步。
- P2-06 插件执行：保持 BLOCKED；Mesh 不提供任何动态加载通道。
