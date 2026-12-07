# SHUTDOWN_RECOVERY — 优雅关闭与异常恢复

> 依据 upprompt1207.md P1-08。最后更新：2026-12-07。

## 1. 关闭顺序（App 停止路径）

`NodeModel.shutdown()`（幂等，`isRunning` 守卫）→ `server.stop()`（先关 HTTP 监听，不再接受控制台请求）→ `console.stop()`：

```
routerTask.cancel()                    // 网关停止接收新命令
bounded drain ≤ 5 s                    // 让正在路由的那条命令跑完（见 §3）
modelPull.cancel() → assistant.stop()  // 挂起的一次性工作与助手
compute.shutdown()                     // 调度器停止接单 + 按策略取消（见 §4）
godsEye.shutdown()
signaling.stop()                       // SIGTERM → 5 s 宽限 → SIGKILL（见 §2）
hub.publish("节点已停止")
```

`console.stop()` 与 `compute.shutdown()` 都幂等：重复调用不改变状态、不重复发事件。

## 2. Daemon 优雅关闭

`MacNodePopopxBridge.terminateDaemon()` 调用 `GracefulProcessStop.terminate(_:graceSeconds:)`（`Sources/PopopxMacNode/Core/GracefulProcessStop.swift`）：SIGTERM → 宽限 5 s 让 Haskell 运行时冲刷 SQLite 句柄 → 必要时一次 SIGKILL，并观察进程真正退出后才返回。返回值区分「合作退出」与「升级强杀」，后者发布 warning。

测试证据（`ComputeShutdownRecoveryTests.testGracefulProcessStopEscalatesOnlyWhenSigtermIsIgnored`，真实子进程）：合作进程（`exec sleep`）在宽限内退出且不升级；`trap '' TERM; exec sleep`（信号忽略跨 exec 保留）在宽限期后被 SIGKILL，全程有界。桥接装配本身为编译验证（App 装配无测试靶）。

## 3. Gateway 优雅关闭（有界排空）

`NodeConsole` 在创建 router 循环时同步置 `routerDrained = false`，循环退出（含取消）后 `markRouterDrained()`。`stop()` 取消 router 后轮询该标志最长 5 s：**正在路由的那条命令会先跑完**，再拆它依赖的子系统；5 s 内未完成则继续关闭，其后续操作在已关闭的连接上无害失败（`signaling.stop()` 的 `failAllPending` 已释放所有等待者）。

诚实边界：App 目标无测试靶，此顺序为编译 + 代码路径核对；排空窗口固定 5 s，不随命令类型延长。

## 4. Scheduler 停止接收 + 运行中任务策略

`ComputeManager.shutdown()` 先置 `shuttingDown = true`（对本实例终态）：

| 状态 | 策略 |
| --- | --- |
| 提交（submit） | 拒绝：「节点正在关闭，不接受新任务」 |
| 排队中（queued） | 立即取消——从未开始，无副作用 |
| 运行中（running） | 撤销令牌 → 取消任务 → 最多等 3 s 自然收敛 → 未收敛则强制 finalize（cancel 终态） |
| 留存工作区 | 全部擦除（shutdown 语义不看留存模式） |

关闭期间不向手机发回执卡（`notify: false`），但回执照常落账本。`pump()` 在关闭期间不再启动排队任务。`snapshot().shuttingDown` 暴露该状态。

## 5. 状态持久化：in-flight 任务日志

新增 `ledger/inflight.json`（`Sources/PopopxMacNode/Compute/ComputeJobJournal.swift`），与回执账本同目录、同纪律：

- 每次受理写一行（queued），开始执行时更新为 running，**只在终态 finalize 后删除**；
- 行内容仅身份与阶段：`task_id / worker / retention / phase / created_at / updated_at`——不含请求载荷、能力令牌或任何路径（零留存承诺不被日志复制破坏）；
- 0600、O_NOFOLLOW、O_EXLOCK 串行化、POSIX 原子写 + 文件/目录 fsync；
- 损坏 → 隔离为 `inflight.json.corrupt-<ts>`（字节保留），报告 warning 后继续；
- 更高 schema 版本 → 只读拒写，原文件字节不动；
- 写失败计入 `journalStatus().failures` 并暴露 warning——证据丢失可见，但**不阻断任务执行**（日志是证据，不是授权）。

一次干净关闭后日志为空；崩溃（进程被杀、断电）留下未删的行。

## 6. 崩溃后检查与三类判定

下次启动时 `ComputeManager.start()` 先做崩溃检查再清剿工作区：读日志 → 分类 → 清空日志 → `purgeOrphans()`（留存标记目录保留）。

| 分类 | 判据 | 含义 |
| --- | --- | --- |
| `resumable`（可以安全恢复） | 崩溃时仍在排队，从未开始 | 无任何副作用；重新提交是安全的 |
| `needs_confirmation`（需要用户重新确认） | 崩溃时正在运行（file_task / local_model） | 效果被约束在已擦除的工作区内，但结果未知，须用户决定是否重交 |
| `replay_forbidden`（不允许自动重放） | 崩溃时正在运行且 worker 为 automation | 工具调用已伸出沙箱，自动重放可能复制外部副作用——任何时候都不 |

**恢复策略：不自动重放任何任务。** 报告（`ComputeRecoveryReport`，带 `policy` 文本）随 `ComputeSnapshot.recovery` 进入计算卡，并在启动时向控制台事件流发布一条 warning（只含计数，不含任务载荷）。下一次干净启动无日志则无报告。

诚实边界：判定是保守的——若崩溃发生在 finalize 的「写留存标记/回执」与「删日志行」之间，已实际完成的任务也会被报为 `needs_confirmation`；宁多报不漏报。

## 7. 已知缺口

- `EngineScheduler` 的 cancelQueued/cancelAll/drain 三种关闭模式仍在库层，生产调度接入随 P1-03；
- Gateway 排空与 Daemon 停止的桥接装配为编译验证（App 目标无测试靶），底层停止原语有真实子进程测试；
- 日志写失败降级为计数 + warning（不阻断任务），此时崩溃恢复证据可能缺失——这是证据能力降级，不是安全降级；
- 未完成任务的分辨不含载荷，因此「恢复」在语义上永远是「人工确认 + 重新提交」。
