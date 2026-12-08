# P4 安全边界 — 不可谈判的 14 条与执行点映射

日期：2026-12-08
依据：P4 任务书 §1.2；P0–P3.1 既有安全语义；`P4_BASELINE_AUDIT.md`。
本文把所有安全边界落到**代码执行点 + 现有测试 + P4 义务**。任何阶段都不得
降低这些边界；P4 新增面必须挂到同一门链上。

## 1. 14 条边界的执行点

| # | 边界 | 代码执行点 | 现状 | P4 义务 |
|---|---|---|---|---|
| 1 | 默认拒绝未授权操作 | Console：bearer/交换码 + 回环 Host/Origin（LocalWebConsoleServer.swift:8893、10169-10232）；电话：配对公钥白名单（MacNodePopopxBridge.swift）；Agent：`CapabilityEvaluator` 缺 grant 即拒（AgentCapability.swift:347-360） | Owner 路径已认证；Agent 路径生产不可达 | P4-01 把 Agent 授权面接入生产；新路由全部未授权测试 |
| 2 | 发现设备不代表信任设备 | Mesh 配对→信任→执行四步分离；默认 Mode 1（MeshModeGate）；未配对节点拒绝（NodeRegistry） | 成立（进程内验证）；真实网络 BLOCKED | 保持；P4 不解除 R-40 |
| 3 | 注册 Tool 不代表允许执行 | `ToolRegistry` 注册 ≠ 执行；执行需 `CapabilityGrant.tools/engines/operations` 白名单（AgentCapability.swift:384-392） | Agent 路径成立；直连引擎路径无此检查（P4-F01） | P4-01 之后新执行一律走管线；直连高风险动作补审批 |
| 4 | Agent 不能自行扩大 Capability | `registerAgent/issueGrant/revokeGrant` 只有库 API；无 Agent 可调用的自服务面 | 成立（构造性：生产无签发方） | P4-01 由 Console（Owner）签发，逐次审计；Agent 无写面 |
| 5 | 高风险操作必须经过 ApprovalGate | `AgentApprovalGate`（AgentApproval.swift:261）；`phantom_sentinel` 引擎内部门链 + 电话一次性 HMAC 审批（PhantomSentinel:78 起） | 两条路径各自成立，但未统一 | P4-02 工作流步骤复用同一门；P4-05 UI 只传提案 |
| 6 | 审批验证有效期/一次性/范围 | 300 s 生命周期（:264）、`usedReceipts` 一次性（:387/:433）、HMAC 签名（:395）、绑定/参数/版本/agent/租约重校验（:404-430） | 成立；内存态（R-32，设计） | P4-08 备份不导出审批态；重启后必须重提案 |
| 7 | 远程请求不能绕过本地授权 | `MeshTargetExecutor` 收到请求后重跑本地管线（Mesh/MeshTargetExecutor.swift:189）；传输显式不可用（App:1230） | 成立；真实远程 BLOCKED | P4-06 的 iPhone 请求同样先过本地授权 |
| 8 | 不允许任意代码执行 | Workflow 步骤只引用注册工具（P4 架构 §5）；Compute 只有 `file_task/local_model/automation` 三类（ComputeProfile.swift:256-259），无 subprocess；`HardenedSandbox` 是预算/权限隔离（R-06 如实声明）；插件执行 BLOCKED | 成立 | 新增面继续禁止；P4-12 专项审计 |
| 9 | 不允许 Mock/假接口伪装生产功能 | 引擎无 mock/fixture（审计 §6）；测试替身只在 Tests；**但** `install/start|cancel`、`pairing/revoke` 固定 `ok:true`（S:9397/9401/9430） | 有 3 处「假成功」形态 | P4-05 改为真实结果；失败必须可见 |
| 10 | 网络发送成功 ≠ 执行成功 | Mesh 派发不可确认 → `indeterminate`（MeshTaskLedger）；电话结果有 delivered/outbox 区分（App:646）；Agent 只在引擎结果 + 回执后记 succeeded（AgentExecutionPipeline.swift:701-714） | 成立 | P4-02 步骤完成只认引擎结果 + 回执 |
| 11 | 不声称 exactly-once | per-target 语义（R-38）；文档与 README 均为否定式 | 成立 | 新文档/新 UI 不得出现该词（除否定） |
| 12 | 不记录私钥/长期 token/敏感内容 | 请求审计只存载荷摘要（App:493-500）；NodeHealth 只序列化数值/枚举/主机名（R-22 测试）；密钥 0600 + O_NOFOLLOW | 成立；已知边界：`sentinel.webhookSecret` 明文 0600（R-20）、审批密钥为 0600 文件而非 Keychain（R-46 同类） | P4-07/08/09 的通知/备份/诊断继续脱敏；不新增明文 |
| 13 | P2-06 插件执行 BLOCKED | `PluginRegistry.executionVerdict` 对所有信任级恒拒绝（R-36；PluginSecurityTests 5/5） | 成立 | P4-10 只做注册/验证元数据；不解封 |
| 14 | Mesh 真实网络执行 BLOCKED | `UnavailableMeshTransport`（App:1230）显式失败；默认 Mode 1 | 成立 | P4 全程保持；解除条件见 `P3_1_SECURE_TRANSPORT.md` |

