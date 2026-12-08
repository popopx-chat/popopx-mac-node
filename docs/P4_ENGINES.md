# P4-03 十引擎产品化 — 交付记录

日期：2026-12-08
基线：P4-02 后 1034/0（本地三绿），全量现阶段 1074/0。
状态：**DONE（本地三绿）**；未提交（任务书 §21）；CI **NOT VERIFIED**（R-12）。

本阶段把十个业务引擎从「能跑的业务流程」推到「可审计的产品能力」：为每一条
直达引擎调用（控制台按钮、配对手机命令、Agent 句柄、调度器）落一条**无内容**
执行回执并持久化，新增只读历史路由，接上晨间电视「按计划」的缺失调用者，
并把隐私提案账本升级到与 Agent 账本相同的写入纪律。审计结论先行：目录/风险/
独立开关/取消/Typed error 分类在 P1 已存在，本阶段**没有**重建它们，只补
「谁、何时、结果、耗时」这条身份链。

## 1. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Engines/EngineProtocol/EngineExecutionLedger.swift` | 新增 `EngineCallOrigin`（console/phone/agent/scheduler；`fingerprint(of:)` = `sha256:<12 hex>`，CryptoKit 缺失时 `key:<8>` 退化）、`EngineExecutionRecord`（13 字段定长集合）、`EngineExecutionDocument`（满 512 修整最旧、`recent` 新到旧）、`EngineExecutionLedgerStatus`、`EngineHistoryRequest/Report`（`.unavailable` 诚实空态）。 |
| `Sources/PopopxMacNode/Engines/TenBusinessEngines.swift` | 装配 `AgentJSONLedger<EngineExecutionDocument>`（`ledger/engine-executions.json`，schema 1）；`tracked(...)` 增 `origin`/`executionID`，结束后 `recordExecution(...)`；`execute(NodeCommand)` 与锁降级分支记 `.pairedDevice(fingerprint:)`（原始公钥绝不落盘）；新公开 `recentExecutions(engine:limit:)`、`executionLedgerStatus()`；协议 3 参 `invoke` 保留为委托（不破坏 `NodeEngines` 一致性）。只读文档只进内存环并暴露 warning，损坏文档隔离后重新起账。 |
| `Sources/PopopxMacNode/Engines/EngineProtocol/TenBusinessEngineHandle.swift` | `execute(action:payload:)` 默认 `.agent` 来源；新增 `execute(action:payload:executionID:origin:)`；调用方铸造的 executionID 原样进入回执（取消可凭它到达）。 |
| `Sources/PopopxMacNode/Engines/MorningTV/TenBusinessEngines+MorningTV.swift` | P4-F09：`morningScheduledDue(now:document:calendar:)`（开关 ∧ 有订阅源 ∧ 窗口开放 ∧ 当日无书签）+ `public morningScheduledTick(now:calendar:broadcast:)`（可注入播报器；真实路径写 `lastBroadcastAt` 使同日下一跳成为 no-op）。 |
| `Sources/PopopxMacNode/Core/HardenedFileWrite.swift` | 新增独立写入原语：0700 目录 + uid/fchmod 校验、`.lock` O_EXLOCK、symlink 拒绝（`fstatat AT_SYMLINK_NOFOLLOW`）、0600 临时文件 + 全量写 + fsync + `renameat` + 目录 fsync；`PersistenceError` 分类不变。 |
| `Sources/PopopxMacNode/PrivacyBridges/PrivacyProposalLedger.swift` | P4-F10：`persist()` 改用 `HardenedFileWrite.write`，文档格式不变；失败计数 `persistFailures`/`lastPersistError` 语义保持。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `ConsoleRoute.engineHistory = "/api/engine/history"`（进入 `all`，钉 53）；`NodeConsoleFacade.engineHistory(engine:limit:)` + `.unavailable` 默认实现。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | JS ROUTE 常量 + 分发分支：别名经 `TenBusinessEngines.engine(for:)` 折叠（未知 → 400）、原始 id ≤ 64 字符（超长 → 400）、`limit` 钳 1…512、默认 20；不在可读集合 ⇒ 自动 POST-only。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 组合根三支 `invokeEngine`（句柄 4 参 / 节点 5 参 / 协议 3 参）；facade `engineHistory` 薄委托；App tick 每拍调用 `morningScheduledTick()` 并按结果发 hub notice。 |
| `Sources/PopopxMacNode/Engines/Support/ENGMediaText.swift` | P4-F12：`ocrText`+`rasterizePDF` 从 ZeroTraceStudio 逐字节搬出（三个引擎共用，原先住在单一引擎文件里）。 |
| `Sources/PopopxMacNode/Engines/Support/ENGStudioFlow.swift` | P4-F12：`renderWithLTX`+`studioNarrate`+`studioRenderAnchor` 从 SoloAutopilot 搬出。 |
| `Sources/PopopxMacNode/Engines/Support/ENGVideoChain.swift` | P4-F12：`concatVideo`+`hashRate`（PhantomSentinel）+ `nodeSalt`（EdgeComputeMesh；审计写的「PhantomSentinel:605」实为 EdgeComputeMesh:677，按实测搬迁）。 |
| `Tests/PopopxMacNodeTests/EngineProductizationTests.swift` | 新增 40 项测试（§6；端点 19210–19216）。 |
| `Tests/PopopxMacNodeTests/MacNodeContractTests.swift` | 路由钉 52→53（注释同步 P4-03）。 |
| `Tests/PopopxMacNodeTests/GodsEyeViewTests.swift` | `ConsoleRoute.all` 含 engineHistory 断言；计数钉 53。 |

