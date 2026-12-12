//
//  SparkleUpdateController.swift
//  PopopxMacNodeApp — the only file that imports Sparkle.
//
//  Sparkle already enforces Ed25519 twice (appcast and archive) against the
//  SUPublicEDKey baked into the bundle. This controller adds the two things
//  Sparkle does not know about:
//
//  * **The drain guard.** Before every relaunch/install it asks whether the
//    execution runtime still has non-terminal tasks and postpones the install
//    until the queue drains (or the owner forces it from the console/menu bar).
//    The delegate callbacks are synchronous, so decisions use a snapshot the
//    one-second drain loop keeps fresh; a snapshot older than two seconds is
//    treated as "not clear" so a stalled loop can only delay an install, never
//    let one interrupt running inference.
//  * **The audit trail.** Checks, downloads, signature rejections, deferrals,
//    releases and forced installs are written through the injected audit sink
//    into the sentinel ledger. A release or a force that cannot be recorded is
//    refused (fail-closed); entering a deferral is best-effort because it is
//    the safe direction.
//
//  Nothing here fabricates a verified online update: `configured` means the
//  feed and key passed validation and the updater started, not that a signed
//  notarized release has ever been fetched.
//

import Foundation
import PopopxMacNode
import Sparkle

@MainActor
final class SparkleUpdateController: NSObject, SPUUpdaterDelegate {
    private let probe: UpdateDrainGuard.Probe
    private let auditSink: (SparkleUpdateAuditEvent) async -> Bool
    private var drainGuard: UpdateDrainGuard?

    private var updaterController: SPUStandardUpdaterController?
    private var updaterStartAttempted = false
    private var config = SparkleUpdateFeedConfig()
    private var validated: SparkleUpdateValidatedConfig?
    private var refusal: SparkleUpdateRefusal?
    private var policy: UpdatePolicy = .manual

    private var latestDrain = UpdateDrainSnapshot.empty
    private var lastDrainRefreshAt: Date?
    private var drainLoop: Task<Void, Never>?

    private var checking = false
    private var lastCheckAt: Date?
    private var lastOutcome: String?
    private var lastError: String?
    private var pendingVersion: String?
    private var foundThisCycle = false

    /// A relaunch Sparkle asked us to postpone. `nil` means no install is
    /// queued behind the drain guard.
    private var pendingInstallHandler: (() -> Void)?

    private var auditTail: [SparkleUpdateAuditEvent] = []
    private static let auditTailLimit = 24
    private static let drainLoopInterval: UInt64 = 1_000_000_000
    private static let drainFreshnessLimit: TimeInterval = 2

    init(
        probe: @escaping UpdateDrainGuard.Probe,
        auditSink: @escaping (SparkleUpdateAuditEvent) async -> Bool
    ) {
        self.probe = probe
        self.auditSink = auditSink
        super.init()
        drainGuard = UpdateDrainGuard(
            probe: { [weak self] in
                guard let self else { return .empty }
                return await self.probe()
            },
            audit: { [weak self] event in
                guard let self else { return false }
                return await self.emit(event)
            }
        )
    }

    deinit {
        drainLoop?.cancel()
    }

    // MARK: - Configure

    func configure(config: SparkleUpdateFeedConfig, policy: UpdatePolicy, checkInterval: TimeInterval) async {
        self.config = config
        self.policy = policy

        let previousRefusal = refusal
        switch config.validate() {
        case let .failure(reason):
            validated = nil
            refusal = reason
            pendingInstallHandler = nil
            updaterController?.updater.automaticallyChecksForUpdates = false
            updaterController?.updater.automaticallyDownloadsUpdates = false
            if previousRefusal != reason {
                _ = await emit(SparkleUpdateAuditEvent(
                    kind: .refused,
                    detail: reason.description,
                    evidence: [
                        "feed_host": config.feedHost,
                        "key_fingerprint": config.keyFingerprint
                    ]
                ))
            }
            refreshDrainCache()
            return
        case let .success(validatedConfig):
            validated = validatedConfig
            refusal = nil
        }

        if updaterController == nil {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: self,
                userDriverDelegate: nil
            )
        }
        guard let updater = updaterController?.updater else { return }

