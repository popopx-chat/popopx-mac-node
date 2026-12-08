# P4-07 Local Notifications — 交付记录

日期：2026-12-08
状态：**DONE（本地三绿，库层）**；宿主投递 **PARTIAL**（§7）
CI **NOT VERIFIED**（R-12）；未提交（任务书 §21）。

本阶段给节点加了一个完全本地的通知层：控制台事件按严重级别进入一条
硬化的单文档收件箱账本，并通过 `UserNotifications` 尝试发出 macOS 通知。
没有远程推送、没有 APNs、没有网络调用；每条记录只含类别、级别、标题与
消息——事件负载从不是 `publish` 的参数，因此无法进入账本。

## 1. 交付切片

| 切片 | 内容 |
| --- | --- |
| P4-07a 词汇表 `NodeNotificationModels` | `NotificationDelivery`（delivered / muted / permissionDenied / unavailable / failed）、`NotificationDeliverer` 协议 + 诚实的 `SilentNotificationDeliverer`（回答 `.unavailable`）、无 `payload` 字段的 `NodeNotificationRecord`、`NodeNotificationSettings`（enabled / muted / retentionDays）、控制面 request/report 与 `NotificationError`（入 `NodeStructuredError` 分类）。 |
| P4-07b 中心 `NodeNotificationCenter`（actor） | `notifications.json` schema 1，`AgentJSONLedger` 硬化持久化。`publish` 顺序：总开关 → 只读检查 → 清洗（空白/控制字符折叠、240 字符上限）→ 追加 → 保留期裁剪 + 200 条环形上限 → 一次落盘 → （未静音时）投递 → 以第二次落盘更新 delivery。静音类别照样入账、`delivery = .muted`；投递被拒或失败同样是落盘状态，重启后仍可见。 |
| P4-07c 控制面动词 | `list`（limit 夹取 1…200，最新在前）、`setenabled`、`mute`/`unmute`（12 个 `ConsoleEvent.Channel` 全部可静音）、`retention`（1–30，越界拒绝并立即按新保留期裁剪）、`clear`、`test`（发一条 system/info 测试记录并在报告里携带 `delivery`）、未知动词拒绝。 |
| P4-07d 宿主投递器 `SystemNotificationDeliverer`（App target） | `Bundle.main.bundleIdentifier == nil` 时回答 `.unavailable`（P3 实测裸可执行文件调用 `UNUserNotificationCenter.current()` 会抛 Objective-C 异常）。首次调用请求 `[.alert, .sound]` 授权；被拒后每次都重新读取 `notificationSettings()`，用户在系统设置里放开即恢复。`userInfo` 只含 category/level 两键。 |
| P4-07e 事件桥 | `configureAgentPipeline` 订阅 `ConsoleEventHub.shared`（`replayBacklog: false`），仅把 notice/success/warning/error 四级事件转成收件箱记录；debug/info 不进收件箱。标题为 `POPOPX · <channel>`。 |
| P4-07f 一条路由 | `POST /api/notifications/control`（`ConsoleRoute.all` 55→59 之一）。动词白名单、`setenabled` 必带 `enabled`、mute/unmute 必带类别、retention 范围双重校验、limit 夹取；错误原句回 400。 |
| P4-07g 控制台面板（step-5） | 总开关、12 类别逐个静音开关（关=静音）、保留天数输入 + 应用、清空（两步确认）、测试通知（toast 里显示真实 `delivery`）、收件箱表（时间/类别/级别/消息/投递）。五态齐全：加载骨架、空收件箱、只读警示、未装配/错误、权限被拒作为投递列的一种可见状态。 |
| P4-07h i18n | 32 个 `nt*` 键进 base 目录 + pt-BR / ko / ar 三份 TSV，键集逐键一致；ConsoleLocalizationTests 5/5 绿。 |
| P4-07i 测试 | 17 项 `NotificationCenterTests`（见 §5）。 |

## 2. 语义承诺（与实现一致的那部分）

- **已投递 = deliverer 返回 `.delivered`。** HTTP 200 只表示「记录已入账」，
  报告里的 `delivery` 才是投递事实；面板按记录逐个显示。
- **静音 ≠ 丢弃。** 静音类别仍写入收件箱（`.muted`），只是不调用投递器。
- **权限被拒 ≠ 静默。** `.permissionDenied` 是一条持久状态；测试按钮的报告
  也会携带它，页面译为「权限被拒」。
- **保留期与环形上限同时生效。** 发布新记录后立即裁剪到 `retentionDays`
  与 200 条以内，账本不会无限增长。
