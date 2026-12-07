# P3 Final Engineering Report — Edge Compute Mesh

> 验收日期：2026-12-08。依据 upprompt1207.md「十四、最终工程验收」与「阶段 E：P3 Edge Compute Mesh」。
> 状态枚举：DONE / PARTIAL / BLOCKED / NOT DONE。**PARTIAL/BLOCKED/NOT DONE 不得记作 DONE。**
> 证据口径：只有实际编译 + 实际测试计数才算验证；本报告中的每个数字都来自本工作区的
> `swift build --build-tests` / `swift test` 真实输出（2026-12-08 01:52 与 01:54 两次）。

## 1. 完成的功能

P3 把单台 Mac 的 AI 本地执行节点升级为「经过身份认证、显式授权、可撤销、
可监控」的 Mac 计算节点网络。按 brief 的任务编号：

| 任务 | 功能 | 状态 |
| --- | --- | --- |
| P3-01 | 节点身份：Ed25519 持久身份、0600 密钥文件、keyVersion、轮换、撤销、验证失败记录 | DONE |
| P3-02 | 节点配对：请求→挑战→证明→机主指纹批准→凭据；过期/重放/重配对规则 | DONE |
| P3-03 | 节点注册表：discovered/pairingPending/paired/trusted/suspended/revoked/offline 状态机、签名心跳、离线只降可用性 | DONE |
| P3-04 | 远程租约：AgentLeaseManager 扩展 `RemoteLeaseScope`（source/target/tool/engine/capabilityVersion 绑定 + 0–120 s skew）、目标端 `authorizeRemote` 重验 | DONE |
| P3-05 | MeshScheduler：模式门、确定性选择、点名目标本地校验、派发/超时/取消/键化重派 | DONE |
| P3-06 | 远程协议：版本化双签信封、目标端与源端验证管线、结构化错误、结果摘要 | DONE |
| P3-07 | 可靠交付：写前 Dispatch 账本、七状态、indeterminate 一等状态、重启降级、幂等重派 | DONE |
| P3-08 | Checkpoint：版本化 + HMAC-SHA256 完整性 + 恢复前完整重授权 | DONE |
| P3-09 | 远程数据安全：四档 MeshDataTier + never-on-the-wire 扫描（键形状/秘密材料/Keychain 引用/凭据目录/全家目录） | DONE |
| P3-10 | Mesh 健康：只读快照（mode、节点信任分布、账本七状态、最老不确定记录年龄、warnings） | DONE |
| P3-11 | Mesh 审计：sha256 哈希链 JSONL、fail-closed、显式轮换重锚、容量上限 4,096 | DONE |
| P3-12 | 执行边界：目标端五道独立门（Mode 3 实时 → 本机信任 → 协议验证 → 远程租约 → 完整 P2 管线），拒绝也签名 | DONE |
| P3-18 | 运行模式：Mode 1 默认、Mode 2/3 需逐字确认短语、无自动升级、降级立即生效 | DONE |

附加交付：`DirectMeshTransport` 双节点验证模型；调度器/恢复协调器全审计接线；
`MeshCheckpointError`/`MeshAuditError` 等错误类型全部接入 `NodeErrorTaxonomy`
（census 钉死 + 样本分类）。

## 2. 修改的文件（P3 轮）

