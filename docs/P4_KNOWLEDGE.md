# P4-04 Knowledge & Memory — 交付记录

日期：2026-12-08
基线：P4-05 后 1099/0；本阶段新增 44 项测试，现全量 **1143/0**
（`swift build` / `swift build --build-tests` / `swift test` 三绿）。
状态：**DONE（本地三绿）**；两项边界交付 **PARTIAL**（§7：Agent/工作流工具
步骤集成延至 P4-10；注入扫描属 P4-12）；未提交（任务书 §21）；
CI **NOT VERIFIED**（R-12）。

本阶段给节点加了一个完全本地的知识库：单文档账本持久化、分块 TF·IDF 检索、
文本/PDF/目录导入，控制面与上传共两条 POST 路由，控制台 step-3 一块新面板。
全部搜索在本进程内完成——没有 embedding 服务、没有网络调用、没有模型；
文档文本一律当作数据，节点从不执行或解释它。

## 1. 交付切片

| 切片 | 内容 |
| --- | --- |
| P4-04a 存储核心 `KnowledgeStore` | 复用 `AgentJSONLedger`（与任务/工作流/引擎同款硬化单文档账本）持久化 `knowledge.json`：集合 + 文档 + 分块。全部上限在写入账本之前判定；同集合内按 `sha256(内容)` 去重；损坏隔离与未来 schema 只读沿用账本语义。 |
| P4-04b 控制面 `KnowledgeControlHandler` | 八个动词：`list/createCollection/import/importFolder/search/remove/erase`，加上传路径共九条入口。每份报告都携带新鲜 `collections` + `documentSummaries(limit:200)` + `warnings`(账本告警) + `readOnly`；失败是 `ok:false` + 节点原句，绝无空成功。 |
| P4-04c 两条路由 | `POST /api/knowledge/control`（JSON）与 `POST /api/knowledge/upload`（`?collection=&filename=` + 原始字节体）。动词在进入 facade 之前归一化/白名单校验，参数缺失即 400；上传声明长度超 8 MiB 在头部阶段 413（字节从不缓冲）。 |
| P4-04d 装配 | App 启动时构造 `KnowledgeStore(url: AppPaths.knowledgeLedgerFile)` 与控制面；账本告警（含只读打开）发 hub 通知。Facade 缺省实现回答 `unavailable`（`ok:false`），未装配的知识库不会伪装成空库。 |
| P4-04e 控制台面板（step-3） | 集合创建、文本导入、文件上传（8 MiB 前端预检 + `FileReader` 原始字节）、目录导入、检索、文档表、集合表；删除/清空全部两步确认（5 秒自动复位），toast 一律复述服务端 `detail`；加载/空/未装配/只读/错误五态齐全。 |
| P4-04f i18n | 58 个 `kn*` 键进 base 目录 + pt-BR / ko / ar 三份 TSV，键集与顺序逐行一致；ConsoleLocalizationTests 5/5 绿。 |
| P4-04g 测试 | 44 项新测试（存储 20 / 控制面 8 / 路由 9 / 面板 7），见 §6。 |

