# Node Identity — P3-01

> 代码：`Sources/PopopxMacNode/Mesh/NodeIdentity.swift`、`Mesh/MeshCrypto.swift`
> 测试：`Tests/PopopxMacNodeTests/NodeIdentityTests.swift`（10/10 绿，2026-12-08）

## 1. 目的与边界

每个 Mesh 成员拥有一份**持久 Ed25519 节点身份**：nodeID + 密钥环 +
keyVersion。节点身份回答「这条消息是谁签的」，不回答「它被允许做什么」——
授权全部在 Lease / Capability / Approval（节点身份 ≠ Agent 身份，见
`P3_THREAT_MODEL.md` 原则表）。

身份只认公钥 + keyVersion，**IP 地址与主机名不参与任何信任判断**。

## 2. 模型

- `MeshNodeIdentity`：nodeID（`^[a-z0-9][a-z0-9-]{7,63}$`）、deviceID、
  publicKey（base64url）、keyVersion、nodeVersion、platform、capabilities、
  createdAt/lastSeenAt、trustStatus、revokedAt；`fingerprint` =
  `ed25519:<32 hex>`（`MeshCrypto.fingerprint`）。
- `NodeKeyRecord`：密钥环条目（version / publicKey / createdAt / retiredAt）。
- `MeshSignature`：`keyVersion + signature`，协议中签名的载体。
- `NodeVerificationFailure`：被记录的对端验证失败（at / peerNodeID / detail，
  上限 64 条，`failureLimit`）。

## 3. 密钥文件

`MeshKeyFileStore`（`MeshCrypto.swift`）：

- 32 字节私钥种子，逐 keyVersion 独立文件，位于 `keyDirectory`；
- 目录 0700、文件 0600，写入 temp + fsync + rename；
- `O_NOFOLLOW` 打开——符号链接攻击面在文件层拒绝；
- 密钥材料仅在签名时读回内存，从不写日志/审计/账本。

## 4. 生命周期（`NodeIdentityManager` actor）

| 动作 | 语义 |
| --- | --- |
| `ensureIdentity(nodeID:)` | 首次生成密钥并落盘；幂等重入返回现值 |
| `signPayload(_:)` | 以当前 keyVersion 签 canonical body；签名不含明文身份状态 |
| `rotateKey()` | 新 keyVersion +1 新密钥；旧 record 标 `retiredAt`，**旧钥仍可验历史**但新签名只用新钥 |
| `revokeIdentity()` | 本端撤销：身份进入 `revoked`，此后 `signPayload` 拒绝 |
| `replacementIdentity(...)` | 被撤销身份不可复活；重生成必须显式调用且返回新身份 |
| `recordVerificationFailure(...)` | 记录对端验证失败（有界 64 条） |

信任状态图 `NodeTrustStatus.mayTransition(to:)` 是唯一迁移表：
`discovered → pairingPending → paired → trusted`，`trusted ⇄ suspended`，
任何非撤销态 → `revoked`，**`revoked` 无出边**；`offline` 是可逆活性覆盖，
回归必须回到进入 offline 前记录的状态（registry 显式恢复）。
`isExecutable` 仅 `trusted` 为真。

## 5. 错误分类（`NodeIdentityError`）

`identityMissing`/`keyUnavailable`/`keyVersionCollision` → nonRetryable；
`identityRevoked`/`ledgerReadOnly` → permission；
`invalidNodeID`/`recoveryRequiresRevocation` → userInput。
全部经 `NodeStructuredError` 分类，进入 `ModuleErrorTaxonomyTests` census。

## 6. 被攻击时（NodeIdentityTests 覆盖）

- 旧 keyVersion 签名被拒（轮换后对端钉新版本）；
- 撤销后签名/新任务拒绝（粘性，无复活边）；
- 重生成身份必须显式，暗中换钥无路径；
- 符号链接密钥路径拒绝；权限位实测 0600/0700；
- 验证失败被记录且上限有界；
- 账本未来 schema → 只读拒写（`ledgerReadOnly`），不覆盖不可识别数据。

## 7. 诚实边界

- 私钥在磁盘上以文件保护而非 Secure Enclave；宿主被 root 完全入侵后的
  防护是撤销/轮换，不宣称硬件隔离（同 `P3_THREAT_MODEL.md` §2）。
- 本仓库不包含跨机器的密钥分发/备份协议；身份文件与账本是同一机主域。