本阶段**没有**新增错误枚举（回执/历史不引入新失败类别，全部复用
`PersistenceError`/`EngineError` 既有分类），`ModuleErrorTaxonomyTests` 计数不动。

## 2. 路由面（POST-only、bearer + 回环）

| 路由 | 请求 | 说明 |
| --- | --- | --- |
| `POST /api/engine/history` | `{"engine"?: String, "limit"?: Int}` | 只读回执历史。engine 别名折叠（`tv` → `morning_tv`），未知/超长 400；limit 钳 1…512，缺省 20；返回 `EngineHistoryReport{ok, records, warning, readOnly}`；未装配引擎层的 facade 得到 `.unavailable`（ok=false），绝不伪装成「干净历史」。 |

401（匿名）、405（GET）、400（未知/超长引擎）、200 往返（别名/limit/默认/
空态）均有测试。页面消费属 P4-05 Engines 页；本阶段 JS 侧只登记 ROUTE 常量。

## 3. 安全边界映射（P4_SECURITY_BOUNDARIES 14 条）

1. **默认拒绝未授权**：路由 401/405/400 齐备；回执不是授权 —— 门先跑，回执只是结果。
2. **发现设备 ≠ 信任设备**：回执记录的是已通过桥接认证的发送者摘要；未认证
   命令（`authenticated == false`）在配对门前即被拒绝，**不产生任何回执**
   （测试钉死：拒绝不等于执行）。
3. **注册 Tool ≠ 允许执行**：未触碰工具面；引擎回执与 ToolRegistry 无耦合。
4. **Agent 不能自我扩权**：`.agent` 来源只是标签；句柄路径仍走节点 `invoke`
   的同一 funnel（开关 → 派发），无旁路。
5. **高风险必须过审批**：未触碰；锁降级/审批逻辑原样，回执包在 `tracked` 外圈，
   审批拒绝同样落一条 ok=false 回执。
6. **审批核销再验证**：未触碰审批门本体。
7. **远程请求不能绕过本地授权**：手机路径经 `execute(NodeCommand)` 的
   authenticated 门后才有回执；原始公钥只以 sha256 前缀落盘（测试：ledger
   文本含 fingerprint、不含原始 key）。
8. **无任意代码执行**：未新增执行面；回执只记录既有调用的元数据。
9. **无 Mock 假接口**：历史来自真实 `tracked` 包裹的调用；晨间 tick 测试用
   注入播报器只为免网络/ffmpeg，真实路径仍是 `morningBroadcast`。
10. **发送成功 ≠ 执行成功**：回执 `ok` 取自引擎 `CommandResult.ok`，
    失败分类进 `errorCategory`；历史路由 200 只表示「读到历史」。
11. **不声称 exactly-once**：回执是每次尝试一条的事实记录，修整按容量（512），
    不承诺无限保留。
12. **不记录私钥/令牌/敏感内容**：回执 13 字段定长（shape 测试逐键钉死），
    无 headline/body/payload/artifact 路径；测试用 payload 标记字符串验证
    全文档不含内容。
13. **P2-06 插件执行**：未触碰，保持 BLOCKED。
14. **Mesh 真实网络执行**：未触碰，保持 BLOCKED（R-40）。

## 4. 回执语义（取证式细节）

- 来源标签：`console` / `phone` / `agent` / `scheduler`；caller 仅 phone 非空，
  为 `sha256:<12 hex>`（同一密钥稳定、不同密钥可区分、不可逆）。