| 文件 | 修改 |
| --- | --- |
| `Sources/PopopxMacNode/HubBridges/AgentLeaseManager.swift` | 扩展而非另建：`RemoteLeaseScope`、`issueRemote(...)`、`authorizeRemote(...)`、`validatedRemoteScope`（skew 0–120 s）；本地租约令牌拒绝远程使用 |
| `Sources/PopopxMacNode/Mesh/MeshScheduler.swift` | P3 内演进：`dataTier` 策略门（P3-09）、`audit:` 接线与 `reportedAuditError()`、`retryIndeterminate` 载荷重扫描 |
| `Tests/PopopxMacNodeTests/ModuleErrorTaxonomyTests.swift` | census 增 `MeshCheckpointError`、`MeshAuditError`；样本增 checkpointInvalid / dataPolicyRefused / chainBroken |
| `README.md` / `README.zh-CN.md` | 新增「Edge Compute Mesh / 边缘算力网格」章节（默认 Mode 1、安全模型、诚实 PARTIAL/BLOCKED 边界） |
| `docs/P3_IMPLEMENTATION_PLAN.md` | 阶段 B–G 状态与证据更新（见本报告 §16） |
| `docs/UPGRADE_IMPLEMENTATION_PLAN.md` | P3 任务表更新为实测状态 |
| `docs/UPGRADE_RISK_REGISTER.md` | P3 风险与残余风险更新 |
| `docs/FINAL_ENGINEERING_REPORT.md` | 追加 P3 轮次摘要与计数 |

说明：本工作区是 P0→P3 连续未提交的工作树；P0–P2 轮的修改文件清单见
`docs/FINAL_ENGINEERING_REPORT.md`。本轮没有覆盖任何未检查的现有实现。

## 3. 新增的文件（P3 轮）

**源码（`Sources/PopopxMacNode/Mesh/`，13 个，合计约 4,543 行）**

`MeshCrypto.swift`（Ed25519/HMAC/指纹/0600 密钥文件存储，P3 前置）、
`NodeIdentity.swift`、`NodePairing.swift`、`NodeRegistry.swift`、
`RemoteTaskProtocol.swift`、`MeshTargetExecutor.swift`、`MeshTaskLedger.swift`、
`MeshScheduler.swift`、`MeshMode.swift`、`CheckpointStore.swift`、
`RemoteDataPolicy.swift`、`MeshHealth.swift`、`MeshAuditLog.swift`。

**测试（`Tests/PopopxMacNodeTests/`，12 个套件 + 1 个支持文件）**

`MeshTestSupport.swift`、`NodeIdentityTests`、`NodePairingTests`、
`NodeRegistryTests`、`RemoteLeaseTests`、`MeshSchedulerTests`、
`RemoteTaskProtocolTests`、`DistributedIdempotencyTests`、
`CheckpointRecoveryTests`、`RemoteDataSecurityTests`、`NodeHealthTests`、
`MeshAuditTests`、`MeshSecurityTests`。

**文档（`docs/`，15 个 md）**

`P3_BASELINE.md`、`P3_ARCHITECTURE.md`、`P3_THREAT_MODEL.md`、
`P3_IMPLEMENTATION_PLAN.md`、`NODE_IDENTITY.md`、`NODE_PAIRING.md`、
`NODE_TRUST_MODEL.md`、`REMOTE_LEASE.md`、`MESH_SCHEDULER.md`、
`REMOTE_TASK_PROTOCOL.md`、`DISTRIBUTED_IDEMPOTENCY.md`、
`CHECKPOINT_RECOVERY.md`、`REMOTE_DATA_SECURITY.md`、`MESH_OPERATIONS.md`、
`P3_FINAL_ENGINEERING_REPORT.md`（本文件）。

## 4. 删除的文件及原因

**无。** 本轮（以及整个 P0–P3 工作树）没有删除任何文件、没有删除任何
业务功能；十引擎、SMP 网关、Web 控制台、配对、算力点等既有路径全部保留。

## 5. P0 / P1 / P2 / P3 完成情况

| 阶段 | 状态 | 摘要 |
| --- | --- | --- |
| P0（8/8） | DONE | Lease 持久化/生命周期、Console 限流与 Host/Origin、Gateway 请求审计、沙箱诚实化、清理失败上报、租户审计 |
| P1（8/8） | DONE | 十引擎拆分 + Engine Protocol/Cancel、EngineScheduler 生产接入、统一错误体系、数据迁移、配置管理、健康监控、优雅关闭 |
| P2（7 项） | 6 DONE + 1 BLOCKED | Capability/Tool/Approval/Task/Contract/幂等全部 DONE；插件**执行**层 BLOCKED（注册/验证/审计子层 DONE），如实拒绝伪装 |
| P3（12+模式） | 12 DONE + 1 DONE（模式） | 见 §1；承载与取消帧的线上部分是 PARTIAL（§11） |