## 2. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Knowledge/KnowledgeModels.swift`（新） | 集合/文档/分块/摘要/命中记录；`KnowledgeControlRequest/Report`（含 `unavailable(verb:)` 拒绝缺省）；`KnowledgeLimits` 全部上限常量；`KnowledgeError` 九个案例，分类入 `NodeStructuredError`。 |
| `Sources/PopopxMacNode/Knowledge/KnowledgeIndex.swift`（新） | 分块（1200 字符/块，文档 ≤512 块）、分词（CJK 单字+双字、拉丁 run ≥2）、TF·IDF 评分、带窗口的片段抽取。 |
| `Sources/PopopxMacNode/Knowledge/KnowledgeStore.swift`（新） | actor：集合 upsert（保留 `createdAt`）、文本/文件/目录导入、检索、单文档删除、集合/全库清空；PDF 经 PDFKit 提取（≤400 页、字符上限、临时文件 0600 即删）。 |
| `Sources/PopopxMacNode/Knowledge/KnowledgeControlHandler.swift`（新） | 动词分派；`upload(collectionID:filename:data:)`；报告始终附带账本现场。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `AppPaths.knowledge`/`knowledgeLedgerFile`；`ConsoleRoute.knowledgeControl`/`knowledgeUpload`（`all` 53→55）；`NodeConsoleFacade` +两条要求（缺省 `unavailable`）。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | 两条路由分派（动词白名单、逐动词必填、limit 夹取 1…50）；`api()` 增加 `opts.body` 原始字节通道；`ROUTE` 表 +2；step-3 进入即 `fetchKnowledge(true)`；新面板 HTML + `renderKnowledge/renderKnowledgeHits/fetchKnowledge/knowledgeSend/...` 共 10 个 `PPX.knowledge*` 入口；base 目录 +58 行。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 启动装配 store/handler、账本告警上报 hub；facade 委托，成功变更（除 list/search）发 hub 通知，remove/erase 用 warning 级。 |
| `Sources/PopopxMacNode/WebConsole/ConsoleTranslations.swift` | pt-BR/ko/ar 各 +58 行（与 base 键集/顺序一致）。 |
| `Tests/PopopxMacNodeTests/KnowledgeStoreTests.swift`（新，20） | 持久化/重启、id 校验与归一化、upsert 保留 createdAt、上限、去重、分块与检索（TF 排序/作用域/trust/CJK/拉丁）、片段窗口、检索参数、删除/清空计数、文件分派、PDF 正反例、目录导入（深度 1、无符号链接、去重跳过）、损坏隔离、未来 schema 只读且文件不动。 |
| `Tests/PopopxMacNodeTests/KnowledgeControlTests.swift`（新，8） | 空库列表全字段、完整回合、删缺席 `ok:false`、重复内容原句、逐动词缺参拒绝、未知动词、上传文本/不支持类型、只读账本下变更拒绝而 list 仍可读。 |
| `Tests/PopopxMacNodeTests/KnowledgeRoutesTests.swift`（新，9） | 匿名 401、GET 405、未知动词/缺参 400 且 facade 零调用、归一化转发（verb trim+lower、limit 999→50）、上传缺 query/空体 400、字节逐字转发、声明超长 413 且不缓冲。 |
| `Tests/PopopxMacNodeTests/KnowledgePanelTests.swift`（新，7） | step-3 拉取与路由字面量、每个内联 handler 都有 PPX 实现、每个 `data-i18n` 键都在 base 目录、报告驱动绘制（`S.knReport`/`hit.trust`/`report.readOnly`/`detail||knUnavailable`/三处 emptyState/骨架）、上传契约（8 MiB 预检、octet-stream、query 命名）、两步破坏性动词、ack/失败复述。 |
| `Tests/PopopxMacNodeTests/MacNodeContractTests.swift` / `GodsEyeViewTests.swift` | 路由 pin 53→55 并列入两条新路由（计数断言的登记义务，非放宽）。 |
| `Tests/PopopxMacNodeTests/ModuleErrorTaxonomyTests.swift` | 错误枚举普查 86→87，登记 `KnowledgeModels.swift::KnowledgeError`（`.userInput`/`.resourceExhausted`/`.permission`/`.nonRetryable` 四类已映射）。 |
| `Tests/PopopxMacNodeTests/ConsoleReceiptsPanelTests.swift` | step-3 进入断言更新为 `fetchEngineHistory(true); fetchWorkflows(true); fetchKnowledge(true);`（同一步新同胞面板，机械同步）。 |

## 3. 上限与账本（写入前判定）

| 项 | 上限 |
| --- | --- |
| 集合数 | 32 |
| 文档数 | 500 |
| 单文档字符 | 2 Mi 字符（字符，非字节） |
| 全库字符 | 8 Mi 字符 |
| 分块 | 1200 字符/块，文档 ≤512 块 |
| 查询 | ≤200 字符；默认 20 条，硬上限 50 |
| 上传字节 | 8 MiB（路由头部阶段拒绝，store 再判一次） |
| 目录导入 | 深度 1；≤100 个文件；单文件 ≤8 MiB；扩展白名单 `txt/md/markdown/json/csv/log/pdf`；点文件跳过 |
| 集合 id | 归一化 `trimmed.lowercased()` 后 `[a-z0-9._-]{1..64}` |

账本语义全部沿用 `AgentJSONLedger`：损坏文件隔离为 `knowledge.json.corrupt-<stamp>`
（告警含「已损坏」，库可写）；未来 schema 打开只读（`readOnly:true` 随每份报告
上行，页面标注 `knReadOnly`，变更动词回答 `ledgerReadOnly` 原句）。

## 4. 检索设计：诚实的 TF·IDF，无假向量