- 时间：`startedAt` 在 `tracked` 进入时取，`endedAt` 在结果回来后取；`durationMs`
  取引擎实测值与连续时钟的较大者（与 `CommandResult.durationMs` 同规）。
- 持久化：`engine-executions.json`（schema 1 信封、0600、O_EXLOCK、fsync +
  renameat + 目录 fsync）。损坏 → quarantine（`.corrupt-<ts>` 保留原件）后重起；
  未来 schema → readOnly，**原文件字节不动**，新回执只留内存并置 warning
  （两条路径均有字节级测试）。
- 幂等性声明：回执按容量修整最旧记录（512），是审计 tail 不是不可变日志。

## 5. 晨间电视「按计划」（P4-F09）

- 窗口 = 配置点火时刻 + 90 分钟宽限（含两端），`morningWindowOpen` 已有；
  新 `morningScheduledDue` 再加：开关开、订阅源非空、当日无 `lastBroadcastAt`。
- `morningScheduledTick` 由 App tick（60 s）驱动；到期即经 `tracked(.morningTv,
  action:"scheduled", origin:.scheduler)` 跑真实 `morningBroadcast(forced:false)`。
- 真实播报成功会写 `lastBroadcastAt`（既有代码），下一次 tick 自然 no-op；
  测试覆盖：窗口两端/窗口外/空订阅源/开关关/同日书签/次日恢复/非到期不入账/
  到期单次注入/失败回执分类。

## 6. 测试（新增 40，恒等式 1034 + 40 = 1074）

- 回执（10）：控制台往返+无内容标记；13 字段 JSON shape 钉死；手机命令
  hashed caller（原始 key 不落盘）；未认证命令零回执；Agent 句柄 executionID
  保留；新到旧+引擎过滤+limit；干净状态；跨重启持久化（0600 + schema 1）；
  未来 schema 只读且字节不动；损坏隔离后重起。
- 文档（7）：512 修整保新；recent 排序/过滤；limit 下限 1；来源标签表；
  fingerprint 稳定/形状；`.unavailable` 诚实空态；请求/报告 wire codec 往返。
- 路由（7）：401；405；未知+超长 400；别名 `tv` 往返；limit 0 仍返回最新一条；
  缺省全部引擎；无引擎层 facade → ok=false warning。
- 晨间调度（8）：§5 所列九种判定的测试化（边界合并在 1 项内）。
- 加固写入（5）：0600/0700/无临时残留；重写收紧既有 0644；symlink 拒绝且
  目标不动（securityViolation）；父路径被占 → directoryCreationFailed
  （retryable）；`PersistenceError` 分类钉死。
- 隐私账本（3）：加固落盘可回读且 0600/0700/无残留；失败计数+错误文本；
  loadError 时拒绝覆盖（字节级不变）。

页面/契约门（既有机制覆盖新代码）：ROUTE 字面量 ⊆ `ConsoleRoute.all` 钉 53、
错误枚举普查（本阶段无新增枚举）、`ConsoleLocalizationTests` 随全量保持绿。

## 7. 验证记录（2026-12-08）

| 门 | 结果 |
| --- | --- |
| `swift build --build-tests` | RC=0，0 error（仅 2 个未触碰测试文件的既有 warning） |
| `swift build` | RC=0，Build complete |
| 新套件定向运行 | RC=0，`Executed 40 tests, with 0 failures (0 unexpected)` |
| `swift test` | RC=0，`Executed 1074 tests, with 0 failures (0 unexpected)` |

恒等式：P4-02 基线 1034 + 新增 40 − 删除 0 = 1074。

## 8. 明确未验证 / 遗留

- **CI：NOT VERIFIED**（R-12；本地三绿是唯一证据）。
- **App tick 的晨间调用无直接单测**（`PopopxMacNodeApp` 无测试 target，R-33）；
  `morningScheduledTick` 本体已被 8 项测试覆盖，App 只是每拍驱动。
- **手机来源回执经 `execute(NodeCommand)` 认证 seam 测试**，不是真机 SMP 往返；
  真实跨设备验证随 P4-06 / P3 的 BLOCKED 项一同保持未验证。
- **无控制台 UI**：历史面板属 P4-05（Console 2.0），本阶段只有路由与数据面。
- 回执容量修整（512）若有长期审计保留需求，归 P4-08/P4-09 评估。
- README（en/zh-CN）锁步更新在 P4 收口统一执行（本阶段只更新本文件与
  `UPGRADE_IMPLEMENTATION_PLAN.md` 头注）。
