# Node Trust Model — P3-03 Node Registry + 信任状态机

> 代码：`Sources/PopopxMacNode/Mesh/NodeRegistry.swift`（状态机定义在
> `Mesh/NodeIdentity.swift` 的 `NodeTrustStatus`）
> 测试：`Tests/PopopxMacNodeTests/NodeRegistryTests.swift`（12/12 绿，2026-12-08）

## 1. 模型

`NodeRecord`：nodeID、deviceID、publicKey、keyVersion、nodeVersion、platform、
engines、tools、resourceProfile、load、health（`MeshNodeHealthState`：
unknown/healthy/degraded/offline）、protocolVersion、lastSeenAt、trustStatus、
trustBeforeOffline、fingerprint、pairedAt、revokedAt。
`isTrusted` = `trustStatus == .trusted && !isRevoked`；`isExecutable` 同义。

## 2. 状态机（唯一迁移表 `mayTransition(to:)`）

```
discovered ⇄ offline           （discovery 永远不给执行权）
discovered → pairingPending → paired
paired → trusted | suspended | offline | revoked
trusted ⇄ suspended            （trusted→suspended→trusted）
* → revoked                    （撤销粘性，revoked 无出边）
offline → 进入前记录的状态       （trustBeforeOffline，签名心跳恢复）
```

- **发现 ≠ 配对 ≠ 信任**：`observe` 只写 `discovered`，没有任何直通边；
  同 nodeID 但公钥/keyVersion 变化直接 `identityChanged` 拒绝——发现通道
  永远不能暗中换钥。
- `adoptPairing` 把配对成功的 `PairingRecord` 落为 `paired`（discovered
  经 pairingPending 中间态在同一写入内落地，中间态不单独持久化）。
- `markTrusted` 必须由具名机主调用；空名字拒绝。这是**唯一**把节点变成
  可执行状态的入口。
- `suspend` / `revokeNode` 机主动作；撤销会同时清掉 trustBeforeOffline，
  记录 state=offline。

## 3. 签名心跳（唯一的状态更新通道）

`applyHeartbeat(_:)` 的拒绝序（全部计入 `heartbeatRejections()`）：

1. 未知节点 → `unknownNode`；
2. 已撤销 → `revokedNode`；
3. 未配对（discovered/pairingPending）→ `heartbeatRejected`；
4. keyVersion 与注册表记录不等 → `identityChanged`（对端轮换必须重配对，
   注册表绝不自行追新钥）；
5. 签名不能由注册表内公钥验证 → `heartbeatRejected("heartbeat signature invalid")`。

通过后：lastSeenAt 取 max、load/engines/tools 更新、health = 自报健康。
若当前为 offline，恢复 trustBeforeOffline（缺省 paired）。**心跳只能
更新可用性面，不能升级信任**。

## 4. 离线判定

`refreshAvailability()`：非撤销、非 discovered/pairingPending 的节点，
lastSeenAt 超 `offlineAfterSeconds`（默认 90 s）→ `.offline`，先把当前
信任写进 trustBeforeOffline。迟到的修复=下一次签名心跳（回到原状态）。
离线/心跳超时**从不自动撤销**、从不自动信任。

## 5. 持久化纪律

注册表走 `AgentJSONLedger` 加固账本：schema v1 信封、O_EXLOCK 串行化、
原子写 + fsync、0600/0700、O_NOFOLLOW、损坏隔离、未来 schema 只读拒写
（`NodeRegistryError.ledgerReadOnly`，写路径拒绝但不丢内存态）。
所有写路径「先落盘、后改内存」——persist 失败则抛错，调用方看到失败。

## 6. 被攻击时（NodeRegistryTests 覆盖）

- 伪签名心跳拒绝且计入拒绝计数；
- 未知节点心跳拒绝；已撤销节点心跳拒绝；
- 发现通道换钥拒绝（identityChanged）；
- 非法状态迁移拒绝（discovered→trusted 无直连边）；
- 心跳超时 → offline，且不撤销；恢复心跳回到先前状态；
- 撤销粘性：重启后撤销仍有效、后续 observe/心跳都拒绝；
- 账本跨重启；未来 schema 只读。

## 7. 与执行侧的关系

`MeshScheduler.selectNode` 只从 `trustedRecords()` 中挑「在线 +
advertise 该 tool」的最少负载节点；显式点名目标时同样本地校验
`isTrusted`。目标节点执行前另有 `MeshTargetExecutor` 五道本地门与
`authorizeRemote`（见 `REMOTE_LEASE.md` / `MESH_SCHEDULER.md`）。
