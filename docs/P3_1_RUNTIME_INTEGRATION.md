# P3.1 — Mesh Runtime Integration（R-51 装配收口）

日期：2026-12-08
状态：**库层 + 运行时可达性 PASS（代码级）**；App 目标仍无测试靶（R-33 已知模式）；真实网络承载不在本文件范围（见 `P3_1_SECURE_TRANSPORT.md`，R-40 维持 BLOCKED）。

---

## 1. 问题回顾（P3 独立验收发现）

P3 独立验收（2026-12-08，见 `P3_INDEPENDENT_ACCEPTANCE.md`）确认：`Sources/` 除
`Mesh/` 外 0 构造引用——mesh 子系统从未被装配进 App，console 无路由、`/api/health`
无快照、操作员在运行产品中触达不到任何 mesh 功能（R-51，S2）。

R-51 的三个禁止项（任务书 §一）：

1. 不允许在每个 API Handler 内重复创建 Mesh 实例；
2. 不允许创建与既有 `AgentLeaseManager`、`CapabilityEvaluator`、`ApprovalGate`
   冲突的第二套授权体系；
3. 不能仅靠「增加构造引用」结案——必须证明运行时可达。

---

## 2. 交付物

### 2.1 Composition Root：`MeshRuntime`（`Sources/PopopxMacNode/Mesh/MeshRuntime.swift`）

- `MeshRuntime.assemble(configuration:leases:pipeline:now:)` 在**启动时一次**构建
  完整对象图：identity、registry、pairing、modeGate、dispatchLedger、audit、
  revocationOutbox、scheduler（源端）、targetExecutor（目标端）、health、faults。
- **共享而非重建**：`leases`/`pipeline` 由调用方传入并原样持有——
  `runtime.leases === App 的 AgentLeaseManager`、`runtime.pipeline === App 的
  AgentExecutionPipeline`（装配测试直接断言对象同一性）。没有第二个 lease 管理器、
  第二个 capability 评估器或第二个 approval gate。
- 生命周期 `created → running → stopped`：`start()` 幂等拒绝二次启动；
  `dispatch`/`cancel`/变更类 control 在非 running 状态下以 `MeshRuntimeError`
  fail-closed（`.notStarted` / `.stopped`）。
- `runtimeToken`（`mesh-runtime-<uuid>`）随每个 `status()/control()/dispatch()`
  报告返回——同一实例的所有出口携带同一 token，用于测试与运维核对「这是哪个运行时」。

### 2.2 生产入口接线（运行时可达性证明链）

```
console route ──► NodeConsoleFacade.meshControl/meshDispatch/meshRuntimeStatus
                     │（App 实现：转发到唯一的 meshRuntime）
                     ▼
              MeshRuntime.control / dispatch / status
```

- `LocalWebConsoleServer` 新增三条路由（`ConsoleRoute.all` 44 → 47）：
  - `GET  /api/mesh/status`   → runtime.status()
  - `POST /api/mesh/control`  → runtime.control(_:)
  - `POST /api/mesh/dispatch` → runtime.dispatch(_:)
- `/api/health` 的 `WEBHealth` 增加 `mesh: MeshRuntimeStatus?`——真实快照，取自
  同一个 runtime；facade 无 runtime 时为 `nil`，不伪造。
- facade 协议新增三个方法，**默认实现一律 `.failure(.unavailable(...))`**：
  未装配 mesh 的 facade 得到 503，不会得到编造的 snapshot。
- `MeshSurfaceFailure` 携带 `NodeErrorCategory`，HTTP 层据此映射
  503（externalDependency）/ 403（permission）/ 400（userInput），
  不新增任何授权判断。

### 2.3 App 装配（`Sources/PopopxMacNodeApp/PopopxMacNodeApp.swift`）

- `configureMeshRuntime(leases:pipeline:)` 在 `configureRuntimeGuards` 内调用一次：
  `MeshRuntime.assemble(...)`，`initialMode = .discoveryOnly`（默认 Mode 1，
  重启回默认），transport 为 `UnavailableMeshTransport(reason:)`——本构建没有
  已认证的 Mac↔Mac 传输，mesh 对外操作一律显式失败，不模拟。
