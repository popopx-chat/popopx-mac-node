# P4-08 Backup & Recovery — 交付记录

日期：2026-12-08
状态：**DONE（本地三绿，库层）**；浏览器内交互 **PARTIAL**（§7）
CI **NOT VERIFIED**（R-12）；未提交（任务书 §21）。

本阶段给节点加了两件事：跨重启恢复（F04/F05）与用户可操作的本机快照
（create / verify / restore / erase）。快照是 `backups/` 目录里的单文件
JSON，恢复目标由固定目录表钉死——快照文件永远不能指定一个任意路径。

## 1. 交付切片

| 切片 | 内容 |
| --- | --- |
| P4-08a 快照模型 `NodeBackupModels` | `popopx-node-backup` 文档名、schema 1；固定目录 13 项（10 个账本 + 3 个配置文件）；上限：20 份快照、单项 ≤ 32 MiB、总体 ≤ 128 MiB、名字 ≤ 128；`BackupError` 入 `NodeStructuredError` 分类。 |
| P4-08b 排除清单 | 显式 7 类永不入快照：`vault/*.key`、`pairing/node.key`、`pairing/devices.json`（撤销名单——恢复不得复活已撤销设备）、console-token、助手 SQLite/RAG、引擎权重/工作区/日志、mesh 密钥。 |
| P4-08c 服务 `NodeBackupService`（actor） | `create`：按目录逐项读取，缺失静默跳过、非常规/超限带 warning 跳过、总量封顶；base64 + sha256 + schema version 入条目；`sortedKeys` + ISO8601 编码；`HardenedFileWrite` 落盘；20 份环形裁剪。`control`：`list`（坏文件产生 warning 而不是失败）、`verify`（必须具名；全部 warning 收集；ok = 无 warning）、`restore`（必须 `confirm == true`；**先全量校验后写第一个字节**；逐项 `HardenedFileWrite`；失败 detail 点名已落盘项；`requiresRestart = true`）、`erase`（必须 confirm；单文件删除后重新 list）、未知动词拒绝。 |
| P4-08d 名字安全 | `.json` 后缀、非点开头、字符集 `[A-Za-z0-9._-]`、≤128、与 `backups/` 目录做包含性校验；加载时校验文档名与 schema（未来 schema 拒绝）。`../escape.json` 等形态由服务层拒绝并有测试。 |
| P4-08e F04 中断中的幂等执行 | `DeduplicationStore(recoverInterruptedInFlight: true)`：启动时把每条持久化的 `inFlight` 结算为 failed 回执，detail 明说「结果未知，副作用可能已经发生」；随后 unsafe 重放由 `begin` 以 `duplicateFailedRefused` 拒绝，safe 操作则以 `fresh(attempt+1)` 重试。默认关闭，库宿主保持原始文档。 |
| P4-08f F05 跨重启失联任务 | `AgentTaskStore(reconcileOnBoot: true)`：非终态任务一次性转为 `failed`（双语原因 + `reconciled on boot` 进度事件），单次落盘失败则整体回滚；`reconciledOnBootCount()` 供 App 上报 hub。默认关闭。 |
| P4-08g 两条路由 | `POST /api/backup/control`（list/verify/restore/erase；restore/erase 必须 `confirm: true`）与 `POST /api/backup/create`（无请求体）。 |
| P4-08h 控制台面板（step-5，原「配置备份与诊断」面板内） | 快照表（名字/项目/大小/创建时间/操作）；每行 verify / restore / erase，restore 与 erase 为 5 秒两步确认；`requiresRestart` 会拼进成功提示并以常驻说明重复；加载骨架、空表、warning、错误四态；排除清单常驻说明。 |
| P4-08i i18n | 22 个 `bk*` 新键 + 32 个 `nt*`、19 个 `mt*` 同批进三语目录（同一面板区）。 |
| P4-08j 测试 | 13 项 `NodeBackupServiceTests` + 6 项 `RecoveryOnBootTests`（见 §5）。 |

## 2. 恢复语义（诚实版本）

- **分阶段生效。** 恢复只写账本/配置文件；已经加载进内存的服务不会热
  重载，`requiresRestart` 是回答的一部分，页面重复展示。
- **全有或全无的校验门。** `restore` 先对每一项重算 sha256 与 schema；
  任何一项不符即整体拒绝，不写任何文件。写入阶段的中途失败会点名已
  落盘项（这是分阶段恢复的现实，不假装事务）。