- 分词：CJK 走单字 + 双字；拉丁按 run 切分且长度 ≥2；查询与分块同一分词器。
- 评分：TF·IDF（`KnowledgeIndex.score`），文档频率按全作用域分块统计；
  得分 >0 才成命中；同分按 `documentID` 稳定排序，再取 limit。
- **不做 embedding/向量检索**：本阶段没有可用的本地 embedding 模型，引入
  远程服务或伪造相似度都违反「不允许假接口伪装生产功能」；关键词检索是真实
  能力，语义检索留待后续阶段带真实模型再上。
- 片段：围绕首个命中词取窗口，`dir:"auto"` 渲染（CJK/拉丁都正常）。

## 5. 安全边界（逐条对任务书 §5）

1. **内容即数据**：`KnowledgeSearchHit.trust` 恒为 `untrusted`；模块内没有一处
   执行、求值或解释文档文本。提示注入**扫描**是 P4-12 的交付物，本阶段只把
   边界显式化（模型消费侧由未来的工具层统一过扫描）。
2. **路由继承全部既有防线**：token 认证、Cookie POST 的 CSRF 同步令牌、
   POST-only（GET→405）、8 MiB wire cap；两条路由各有匿名 401 与 405 测试。
3. **目录导入不跟符号链接**：`lstat` + `S_IFREG` + 深度 1 + 扩展白名单 +
   单文件/总数上限；不支持的类型跳过并计入 warnings，不伪装成功。
4. **PDF**：临时文件 0600、解析后立即删除；页数 ≤400、累计字符到上限即停；
   无文本层的 PDF 拒绝（`unsupportedFile`），不会产出空文档。
5. **不记录敏感材料**：知识库只存用户主动导入的内容与元数据；不写私钥、
   不写长期 token（与任务书 §5 一致）。
6. **未装配 ≠ 空库**：facade 缺省 `unavailable`（`ok:false`），页面渲染
   `detail`，绝不显示「暂无文档」来掩盖未装配。

## 6. 测试与计数恒等式

- 新测试 44：`KnowledgeStoreTests` 20 + `KnowledgeControlTests` 8 +
  `KnowledgeRoutesTests` 9 + `KnowledgePanelTests` 7。
- 恒等式：**1099（基线）+ 44（新增）− 0（删除）= 1143**；
  全量 `Executed 1143 tests, with 0 failures (0 unexpected)`。
- 既有测试仅三处机械 pin 更新（见 §2 表）：路由计数 53→55 ×2、
  错误枚举普查 86→87、step-3 拉取字面量。均为登记义务，无断言放宽、无文件覆盖。
- 构建：`swift build` 与 `swift build --build-tests` 均 `Build complete!`，
  0 新警告；内联脚本 `node --check` 通过；本地化门 5/5。

## 7. 明确延后（PARTIAL / 归属他阶段）

| 项 | 状态 | 原因 |
| --- | --- | --- |
| Agent/工作流工具步骤集成 | **PARTIAL → P4-10** | `ToolDescriptor` 是 engine-scoped（`engineScope/engineAction` 必须过 `EngineCapabilityCatalog` 校验），目录里没有 knowledge 动作；为接入而伪造一个 engine 或往 P1 管线塞旁路分支，都违反「不伪造生产功能」。正式做法是 P4-10 开发者平台提供一等公民的 tool 类型（含审批/收据语义）后再接。 |
| 提示注入扫描 | **PARTIAL → P4-12** | P4-12 二十项安全审计的交付物；本阶段仅以 `trust:"untrusted"` 显式标注。 |
| 语义/向量检索 | 不在 P4-04 范围 | 无真实本地模型可用；关键词检索是当前真实能力，不造假。 |
| 真实跨机 mesh 的知识同步 | **BLOCKED（R-40）** | Mesh 真实网络执行继续 BLOCKED，本阶段 Local-Only。 |

## 8. 本阶段裁决

- 功能可用性：知识库的集合/导入（文本/文件/目录/PDF）/检索/删除在本机
  **真实可用**，Console 可操作，数据落 `~/Library/Application Support/.../knowledge/knowledge.json`。
- 安全边界：全部保持；无新增网络面（仅 loopback 控制台两条 POST）。
- 测试：PASS（1143/0）。
- CI：**NOT VERIFIED**（R-12 资源阻塞），不得声称 CI 通过。
- 未提交：按任务书 §21，工作树交付。
