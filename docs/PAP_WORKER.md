# PAP v1 Worker — 交付记录

日期：2026-12-10
基线：`e0c3926`（main，PR #1 合并后），全量 1279/0。
分支：`feat/pap-worker`。
状态：本地实现 + 测试完成；云端验证由指向 `main` 的 PR 触发（`ci.yml` 只在 `main` 与 PR 上运行，分支推送本身不触发）。

本阶段把本机接入 PAP v1 跨产品调度契约的执行端：`popopx-service-suite`
作为注册中心，`popopx-bot-studio` 作为派发方，本节点接收任务、本地执行、
按契约回传**无明文**的结构化结果与耗时指标，并可向注册中心登记算力。

## 1. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/PAP/PAPProtocol.swift` | 新增：信封、回调、注册、快照模型与常量；`pap_version = "1.0"`；签名体（field=value，非 JSON）；payload 摘要；`PAPValidationError` 错误码表。 |
| `Sources/PopopxMacNode/PAP/PAPCapabilityExecutors.swift` | 新增：三个能力执行器（本地 LLM、抽取式摘要、媒体元数据），输出只有摘要/计数/元数据。 |
| `Sources/PopopxMacNode/PAP/PAPWorker.swift` | 新增 actor：校验阶梯（版本→字段→目标→时窗→容量→摘要→允许名单→Ed25519→能力→去重→回调 URL）、执行、签名回调、注册；`PAPHTTPTransport` seam。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | 5 条路由常量并入 `ConsoleRoute.all`（60→65）；`NodeConsoleFacade` 三个 PAP 方法（含 `.unavailable` 默认）；`AppPaths.pap*` 三处路径。 |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | 5 个分发分支；注册 URL 在路由层先验形状；`WEBConsoleError` 三个 PAP 映射（503/403/400）。 |
| `Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift` | `WEBConsoleError` 新 case 的分类映射。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | 组合根：加载/生成 PAP Ed25519 种子（`pap/keys`）、发送方指纹允许名单（`config/pap_senders.json`），装配执行器；facade 薄委托。 |
| `Tests/PopopxMacNodeTests/PAPWorkerTests.swift` | 新增 16 项核心测试。 |
| `Tests/PopopxMacNodeTests/PAPConsoleRoutesTests.swift` | 新增 6 项真实监听器上的路由测试（端口 19_290）。 |
| `Tests/PopopxMacNodeTests/MacNodeContractTests.swift` | 路由钉 60→65（注释同步）。 |
| `Tests/PopopxMacNodeTests/GodsEyeViewTests.swift` | `ConsoleRoute.all.count` 钉 60→65 + 5 条新路由断言。 |

## 2. 路由面（bearer + 回环，匿名一律 401）

| 路由 | verb | 说明 |
| --- | --- | --- |
| `GET /api/pap/v1/capabilities` | GET | 返回 `PAPCapabilityReport`（与注册信封同一组数字）。POST → 405。 |
| `GET /api/pap/v1/status` | GET | 返回 `PAPWorkerSnapshot`（计数器、最近 8 条记录、上次注册）。 |
| `POST /api/pap/v1/tasks` | POST | 本地直达通道：信封完整解码后交给 worker 走完整校验阶梯。 |
| `POST /api/pap/v1/registry/tasks` | POST | 注册中继通道：额外要求发送方公钥指纹在允许名单内。 |
| `POST /api/pap/v1/registration` | POST | body `{"registry_url": "https://…"}`；URL 形状在路由层先验，再交给 worker 签名 POST。 |

失败映射：`unavailable` → 503；`securityViolation` → 403；其余校验拒绝 → 400，
响应 `error` 字段携带结构化错误码（如 `unknown_capability: …`）。

## 3. 信封与签名（wire 契约）

`POST /api/pap/v1/tasks` 的 body（snake_case）：

