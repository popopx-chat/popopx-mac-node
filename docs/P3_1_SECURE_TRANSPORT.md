# P3.1 — Secure Transport（R-40 / R-54）

日期：2026-12-08
状态：**真实加密 Mac↔Mac 传输 BLOCKED**；R-54（Lease Token 不得依赖未认证外层传输）
以「不落盘 + 只传摘要 + 摘要进签名体」缓解，但网络机密性仍不存在，不宣称安全传输。

---

## 1. R-40：没有已认证的 Mac↔Mac 传输

任务书要求：复用现有成熟协议与依赖，不自创加密传输协议；现有依赖无法满足时
明确 BLOCKED，不允许伪造一个看似加密的包装层。

事实核查（2026-12-08）：

- 本仓库**不存在**已认证的端到端网络传输。P3 的 `MeshTransport` 协议有且只有
  两种实现参与运行：
  - `DirectMeshTransport`——把同进程内的两个节点栈直接相连（测试/进程内验证用，
    不冒充网络行为）；
  - `UnavailableMeshTransport`——生产 App 的装配值：`isConnected() == false`，
    所有 send 显式抛 `MeshTransportError.notConnected(reason)`。
- 没有 TLS/Noise/SMP 适配器，没有引入任何第三方加密库来「补」这一层。
  本阶段**没有**自创加密协议，也**没有**用 any 包装层假装已加密。
- 因此 R-40 维持 **BLOCKED**：mesh 的全部安全属性目前只到「应用层签名信封 +
  进程内直连」为止，真实网络路径上的机密性、完整性与对端认证均未建立。

解除条件（供后续阶段执行，不在本阶段假装完成）：

1. 选型一个成熟、可审计的已认证传输（例如复用 SimpleX SMP 客户端协议栈，
   或 TLS 1.3 + 公钥 pin），以 `MeshTransport` 适配器接入；
2. 对端证书/静态公钥绑定到 mesh 身份指纹（`ed25519:<32hex>`），
   并在配对流程中核对；
3. 在其上重跑 `P3_1_CROSS_MAC_VALIDATION.md` 的 12 场景，取得真实证据。

## 2. R-54：Lease Token 的落盘与线上形态

既有限制：不允许依赖未经认证的外层 transport 保护 Lease Token。

本阶段的处理（均有测试/源码证据）：

| 属性 | 实现 | 证据 |
|---|---|---|
| token 只返回一次 | `issue-lease` 的 `control` 报告携带一次 `leaseToken`，此后面向操作的报告不再回显 | `MeshRuntimeTests.testIssueLeaseReturnsTheTokenOnceAndNeverWritesItToDisk` |
| token 不落盘 | 该测试对节点目录**全文件扫描**，token 字面量不出现在任何文件中 | 同上 |
| 线上只传摘要 | `RemoteTaskRequest` 携带 `leaseTokenDigest = sha256(token)`（`RemoteTaskProtocol.swift:227`） | 目标端用摘要核销，token 原文只存在于源端内存 |
| 摘要进签名体 | `leaseTokenDigest` 是 `signingBody` 的一部分，被 Ed25519 签名覆盖 | 篡改摘要即坏签名（`RemoteTaskValidationError.badSignature`） |
| token 不进审计 | 审计事件只记录 leaseID/摘要语义，不含 token | `MeshAuditLog` 写入路径 + 全目录扫描测试 |

结论：即使外层传输完全不可信，截获的报文里也没有可复用的 token 原文；重放受
requestID/deadline/签名约束。**但**这不等价于传输安全——报文内容（任务参数、
结果摘要）在网络上的机密性仍未建立，见 §1。

## 3. 本阶段能证明与不能证明的

**能证明（进程内 / HTTP 本机回环层级）：**

- 应用层信封：Ed25519 签名（CryptoKit）、keyVersion 绑定、重放窗口、deadline；
- 目标端五道门（mode → 数据政策 → 名字解析/信任 → 身份 → 传输可达）的顺序
  与 fail-closed 语义；
- 取消/撤销信封各自独立签名并可回验（见 `P3_1_REMOTE_CANCELLATION.md` 与
  `P3_1_RUNTIME_INTEGRATION.md`）；
- console 路由（`/api/mesh/*`）在**本机 127.0.0.1** 上真实可用，未装配 runtime
  时 503。

**不能证明（本阶段明确不宣称）：**

- 任何真实网络路径上的机密性/完整性/对端认证；
- 中间人、丢包、重排序、分区在真实网络上的表现；
- 生产可用。`UnavailableMeshTransport` 使 App 中的 mesh 操作全部显式失败，
  这是诚实状态，不是缺陷隐藏。
