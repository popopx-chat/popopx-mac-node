# P3 Production Readiness — 独立验收裁决

> 验收日期：2026-12-08。依据独立验收任务 §8：六类裁决**只能**取
> PASS / PARTIAL / BLOCKED / NOT VERIFIED；不用单一总分掩盖阻断项。
> 全部证据见 `docs/P3_INDEPENDENT_ACCEPTANCE.md` 与
> `docs/P3_CROSS_NODE_TEST_MATRIX.md`（本轮 2026-12-08 02:04–02:06
> 实测：专项 130/0，全量 921/0，库与 App 构建 exit 0）。
>
> **2026-12-08 P3.1 增量（同日）：§1–§4 为 P3 时点原文，保留不改写。
> P3.1 已完成 R-51 装配、R-41 线上取消、R-50 TOFU 修复、R-52/R-53/R-54 缓解；
> 全量 954/0（921 + 33 − 0）。R-40 真实传输仍 BLOCKED。增量裁决见 §5。**

## 1. 六类裁决

| 类别 | 裁决 | 依据 |
| --- | --- | --- |
| Code Quality | **PASS** | 13 个 Mesh 源文件逐行审查：无占位实现、无空接口、无静默吞错（安全/持久化路径）；加固账本纪律贯穿（schema_version、原子写、O_EXLOCK、损坏隔离、未来 schema 只读）；拒绝全部结构化且尽量签名；密码学只用系统实现（Ed25519/HMAC/SHA-256），密钥 0600+O_NOFOLLOW+CSPRNG |
| Test Quality | **PASS** | 130 项 P3 测试全部为真实组件测试：真实签名、真实双账本、真实门链；唯一替身 `FakeAgentEngine` 只替换终端引擎执行；无任何安全门被 Mock；测试断言覆盖「拒绝先于租约/引擎」「拒绝也被签名」等关键顺序；本轮复跑 130/0 与 921/0，计数恒等式成立，无同名测试（R-48 门持续成立） |
| Security Readiness | **PARTIAL** | 五道门链 + P2 全链在代码与测试层完整（伪造/重放/过期/越权/撤销全拒）。未闭合：`leaseToken` 不入签名体（R-54，依赖加密传输）、访客端配对无 host 指纹确认（R-50）、心跳 protocolVersion 不校验（R-49）、决策审计不覆盖配对/信任/模式（R-53）、撤销无推送（R-52）；密钥为文件而非 Keychain/Secure Enclave（R-46，如实声明） |
| Distributed Reliability | **BLOCKED** | 12 场景矩阵：模型内 8 完整 / 3 部分 / 1 未验证（目标执行中重启仅代码推演）；**真实跨进程 0/12、真实跨 Mac 0/12**；无 SMP 承载（R-40）、无线上 cancel 帧与停止确认（R-41）；不宣称 exactly-once（per-target 语义，R-38） |
| Operational Readiness | **PARTIAL** | 运行手册 `MESH_OPERATIONS.md` 存在且与实现一致；`MeshHealthSnapshot` 只读可查、`MeshAuditLog` 哈希链可验证；但 **mesh 未被装配进 App**（R-51）：无 console 路由/UI、无 `/api/health` 快照、无启动/停止开关——操作员无法在运行产品中触达任何 mesh 功能 |
| Production Readiness（对 mesh 能力） | **BLOCKED** | 运行时不可达（R-51）× 无真实分布式验证（R-40）× 无加密传输（R-54 依赖）三项任一即阻断对外宣称；默认 Mode 1 下对既有产品行为零影响（921/0 无回归），故「产品发布」与「mesh 发布」必须分开表述 |

## 2. 明确结论（对 brief §8）

### 2.1 是否可以进入 P4

**可以进入，但不得把 P4 建立在「跨 Mac mesh 已可用」的前提上。**
P3 的代码与测试质量达到进入下一阶段的标准；但 P4 若依赖跨节点执行，
必须先完成 P3 收尾三件套：
1. 装配 mesh 进运行时（R-51）；
2. SMP 承载适配器 + 加密信道（R-40/R-54）；
3. 线上 cancel 帧与停止确认（R-41）。
在它们落地并完成双机 E2E 前，P4 的分布式相关表述只能引用本矩阵的
「模型内已验证」层级。

### 2.2 是否可以有限范围内部试运行

**可以，但仅限既有默认行为（Mode 1）。**
- 产品本体（P0–P2：租约、引擎、控制台、配对、算力点、Agent 管线）在本轮
  全量 921/0 中无回归，可继续内部试运行；CI 未验证（R-12）需在恢复后补跑。
- **Mesh 功能不构成可试运行项**：它在运行产品中不可达（R-51），操作员手册
  描述的入口尚不存在。
- 若要在内部开启 Mode 2/3 做单机实验，只能走测试层（`swift test`）或在
  代码中显式装配；不得对外称之为「跨 Mac 网格试运行」。

### 2.3 是否可以对外发布

**不可以对外发布或宣称 P3 Mesh 能力。** 三条硬阻断：
1. **运行时不存在**：App 未构造任何 mesh 对象、无路由、无 UI（R-51）；
2. **无真实跨节点证据**：0/12 场景经过真实跨进程/跨 Mac（R-40）；
3. **wire 机密性未落地**：`leaseToken` 依赖尚不存在的加密传输（R-54）。
既有产品能力（P0–P2）的对外发布状态不受本验收否定——但同样带
「CI 未验证（R-12）」的注明。任何 README/营销文字不得出现
「跨 Mac 网格已可用」「分布式 exactly-once」等表述（后者本就全仓否定式）。

