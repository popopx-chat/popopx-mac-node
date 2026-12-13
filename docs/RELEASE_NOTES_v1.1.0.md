# RELEASE_NOTES v1.1.0 — 正式发布

- 状态：**已发布**（Annotated tag `v1.1.0`，2026-12-13）。版本三处一致：tag 核心、`NodeVersion.current`、`DEFAULT_VERSION` 均为 `1.1.0`；`CFBundleVersion` 为 6。
- 对照基线：`v1.0.3`（tag 指向 `f0c73e0`，2026-12-04）↔ 本次发版提交（tag `v1.1.0`，2026-12-13）。
- 本文件只记录**已落地且有测试证据**的差异；标「未见证」的项目不得在发行页写成已交付。
- 配套文档：`CHANGELOG.md`、`docs/FEATURE_MATURITY.md`、`docs/ENGINE_CAPABILITY_MATRIX.md`。

## 1. v1.0.3 → v1.1.0 对照

| 领域 | v1.0.3 | v1.1.0（已发布） | 证据 |
| --- | --- | --- | --- |
| 执行入口 | 引擎各自调用，手机 / 控制台 / Agent 路径分散 | `NodeExecutionCoordinator` 成为唯一漏斗：手机 `NODE_CMD`、控制台 invoke/抽屉、HTTP、Agent、PAP、Solo 全部经 12 态 `ExecutionTaskRuntime` | `ExecutionTaskRuntimeTests`、`NodeExecutionCoordinatorTests` |
| 节点级零信任 | 无 | `ZeroTrustDecisionPoint`：默认拒绝；一次性 HMAC 凭证绑定 task+device+operation+resource+expiry+nonce；nonce/吊销持久化跨重启；只读账本 fail-closed | `ZeroTrustDecisionPointTests`（13 项） |
| 哨兵事件与闭锁 | 事件采集未接线 | 结构化事件采集、精确 kind 优先、准入先落审计、审计不可写即拒绝；闭锁前预检账本可写 | `SentinelRulePrecedenceTests`、`SentinelLockdownTests` |
| 首次引导 | 无原生引导，需命令行 | 零点命令首启：Keychain Ed25519 身份、端口 18920 起 20 个回环候选自动回退、三档内存建议、5 项零下载能力与 3 个确认后模型包、配对 URI/QR | `OutOfTheBoxOnboardingTests`（39 项） |
| PAP v1 跨产品执行 | 无 | 签名信封 + 摘要、内容无关回调、`message_id` 去重与回调 outbox 持久化（at-least-once，非 exactly-once） | `PAPWorkerTests`、`PAPDurabilityTests`（7 项） |
| 在线更新 | 手动下载 | Sparkle 2.10.1 + Ed25519 验签；`UpdateDrainGuard` 在非终态任务存在时延迟安装，强制安装需机主确认并先写审计 | `SparkleUpdatePolicyTests`、`UpdateDrainGuardTests`；**真实线上更新未验证（R-63）** |
| 运行时安全 | 基础沙箱 | `popopx.sandbox.zero-residue.v1` HMAC 清除证据、四相取消（SIGTERM/宽限/SIGKILL）、已验证执行主体、Webhook 密钥迁移 Keychain | `EngineCancellationTests`、`VerifiedPrincipalTests`、`SentinelWebhookSecretTests` |
| 控制台运行时可读性 | 仅有原始状态与相位字符串 | 「统一执行运行时」卡新增用户向一句话解释：状态（排队/运行中/待审批）、取消相位（已受理→停止中→已终止）、审批等待计数；模型阶梯改称「引擎模型准入阶梯（逐任务）」并注明不等于机器内存档 | `RuntimeConsolePanelTests`、`ConsoleLocalizationTests` |
| 守护进程安装来源 | 无钉扎的分支裸脚本（内容可变、无校验和） | 固定标签 `v1.2.0` + 本仓库实测 SHA-256 + `SHA256SUMS.txt` 先校验后执行；README、控制台 5 处文案、向导一键复制同源，`DaemonInstallGuide` 为唯一文案源 | `DaemonInstallGuideTests`、README/控制台契约测试 |
| 引擎与治理文档 | 分散在审计报告 | 新增 `ENGINE_CAPABILITY_MATRIX.md`、Issue 模板、商业许可边界一句话 | 本仓库文档 |