未把任何 PARTIAL/BLOCKED 记作 DONE。

## 6. 测试总数

- 模块全量（`swift test`，2026-12-08 01:59）：**921** 个测试用例
  （`Executed 921 tests, with 0 failures (0 unexpected) in 15.121 (15.161) seconds`）；
  其中 14 项是 P1-07 健康测试的恢复（见 §8 事故记录：P3 同名文件曾覆盖该文件）；
- P3 专项 12 套件（2026-12-08 01:52 单独复跑）：**130** 个测试用例，逐套件：

| 套件 | 计数 | 套件 | 计数 |
| --- | --- | --- | --- |
| NodeIdentityTests | 10 | CheckpointRecoveryTests | 14 |
| NodePairingTests | 16 | RemoteDataSecurityTests | 9 |
| NodeRegistryTests | 12 | NodeHealthTests | 2 |
| RemoteLeaseTests | 9 | MeshAuditTests | 8 |
| MeshSchedulerTests | 11 | MeshSecurityTests | 15 |
| RemoteTaskProtocolTests | 18 | DistributedIdempotencyTests | 6 |

## 7. 测试通过数

**921 / 921**（全量，0 failures，0 unexpected）。P3 专项 **130 / 130**。
构建 `swift build --build-tests` exit 0（`Build complete!`）。P2 基线 791 项
（含 P1-07 的 14 项健康测试）全部保持绿；791 + 130 = 921，无回归、无净删减。

## 8. 测试失败数

**0。** 本轮开发中曾出现并已修复的失败（如实记录）：checkpoint 篡改锚点
因账本 pretty-printed 形态取 0、`client_secret` 未被片段表命中、
NodeHealth 信任迁移缺 adoptPairing、心跳签名钥与记录钥不一致、
MeshAudit 期望错误类型不符——全部为测试夹具/期望修正，产品逻辑未降级
安全门来「过测试」。

文档收尾轮发现并修复的两起回归（2026-12-08 01:58–01:59）：

1. **P3 的 `NodeHealthTests.swift` 与 P1-07 既有同名文件冲突**：创建 P3 套件时
   整文件写入覆盖了 P1 的 14 项健康测试，导致全量构成 907 = 791 − 14 + 130。
   处置：从会话转录逐条重放原文件的写入与全部后续编辑，重建为
   `Tests/PopopxMacNodeTests/NodeHealthMonitorTests.swift`（类名改为
   `NodeHealthMonitorTests` 消除冲突，14 个测试原样保留），过滤复跑 14/14。
2. **README 双语锁步钉过时**：P3 在 README.md / README.zh-CN.md 各新增一个
   二级章节后，`testTheTwoReadmeLanguagesStayInLockstep` 的段数钉仍是 11
   （实际 12）。按「移动验收钉子、不回退功能变更」把钉更新为 12 并注明原因。

处置后定稿全量：`Executed 921 tests, with 0 failures (0 unexpected) in
15.121 (15.161) seconds`，`Test Suite 'All tests' passed`。

## 9. 未执行测试及原因

| 未执行项 | 原因 |
| --- | --- |
| 跨机器真实网络 E2E（双 Mac 经 SMP 派发） | 真实 SMP 承载适配器未接线（§11-1）；本仓库可验证范围是单进程双节点全链 |
| 线缆级取消传播测试 | 协议尚无 cancel 帧（§11-2） |
| App 目标的运行时行为测试 | 本仓库无 App 测试靶；App 目标以 `swift build` 编译验证 + 代码路径核对 |
| 目标节点被 root 完全入侵场景 | 超出本模型（见 `P3_THREAT_MODEL.md` §2），防护手段是撤销/轮换而非隔离 |
| Console UI 的 mesh 操作界面 | 本轮未提供控制台路由/UI（有意：不新增路由，钉 44 不变） |

