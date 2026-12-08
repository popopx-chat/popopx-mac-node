# P4-10 Developer Platform — 交付记录

日期：2026-12-08
状态：**DONE（本地三绿，元数据面）**；插件执行 **BLOCKED（R-36，未解封）**
CI **NOT VERIFIED**（R-12）；未提交（任务书 §21）。

开发者平台交付的是「契约与元数据」，不是「执行入口」：一份可核对的
工具描述符规范、一个只读目录 + 注册干跑（dry-run）的 HTTP 面，以及
与既有控制台/手机协议的关系说明。注册仍然只发生在进程内（启动引导与
测试）；没有任何线上动词能注册、启用或执行插件。

## 1. 交付切片

| 切片 | 内容 |
| --- | --- |
| P4-10a 目录投影 `ToolCatalogEntry` | 描述符的契约视图：id/name/version/summary/risk/engineScope/engineAction/availability/owner/builtIn/timeoutSeconds/maxPayloadBytes/requiresOwnerApproval/revoked。不含审计流水与参数值。 |
| P4-10b 干跑 `ToolRegistry.registrationIssues(for:)` | 把 `register` 用的同一检查集公开为纯函数；`DeveloperToolCatalog.verifyReport(descriptor:)` 返回 `ok` 与逐条 `issues`，绝不写账本、不产审计事件、不创建文件（有测试对照：同一注册表随后真实 register 成功）。 |
| P4-10c 列表 `DeveloperToolCatalog.listReport` | 按 id 排序、`limit` 夹取 1…`ToolRegistry.toolLimit`(256)、`total` 是完整目录数而不是本页数；携带注册表自身的 warning 与只读状态。 |
| P4-10d 一条路由 `POST /api/dev/tools` | 动词白名单 `list` / `verify`；`verify` 必须携带 descriptor；其余动词在 facade 之前 400。没有任何 register/enable/invoke 动词。 |
| P4-10e 装配 | App 保存启动时构建的 `ToolRegistry`，facade `toolCatalogControl` 只做三件事：list 投影、verify 干跑、未知动词拒绝。 |
| P4-10f 测试 | `DeveloperToolCatalogTests` 6 项 + `DeveloperToolRoutesTests` 6 项（见 §6）。 |

## 2. 认证与方法纪律（所有开发者面共用）

- 环回监听；每个 `/api/*` 请求须带 `X-PPX-Token: <bearer>`，或携带
  页面下发的 `ppx_console_session` HttpOnly cookie 并在变更请求上回显
  `X-PPX-CSRF`。bearer 不依赖 ambient cookie，天然豁免 CSRF。
- 非只读路由 POST-only（`ConsoleRoute.allows`）；GET 一律 405。
- 未认证 401、CSRF 缺失 403、方法不符 405、参数/动词不合法 400。
- **业务拒绝是 HTTP 200 + `ok:false` + `detail`。** 200 只表示「节点给出
  了答案」，不表示执行成功——执行结果看回执（`/api/engine/history`）。

## 3. 工具描述符规范（`ToolDescriptor`）

| 字段 | 规则（注册检查原文） |
| --- | --- |
| `id` | 1–120 字符，`[A-Za-z0-9._-]` |
| `name` | 1–120 字符 |
| `version` | 语义化 `x.y.z`；同 id 重注册必须严格更高 |
| `owner` | 必填 |
| `timeoutSeconds` | 1–86400 |
| `maxPayloadBytes` | 1 B – 8 MiB |
| `availability` | 新注册不得为 `revoked` |
| `engineScope` + `engineAction` | 必须是 `EngineCapabilityCatalog` 能路由的（动作按 `dispatch` 同一归一化：trim、小写、空格→下划线） |
| `risk` | 路由表标记 destructive 的动作必须 `destructive`；要求 owner 审批的动作至少 `sensitive` |
| `requiredOperations` | 引擎型工具必须包含 `engine.invoke` |
| `inputSchema` / `outputSchema` | 封闭子集（见 §4），超出子集在注册时拒绝而不是静默忽略 |

动作别名与 canonical 名等价（例如 `run` 落在 `briefing` 组）。风险与
审批的对应关系：`readOnly`/`lowRisk` 不弹审批；`sensitive`/`destructive`
需要 owner 决定（`ToolRiskLevel.requiresOwnerApproval`）。

## 4. Schema 子集

- 根：`type == "object"`，`required`、`properties`、`additionalProperties`。
- 属性类型：`string` / `integer` / `number` / `boolean` / `object` / `array`。
- 字符串：`enum`、`minLength`、`maxLength`（长度只对字符串合法）。
- 数值：`minimum` / `maximum`。
- 数组：必须有 `items`，元素类型限 `string/integer/number/boolean`；
  字符串元素可带 `enum`。
- `required` 中的每个名字必须有声明。未知约束类型在注册时失败。

`prepare(id:arguments:)` 在每次执行前用同一子集校验实参并计算载荷字节数，
超过 `maxPayloadBytes` 直接拒绝。