### 2.4 仍然阻止生产发布的 P0/P1 风险

| 风险 | 等级 | 为何阻断 |
| --- | --- | --- |
| R-51 mesh 未装配（运行时不可达） | S2 | 功能在运行产品中不存在；「已实现」只能指库层 |
| R-40 无真实 SMP 承载 / 无跨机验证 | S2 | 分布式声明没有任何真实网络证据 |
| R-54 leaseToken 不入签名体 + 无加密传输 | S3 | 一旦出现明文承载即泄漏租约令牌 |
| R-41 无线上 cancel / 无停止确认 | S3 | 取消只能诚实降级，无法证明目标已停 |
| R-50 配对访客端 TOFU | S3 | 中间人可冒充主机直到带外比对 |
| R-52 撤销/轮换无实时传播 | S3 | 撤销只在下次本地验证生效；级联无生产调用者 |
| R-53 决策审计覆盖不全 | S3 | 配对/信任/模式升级不入哈希链，事后追责缺口 |
| R-12 CI 未验证 | S3 | 唯一权威环境（CI 宿主机）尚未跑过本工作树 |

（R-46 文件式密钥为已声明的平台边界，不计入「阻断但未披露」；R-32
审批内存态为保守设计约束；R-48 已修复。）

## 3. 发布措辞纪律（强制）

- 允许：「P3 Edge Compute Mesh 库已实现并通过 130 项进程内集成测试，
  默认 Mode 1 关闭，尚未接入运行时与真实网络。」
  - **P3.1 更新**：改为「P3 + P3.1 Edge Compute Mesh 已通过 163 项进程内测试
    （含 console 路由回环 E2E），已装配进 App 组合根但默认 Mode 1，
    真实跨机传输未接线（BLOCKED）」；禁止项不变。
- 禁止：「网格已可用」「已支持跨 Mac 分布式执行」「exactly-once」
  「加密传输」「硬件隔离」。
- 任何对外材料引用测试计数时必须带层级说明（in-process，非跨机）。

## 4. 解除阻断的建议顺序

1. **装配**：App 组合根构造 Mesh 对象 + Mode 门（默认 Mode 1）+ 关闭开关；
   补 App 侧装配的编译/路径核对（R-33 模式）。
2. **承载**：SMP 适配器复用同一验证管线（不得绕过任何一跳本地校验），
   同批提供加密信道，使 R-54 的前提成立。
3. **取消帧**：协议 v2 增加 signed cancel + 目标停止回执；账本
   dispatched→indeterminate 的降级仍保留为诚实兜底。
4. **双机 E2E**：两台 Mac 按 `P3_CROSS_NODE_TEST_MATRIX.md` 逐行执行，
   回填「实测」列并把 BLOCKED 逐项改为 PASS/PARTIAL。
5. **可观测性**：console mesh 路由（节点列表/远程任务/不确定态年龄/审计
   校验）+ `/api/health` 快照 + 决策类审计事件（R-53）。
6. **CI**：推送后在 macOS-arm64 容量恢复时补跑全量（R-12），以 CI 宿主机
   为权威复验 921/0。

以上 1–3 完成前，P3 的对外状态保持「默认关闭的实验性能力（库级）」。

**2026-12-08 P3.1 状态：第 1 项（装配）与第 3 项（签名取消帧）已完成；
第 5 项部分完成（路由/health/决策审计已落地，UI 未做）；第 2 项（承载）
维持 BLOCKED；第 4 项（双机 E2E）无第二台 Mac，仍是 BLOCKED；第 6 项 CI
仍为 NOT VERIFIED（R-12）。**

## 5. P3.1 增量裁决（2026-12-08）

| 类别 | P3 裁决 | P3.1 后 | 依据 |
| --- | --- | --- | --- |
| Code Quality | PASS | **PASS** | 新增 `MeshRuntime`（Composition Root）、取消/撤销协议、TOFU 修复：无占位、无空接口、安全/持久化路径无静默吞错；错误全部结构化并分类 |
| Test Quality | PASS | **PASS** | 新增 33 项（4 个新文件）；全量 954/0（921 + 33 − 0）；两处回归/竞态修复均记录机制而非重试（调度器 `isConnected` 顺序、`CommandGateway` settle 前读取） |
| Security Readiness | PARTIAL | **PARTIAL（收敛）** | R-50 已修复；R-52/R-53/R-54 已缓解；仍缺：R-40 加密传输、R-49 心跳版本校验、R-46 密钥文件化（已声明）。新增面全部 fail-closed |
| Distributed Reliability | BLOCKED | **BLOCKED** | 真实跨进程/跨 Mac 仍 0/12（无第二台 Mac、无传输）；模型内场景 3/8/12 增强（撤销传播/重启补投/取消协议）；场景 7（目标执行中重启）仍 NOT VERIFIED |
| Operational Readiness | PARTIAL | **PARTIAL（改善）** | mesh 现有 3 条 console 路由（44→47）+ `/api/health` 快照 + facade 503（HTTP 回环 E2E）；App 进程内驱动 NOT VERIFIED（R-33 模式）；运维 UI 未做 |
| Production Readiness（mesh） | BLOCKED | **BLOCKED** | R-40 未解除，真实跨机零证据；措辞纪律照旧，不宣称生产可用 |

P3.1 交付与证据：`P3_1_RUNTIME_INTEGRATION.md`、`P3_1_SECURE_TRANSPORT.md`、
`P3_1_REMOTE_CANCELLATION.md`、`P3_1_CROSS_MAC_VALIDATION.md`。
