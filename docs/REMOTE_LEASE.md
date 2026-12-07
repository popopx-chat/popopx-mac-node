# Remote Lease — P3-04

> 代码：`Sources/PopopxMacNode/HubBridges/AgentLeaseManager.swift`（扩展，非并行授权体系）
> 测试：`Tests/PopopxMacNodeTests/RemoteLeaseTests.swift`（9/9 绿，2026-12-08）

## 1. 目的

远程 Lease 把 P2 的本地 bearer lease 扩展为**点名一对节点**的远程执行
凭据。目标节点用 `authorizeRemote` 在本地重新推导全部授权输入——
源节点的主张永远不是授权；令牌本身永远不是通行证。

## 2. 绑定（`RemoteLeaseScope`）

| 字段 | 含义 |
| --- | --- |
| `sourceNodeID` | 只允许这一台源节点出示 |
| `targetNodeID` | 只允许在这一台目标节点执行 |
| `toolIDs` | 工具白名单（与引擎白名单**双重收窄**） |
| `capabilityVersion` | 签发时看到的 agent capability 版本；目标端 evaluator 版本不一致即拒 |
| `skewToleranceSeconds` | 0–120 s（`maximumSkewSeconds`），默认 30 |

`AgentLeaseRecord.remoteScope == nil` 表示纯本地控制台租约——此类租约
出现在远程请求里**直接拒绝**（`remoteScopeRequired`）。

## 3. 签发（`issueRemote`）

目标节点本地签发（`AgentLeaseIssue`：`.lease` 行 + `.token` 明文，令牌
只以 sha256 摘要 `tokenHash` 落账本，明文只在返回值出现一次）。TTL
300 s–7 天；每账本 ≤64 条活跃记录（`recordLimit`）。账本纪律=P0 加固
账本（事务化 persist、0600/0700、O_NOFOLLOW、O_EXLOCK、写前合并、吊销
单调、损坏隔离、未来 schema 只读拒写）。

## 4. 目标端验证（`authorizeRemote`）按序

1. 令牌前缀 `ppxlease-`；未知摘要 → `unknownToken`；
2. 无 remoteScope → `remoteScopeRequired`（本地租约不可跨网）；
3. 已撤销 → `revoked`（**先于任何 skew 宽限**）；
4. 过期：`now < expiresAt + skew`；
5. 未生效：`now + skew ≥ createdAt`；
6. 冻结 → `frozen`；
7. `scope.sourceNodeID` 全等 → 否则 `remoteScopeMismatch(sourceNodeID)`；
8. `scope.targetNodeID` 全等 → 否则 `remoteScopeMismatch(targetNodeID)`；
9. `record.engines` 含本次 engine → `engineNotAllowed`；
10. `scope.toolIDs` 含本次 toolID → `toolNotAllowed`。

通过后更新 lastUsedAt/useCount（遥测持久化失败不影响授权结果——usage
不是授权门）。每个拒绝都写一行审计（verb=authorizeRemote，source=mesh-target）。

## 5. 撤销与级联

- `revoke(id:)` 先内存后落盘、落盘失败即抛——「成功」只在持久化完成后报告；
- 节点级联：`NodeRegistry.revokeNode` 是节点层；`MeshTargetExecutor` 在
  每个请求上检查源节点 `isTrusted`，节点撤销后其所有租约事实失效（即便
  租约记录本身未逐个撤销，目标端第 7 步之前的 trust 门先拒）；
- 重启不复活：吊销单调合并，磁盘上已撤销的行不会被旧内存覆盖。

## 6. 防止权限放大

- Scope 只能在签发时收窄：source/target/tool/engine/capabilityVersion 全部
  是「必须相等/属于」检查，没有任何「源节点已批准」直通字段；
- 请求协议里不存在布尔授权通行证（`RemoteTaskProtocol` 只携带可重验材料）；
- capabilityVersion 绑定让「签发后 agent 权限被改」立即暴露
  （evaluator 返回 `capabilityVersionStale` → 目标端拒绝）。

## 7. 被攻击时（RemoteLeaseTests 覆盖）

- 本地租约令牌跨网 → 拒绝；
- 过期 / 冻结 / 未生效 / 已撤销 → 类型化拒绝，撤销先于 skew；
- source/target 不匹配、engine/tool 越界 → 拒绝；
- skew 边界（超 `maximumSkewSeconds` 的配置被拒）；
- 远端租约撤销立即生效；节点撤销后新任务拒绝；
- 账本跨重启、损坏隔离、未来 schema 只读（P0 测试族同源）。

## 8. 诚实边界

- 令牌通过请求载荷跨节点传输——机密性依赖部署的加密通道；本仓库的
  传输适配是进程内直连（见 `REMOTE_TASK_PROTOCOL.md` §传输）。
- 目标端拒绝是最终裁决；审计事件在目标端账本，跨节点对账不做自动同步。