## 10. 构建结果

- `swift build --build-tests`：exit 0（2026-12-08 01:59，随全量 `swift test` 再次编译）；
- `swift test`：`Test Suite 'All tests' passed`，921/0；
- App 目标随 `swift build` 一起编译通过（P0–P3 各轮均复验）；
- 无新增第三方依赖：全部使用 CryptoKit / Foundation；未自行设计密码算法
  （Ed25519、HMAC-SHA256、SHA-256 均为系统实现）。

## 11. 仍然存在的安全风险

1. **真实 SMP 承载未接线（PARTIAL）**：跨机器派发需要一个把
   `RemoteTaskRequest` 当受控命令载荷搬运的适配器；在它落地并经过真机
   验证前，mesh 只在单进程双节点模型内被证明。2026-12-08 独立验收进一步
   确认：mesh 也**未被装配进 App**（Sources 除 `Mesh/` 外零构造引用，
   无 console 路由、`/api/health` 无 mesh 快照），运行时不可达——见 §17 与 R-51。
2. **无线上 cancel 帧（PARTIAL）**：源端 `cancel` 只做账本层诚实降级
   （dispatched → indeterminate），不会停止目标执行。
3. **审批门是内存态**：重启后审批全部失效（恢复需重新提案）——这是
   刻意的防回放设计，但也意味着长任务跨重启恢复必须由人重新批准。
4. **密钥文件非 Secure Enclave**：0600 文件 + O_NOFOLLOW；宿主被 root
   完全入侵后的防护是撤销/轮换，不宣称硬件隔离。
5. **数据策略是启发式**：键名/值形状扫描挡常见外传形态，挡不住精心
   命名的字段；最终边界仍是目标端本地授权链。
6. **P2-06 插件执行保持 BLOCKED**：mesh 无动态加载通道；解封条件见
   `P2_PLUGIN_SECURITY_ASSESSMENT.md`。
7. **不宣称分布式 exactly-once**：目标执行与回执写入之间的崩溃窗口
   如实进入 indeterminate；`effectivelyOnce` 依赖目标端去重存储。
8. **审计链是检测而非阻止**：sha256 链能定位篡改，不能阻止有写权限
   的攻击者整体删除/重写文件；轮换是显式操作员动作。
9. **心跳协议版本不校验（R-49，S4）**：`applyHeartbeat` 只验签名与
   keyVersion，`protocolVersion` 任意值均被接受（仅记录）。
10. **配对访客端为 TOFU（R-50，S3）**：主机端有指纹+operator 确认；
    访客端 `accept()` 仅密码学校验，操作员不与主机指纹做带外比对。
11. **撤销/轮换无实时传播（R-52，S3）**：无推送通道；`revokePeer` 不自动
    级联注册表/租约，`revokeForNode` 为显式 API 且无生产调用者；
    以目标端下次本地验证为准。
12. **决策审计不完整（R-53，S3）**：哈希链只覆盖 dispatch/recovery 11 种
    事件；配对批准、信任迁移、Mode 升级、身份轮换/撤销不入链。
13. **`leaseToken` 不入签名体（R-54，S3）**：其机密性依赖尚不存在的
    加密传输（与 R-40 同批解除）。

## 12. macOS 平台限制

- 无内核级隔离原语可用：seatbelt 是进程级且 `sandbox_init` 为私有 API；
  本构建不做「内核强制」宣称（沿用 `SANDBOX_DESIGN.md` 结论）。
- APFS 安全删除不宣称物理擦除；`SecureCleanup` 只承诺覆盖 + 删除 + 证明。
- macOS 27 对未签名进程的受保护原子写有额外限制（见既有工具链备忘），
  CI/签名宿主为权威环境。
