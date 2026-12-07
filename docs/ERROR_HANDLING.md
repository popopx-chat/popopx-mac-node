# ERROR_HANDLING — 统一错误体系与关键路径 `try?` 审计

> 依据 upprompt1207.md P1-04。最后更新：2026-12-08。

## 1. 分类模型

`NodeErrorCategory`（`Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift`）用一个平铺枚举表达七种区分，调用方可穷尽 switch 而不必解析字符串：

| 分类 | 含义 | 默认可重试 |
| --- | --- | --- |
| `retryable` | 瞬时失败，可安全重试 | 是 |
| `nonRetryable` | 重试不会改变结果 | 否 |
| `userInput` | 输入不合法，需用户修正 | 否 |
| `permission` | 认证/授权/租约不允许 | 否 |
| `securityViolation` | 安全不变量被破坏（路径不安全、回放、密钥失效等） | 否 |
| `resourceExhausted` | 内存/并发/成本预算不足 | 否 |
| `externalDependency` | 外部依赖不可用（网络、远端服务） | **否**（分类不知道操作是否幂等，重试策略由调用方结合幂等键决定） |

`NodeStructuredError` 协议只要求 `category`；`isRetryable` 默认仅在 `.retryable` 时为真。`Error.nodeErrorCategory` 对已采用分类的错误返回类别，其余返回 `nil`（不猜测）。

## 2. 十个规范错误类型

`AuthenticationError`、`AuthorizationError`、`PersistenceError`、`LeaseError`、`SandboxError`、`EngineError`、`NetworkError`、`SchedulerError`、`ApprovalError`、`ConfigurationError`——均为 `Error, Equatable, Sendable, CustomStringConvertible`，每个 case 在实现内显式映射类别（测试逐 case 锁定）。

## 3. 既有安全关键存储的采用

保持原 case 名与行为不变，仅新增分类扩展（`extension X: NodeStructuredError`）：

| 模块 | 错误类型 | 关键映射 |
| --- | --- | --- |
| AgentLeaseManager | `AgentLeaseError` | `persistenceFailed` → `securityViolation`（吊销未能落盘 = 安全控制未生效，禁止自动重试） |
| AgentLeaseLedger | `AgentLeasePersistenceError` | `permissionFailed`/`unsafePath` → `securityViolation`；`corrupted`/`incompatibleSchema`/`encodingFailed` → `nonRetryable`；IO 类 → `retryable` |
| PairingDeviceLedger | `PairingDeviceLedgerError` | 同上（revoked 单调同一策略） |
| RequestAuditLog | `RequestAuditError` | `unsafePath` → `securityViolation`；`io` → `retryable` |
| HardenedSandbox | `HardenedSandboxError` | 内存熔断 → `resourceExhausted`；密钥类 → `securityViolation` |

## 4. `try?` 政策

**禁止**：安全/授权/持久化/审批状态的写入或读取失败被 `try?` 吞掉且无任何可观察结果（返回 `Bool`/计数/`persisted` 标志/抛错至少其一）。

**允许**（审计中逐点核对过）：

1. **探测即缺席语义**：`try?` 的结果直接参与显式判空或错误映射（如 `guard let data = try? Data(...) else { throw .readFailed }`、解码探测加计数）。
2. **清理后以存在性复测**：`SecureCleanup` 的 `try? removeItem` 之后一律 `pathExists` 复测并计入 `removalFailures`；临时文件删除后以 `rename` 成功为准。
3. **取消即退出**：后台循环中 `try? await Task.sleep(...)`，循环体重新检查状态。
4. **诊断输出**：正则编译、JSON 序列化等只影响展示的路径。

## 5. 本次修复（2026-12-07）

| 位置 | 原问题 | 修复 |
| --- | --- | --- |
| `HardenedSandbox.open` | 沙箱根目录 `chmod 0700` 失败被吞，密钥材料可能留在宽松权限目录下 | `try` 化，失败即 `directoryCreationFailed`（失败关闭） |
| `ExecutionWorkspace.init` | 同上（工作区根目录） | `try` 化，初始化即抛错 |
| `RequestAuditLog.recent` | 审计读取失败返回 `[]`，与健康空日志不可区分 | 计数 `failureCount` + `lastError` 后返回空 |
| `MacNodePopopxBridge.prepareIdentity` | `node.key` 读取失败按「不存在」处理，将重新生成并覆盖原身份 | 文件存在但不可读时失败关闭：报错、不生成、不写盘 |
| `PrivacyApprovalSigner` / `OneShotApprovalSigner` / `AssistantApprovalSigner` | 密钥写入、`chmod 0600` 失败被吞；不可读密钥被当作缺失而覆盖 | 统一走 `ApprovalKeyFile`：不可读文件绝不覆盖；`chmod` 失败删除未定权的文件；新增 `persisted` 标志报告「仅内存」 |
| `PrivacyProposalLedger` | persist 写入失败被吞；损坏/不可读账本被当作空账本，下次写覆盖 | persist 失败计数 `persistFailures`/`lastPersistError`；加载失败记录 `loadError` 并拒绝覆盖写 |
| `MCPServerRegistry.save` | `try? chmod 0600` 失败被吞，允许清单可能以 0644 留存（与文件头「0600」承诺矛盾） | chmod 改为显式 `try`：失败返回「无法收紧文件权限」拒绝串；新增注入 setter 的失败路径测试（HubMCPTests） |

