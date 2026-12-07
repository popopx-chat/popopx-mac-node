# Node Pairing — P3-02

> 代码：`Sources/PopopxMacNode/Mesh/NodePairing.swift`
> 测试：`Tests/PopopxMacNodeTests/NodePairingTests.swift`（16/16 绿，2026-12-08）

## 1. 目的

配对是「两台 Mac 首次互相认识」的唯一入口：双向 Ed25519 挑战应答 +
**机主核对指纹**。配对只产生凭据（`NodeCredential`），**不产生任何执行
权限**——执行要另外走 Lease/Capability/Approval。

前置条件：两端都已在 Mode 2（`trustedNodeManagement`）或以上；
每个入口 `requireAtLeast(.trustedNodeManagement)`。

## 2. 协议（`PairingProtocol.version = 1`）

```
guest: makeRequest(targetNodeID)      → PairingRequest
host:  receiveRequest(request)        → PairingChallenge
guest: answer(challenge, for:)        → PairingProof
host:  submitProof(proof)             → proofVerified = true
host:  approve(requestID, operator:, fingerprintSeen:) → NodeCredential（签名）
guest: accept(credential, for:, challenge:)            → PairingRecord
```

常量：会话 TTL 300 s（`sessionTTLSeconds`）；凭据 TTL 30 天
（`credentialTTLSeconds`）；消费式 requestID 上限 128 条（`consumedIDLimit`，
持久化，旧 id 轮出后由硬过期兜底）。

## 3. 逐跳校验

| 步骤 | 校验 |
| --- | --- |
| `receiveRequest` | 模式门；协议版本；目标 = 本机 nodeID（`targetMismatch`）；未过期；requestID 一次性（live session = `duplicateRequest`，已消费 = `replayRefused`）；重配对只能以更高 keyVersion 且不得是被撤销过的版本（`peerRevoked` / `staleKeyVersion`） |
| challenge | 绑定 requestID + 本机身份；`expiresAt = min(request.expiresAt, now+300)` |
| `submitProof` | 会话存在且 pending；未过期（过期即销毁会话）；nonce 全等；证明签名必须由**请求中携带的公钥**验证且 keyVersion 相等——在机主确认指纹之前这是 TOFU |
| `approve` | 模式门；会话 pending；**proof 已验证**（否则 `approvalRequired`）；机主名非空；`fingerprintSeen` 必须逐字符等于请求钥的指纹（`fingerprintMismatch` 即拒，这是防 MITM 的人工锚点）；铸凭据（无执行字段）并以本机当前钥签名 |
| `accept`（guest） | 凭据签名由 challenge 中主机公钥验证；source/target/publicKey/keyVersion 全部与请求相等，否则 `credentialInvalid("the credential names a different pair")` |
| `deny` | 会话置 denied + requestID 消费落盘 |
| `revokePeer` | 粘性撤销：记录 `revokedAt`，当前对端 keyVersion 加入 `revokedKeyVersions`；旧钥重放永远无法重配对 |

`PairingError` 全部经 `NodeStructuredError` 分类：协议/重放/证明/指纹类 →
securityViolation；`peerRevoked`/`ledgerReadOnly` → permission。
账本持久化失败即抛（不吞），未来 schema 只读拒写。

## 4. 信任 ≠ 配对

配对成功只写 `PairingRecord`（role inbound/outbound）。registry 的
`adoptPairing` 把记录带入节点表并停在 `paired`；**升级到 `trusted` 是
`markTrusted(nodeID:operator:)` 的独立机主动作**。两者之间没有自动边
（`NodeTrustStatus.mayTransition` 中 `paired` 的合法出边不含隐式路径）。

## 5. 被攻击时（NodePairingTests 覆盖）

- 未批准（proof 未验证）无凭据；
- 无效证明签名 / nonce 错 / 过期会话拒绝；
- requestID 重放与重复开始分别类型化拒绝；
- MITM：指纹不符时 `approve` 拒绝，凭据绑定字段不一致时 `accept` 拒绝；
- 已撤销对端：旧 keyVersion 重放 `peerRevoked`；更高 keyVersion 才可重配对，
  且被撤销过的版本永久拒绝；
- 模式降级后配对入口拒绝（`modeDenied`）；
- 账本跨重启：配对记录与 consumed id 持久化，重启后重放仍被拒。

## 6. 诚实边界

- 指纹核对是人工步骤；机主若不核对就点批准，协议无法代替人眼。
- 配对凭据本身无执行语义（见 `NODE_TRUST_MODEL.md` 的「凭据≠授权」）。