## 5. 执行链与保证（工具注册 ≠ 允许执行）

桌面路径：控制台/手机 → `AgentExecutionPipeline` → Capability 评估 →
Approval Gate（sensitive/destructive）→ `ToolRegistry.prepare` →
Idempotency/Lease → `EngineScheduler` → 引擎 → 执行回执（
`/api/engine/history`）。注册表只回答「工具是否存在、参数是否合法」，
从不回答「这个调用者是否被允许」。

无幂等键时的保证（`ToolDescriptor.unkeyedGuarantee`）：

| 外部副作用 | 无键保证 |
| --- | --- |
| `none` | `atLeastOnce`（可安全重试） |
| 其余（email/calendar/publish/webhook/fileWrite/payment/externalSystem） | `atMostOnce`（绝不二次启动；重试被拒绝） |
| 任意副作用 + 幂等键 | `effectivelyOnce`（本节点内按键去重，**不是** exactly-once） |

## 6. 新端点契约

`POST /api/dev/tools`（console-only、POST-only、bearer 或 cookie+CSRF）。

列表：

```http
POST /api/dev/tools HTTP/1.1
X-PPX-Token: <bearer>
Content-Type: application/json

{"verb":"list","limit":100}
```

```json
{"ok":true,"verb":"list","detail":"已注册工具 N 个 / N tool(s) registered",
 "tools":[{"id":"engine.shadow_cos.briefing","risk":"sensitive","engineScope":"shadow_cos",
           "engineAction":"briefing","requiresOwnerApproval":true,"revoked":false, "...": "..."}],
 "total":N,"warning":null,"readOnly":false}
```

注册干跑（不写入）：

```json
{"verb":"verify","descriptor":{"id":"engine.shadow_cos.briefing","name":"Daily briefing",
 "version":"1.0.0","summary":"candidate","inputSchema":{"type":"object","required":[],
 "properties":{},"additionalProperties":true},"requiredOperations":["engine.invoke"],
 "engineScope":"shadow_cos","engineAction":"briefing","risk":"sensitive",
 "timeoutSeconds":120,"maxPayloadBytes":262144,"externalSideEffect":"none",
 "availability":"available","owner":"developer","builtIn":false}}
```

成功干跑回答 `ok:true` 且 `detail` 明说「未注册」；失败回答
`ok:false` + `issues[]`，每条对应 §3/§4 的一条检查。线上动词只有
`list` 与 `verify`——`register`、`enable`、`invoke` 在路由前即 400，
有测试逐个钉住。

## 7. 边界与阻断

- **注册只在进程内。** 内置目录在启动时按 `EngineCapabilityCatalog`
  每个动作注册一个 bridge 工具；没有远程注册动词，因为注册表是持久化、
  有审计的目录，远程写入需要独立设计（签名、归属、审计），不属于本阶段。
- **插件执行 BLOCKED（R-36）。** 本阶段不解封；`/api/dev/tools` 只返回
  元数据。工具执行仍须走完整流水线。
- **知识工具步骤未接入。** P4-04 的知识检索是只读引用（命中带
  `trust:"untrusted"`）；把它绑定成工作流/Agent 步骤需要一个真实的
  引擎能力或新的步骤种类，伪造一个引擎会违反「不允许 Mock 伪装生产」。
  该集成在本阶段明确**不做**，见终局报告的 PARTIAL 记录。
- **手机侧**复用 `NODE_CMD::control::…`（见 `P4_IPHONE_CONTROL.md`），
  使用同一授权面；iOS 客户端不在本仓库，真机互通 NOT VERIFIED。

## 8. 测试与门

- `swift build` / `swift build --build-tests` / `swift test` 三绿。
- `DeveloperToolCatalogTests` 6/0：好描述符通过且明说未注册、未路由动作
  被点名、destructive 降级被拒、子集外 schema 与坏版本被拒、干跑零写入
  （账本/审计/文件）且随后真实 register 成功作对照、列表排序/夹取/total。
- `DeveloperToolRoutesTests` 6/0：匿名 401、GET 405、register/enable/
  invoke/publish 在 facade 前 400、verify 缺 descriptor 400、verify 逐字段
  转发并回传 issues、list 的 limit 夹到 256。
- 路由计数钉 59→60（`GodsEyeViewTests` / `MacNodeContractTests`）。

## 9. 如何验证

```bash
swift test --filter DeveloperToolCatalogTests
swift test --filter DeveloperToolRoutesTests
```

## 10. 已知边界 / 待办

- 控制台没有为开发者目录加面板：本阶段的交付是 API 契约；没有经过
  浏览器点击验证（不适用 UI 五态要求，因为没有 UI）。
- 描述符视图不展示 `inputSchema` 本身的内容字体；验证目的由
  `verify` 动词承担。
- 干跑不检查「与现有目录的版本冲突」——那是 `register` 的持久化阶段
  行为；`verify` 只回答描述符自身是否合法且可路由。
