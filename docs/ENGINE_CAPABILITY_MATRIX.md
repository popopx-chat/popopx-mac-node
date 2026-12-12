# 十引擎对外能力矩阵（v1.1.0 草案）

- 用途：对外说明「每个引擎要不要模型 / 要不要 ffmpeg / 哪些动作需要审批 / 已知限制」，并划清三个容易混淆的边界。
- 事实来源：`EngineKind` 的 `substrate` / `usesModelInLoop` / `isDeterministic`、`EngineCapabilityCatalog` 的动作风险表、`docs/FEATURE_MATURITY.md` 的成熟度记录。
- 成熟度口径沿用 `FEATURE_MATURITY.md`：本文所列引擎均为 **L3（主机单元/集成测试）**；没有真实外部组件参与的成功记录，不得写成 L4。

## 1. 能力矩阵

| 引擎 | 需要本地模型 | 需要 ffmpeg | 引擎目录内的审批门 | 已知限制 / 边界 |
| --- | --- | --- | --- | --- |
| `shadow_cos` 影子首席幕僚 | 是（Ollama / Qwen3.8） | 否 | 无（brief / negotiation 为只读产出） | 无模型时返回 `modelRefusal`，不降级、不伪造；真实模型效果未基准化 |
| `zero_trust_warroom` 零信任暗室 | 否 | 是（GOP 切片 + FFmpeg） | 无 | 语义是**视频水印 / 泄露溯源**，不是节点安全策略；真实 ffmpeg 水印嵌入/解出往返未实证 |
| `zerotrace_studio` 零痕脱敏 | 是（Ollama） | 是（Vision + FFmpeg） | 无（`shred` 在目录里是 destructive，但审批由工具层风险升级承担，见 §3） | APFS CoW / SSD 重映射的物理残留无硬件取证；`shred` 拒绝符号链接并复核 inode/dev |
| `solo_autopilot` 一人公司流水线 | 是（LTX-2.5 MLX + 脚本模型） | 是 | 无（管线逐步骤经协调器、哨兵与凭证，见 §3） | 固定管线，没有「LLM 自拟能力清单」；重型渲染过 `ENGRenderGate`；缺工具显式拒绝 |
| `edge_compute_mesh` 边缘算力 | 按任务（沙箱内） | 按任务（`ffmpeg-transcode` / `ffmpeg-normalise`） | **有**：lease + capability + 审批绑定参数摘要 | 跨机真机只有 P3.1 文档记录；远程插件传输 BLOCKED（R-36 / R-40），不提供伪通道 |
| `morning_tv` 早间电视台 | 是（Ollama + TTS） | 是 | 无 | 真实 TTS / ffmpeg 输出未在本轮复跑 |
| `phantom_sentinel` 物理空间哨兵 | **否（永不调用 LLM）** | 否 | **有**：一次性 HMAC 审批；不可逆动作（清剪贴板、卸载卷）缺审批即失败关闭 | 是执行器，不采集遥测；闭锁令执行前预检审计账本可写 |
| `chrono_ark` 时光数字方舟 | 否 | 否 | 无（seal / unseal 是机主发起的恢复动作） | 加密归档；路径经 `resolveInput` 解析并做包含检查 |
| `health_sentinel` 健康哨兵 | 部分（报告解析） | 否（双耳节拍为纯 DSP 合成） | 无 | 小样本 Vision/PDFKit 解析；未做大规模真实病历基准 |
| `creator_paywall_hub` 付费频道 | 是 | 是（每次发放一次 ffmpeg 渲染） | 无 | 本地账本；无链上 / 外部支付对账 |

## 2. 两个「零信任」不是一回事

| 名称 | 所在层 | 做什么 | 不做什么 |
| --- | --- | --- | --- |
| `zero_trust_warroom` | 业务引擎（媒体） | 视频 GOP 切片水印、嵌入、逆向溯源、登记表 | 不参与节点运行时安全决策，不拦截任何引擎执行 |
| `ZeroTrustDecisionPoint` | 节点平台（策略） | 每次引擎执行前的默认拒绝策略；一次性 HMAC 凭证绑定 task+device+operation+resource+expiry+nonce；nonce/吊销持久化；只读账本 fail-closed | 不生成水印，不处理媒体 |

> 发行说明、控制台文案与客服口径必须把两者分开写。把水印引擎说成「节点安全策略」是事实错误。

## 3. 审批门的三层归属

1. **引擎目录（`EngineCapabilityCatalog`）**：只有 `phantom_sentinel.lockdown` 标了 `ownerApproval: true`；`zerotrace_studio.shred` 标了 `destructive: true` 但目录内不设审批。
2. **Agent 工具层（`ToolRegistry` / `ToolRiskLevel`）**：`sensitive` 与 `destructive` 动作一律需要机主审批；因此通过 Agent 调用 `shred` 会被这一层拦下，即使引擎目录没有审批位。
3. **Mesh / Solo 执行面**：Mesh 的审批绑定 lease 与参数摘要并落 SQLite 账本；Solo 每步复验会话凭证并经哨兵停链。它们不是「引擎目录审批」，但同样失败关闭。

## 4. `popopx.sandbox.zero-residue.v1` 的证据边界

- **它是什么**：每个任务独立 0700 沙箱、环境变量白名单、内存/时限熔断、一次性 256-bit 密钥仅驻留内存；结束后 CSPRNG 覆写、删除目录，并在终态路径签发 HMAC 零残留证明（`files`、`bytes`、`manifestDigest`、`keyFingerprint`、`keyZeroized`、`directoryRemoved`、`issuedAt`、`proof`）。
- **它不是什么**：
  - 不是物理销毁证明。APFS 在 SSD 上可能保留 CoW 旧块；证明只说明「目录项已删除、密钥已清零、覆写已执行」。
  - 不是内核级隔离，任何文案不得这样描述。
  - 不是授权凭证：没有路径会凭零残留证明启动或扩大任务。
  - 不防同一 uid 的本地攻击者（其可读进程内存），只防行为异常的任务与磁盘残留。
- `directoryRemoved` 为 `false` 的签名证明是**如实的失败**，不是成功。

## 5. 与 v1.0.3 的关系

本矩阵是 v1.1.0 草案的对外文档；v1.0.3 没有这十个引擎的对外能力表。正式发版时若引擎能力、审批归属或沙箱证明字段发生变化，必须先改本文件再改发行页，避免两处口径漂移。