- 无分布式时钟同步：只做显式 skew 容忍（租约 0–120 s、协议 ±120 s、
  检查点未来偏移 ≤120 s）。

## 13. 数据迁移说明

- Mesh 全部账本是**新文件**（`dispatches.json`、`registry.json`、
  `checkpoints/checkpoints.json`、`audit.jsonl`、节点身份 `identity.json`、
  配对账本），schema_version = 1，无旧格式迁移对象；
- 全部走既有 `AgentJSONLedger`/加固账本纪律：未来 schema 只读拒写、
  损坏隔离 `.corrupt-<ts>` 字节保留、原子写；损坏时服务降级而非丢数据；
- 既有 P0–P2 数据（Lease v2、Pairing v2、compute v2、scheduler v1、
  settings v1、SQLite user_version v1）不受影响；本轮未改任何既有 schema；
- 跨节点数据不迁移：撤销/轮换是显式机主动作。

## 14. 兼容性说明

- P1/P2 行为不回退：791 基线 → 921 全绿；十引擎、SMP 网关、Web 控制台、
  配对、算力点、Integrations 契约全部保持；
- `AgentLeaseManager` 为**扩展**：本地租约路径不变（`remoteScope: nil`），
  远程能力是增量参数；既有调用方零改动；
- `MeshDispatchPlan` 新增 `dataTier` 带默认值；`MeshScheduler.init` 新增
  `audit:` 带默认值——旧构造调用不变；
- 控制台路由数保持 44（未新增 mesh 路由），`MacNodeContractTests` 与
  `GodsEyeViewTests` 两处路由钉不变；
- 默认运行模式是 Mode 1：升级代码不等于开启远程执行，机主必须显式
  逐字确认才能进入 Mode 2/3。

## 15. 发布建议

1. **可以发布**：代码在默认 Mode 1 下不改变任何既有用户行为；mesh 模块
   全绿且门链完备。建议以「默认关闭的实验性能力」写进发布说明。
2. 对外宣称前先补两件事：真实 SMP 承载适配器 + 线上取消帧，并做双机
   真网 E2E；在此之前 README/营销不得声称「跨 Mac 网格已可用」。
3. 操作员上手前阅读 `MESH_OPERATIONS.md` 运行手册（进入/撤销/排障顺序）。
4. 任何 mesh 租约签发都应记录在案；撤销演练（节点/租约/capability 三层）
   建议纳入验收清单。
5. 保持「不宣称 exactly-once、不宣称加密传输=可信执行环境、不宣称
   硬件隔离」三条措辞纪律。

## 16. P3 专项测试证据与攻击类别映射（brief ≥28 类）

| 攻击/故障类别 | 证据套件 |
| --- | --- |
| 未配对节点请求、签名无效、重放、过期、MITM 指纹替换、节点身份替换 | NodePairingTests 16 |
| 密钥轮换、撤销、旧钥复活、失败记录、符号链接/权限 | NodeIdentityTests 10 |
| 伪签心跳、离线判定、恢复回归、撤销粘性、非法迁移、发现通道换钥 | NodeRegistryTests 12 |
| 租约过期/撤销/冻结/未生效、目标不匹配、时钟偏差、本地令牌跨网、节点级撤销 | RemoteLeaseTests 9 + MeshSecurityTests |
| 选择策略、敏感本地数据、离线不派发、取消诚实、超时、故障转移、盲重试拒绝 | MeshSchedulerTests 11 |
| 版本/目标/唯一 ID/重放/schema/摘要/结果完整性/伪响应 | RemoteTaskProtocolTests 18 |
| 重复派发、重复回执、分区不确定、重启、禁盲目重试 | DistributedIdempotencyTests 6 |
| 检查点篡改、版本不兼容、过期、恢复重授权（mode/lease/capability/approval/trust） | CheckpointRecoveryTests 14 |
| 密钥/家目录禁传、策略档位、越权路径、零泄漏（账本 0 条/传输 0 次） | RemoteDataSecurityTests 9 |
| 指标关联、在线定义、最老不确定年龄、无身份如实 nil | NodeHealthTests 2 |
| 篡改审计链、断链冻结追加、显式轮换、容量上限、0600、调度器/协调器接线 | MeshAuditTests 8 |
| 权限放大、伪造签名先于租约/引擎拒绝、撤销后新任务拒绝、集成拒绝矩阵、Mode 降级即时生效、目标身份撤销后拒绝不可签 | MeshSecurityTests 15 |