- **不记录敏感内容。** 记录的字段集固定为 7 项（id/category/level/title/
  message/createdAt/delivery）；`testRecordShapeCarriesNoPayloadField`
  解析落盘 JSON 的 `payload.records[0]` 键集钉住这一点（账本外壳的
  `payload` 键是格式本身，不是记录字段）。

## 3. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/Notifications/NodeNotificationModels.swift`（新） | 上述词汇表与上限常量（200 条 / 1–30 天 / 80·240 字符）。 |
| `Sources/PopopxMacNode/Notifications/NodeNotificationCenter.swift`（新） | actor 中心、清洗、裁剪、投递两段落盘、控制面与报告。 |
| `Sources/PopopxMacNodeApp/SystemNotificationDeliverer.swift`（新） | `UserNotifications` 桥；bundle 守卫、授权记忆 + 状态复查、`userInfo` 两键。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 装配中心与观察 Task；`notificationsControl` facade 委托。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `AppPaths.notificationsFile`；`ConsoleRoute.notificationsControl`；facade 要求 + 缺省 `unavailable`。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | 路由分派；`ROUTE.notificationsControl`；step-5 面板 HTML + `renderNotifications/fetchNotifications/notificationsSend/...` 共 7 个 `PPX.notifications*` 入口；base 目录 +32 行；`CHANNELS` 补全 12 频道（见 §7 附注）。 |
| `Sources/PopopxMacNode/WebConsole/ConsoleTranslations.swift` | pt-BR/ko/ar 各 +32 行。 |
| `Tests/PopopxMacNodeTests/NotificationCenterTests.swift`（新，17） | 持久化跨重启、总开关关闭零投递、静音入账不投递、取消静音恢复、发布时保留期裁剪、保留期动词边界、200 条环形、清空、清洗（换行/制表/控制符、240 上限、空标题回退类别、200 字符标题裁剪）、记录无载荷字段（落盘 + 内存双证）、permissionDenied 跨重启、failed 入库、test 动词报告 delivery、未知动词/类别拒绝、list 夹取与最新在前、损坏隔离、未来 schema 只读且文件逐字节不变。 |

## 4. 边界

- **无远程推送。** 没有 APNs、没有 FCM、没有任何外发网络调用；本机
  `UserNotifications` 之外不存在第二条投递路径。
- **库默认 `.unavailable`。** 未装配投递器的宿主得到诚实回答，而不是
  「已送达」。App 是唯一注入真实投递器的地方。
- **测试不让真实弹窗。** 17 项测试用 `RecordingDeliverer` 替身；测试宿主
  无 bundle，真实投递器在测试里经 bundle 守卫直接回答 `.unavailable`。

## 5. 测试与门

- `swift build` / `swift build --build-tests` / `swift test` 三绿。
- `NotificationCenterTests` 17/0。
- `PhaseHConsoleRoutesTests` 11/0 在真实监听器上覆盖本阶段四条新路由
  （P4-07/08/09 共用）：匿名 401、GET 405、未知动词/缺字段/越界天数在
  facade 之前拒绝、动词归一与 limit 夹取、restore/erase 的 confirm 门、
  backup create 无请求体。
- `node --check`（`testConsoleScriptParsesAsJavaScript`）通过；控制台
  目录键集三语一致（`ConsoleLocalizationTests` 5/0）。
- 路由计数钉 59（`GodsEyeViewTests` / `MacNodeContractTests`）。

## 6. 如何验证

```bash
swift test --filter NotificationCenterTests
swift test --filter ConsoleLocalizationTests
```

## 7. 已知边界 / 待办

- **PARTIAL — 真机 GUI 投递未验证。** 本会话在打包 App 内实际点击
  「发送测试通知」并观察系统横幅/权限对话框的动作没有执行；结构门
  （JS 解析、路由白名单、i18n、库测试）已绿。验证方法：`swift run` 打包
  版本或 `open` 装好的 App → 控制台 step-5 → 发送测试通知 → 观察
  `delivery` 列与系统设置里的授权状态。
- **附注（顺手修复的既存缺口）：** 页面 `CHANNELS` 此前只挂了 9 个 SSE
  监听，`privacy/update/discover` 三个频道的事件从未到达日志面板；本阶段
  补全为 12 个。该修复不在 P4-07 验收条件内，单独记录以免混淆。
- 通知内容策略（哪些级别值得弹窗）在 §2 之外没有自适应逻辑；后续可
  在设置层加每类别级别阈值，但需要新键与新测试。
