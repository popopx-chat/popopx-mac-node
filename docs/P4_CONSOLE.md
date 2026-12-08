# P4-05 Console 2.0 — 交付记录

日期：2026-12-08
基线：P4-03 后 1074/0；本阶段新增 25 项测试，现全量 **1099/0**
（`swift build --build-tests` / `swift build`（App）/ `swift test` 三绿，0 新警告）。
状态：**DONE（本地三绿）**——本文件是 P4-05 阶段的历史交付记录。
P4-05 中 CSP 收紧一项当时记 **PARTIAL**，**已于 ROUND_P4_2 关闭**
（每响应 nonce、无 `unsafe-inline`，见 `P4_SECURITY_AUDIT.md` §20/§24）。
CI：阶段当时的 NOT VERIFIED 已由后续推送解除——P4 增量 Run 47984176647
success（1271 executed / 1 skipped / 0 failures），ROUND_P4_2 的 Run 见
`P4_FINAL_ENGINEERING_REPORT.md` §16。

本阶段把 Console 从「能看」推进到「敢信」：新面板只消费既有真实路由，
每个可见状态来自服务端字段；安装/取消与撤销的应答改为节点现场状态，
不再有固定 `ok:true`；会话 Cookie 的变更请求补齐同步令牌（CSRF）防线。

## 1. 交付切片

| 切片 | 内容 |
| --- | --- |
| P4-05a 执行回执面板（step-3） | 消费 `POST /api/engine/history {limit:20}`：加载骨架、空历史、引擎层未装配（`ok:false` + `warning`）、只读账本标注、读失败行内错误；来源标签 console/phone/agent/scheduler；进入第 3 步即刷新。 |
| P4-05b 工作流面板（step-3） | 消费 `POST /api/workflow/control {verb:"list"}`：定义表 + 手动 Run；运行表按记录状态着色（awaitingIdentity/running/waitingApproval/interrupted/succeeded/failed/cancelled），进度 = succeededCount/steps.length；Resume/Cancel 只在合法状态出现，toast 复述节点回报的状态；协调器未装配时显示其 `detail`。 |
| P4-05c 安装应答诚实化 | `NodeConsoleFacade.installStatus()` 新缝（缺省 idle）：start 后读现场状态，`ok = running || phase==ready`；cancel 在调用前后各采样一次，`ok = 调用前确实在跑`；页面 toast 复述 phase 文案（新增 `deployIdle`）。闲置 cancel 不再装成功。 |
| P4-05d CSRF 同步令牌 | 会话 Cookie 只对 GET/HEAD 有效；`POST/PUT/PATCH` 若凭 Cookie 认证，必须回传页面内嵌的 `X-PPX-CSRF` 令牌（常量时间比较）；bearer 头/`?t=` 显式凭据豁免。令牌按会话存储、served 页面注入；第二标签页复用同一会话，不轮换 Cookie。见 §4。 |
| P4-05e 撤销应答诚实化 | `revokeDevice`/`revokePairing` 返回 `Bool`（仅当本次把在册设备置为撤销且持久化成功为 true）：未知键、已撤销、持久化失败都答 `ok:false`；页面 toast 随应答走（新增 `revokeMissing`），不再固定「设备已撤销」。 |
| P4-05f 备份与诊断面板（step-5） | 导出按钮 `POST /api/config/export`（路由 POST-only，故经 fetch 取字节后本地保存，不带任何二次加工）；恢复按钮读取所选文件文本原样 `POST /api/config/import`，大小先验 8 MiB，结果全部来自节点报告（`ok`/`revision`/`preservedLocalSecrets`/`warnings`），拒绝即 `bkImportRefused`。 |

## 2. 新增/修改文件