**结论：P3 验收标准（「二十」）逐项满足**；跨机器实网传输与线上取消
如实标 PARTIAL，插件执行保持 BLOCKED，其余 12 项 + 模式门 DONE。

## 17. 独立工程验收结论（2026-12-08 追加）

本轮为**独立验收**（不扩展功能）：审查全部 13 个 Mesh 源文件、App 组合根、
console 路由与健康接线，并复跑证据——`swift build --build-tests` exit 0、
`swift build`（App）exit 0、P3 专项 **130/0**（02:04:58
`Executed 130 tests, with 0 failures (0 unexpected) in 1.532 (1.538) seconds`）、
全量 **921/0**（02:05 `Executed 921 tests, with 0 failures (0 unexpected) in
20.394 (20.436) seconds`）。测试登记普查（77 文件/75 类）无重名。

**中心发现**：mesh 是库级完备、测试完备、**但未装配进运行时**的子系统
（`Sources/` 除 `Mesh/` 外零构造引用；`issueRemote(`/`revokePeer(`/
`revokeForNode(` 无生产调用者；44 条路由无 mesh；`/api/health` 无 mesh
快照）。因此 mesh 的运行时可达性为 NOT VERIFIED（R-51），任何
「跨 Mac 网格已可用」的表述不成立。

**新登记风险**：R-49 心跳版本不校验（S4）、R-50 访客端配对 TOFU（S3）、
R-51 mesh 未装配（S2）、R-52 撤销/轮换无实时传播（S3）、R-53 决策审计
覆盖不全（S3）、R-54 leaseToken 不入签名体依赖加密传输（S3）；R-38 已
补充 per-target 幂等边界与 inFlight 崩溃「同 key 永拒」语义。

**12 场景矩阵**：单进程双节点模型内 8 完整验证 / 3 部分 / 1 未验证
（目标执行中重启仅有代码推演）；**真实跨进程 0/12、真实跨 Mac 0/12，
按任务要求如实 BLOCKED**（无第二台 Mac、无 SMP 承载）。

**六类裁决**：Code Quality PASS；Test Quality PASS；Security Readiness
PARTIAL；Distributed Reliability BLOCKED；Operational Readiness PARTIAL；
Production Readiness（对 mesh）BLOCKED。P4 可有条件进入（不得假设跨 Mac
可用）；内部试运行仅限既有 Mode 1 行为；mesh 不可对外发布。详见
[`P3_INDEPENDENT_ACCEPTANCE.md`](P3_INDEPENDENT_ACCEPTANCE.md)、
[`P3_CROSS_NODE_TEST_MATRIX.md`](P3_CROSS_NODE_TEST_MATRIX.md)、
[`P3_PRODUCTION_READINESS.md`](P3_PRODUCTION_READINESS.md)。

**文档更正**：`P3_THREAT_MODEL.md` T-20 原表述「cancel 经传输级到达目标」
与 `MeshTaskLedger.cancel`（dispatched→indeterminate，目标可能仍在执行，
无线上 cancel 帧）矛盾，已在本轮更正；T-12 补充「撤销级联为显式 API、
无自动推送」的注记。

## 18. P3.1 收口（2026-12-08 追加）

任务：P3.1 Mesh Runtime Integration & Secure Transport（R-40/R-41/R-50/R-51/
R-52/R-53/R-54）。§17 的「运行时不可达」结论已被本节的装配工作取代；R-40
（真实传输）维持 BLOCKED。