本轮验证基线（2026-12-13，`release/v1.1.0` → `main`，发版提交 tag `v1.1.0`）：`NodeVersion.current` 1.1.0 / `DEFAULT_BUILD` 6；全量 `swift test` **executed 1527 / failures 0**；CI 计数门下限 1527；路由 pin **74**（本轮未新增路由）；`shellcheck` 通过（含 `Scripts/verify_pap_interop.sh`；全 `Scripts/` 在 `-S warning` 下无告警）。

## 2. 内存档位与「零下载 / 按需下载」统一口径

全仓用户可见口径统一为三档（与首次引导 `OnboardingComputeTier` 完全一致）：

| 统一内存 | 建议本地文本模型 | 立即可用 | 重型视频 / 模型包 |
| --- | --- | --- | --- |
| `≤ 16 GB` | 3B 级，4-bit | 5 项零下载能力 | 模型包需确认后安装；重型渲染路由至边缘算力共享节点 |
| `17–31 GB` | 7–8B 级，4-bit | 同上 | 短片段本机渲染；更重任务逐任务准入 |
| `≥ 32 GB` | 13–14B 级，6/8-bit | 同上 | 仍逐任务准入；27B 满血权重需要更多可用内存 |

| 立即可用 · 零下载（5） | 确认后按需下载（3） |
| --- | --- |
| 文档文本抽取、图片格式与尺寸处理、系统原生 OCR、语音转写、安全 Solo 动作 | 本地大模型包（Ollama）、LTX 视频渲染权重、媒体工具链（ffmpeg 等） |

> 三档是**引导建议**，不是准入保证。重型模型包仍由控制台的逐模型内存判定按任务裁决，引擎内部保留自己的准入带（`ComputeTier` / `ModelPlan` 行为不变）。README 不再发布 tok/s 估算：没有实验室实测的吞吐数字一律不写。

## 3. 已知限制（发行页必须如实保留）

- **干净 Mac 首启未见证（L3）**：`.dmg` 在从未安装过的 Mac 上的真实首次启动未在本轮记录。
- **线上自动更新未验证（R-63）**：Sparkle 验签与延迟安装有测试，但真实签名公证包的线上更新链路未见证。
- **PAP 跨产品互通仍为 BLOCKED**：解除条件见 `docs/PAP_WORKER.md` §9；当前发现策略是「配置 URL + 钉扎公钥」，没有 mDNS/Bonjour 广播。
- **Mesh 远程插件传输 BLOCKED（R-36 / R-40）**：不提供伪通道。
- **回调语义为 at-least-once**：重投不重跑任务，但不是 exactly-once。
- v1.1.0 为本轮正式发布；v1.0.3 的 tag 与资产保持原位。

## 4. 正式发版执行记录（2026-12-13）

1. [x] 版本三处提升与字面量普查：`NodeVersion.current` 与 `Scripts/build_dmg.sh` 默认版本为 `1.1.0`，`DEFAULT_BUILD` 5 → 6；README×2、`integrations/CONTRACT*.md`、`docs/INTEGRATION_CONTRACT.md` 同步。
2. [x] 全量 `swift test` 1527/0；`ci.yml` 门禁下限 1527；路由 pin 74；`shellcheck` 通过。
3. [ ] 干净 Mac 上的 DMG 首启见证 —— 仍未完成（L3 边界见 §3）。
4. [ ] Sparkle Ed25519 私钥配置与真实线上更新见证 —— 仍未完成（R-63 边界见 §3）。
5. [x] PAP 仓库侧验收（2026-12-12 `--self-check` + 本地回环，记录见 `docs/PAP_WORKER.md` §11）；跨产品状态仍为 BLOCKED，解除需一次有记录的真机对端演练。
6. [x] Annotated tag、签名公证 Release CI、`SHA256SUMS.txt` 校验；发行页正文沿用 `release.yml` 模板并完整保留本文件 §3。