| 文件 | 变更 |
| --- | --- |
| `Sources/PopopxMacNode/WebConsole/LocalWebConsoleServer.swift` | step-3 回执/工作流面板、step-5 备份面板；JS：`renderEngineHistory/fetchEngineHistory`、`renderWorkflows/fetchWorkflows/workflowVerb`、`installAckText`、`doExportConfig/doImportConfig/doPickConfig`；`api()` 增加 `opts.text` 文档直传；`CSRF` 引导变量与 `X-PPX-CSRF` 头；`WEBSession{expiresAt, csrf}`、`liveSession`、`requireCSRFIfCookieBound`、serve 时注入令牌（`csrfPageMarker`）；错误枚举 +`csrfRefused`（403）。 |
| `Sources/PopopxMacNode/Models/MacNodeModels.swift` | `NodeConsoleFacade`：+`installStatus()`（协议扩展缺省 idle）、`revokePairing(publicKey:) async -> Bool`；`NodeSignaling.revokeDevice(...) async -> Bool`。 |
| `Sources/PopopxMacNode/Core/MacNodePopopxBridge.swift` | `revokeDevice` 三个提前返回（未知/已撤销/持久化失败）与成功路径都返回真实结果。 |
| `Sources/PopopxMacNode/Errors/NodeErrorTaxonomy.swift` | `csrfRefused` → `.permission`。 |
| `Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift` | `installStatus()` 委托 `environment.installState()`；`revokePairing` 仅在真实撤销时发 hub notice 并返回 `Bool`。 |
| `Sources/PopopxMacNode/WebConsole/ConsoleTranslations.swift` | pt-BR/ko/ar 三份 TSV 追加 eh\*/wf\*/deployIdle/revokeMissing/bk\* 共 64 行（与 base 键集完全一致）。 |
| `Tests/PopopxMacNodeTests/ConsoleReceiptsPanelTests.swift`（新，6） | 回执/工作流面板的路由、状态与标签契约；toast 复述服务端状态。 |
| `Tests/PopopxMacNodeTests/InstallAckTests.swift`（新，4） | 三个真实路由用例（start 报 detecting、运行中 cancel ok、闲置 cancel ok:false）+ toast 契约。 |
| `Tests/PopopxMacNodeTests/ConsoleCSRFTests.swift`（新，6） | 令牌注入、无/错令牌 403、正确令牌 200、bearer 豁免、第二标签页不轮换会话。 |
| `Tests/PopopxMacNodeTests/ConsoleRevokeAckTests.swift`（新，3） | 撤销成功 ok:true；无可撤销 ok:false；toast 契约。 |
| `Tests/PopopxMacNodeTests/ConsoleBackupPanelTests.swift`（新，6） | 两个按钮接真实路由、文件文本原样上行、服务端报告决定文案、8 MiB 预检、下载字节、键目齐全。 |
| 15 个既有测试文件的 17 个 facade 桩 | `revokePairing` 机械改为返回 `Bool`（`false`；捕获盒桩返回 `true`），无断言改动。 |

## 3. 诚实性规则（面板共同点）

1. **一切状态来自服务端字段**，UI 不猜：`report.ok`/`warning`/`readOnly`/`run.state`/`phase`/`revision`。
2. 每个数据面板至少四态：加载（骨架）、空、未装配/只读（显式文案）、错误（行内 + 原句）。
3. 变更路由的应答必须可失败：固定 `ok:true` 视为缺陷（P4-05c/e 即修此）。
4. 按钮驱动真实请求；无死按钮（本轮新增 7 个 `onclick` 均有实现）。
5. 页面不模拟审批/执行结果；审批 UI 仅展示节点回报。

## 4. CSRF 设计裁决：同步令牌，而非裸双提交

- Cookie `ppx_console_session` 是环境凭据（跨站表单可搭乘），因此
  **Cookie 认证的 POST/PUT/PATCH 必须回传同步令牌**；令牌随会话存储
  （`sha256(cookie)` → `WEBSession.csrf`），在 serve 页面时注入
  `var CSRF = /*PPX_CSRF*/"...";`（静态文档保留空字面量）。
- 比较用 `Digest.matches`（常量时间）；缺失/不符 → `csrfRefused` 403。
- **豁免**：`X-PPX-Token` 头或 `?t=` 查询的显式 bearer —— 它们不是环境凭据；
  全部既有 API 测试与本地脚本走此路，行为不变。
- **不做 JS 可读的 Cookie 双提交**：攻击者可写 Cookie，双提交在 Cookie 注入
  面前弱于服务端存储的同步令牌；页面注入的令牌无法被跨站读取（SameSite=Strict
  + frame-ancestors 'none' + CORP）。
- **多标签页**：只有「无活会话」的页面加载才铸造新会话；已有活会话的加载复用
  其令牌且不下发 `Set-Cookie`，第二个标签页不会作废第一个页面的令牌。
- 交换码 `?c=` 仍一次性；302 只下发会话 Cookie，令牌在随后的页面加载中注入。

## 5. 13 个页面/面板对账

| 页面 | 载体 | 状态 |
| --- | --- | --- |
| Overview | step-1 头部、全局仪表 | 既有（快照 + SSE 实时） |
| Agents / Tasks / Approvals | step-4 隐私桥接 + `agentApproval` 列表/裁决 | 既有（P2/P3 管线 UI） |
| Workflows | step-3 新面板 | **P4-05b** |
| Engines | step-3 引擎开关 + 新回执面板 | **P4-05a** |
| Knowledge | — | **BLOCKED**：后端属 P4-04（阶段 F），不发布假页面 |
| Devices/Pairing | step-2 生成 QR/设备表 + 诚实 revoke | **P4-05e** |
| Mesh（Discovery Only） | 快照携带状态；`/api/mesh/status` 未接页面 | **PARTIAL**：真实网络执行 BLOCKED（R-40）；本构建无 mesh 运行时 |
| Health/Metrics | step-5 hv\*/up\*/hub 面板（真实工具状态轮询） | 既有 |
| Logs/Audit | 执行回执面板（引擎历史） | **P4-05a** 子集；统一审计视图（P4-F06）留阶段 I |
| Settings | step-5 表单 + 保存条 | 既有 |
| Backup/Diagnostics | step-5 新面板（导出/恢复/修订号/警告） | **P4-05f** |