        let interval = max(15 * 60, min(7 * 24 * 3600, checkInterval))
        updater.automaticallyChecksForUpdates = policy.automaticallyChecks
        updater.updateCheckInterval = interval
        // `security_only` and `manual` start with downloads off; the per-item
        // decision happens in didFindValidUpdate once the item (and its
        // critical flag) is known.
        updater.automaticallyDownloadsUpdates = policy == .auto
        if !updaterStartAttempted {
            updaterStartAttempted = true
            do {
                try updater.start()
            } catch {
                lastError = "SPUUpdater.start 失败 / failed to start: \(error.localizedDescription)"
            }
        }
        startDrainLoop()
        refreshDrainCache()
    }

    private func startDrainLoop() {
        guard drainLoop == nil else { return }
        drainLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.drainTick()
                try? await Task.sleep(nanoseconds: Self.drainLoopInterval)
            }
        }
    }

    /// Keeps the synchronous delegate decisions honest: the cache is at most one
    /// interval old, and a stale cache counts as "not clear".
    private func refreshDrainCache() {
        Task { [weak self] in
            guard let self, let drainGuard = self.drainGuard else { return }
            let snapshot = await drainGuard.refresh()
            self.latestDrain = snapshot
            self.lastDrainRefreshAt = Date()
        }
    }

    private func drainIsClearForInstall() -> Bool {
        guard let lastDrainRefreshAt else { return false }
        guard Date().timeIntervalSince(lastDrainRefreshAt) <= Self.drainFreshnessLimit else { return false }
        return latestDrain.isEmpty
    }

    /// Called by the one-second loop. Releases a queued install only through the
    /// guard, so the release audit exists before the handler runs.
    func drainTick() async {
        guard let drainGuard else { return }
        let snapshot = await drainGuard.refresh()
        latestDrain = snapshot
        lastDrainRefreshAt = Date()

        guard let handler = pendingInstallHandler else { return }
        let decision = await drainGuard.evaluate(snapshot: snapshot, pendingVersion: pendingVersion)
        switch decision {
        case .proceed, .proceedForced:
            pendingInstallHandler = nil
            handler()
        case let .deferred(_, reason):
            if reason == UpdateDrainGuard.reasonAuditUnavailable {
                lastError = "审计账本不可写，安装保持推迟 / the audit ledger refused the release; the install stays deferred"
            }
        }
    }

    // MARK: - Verbs

    func check() async -> SparkleUpdateStatus {
        guard validated != nil, let updater = updaterController?.updater else {
            return await status()
        }
        guard updater.canCheckForUpdates else {
            lastOutcome = "busy"
            return await status()
        }
        checking = true
        foundThisCycle = false
        lastOutcome = "checking"
        lastError = nil
        _ = await emit(SparkleUpdateAuditEvent(
            kind: .checkStarted,
            detail: "owner started an update check / 机主发起更新检查",
            evidence: ["policy": policy.rawValue]
        ))
        updater.checkForUpdates()
        return await status()
    }

    func forceInstall() async -> SparkleUpdateStatus {
        guard validated != nil, let drainGuard else { return await status() }
        let armed = await drainGuard.force(pendingVersion: pendingVersion)
        guard armed else {
            lastError = "审计账本不可写，强制安装未生效 / the audit ledger refused the forced install"
            return await status()
        }
        if let handler = pendingInstallHandler {
            _ = await drainGuard.evaluate(snapshot: latestDrain, pendingVersion: pendingVersion)
            pendingInstallHandler = nil
            handler()
        }
        return await status()
    }

    func status() async -> SparkleUpdateStatus {
        let state = await drainGuard?.state()
            ?? UpdateDrainState(snapshot: latestDrain, deferred: false, deferredSince: nil, forcedArmed: false)
        let configured = validated != nil && refusal == nil
        let note: String
        if let refusal {
            note = refusal.description
        } else if !configured {
            note = "签名自动更新尚未装配 / the signed updater is not assembled yet"
        } else {
            note = "Ed25519 校验由 Sparkle 对 bundle 公钥执行；真实签名发布包的线上更新尚未验证 / Ed25519 is enforced by Sparkle against the bundle key; a real signed online release has not been verified"
        }
        return SparkleUpdateStatus(
            assembled: true,
            configured: configured,
            policy: policy.rawValue,
            currentVersion: NodeVersion.current.semanticString,
            bundleVersion: (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "",
            buildSHA: validated?.buildSHA ?? config.buildSHA,
            feedHost: validated?.feedHost ?? config.feedHost,
            keyFingerprint: validated?.keyFingerprint ?? config.keyFingerprint,
            refusal: refusal?.description,
            checking: checking,
            lastCheckAt: lastCheckAt.map { PrivacyStamp.iso($0) },
            lastOutcome: lastOutcome,
            lastError: lastError,
            pendingVersion: pendingVersion,
            installDeferred: pendingInstallHandler != nil || state.deferred,
            deferredSince: state.deferredSince,
            deferredTaskIDs: state.snapshot.taskIDs,
            activeTasks: state.snapshot.blockingCount,
            runningTasks: state.snapshot.running,
            awaitingApprovalTasks: state.snapshot.awaitingApproval,
            forcedInstallArmed: state.forcedArmed,
            auditEvents: auditTail,
            note: note
        )
    }

    // MARK: - Audit

    private func emit(_ event: SparkleUpdateAuditEvent) async -> Bool {
        let wrote = await auditSink(event)
        guard wrote else { return false }
        auditTail.append(event)
        if auditTail.count > Self.auditTailLimit {
            auditTail.removeFirst(auditTail.count - Self.auditTailLimit)
        }
        return true
    }

    private func auditSoon(_ event: SparkleUpdateAuditEvent) {
        Task { [weak self] in
            _ = await self?.emit(event)
        }
    }

    // MARK: - SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        validated?.feedURL.absoluteString
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        pendingVersion = item.displayVersionString
        foundThisCycle = true
        lastOutcome = "found"
        lastCheckAt = Date()
        // Decide silent download per item: `security_only` admits critical items
        // only; `auto` admits everything; `manual` never downloads on its own.
        updater.automaticallyDownloadsUpdates = policy.automaticallyDownloads(criticalUpdate: item.isCriticalUpdate)
        auditSoon(SparkleUpdateAuditEvent(
            kind: .found,
            detail: "verified update \(item.displayVersionString) / 已验签的更新",
            evidence: [
                "version": item.versionString,
                "critical": item.isCriticalUpdate ? "1" : "0",
                "policy": policy.rawValue
            ]
        ))
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        auditSoon(SparkleUpdateAuditEvent(
            kind: .downloadStarted,
            detail: "downloading \(item.displayVersionString) / 开始下载更新包",
            evidence: [
                "version": item.versionString,
                "host": request.url?.host ?? ""
            ]
        ))
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        pendingVersion = item.displayVersionString
        lastOutcome = "downloaded"
        auditSoon(SparkleUpdateAuditEvent(
            kind: .downloadFinished,
            detail: "downloaded \(item.displayVersionString); Sparkle verified its Ed25519 signature / 已下载并完成 Ed25519 验签",
            evidence: ["version": item.versionString]
        ))
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        lastError = error.localizedDescription
        lastOutcome = "download_failed"
        let kind: SparkleUpdateEventKind = Self.isSignatureError(error) ? .signatureRejected : .downloadFailed
        auditSoon(SparkleUpdateAuditEvent(
            kind: kind,
            detail: kind == .signatureRejected
                ? "download refused: Ed25519/signature validation failed / 验签失败，已拒绝更新包"
                : "download failed / 更新包下载失败",
            evidence: [
                "version": item.versionString,
                "domain": (error as NSError).domain,
                "code": "\((error as NSError).code)"
            ]
        ))
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock block: @escaping () -> Void
    ) -> Bool {
        pendingVersion = item.displayVersionString
        guard !drainIsClearForInstall() else {
            pendingInstallHandler = nil
            auditSoon(SparkleUpdateAuditEvent(
                kind: .installScheduled,
                detail: "runtime drained; relaunch proceeds / 活跃任务已排空，放行重启安装",
                evidence: ["version": item.versionString]
            ))
            return false
        }
        pendingInstallHandler = block
        queueDeferralAudit(version: item.versionString)
        return true
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        pendingVersion = item.displayVersionString
        guard !drainIsClearForInstall() else {
            auditSoon(SparkleUpdateAuditEvent(
                kind: .installScheduled,
                detail: "silent update will install on quit; no active tasks / 退出时安装更新；当前无活跃任务",
                evidence: ["version": item.versionString]
            ))
            return false
        }
        // Take control so Sparkle stops its own cycle until the queue drains.
        pendingInstallHandler = immediateInstallHandler
        queueDeferralAudit(version: item.versionString)
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        auditSoon(SparkleUpdateAuditEvent(
            kind: .installScheduled,
            detail: "installing \(item.displayVersionString) / 开始安装更新",
            evidence: ["version": item.versionString]
        ))
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        checking = false
        lastCheckAt = Date()
        if let error {
            let ns = error as NSError
            if Self.isNoUpdateError(ns) {
                lastOutcome = "none"
                lastError = nil
                auditSoon(SparkleUpdateAuditEvent(
                    kind: .noUpdate,
                    detail: "no newer signed release / 没有更新的已签名版本"
                ))
            } else {
                lastOutcome = Self.isSignatureError(error) ? "signature_rejected" : "error"
                lastError = error.localizedDescription
                let kind: SparkleUpdateEventKind = Self.isSignatureError(error) ? .signatureRejected : .checkFailed
                auditSoon(SparkleUpdateAuditEvent(
                    kind: kind,
                    detail: "update cycle failed / 更新检查失败: \(error.localizedDescription)",
                    evidence: ["domain": ns.domain, "code": "\(ns.code)"]
                ))
            }
        } else if foundThisCycle {
            lastOutcome = "found"
            lastError = nil
        } else {
            lastOutcome = "none"
            lastError = nil
        }
        foundThisCycle = false
    }

    private func queueDeferralAudit(version: String) {
        Task { [weak self] in
            guard let self, let drainGuard = self.drainGuard else { return }
            _ = await drainGuard.evaluate(snapshot: self.latestDrain, pendingVersion: version)
        }
    }

    // MARK: - Sparkle error taxonomy

    /// `SUError` raw codes from SUErrors.h: 3001 `SUSignatureError`,
    /// 3002 `SUValidationError`, 1002 `SUAppcastError` (a feed that fails its
    /// Ed25519 check surfaces here).
    private static func isSignatureError(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == "SUSparkleErrorDomain" else { return false }
        return ns.code == 3001 || ns.code == 3002 || ns.code == 1002
    }

    private static func isNoUpdateError(_ error: NSError) -> Bool {
        error.domain == "SUSparkleErrorDomain" && error.code == 1001
    }
}