测试：`ErrorTaxonomyTests`（9）、`ApprovalKeyPersistenceTests`（6）以及既有存储套件回归；全量 `Executed 591 tests, with 0 failures`。

## 6. 已知保留项（非关键路径或已有可观察结果）

- `HardenedSandbox.purgeInternal`：列举失败不再与「无孤儿」混淆——失败原因记入 `lastPurgeListingFailure`、成功列举清除（2026-12-08 收尾，两条路径各有测试）；根目录尚不存在视为完成的清剿而非失败。
- `SecureCleanup.inventory`：目录列举失败仍返回空清单，但计入 `SecureCleanupOutcome.listingFailures`（2026-12-08）——`removed` 继续以 `pathExists` 复测，`files`/`bytes` 少计不再无迹可查；回执与 `ZeroResidueProof` schema 按 P0-07 决策未扩展。
- `RequestAuditLog` 内 3 处临时文件/关闭清理、`ConsoleCredentialFile.remove`：文档化 best-effort 清理，结果由调用方后续写/存在性检查反映。
- `EngineScheduler` 的 `try? await Task.sleep`：取消即退出，状态机 `settle` 决定终态。
- `AssistantAuditStore`：目录创建失败后由 SQLite 打开失败反映到 `healthy=false` 与 `lastError`。

## 7. 全量采纳（2026-12-08）

仓库全部 60 个 `Error` 枚举都已给出 `NodeStructuredError.category`：

- 10 个规范错误类型 + 5 个安全关键存储（§2/§3）在 `NodeErrorTaxonomy.swift` 内联定义/扩展；
- 10 个引擎错误枚举在各自 `TenBusinessEngines+<Engine>.swift` 声明处 conform（P1-01 阶段 3）；
- 4 个账本错误（`NodeConfigurationError`、`SchedulerRecordLedgerError`、`ComputeJobJournalError`、`ComputeReceiptLedgerError`）声明处内联；
- 27 个模块枚举经 `NodeErrorTaxonomy.swift` 的扩展分类（Assistant 审批门/语音/邮件/Inkling、日程协商、Compute、OneShot 审批、ENGNet、GodsEye、CalDav、EdgeBoundary、ExternalIM 四类含 `ExternalIMAES.Failure`、HomeAssistant、HubLink、MCP、MQTT、NodeFailure、ModelPull、OpaquePairing、Workspace、Updates 两类、WebConsole）；
- 2 个 `private` Discover 枚举（`FolderError`/`FeedError`）在 `DiscoverCenter.swift` 内联 conform——模块外不可见，无法放进分类文件。

`EngineScheduler.submit` 的拒绝携带 `SchedulerError`（可按 category 分支）。分类开关全部穷尽（新增 case 未分类会编译失败），但类别判断本身靠代码评审：`ModuleErrorTaxonomyTests` 以 90+ 条代表性样本锁定语义，census 门锁定「每个枚举都必须 adopted」。

漂移门（`ModuleErrorTaxonomyTests`，3 项）：

1. 60 条声明 census 钉死（新增/删除/改名枚举必须显式更新清单）；
2. 每个 Error 枚举必须内联或扩展 adopted `NodeStructuredError`；
3. 代表性类别样本逐条断言。

负控制：临时植入一个未分类 `Error` 枚举后，第 1、2 项门均变红（计数不符 + 未分类），移除后恢复绿。`isRetryable` 语义不变：仅 `.retryable` 预授权。

同一轮审计发现并修复 `MCPServerRegistry.save` 的 `try? chmod 0600`（见 §5）。

测试：`ModuleErrorTaxonomyTests` 3、`ErrorTaxonomyTests` 9、`EngineFailureTaxonomyTests` 9、`HubMCPTests` 46；全量 `Executed 684 tests, with 0 failures`。 2026-12-08 收尾：列举失败可观测性（§6）落地，全量 `Executed 686 tests, with 0 failures`。