## 6. 无 UI 路由（普查实证，均有理由）

| 路由 | 无页面原因 |
| --- | --- |
| `GET /api/health` | 存活探针；页面状态走快照/SSE，不为它造按钮 |
| `POST /api/pairing/rotate` | 被 `pairing/generate`（rotate+SVG 一次完成）取代；保留给 API 客户端 |
| `POST /api/engine/cancel` | 控制台不发起引擎运行（运行来自 Agent 管线/工作流/手机），无可取消对象；路由与测试在 P4-03 已备 |
| `POST /api/config/export` 与 `/api/config/import` | **P4-05f 已接页面**（此前无 UI） |
| `POST /api/agent/invoke|approval` | 既有 step-4 UI 消费（`ROUTE.agentInvoke/agentApproval` 有引用） |
| `GET /api/mesh/status`、`POST /api/mesh/control|dispatch` | Mesh 运行时 BLOCKED（R-40）；不发布假页面 |

## 7. 安全边界映射（14 条中相关项）

1. 默认拒绝：CSRF 门在 Cookie 路径默认拒绝缺失令牌；撤销/安装应答可失败。
2. 发现 ≠ 信任：配对/撤销 UI 不改变白名单语义。
3. 注册 ≠ 允许：回执/工作流面板只读，不提供绕开管线的执行入口。
5. 高风险过审批：工作流运行面板不代持身份；`awaitingIdentity` 显示为等待，
   恢复需控制调用现场提供凭据（P4-02 语义原样）。
9. 无任意代码执行：备份导入走 `NodeConfiguration` 白名单校验，页面仅转发文本。
12. 不记密钥：导出文档由 facade 生成且已去敏（路由测试在案）；导入不回传文档；
    页面从不读取 Cookie 值以外的凭据，同步令牌只存于内存变量。
14. Mesh 保持 BLOCKED：未新增任何 mesh UI 或假实现。

## 8. 测试与验证

- 新增 25 项：回执/工作流 6、安装应答 4、CSRF 6、撤销应答 3、备份面板 6。
- 恒等式：**1074 + 25 − 0 = 1099**；`swift test` 摘要 `Executed 1099 tests, with 0 failures`。
- 聚焦：五套新套件 + `WebConsoleBindTests`/`ConsoleLocalizationTests`/`MacNodeContractTests`
  全绿；i18n 键集三语言与 base 逐键相等（含新 64 行）；内联脚本 `node --check` 通过。
- 端口：19220–19222、19230、19240–19241（与本仓既有套件不冲突）。
- App 目标 `swift build` exit 0；0 新警告（唯一警告为 MeshRuntimeTests 既有项）。
- CI（阶段当时）：NOT VERIFIED；后由 P4 增量 Run 47984176647
  （1271/1 skipped/0）与 ROUND_P4_2 的 Run（最终报告 §16）解除。

## 9. 已知缺口

1. ~~CSP 未收紧（PARTIAL）~~：**ROUND_P4_2 已关闭**——保留单文档不动，
   `<script>`/`<style>` 回应期补齐每响应 nonce，整页 104 处内联处理器迁到
   `data-ppx-click`/`data-ppx-change` 文档级委托（59 处内联样式经 CSSOM 注入），
   策略无 `unsafe-inline`（`P4_SECURITY_AUDIT.md` §20/§24；`ConsoleCSPNonceTests`）。
2. 统一审计视图（P4-F06）未建：现以执行回执为审计入口；跨模块审计留阶段 I。
3. Knowledge 页 BLOCKED（待 P4-04）；Mesh 页 BLOCKED（R-40）。
4. iPhone 端 Console 不属本阶段（P4-06，阶段 G）。
5. 无浏览器级 UI 走查截图：本环境无 Safari 自动化通道，页面契约以服务端文档
   解析 + 真实路由断言为证据（如实记录，不冒充截图级验证）。

## 10. 结论

P4-05 主体 **PASS**：25 项新测试、五套页面契约、CSRF 与两类诚实应答落地；
CSP 收紧于 ROUND_P4_2 完成（20 点审计现为 19 PASS / 1 PARTIAL）；
CI 已分层验证（Run 47984176647 + ROUND_P4_2 Run，见最终报告 §16）。
