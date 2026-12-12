# Changelog

本仓库的变更记录。版本号以 `NodeVersion.current` 为准；本轮为 v1.1.0 的**发布准备草案**，尚未打 Tag。

## [Unreleased — v1.1.0 draft] — 2026-12-12

### Added

- 统一执行协调器：`NodeExecutionCoordinator` 成为唯一执行漏斗，手机、控制台、HTTP、Agent、PAP、Solo 全部经 12 态 `ExecutionTaskRuntime`。
- 节点级零信任决策点：默认拒绝、一次性 HMAC 凭证、nonce/吊销持久化、只读账本 fail-closed。
- 哨兵结构化事件采集：精确 kind 优先、准入先落审计、审计不可写即拒绝；闭锁前预检账本。
- 零命令行首次引导：Keychain 身份、端口自动回退、三档内存建议、5 项零下载能力与 3 个可选模型包、配对 URI/QR。
- PAP v1 跨产品执行面：签名信封、内容无关回调、去重与回调 outbox 持久化。
- Sparkle 2 签名在线自动更新 + 运行时排空守卫（真实线上更新未验证）。
- 守护进程固定标签安装指引：`DaemonInstallGuide` 单一事实源，README、控制台与向导一键复制共用。
- `docs/ENGINE_CAPABILITY_MATRIX.md`、`.github/ISSUE_TEMPLATE/`、`Scripts/verify_pap_interop.sh`。

### Changed

- 内存档位用户口径统一为 `≤ 16 GB` / `17–31 GB` / `≥ 32 GB`，并对照「立即可用（5 项零下载）」与「确认后按需下载（3 个包）」。
- `popopx-chat` 安装来源从可变 `master` 分支改为固定标签 `v1.2.0` + 实测 SHA-256 + `SHA256SUMS.txt` 先校验后执行。
- README 不再发布 tok/s 估算；有实测才写数字。
- 商业许可边界在 README 增加一句话说明（服务与品牌，不是源码）。

### Security

- 沙箱零残留证据 `popopx.sandbox.zero-residue.v1`、四相取消、已验证执行主体、Webhook 密钥迁移 Keychain。
- 控制台 CSP nonce、R-55 审计告警、运行时审批账本。

### Known limits

- 干净 Mac 首启未见证；线上自动更新未验证（R-63）；PAP 跨产品互通与 Mesh 远程插件传输仍为 BLOCKED。
- 本轮无新 Tag、无 Release；`v1.0.3` 保持原位。

## [1.0.3] — 2026-12-04

- Developer ID 签名、公证并装订的发布构建；修复 `hdiutil create` 偶发失败（3 次重试）。
- 发行资产含 `SHA256SUMS.txt`，安装说明按「先校验后运行」组织。