- `NodeConsole.stop()` 中 `await meshRuntime?.stop(); meshRuntime = nil`——
  关闭时停止 Mesh Runtime（生命周期闭环）。
- 三个 facade 方法转发到该唯一实例；错误经
  `(error as? any NodeStructuredError)?.category` 包装为 `MeshSurfaceFailure`。
- 审批决定（approve/deny）同时向 `meshRuntime.audit` 追加
  `approvalGranted/approvalDenied`（R-53 的决策面）。

---

## 3. 测试证据（新增，均为新文件，不覆盖既有测试）

`Tests/PopopxMacNodeTests/MeshRuntimeTests.swift`（15 项，全绿）：

| 测试 | 证明 |
|---|---|
| `testAssemblySharesTheLeaseManagerAndPipelineItWasHanded` | 装配复用同一 leases/pipeline 实例；新运行时默认 Mode 1；审计链有效 |
| `testLifecycleRefusesControlBeforeStartAndAfterStop` | notStarted/alreadyRunning/stopped 三态 fail-closed；stop 后 dispatch 亦拒 |
| `testMutatingVerbsRequireANamedOperator` | 匿名 operator 无法变更状态，mode 未动 |
| `testUnknownVerbIsRefused` | 未知 verb 显式拒绝 |
| `testSetModeRequiresTheAcknowledgementAndApplies` | Mode 3 需要确认短语；成功后同一实例的 mode 生效 |
| `testIssueLeaseReturnsTheTokenOnceAndNeverWritesItToDisk` | 全目录扫描：lease token 不出现在任何落盘文件（R-54） |
| `testDispatchIsRefusedInDiscoveryOnlyMode` | Mode 1 派发拒绝（modeDenied） |
| `testDispatchIsRefusedHonestlyWhenNoTransportIsConnected` | 断链在账本之前拒绝（transportUnavailable），不留记录 |
| `testCancelOfAnUnknownRequestIsRefused` | 未知 requestID 的 cancel 显式拒绝 |
| `testDispatchRunsTheWholeLoopThroughTheRuntime` | 双运行时真实环路：签名请求→目标五道门→P2 链→引擎执行→签名响应→源端账本 succeeded |
| `testRemoteCancelStopsTheTargetLocallyAndTheSourceSaysCancelled` | 目标真的本地停止（inFlight 清空、账本 cancelled、非 succeeded） |
| `testARevokedPeerIsRefusedNewDispatchImmediately` | 撤销后即时拒绝新派发，目标引擎 0 次执行 |
| `testTheConsoleRoutesReachTheAssembledRuntime` | **HTTP E2E**：`GET /api/mesh/status` 与 `POST /api/mesh/control` 返回的 runtimeToken 与测试持有的实例一致；mode 在实例上真实变化 |
| `testARouteWithNoAssembledRuntimeAnswers503` | 无 runtime 的 facade 得到 503，而非编造快照 |
| `testTheAuditChainStaysValidAcrossRuntimeControls` | 控制面操作后审计链仍可验证 |

---

## 4. 本阶段结案与残余

| 项 | 状态 |
|---|---|
| 单一实例（无 per-handler 重建） | **PASS**——App 只有 `configureMeshRuntime` 一处构造 |
| 无第二套授权体系 | **PASS**——复用同一 `AgentLeaseManager`/`AgentExecutionPipeline`，对象同一性有测试 |
| 运行时可达（路由/health/facade） | **PASS（代码级 + HTTP E2E 测试）** |
| App 关闭停止 runtime | **PASS（代码级）**；App 目标无测试靶（R-33 模式），未在真实 App 进程内驱动 |
| 真实网络传输 | **BLOCKED**——`UnavailableMeshTransport` 如实失败（R-40） |
| App 进程内 E2E | **NOT VERIFIED**——需要签名 App 构建与真实双端，见 `P3_1_CROSS_MAC_VALIDATION.md` |

不宣称 Mesh 生产可用：运行时可达 ≠ 有安全传输 ≠ 跨机可用。