```json
{
  "pap_version": "1.0",
  "message_id": "pap-msg-…",
  "task_id": "pap-task-…",
  "sender": "popopx-bot-studio",
  "sender_key": "<base64url Ed25519 public key>",
  "target_node": "",
  "capability": "text.summarize",
  "issued_at": "2026-12-10T00:00:00Z",
  "callback_url": "https://…",
  "payload": {"prompt": "", "text": "…", "model": "", "media_base64": ""},
  "payload_sha256": "<sha256 over canonical payload JSON>",
  "signature": "<base64url Ed25519>"
}
```

- 签名体为 field=value 行（与 `RemoteTaskProtocol` 同风格），前缀 `pap-task.v1`，
  覆盖 message/task/sender/senderKey/target/capability/issuedAt/callback/payloadSHA256。
- `payload_sha256` 是 `PAPProtocol.payloadDigest(payload)`：`NodeJSON.encoder()`
  （sortedKeys）渲染后的 SHA-256；payload 的 wire key 为 `media_base64`。
- `issued_at` 固定 ISO-8601 UTC 整秒；与时窗 ±120 s（可配置）。

## 4. 校验阶梯与信任模型

顺序（任一失败即拒、不执行）：版本 → 字段（message/task/sender 非空且 ≤80）→
目标（空或等于本机 node_id）→ 时窗 → payload 容量（≤8 MiB）→ 摘要 →
（registered 通道）发送方指纹允许名单 → Ed25519 验签 → 能力已知 → message 去重 →
回调 URL 策略。

- `local` 通道：控制台 bearer token 已把住传输层，本层仍要求完整自签名。
- `registered` 通道：在验签**之前**要求 `sender_key` 的指纹
  （`ed25519:<32 hex>`）出现在 `config/pap_senders.json`
  （`{"sender_keys": ["<base64url public key>", …]}`）。名单为空 ⇒ 拒绝所有中继发送方，
  本地通道不受影响。
- 回调/注册 URL：仅 `https`；`http` 只允许回环主机（127.0.0.1 / localhost / ::1）。
  不存在硬编码的外部主机。

## 5. 能力与执行器

| capability | 执行器 | 输出 fields |
| --- | --- | --- |
| `llm.inference` | `PAPLLMExecutor`，走既有 `ComputeModelGenerating` 回环传输（120 s 超时） | `model` |
| `text.summarize` | `PAPSummarizerExecutor`，确定性抽取式（前 5 句，无网络、无模型） | `input_characters`、`summary_sentences` |
| `media.process` | `PAPMediaExecutor`，ImageIO 读元数据（≤8 MiB） | `format`、`width`、`height`、`media_bytes` |

## 6. 隐私契约（严禁明文外传）

`PAPExecutionOutput` / `PAPTaskResult` 没有任何可放正文的成员：回调与同步回执只携带
`output_sha256`、`output_bytes`、`output_characters` 与上述元数据。prompt、生成结果、
媒体字节在执行器内被哈希后丢弃——明文泄漏是类型错误，而不是一条可能被忘记的策略。
测试对回调/回执的 wire body 断言 prompt 与回复原文不出现。

## 7. 测试

- `PAPWorkerTests`（16 项）：验签成功/篡改摘要/外键签名/版本/时窗/目标/去重/
  未知能力（0 次执行）、registered 允许名单正反例、回调签名与无明文、
  执行失败仍发 failed 回调、媒体元数据（2×3 PNG）、注册信封签名、拒绝外部 http 注册。
- `PAPConsoleRoutesTests`（6 项）：匿名 401、GET/POST 纪律、坏信封不触 facade、
  未知能力 400 且错误码上 wire、双通道到达 facade、注册 URL 在 facade 之前被拒。
- 全量套件：1279 + 22 = **1301** 项（本地执行数，CI 门禁下限 1301）。

## 8. 边界与已知限制

- 控制台仍只绑定回环（既有安全姿态）。"局域网直连"以**注册中继通道**表达：
  派发方经 service-suite 中继投递到本机控制台；本构建不开放监听地址。
- 回调投递为单次 POST（5 s 超时），无重试队列；失败在 `PAPCallbackReport` 中如实上报。
- `registered` 通道的允许名单当前为静态文件，运行时修改需重启节点。
- `ci.yml` 仅在 `main`/PR 上触发；分支推送本身不产生 CI run；PR 打开后由 PR run 作为云端验证。