**交付**：

- `MeshRuntime` Composition Root：启动时一次装配，App 只有
  `configureMeshRuntime` 一处构造；与 App 共享同一 `AgentLeaseManager` /
  `AgentExecutionPipeline`（对象同一性有测试）；生命周期
  created→running→stopped，非 running 的变更/派发/取消一律 fail-closed。
- 运行时可达：`GET /api/mesh/status`、`POST /api/mesh/control`、
  `POST /api/mesh/dispatch`（`ConsoleRoute.all` 44→47）；`/api/health` 携带
  同一 runtime 的真实快照；facade 未装配 → 503，不伪造。
- 签名取消协议 v1（R-41）：Request/Acknowledgement/TaskStopped/
  CancellationRejected/CancellationUnknown，120s 重放窗 + deadline，
  逐报文签名与绑定；目标真实停止由运行时 E2E 证明（in-flight 清空、
  账本 cancelled、非 succeeded）。
- 撤销/轮换传播（R-52）：本地先行撤销、通知先落盘再发送、仅签名回执记
  acknowledged、不可达保持 pending、`retry-revocations` 补投、重启重签补投、
  keyRotated 两阶段（对端持有新钥前保持 pending）。
- 配对 TOFU 修复（R-50）：访客必须携带操作员确认的主机指纹；替换挑战公钥、
  过期挑战、轮换后新 keyVersion 均有测试。
- 审计（R-53）：事件扩至 31 种，覆盖配对/信任/租约/轮换/审批/执行/取消/撤销。
- R-54：`leaseTokenDigest` 进入 `RemoteTaskRequest.signingBody`
  （`RemoteTaskProtocol.swift:227`）；token 只返回一次，全目录扫描证明不落盘。

**测试**：新增 4 个文件 33 项（`MeshRuntimeTests` 15、
`MeshRevocationPropagationTests` 5、`MeshPairingTofuTests` 4、
`MeshCancelProtocolTests` 9），未删除既有测试。**921 + 33 − 0 = 954**；
全量 `Executed 954 tests, with 0 failures (0 unexpected) in 20.385 (20.428)
seconds`，`Test Suite 'All tests' passed`；`swift build --build-tests` 与
`swift build`（App）均 exit 0。CI NOT VERIFIED（R-12）。

**回归与修复（如实）**：

1. 首轮全量 954/14 红：调度器在 `dispatchInner` 最前检查
   `transport.isConnected()` 且协议扩展默认 `false`——既有传输替身全部被
   误判为断链，策略/目标拒绝的优先级也被颠倒。修复：默认改为乐观 `true`
   （无法观测连通性的传输仍会在 send 失败时记 indeterminate，绝不记成功），
   检查移到本地拒绝之后、账本之前。12 项恢复。
2. Error 枚举普查钉 79→85：新增 6 个 P3.1 枚举按源声明顺序分类入册。
3. `CommandGatewayTests.testWedgedCommandIsTimedOutAndTheQueueMovesOn` 在
   第二轮全量中 1 次失败（单测 15/15 通过）：断言在任务 settle 之前读
   `runningCount` 的竞态。改为有界等待空转，不重试测试。
4. 第三轮全量 954/0 绿。

**裁决（P3.1，对 mesh）**：装配与运行时可达 PASS（代码级 + HTTP 回环 E2E）；
取消/撤销/TOFU/审计 PASS（进程内）；真实传输 BLOCKED（R-40）；真实跨 Mac
0/12 BLOCKED；App 进程内驱动 NOT VERIFIED（R-33 模式）。不宣称生产可用。
详见 `P3_1_RUNTIME_INTEGRATION.md`、`P3_1_SECURE_TRANSPORT.md`、
`P3_1_REMOTE_CANCELLATION.md`、`P3_1_CROSS_MAC_VALIDATION.md`。