## 2. P4 新增面的边界（同样不可谈判）

| 边界 | 执行点要求 | 验收 |
|---|---|---|
| 不可信内容不得变成工具调用 | 知识库/订阅源/实验报告/视频元数据进入模型前打标签；模型输出不得直接产生工具调用；工具调用只能来自结构化提案并经 capability/审批 | P4-12 提示注入测试集；负控制（恶意文档不触发动作） |
| Workflow 定义是数据，不是代码 | schema 校验（未知字段拒绝、步数/参数大小上限）；参数绑定白名单；无表达式求值 | DAG 校验 + 注入用例 |
| 恢复=重授权 | Workflow/任务恢复必须重跑 capability/审批/新鲜度（R-42 原则） | 检查点恢复测试（过期/撤销/降级各自拒绝） |
| 备份不含秘密 | 清单排除 Keychain、`vault/*.key`、token、outbox 敏感载荷 | 字节级测试：备份产物中 0 命中密钥形状 |
| 通知不含敏感内容 | 仅状态与计数；标题/正文脱敏 | 通知内容测试 |
| Console CSRF/CSP | 双提交令牌；变更 POST-only；CSP 收紧；SameSite=Strict 保持 | 跨站请求拒绝测试 |
| 诊断/指标脱敏 | 只序列化数值/枚举/URL 主机名；路径/查询串/token 0 命中 | 扩展 R-22 的字节级测试 |
| 开发者平台不执行代码 | 注册/验证元数据面；执行恒拒绝 | PluginSecurityTests 保持绿 |
| UI 不能模拟审批成功 | UI 只发提案/决定；服务端核销时重验；无「已是批准」状态写入 | 路由 E2E：UI 批准后仍需服务端校验；伪造回执拒绝 |

## 3. 现有测试锚点（不得弱化）

- 审批：`AgentPipelineTests`（重放/过期/绑定）；`OneShotApprovalGate` 测试。
- 能力：`AgentCapabilityTests`（范围/预算/版本/撤销）。
- 网关：`WebConsoleBindTests`（401、403、405、回环 Host/Origin、认证限流）。
- Mesh：`MeshAuditTests`、`RemoteDataSecurityTests`、`MeshCancelProtocolTests`、
  `MeshPairingTofuTests`、`MeshRevocationPropagationTests`。
- 持久化：`AgentLeaseLedger`、`PairingDeviceLedgerTests`、`ComputeShutdownRecoveryTests`、
  `CheckpointRecoveryTests`。
- 插件：`PluginSecurityTests`（5/5 恒拒绝）。
- 脱敏：`NodeHealthTests.testDependencyDetailsNeverCarrySecretsPathsOrQueries`。
- 错误分类：`ModuleErrorTaxonomyTests`（85 枚举普查；P4 新枚举必须登记）。

## 4. 每阶段安全门清单（Definition of Done）

1. 新路由：匿名 401、错误 token 401、非回环 Host/Origin 403、GET 变更 405；
2. 新动作：无 capability/grant 拒绝；跨 agent/超范围/超预算拒绝；
3. 新审批：过期、重放、换参数、换 agent、换租约全部拒绝；
4. 新持久化：损坏隔离、未来 schema 只读、并发写合并；
5. 新错误：分类表登记；安全路径无静默吞错；
6. 新日志/审计/通知/诊断：密钥形状 0 命中；
7. 新执行路径：不存在绕过 `AgentExecutionPipeline` 的隐式通道（Owner 直连
   必须显式标注并在 P4-12 审计中出具名单）；
8. 任何「发送成功」不得渲染为「执行成功」；不确定态必须可见；
9. 计数恒等式与三绿构建；
10. 风险登记：闭合项回填 R 编号，新发现登记（R-55 起）。

## 5. 永不降低的红线（摘要）

- `phantom_sentinel` 永不经 LLM；破坏性动作只走确定性状态机 + 审批。
- 审批一次性、短时、绑定参数；旧批准不得回放。
- 远程节点不因发现/配对自动获得信任或权限。
- 无任意代码执行；插件执行 BLOCKED；Mesh 真实网络 BLOCKED。
- 无 exactly-once 声明；无静默失败；无假按钮；无假成功。
- 私钥/长期 token/敏感内容不落日志、审计、备份、通知。