- **撤销不可逆。** `devices.json` 不在目录表内，恢复永远无法恢复一台
  已撤销设备的信任。
- **密钥不旅行。** 快照不含任何私钥或长期令牌；这与「导出配置」的
  白名单原则一致。
- **快照文件本身是数据。** 名字来自页面的点击，不是来自文件的自由文本；
  目录表之外的 identifier 一律拒绝（有测试）。

## 3. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Backup/NodeBackupModels.swift`（新） | 限额、目录表、排除表、文档/摘要/控制面类型、`BackupError`。 |
| `Sources/PopopxMacNode/Backup/NodeBackupService.swift`（新） | create/verify/restore/erase/list 与名字安全。 |
| `Sources/PopopxMacNode/Agent/Idempotency.swift` | F04：init 增 `recoverInterruptedInFlight` 与结算逻辑、`recoveredInFlightCount()`。 |
| `Sources/PopopxMacNode/Agent/AgentTask.swift` | F05：init 增 `reconcileOnBoot` 与一次性结算、`reconciledOnBootCount()`。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 启动时两处 opt-in 打开并上报数量；构建 `NodeBackupService`；`backupControl`/`backupCreate` facade 委托。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `AppPaths.backups`（并纳入 `ensureLayout`）；两条 `ConsoleRoute`；facade 要求 + 缺省 `unavailable`。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | 两条路由分派；`ROUTE` +2；bk 面板扩展 + `renderBackupSnapshots/fetchBackupSnapshots/backupSend/...` 共 6 个 `PPX.backup*` 入口；base 目录 +22 行。 |
| `Sources/PopopxMacNode/WebConsole/ConsoleTranslations.swift` | pt-BR/ko/ar 各 +22 行。 |
| `Tests/PopopxMacNodeTests/NodeBackupServiceTests.swift`（新，13） | create 只含存在项、符号链接 warning、20 份环形、全新快照 verify、确定性首字符篡改被摘要拒绝、多成员同时损坏时每条各自被点名（不在第一处停下）、伪造未知 identifier 拒绝、restore confirm 门 + 逐字节还原 + requiresRestart、校验失败不写任何文件、名字包含性拒绝（`../escape.json` 等）、erase confirm + 单文件删除、未来 schema 拒绝 + list warning、损坏文件在 list 中只产生 warning 不拖垮列表、未知动词/快照拒绝。 |
| `Tests/PopopxMacNodeTests/RecoveryOnBootTests.swift`（新，6） | F05：孤儿任务结算（状态/原因/进度事件/跨重启持久化）、终态任务不动、flag-off 保留原账；F04：中断执行结算为结果未知且 unsafe 重放拒绝、safe 重试为 attempt 2、flag-off 保留 in-flight 断言。 |

## 4. 边界

- **无云备份、无外发。** 快照只在 `backups/` 目录里；没有上传路径。
- **不覆盖现有测试文件。** 新增两个测试文件；既有测试只改路由计数钉
  与注释（55→59）。
- **App 装配打开两个恢复开关**；库层默认关闭，普通宿主不受影响。

## 5. 测试与门

- 三绿：`swift build` / `swift build --build-tests` / `swift test`。
- `NodeBackupServiceTests` 13/0；`RecoveryOnBootTests` 6/0。
- `PhaseHConsoleRoutesTests` 11/0（P4-07/08/09 共用）：其中备份侧覆盖
  匿名 401、GET 405、未知动词与缺名/超长名在 facade 之前拒绝、
  restore 无 confirm 拒绝、`" Restore "` + 名字 trim 后逐字段转发。
- 路由计数钉 59；`node --check` 与目录键集一致同批通过。

## 6. 如何验证

```bash
swift test --filter NodeBackupServiceTests
swift test --filter RecoveryOnBootTests
```

## 7. 已知边界 / 待办

- **PARTIAL — 浏览器内交互未执行。** 面板的点击流（创建→校验→恢复→
  requiresRestart 提示→删除）在本次会话没有经真实浏览器操作；结构门与
  服务层测试已绿。验证方法：启动节点 → step-5 → 依次点击，观察 toast
  复述服务端 detail 与刷新后的快照表。
- **恢复不热加载。** 需要重启节点；页面已有常驻提示，但没有自动重启
  按钮（也不应该有——重启是宿主的动作）。
- **快照加密未做。** 目录表内是账本与配置，本身不含密钥；如果未来把
  敏感配置纳入目录，需要先决定静态加密策略。
