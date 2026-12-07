# P3.1 — Cross-Mac Validation（§四 12 场景）

日期：2026-12-08
状态：**真实跨 Mac 0/12 —— BLOCKED**。本环境没有第二台可用 Mac，也没有任何
已认证传输适配器（R-40）。本文只登记「代码与进程内已完成什么」以及「真实跨机
还缺什么、怎么做」，不做任何跨机声明。

---

## 1. 全局事实

- 测试层级（定义见 `P3_INDEPENDENT_ACCEPTANCE.md` §2）：Unit /
  In-process Integration / Cross-process / Cross-Mac。本阶段新增的 33 项测试
  全部属于前两层。
- 传输替身 `DirectMeshTransport`（以及 P3.1 测试中的 `SwitchableMeshTransport`）
  只是把同进程内两个完整节点栈直连，**不冒充网络行为**。
- App 生产装配为 `UnavailableMeshTransport`：mesh 操作全部显式失败。
- 因此 12 场景的「真实跨 Mac」列一律 **BLOCKED**；「真实跨进程」同样 BLOCKED
  （无第二个进程实例化产品栈的证据；进程内不算）。

## 2. 12 场景：P3.1 后的状态

| # | 场景 | 模型内结论（P3.1 更新后） | 真实跨 Mac |
|---|---|---|---|
| 1 | 配对 + 低风险任务 | 已验证；**新增** TOFU 全流程（访客须持机主确认的指纹完成配对；替换挑战公钥、过期挑战均被拒；轮换后新配对携带新 keyVersion）——`MeshPairingTofuTests` 4 项 | BLOCKED |
| 2 | 未配对节点请求被拒 | 已验证（P3 测试，未变） | BLOCKED |
| 3 | 租约撤销后请求被拒 | 已验证且**增强**：本地先行撤销、线上通知持久化、仅凭对端签名回执记 acknowledged、不可达保持 pending、重试/重启补投——`MeshRevocationPropagationTests` 5 项 | BLOCKED |
| 4 | 重复派发 | 已验证（P3 测试，未变） | BLOCKED |
| 5 | ACK 丢失 | 已验证（P3 测试，未变） | BLOCKED |
| 6 | 分区 | 已验证（P3 测试，未变） | BLOCKED |
| 7 | 目标执行中重启 | **NOT VERIFIED**（仍只有代码推演；本阶段未补该测试） | BLOCKED |
| 8 | 源节点回执前重启 | 已验证（P3）；P3.1 另证**撤销 outbox 跨重启**（重签同一 noticeID 后补投） | BLOCKED |
| 9 | Capability 被撤销 | PARTIAL（管线层覆盖；mesh 线上未单测） | BLOCKED |
| 10 | Approval 过期 | PARTIAL（审批门/恢复覆盖；mesh 线上未单测过期） | BLOCKED |
| 11 | 预算不足 | PARTIAL（协议边界 + 超时已验证；目标预算耗尽未单测） | BLOCKED |
| 12 | 签名/摘要/版本错误 | 已验证且**增强**：取消信封 9 项（重放窗口、deadline、换字段、错目标、keyVersion、异钥、三种回答绑定）；撤销通知篡改（翻首位字符）→ `badSignature` | BLOCKED |

**合计：模型内完全验证 8/12（其中 2 项本阶段增强），部分 3/12，未验证 1/12；
真实跨进程 0/12；真实跨 Mac 0/12。**

## 3. 真实跨 Mac 验收的解除条件与步骤（待执行）

前置：

1. 两台可签名的 Mac（各带独立 Ed25519 身份）；
2. 已认证传输适配器（SMP 或 TLS 1.3 + 公钥 pin，见 `P3_1_SECURE_TRANSPORT.md` §1）；
3. 双端 Mode 3 操作员确认（含确认短语）与配对指纹核对。

每个场景的证据要求（缺一不可）：

- 双端各自的账本与审计链文件，跑完后 `audit-verify` 双端为 valid；
- 目标端引擎执行计数/副作用证据（不能只看源端回执）；
- 取消/撤销场景：目标端「真实停止/真实撤销」的本地记录，与源端结论分离呈现；
- 失败场景：保留原始错误与 indeterminate/unconfirmed 记录，不做「修复后重跑
  只报绿」。

本阶段**没有**执行以上任何一步（无第二台 Mac、无传输），故不填写「实测」列。

## 4. 结论

- R-51 的「运行时可达」已在代码级与 HTTP 本机回环级证明（见
  `P3_1_RUNTIME_INTEGRATION.md`），但「生产入口在真实 App 进程内驱动」仍是
  NOT VERIFIED（App 目标无测试靶，R-33 模式）。
- 本阶段不宣称 Mesh 生产可用；任何跨机能力都要等 R-40 解除后按本文 §3 重跑。
