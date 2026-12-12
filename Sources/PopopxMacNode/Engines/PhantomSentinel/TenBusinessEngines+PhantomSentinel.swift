//
//  TenBusinessEngines+PhantomSentinel.swift
//  PopopxMacNode — Engine 7 · phantom_sentinel, split verbatim out of TenBusinessEngines.swift
//  under P1-01 stage 2. Actor state and shared plumbing stay on the type in
//  TenBusinessEngines.swift; this file carries only this engine's methods.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Engine 7's own failure vocabulary. Every refused trigger funnels through
/// `sentinelRefusal`, so one classified case covers the whole lock funnel.
enum PhantomSentinelError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case lockdownRefused(code: String)

    var category: NodeErrorCategory {
        switch self {
        case .lockdownRefused: return .permission
        }
    }

    var description: String {
        switch self {
        case let .lockdownRefused(code): return "phantom_sentinel: lockdown refused (\(code))"
        }
    }
}

extension TenBusinessEngines {
    // MARK: - Engine 7 · phantom_sentinel

    /// The deterministic lockdown, behind the full gate stack.
    ///
    /// Contract, restated in code: no model, no model-shaped await, no
    /// `URLSession AI` call, nothing that can block on inference. Every step here
    /// is a fixed sequence of local syscalls with a bounded timeout, and the whole
    /// function is designed to finish in well under a second even when the webhook
    /// endpoint is a black hole (1.5 s ceiling). User-visible text from the wire is
    /// only ever used as an opaque trigger label — it is never interpolated into a
    /// shell command, and `osascript` is not used at all, because AppleScript
    /// string interpolation from a remote message is a code-execution path.
    ///
    /// Authorization order, enforced here and only here so `execute` and `invoke`
    /// cannot drift apart:
    ///
    ///   ① the engine is explicitly enabled (settings document, not the ledger);
    ///   ② the caller is on the paired-device whitelist (the console is the
    ///      owner at the machine behind the loopback bearer token);
    ///   ③ the cooldown debounce — skipped only when the owner's one-shot
    ///      approval is being redeemed, because that is consent, not a stray
    ///      trigger;
    ///   ④ irreversible steps (`clear_clipboard`, `unmount_volume`) run only
    ///      under a consumed one-shot approval or the owner's explicit
    ///      emergency shortcut. Otherwise they are deferred and a card is minted.
    ///
    /// A refused trigger touches nothing: no clipboard, no volume, no webhook,
    /// no ledger row, no debounce arm.
    func performSentinelLockdown(
        _ request: SentinelLockdownInvocation,
        document: NodeSettings
    ) async -> CommandResult {
        let watch = Stopwatch()
        var steps: [StepTiming] = []
        let label = String(request.trigger.prefix(24))
        let config = document.sentinel
        let startedAt = Date()
        let cooldownRemaining = Self.sentinelCooldownRemaining(
            lastLockAt: config.lastLockAt,
            cooldownSeconds: config.cooldownSeconds,
            now: startedAt
        )
        let claim = SentinelApprovalClaim(payload: request.payload)

        // ① Engine switch. Read from the document on every trigger so a switch
        //    flipped in the console takes effect before the next press.
        guard document.isEnabled(.phantomSentinel) else {
            return await sentinelRefusal(.engineDisabled, request: request, cooldownRemaining: cooldownRemaining)
        }
        // ② Paired-device whitelist. The provider is asked on every trigger; a
        //    missing provider fails closed instead of trusting `authenticated`.
        var allowlisted = true
        if case .pairedDevice(let publicKey) = request.caller {
            if let provider = pairedDeviceAllowlist {
                allowlisted = await provider(publicKey)
            } else {
                allowlisted = false
            }
        }
        if let refusal = SentinelLockdownPolicy.preflight(
            engineEnabled: true,
            caller: request.caller.kind,
            authenticated: request.authenticated,
            allowlisted: allowlisted,
            cooldownRemainingSeconds: Int(cooldownRemaining.rounded(.up)),
            approvalPresented: claim != nil
        ) {
            return await sentinelRefusal(refusal, request: request, cooldownRemaining: cooldownRemaining)
        }

        let targets = await sentinelUnmountTargets(configured: config.unmountPaths)
        let configuredIrreversible: [SentinelLockdownAction] =
            (config.clipboardClear ? [.clearClipboard] : []) + (targets.isEmpty ? [] : [.unmountVolume])

        // ③b Redeem the owner's approval, if one was carried in. A presented-
        //     and-invalid receipt refuses the whole trigger; it never degrades
        //     into "execute the reversible half and hope".
        var authorization: OneShotAuthorization?
        if let claim, !configuredIrreversible.isEmpty, !config.emergencyLocalShortcut {
            guard let approvalGate = sentinelApprovalGate else {
                return await sentinelRefusal(.approvalUnavailable, request: request, cooldownRemaining: cooldownRemaining)
            }
            do {
                authorization = try await approvalGate.authorize(
                    id: claim.id,
                    receipt: claim.receipt,
                    kind: SentinelLockdownApproval.kind,
                    target: SentinelLockdownApproval.target(configuredIrreversible),
                    digest: SentinelLockdownApproval.digest(
                        actions: configuredIrreversible,
                        configuredUnmountPaths: config.unmountPaths
                    )
                )
            } catch {
                let detail = (error as? OneShotApprovalError)?.description ?? String(describing: error)
                return await sentinelRefusal(.approvalInvalid(detail), request: request, cooldownRemaining: cooldownRemaining)
            }
        }

        let plan = SentinelLockdownPolicy.plan(
            clipboardClear: config.clipboardClear,
            unmountTargetCount: targets.count,
            lockScreen: config.lockScreen,
            sleepDisplays: config.sleepDisplays,
            emergencyShortcut: config.emergencyLocalShortcut,
            approvalAuthorized: authorization != nil
        )

        // ③d Fail closed on an unwritable audit sink. The receipt is the only
        //     evidence this trigger will leave; a lockdown that cannot be
        //     recorded must not touch the clipboard or a volume, and it must
        //     not mint an approval card for steps it could never record. The
        //     probe rewrites the current rows, so a healthy ledger is
        //     content-identical after it.
        guard ENGFiles.writeJSON(readLockdownLedger(limit: 200), to: lockdownLedgerURL) else {
            return await sentinelRefusal(
                .auditUnavailable,
                request: request,
                cooldownRemaining: cooldownRemaining
            )
        }

        // ③c The card the owner approves on the phone. Only irreversible steps
        //     are deferred, so a card is minted only when one exists.
        var approvalError: String?
        var pendingApprovalID: String?
        if plan.needsApproval, let approvalGate = sentinelApprovalGate {
            do {
                let ticket = try await approvalGate.request(
                    kind: SentinelLockdownApproval.kind,
                    target: SentinelLockdownApproval.target(plan.deferred),
                    digest: SentinelLockdownApproval.digest(
                        actions: plan.deferred,
                        configuredUnmountPaths: config.unmountPaths
                    ),
                    title: "哨兵闭锁审批 · Phantom Sentinel lockdown",
                    detail: "不可逆动作等待主人一次性批准 / irreversible lockdown steps await the owner's one-shot approval\n触发 / trigger: \(label)\n动作 / actions: \(SentinelLockdownApproval.target(plan.deferred))"
                )
                pendingApprovalID = ticket.id
            } catch {
                approvalError = (error as? OneShotApprovalError)?.description ?? String(describing: error)
            }
        } else if plan.needsApproval {
            approvalError = SentinelLockdownRefusal.approvalUnavailable.detail
        }

        // 1. Clipboard. MainActor hop because NSPasteboard is main-thread only;
        //    this is the one await in the path that touches AppKit, and it is a
        //    synchronous AppKit call with no I/O.
        var clipboardCleared = false
        #if canImport(AppKit)
        if plan.execute.contains(.clearClipboard) {
            clipboardCleared = await MainActor.run {
                // clearContents returns the pasteboard change count, not a
                // success flag; the call itself has no failure path.
                _ = NSPasteboard.general.clearContents()
                return true
            }
        }
        #endif
        steps.append(StepTiming(
            name: "clipboard",
            milliseconds: watch.elapsedMs,
            outcome: clipboardCleared
                ? "cleared"
                : (plan.deferred.contains(.clearClipboard) ? "deferred: approval required" : "skipped/refused")
        ))

        // 2. Unmount the configured (or any removable) external volumes — only
        //    when the plan permits it.
        var unmounted: [String] = []
        var mountFailures: [String] = []
        if plan.execute.contains(.unmountVolume) {
            for target in targets {
                let outcome = await unmount(volume: target)
                if outcome.unmounted {
                    unmounted.append(target.mount)
                } else {
                    mountFailures.append("\(target.mount): \(outcome.note)")
                }
            }
        }
        steps.append(StepTiming(
            name: "unmount",
            milliseconds: watch.elapsedMs,
            outcome: plan.deferred.contains(.unmountVolume)
                ? "deferred: approval required (\(targets.count) target(s))"
                : "\(unmounted.count) down, \(mountFailures.count) failed of \(targets.count)"
        ))

        // 3. Home-automation / presence webhook, signed, best effort.
        let webhook = await postLockdownWebhook(config: config, trigger: label)
        steps.append(StepTiming(name: "webhook", milliseconds: watch.elapsedMs, outcome: webhook.outcome))

        // 4. Displays, then the screen lock. Both are fixed argument vectors to
        //    absolute launch paths; the trigger text never reaches them.
        var displaysSlept = false
        if plan.execute.contains(.sleepDisplay), FileManager.default.isExecutableFile(atPath: "/usr/bin/pmset") {
            displaysSlept = await Shell.runAbsolute(launchPath: "/usr/bin/pmset", ["displaysleepnow"], timeout: 4).succeeded
            steps.append(StepTiming(name: "displays", milliseconds: watch.elapsedMs, outcome: displaysSlept ? "slept" : "rejected"))
        }
        var screenLocked = false
        if plan.execute.contains(.lockScreen) {
            let cgSession = "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession"
            if FileManager.default.isExecutableFile(atPath: cgSession) {
                screenLocked = await Shell.runAbsolute(launchPath: cgSession, ["-suspend"], timeout: 6).succeeded
            }
            steps.append(StepTiming(name: "screen", milliseconds: watch.elapsedMs, outcome: screenLocked ? "locked" : "CGSession unavailable"))
        }

        // The trigger was accepted: it arms the debounce and leaves a receipt,
        // including the irreversible steps it withheld and why.
        let elapsed = watch.elapsedMs
        let receipt = LockdownReceipt(
            trigger: label,
            clipboardCleared: clipboardCleared,
            unmounted: unmounted,
            mountFailures: mountFailures,
            screenLocked: screenLocked,
            displaysSlept: displaysSlept,
            webhookStatus: webhook.status,
            webhookTarget: webhook.target,
            elapsedMs: elapsed,
            modelInvolved: false,
            triggeredAt: startedAt,
            caller: request.caller.kind.rawValue,
            deferredActions: plan.deferred.map(\.rawValue),
            approvalID: authorization?.id,
            emergencyShortcut: config.emergencyLocalShortcut
        )
        var ledger = readLockdownLedger(limit: 200)
        ledger.append(receipt)
        let receiptPersisted = ENGFiles.writeJSON(Array(ledger.suffix(200)), to: lockdownLedgerURL)
        await settings.mutate { document in
            document.sentinel.lastLockAt = startedAt
        }
        if plan.executesIrreversible, let approvalGate = sentinelApprovalGate {
            // Whatever earlier cards are still pending must not authorize a
            // second destructive sweep after this one.
            _ = await approvalGate.cancelPending(kindPrefix: SentinelLockdownApproval.kind)
        }

        let timings = steps.map { "\($0.name) \($0.milliseconds) ms (\($0.outcome))" }.joined(separator: " · ")
        let deferredLine = plan.deferred.isEmpty
            ? ""
            : "\n⏸ 已暂缓 Deferred (需要手机一次性审批 / needs a one-shot phone approval): \(plan.deferred.map(\.rawValue).joined(separator: ", "))"
                + (approvalError.map { "\n   ⚠︎ \($0)" } ?? "")
        let body = """
        触发 Trigger: \(label) — 状态机直达，无大模型参与 (deterministic path, 0 model calls)
        来源 Caller: \(request.caller.kind.rawValue)
        总耗时 Elapsed: \(elapsed) ms

        1. 剪贴板 Clipboard: \(clipboardCleared ? "已清空 cleared" : (plan.deferred.contains(.clearClipboard) ? "已暂缓 deferred — 等待审批 approval required" : "按设置跳过 skipped by config"))
        2. 卸载 Unmounted: \(plan.deferred.contains(.unmountVolume) ? "已暂缓 deferred — 等待审批 approval required" : (unmounted.isEmpty ? (targets.isEmpty ? "无外部卷 none mounted" : "无成功 none succeeded") : unmounted.joined(separator: ", ")))
        \(mountFailures.isEmpty ? "" : "   失败 Failed: " + mountFailures.joined(separator: "; "))
        3. 通知 Webhook: \(webhook.outcome)
        4. 屏幕 Screen: \(plan.execute.contains(.lockScreen) ? (screenLocked ? "已锁定 locked" : "锁定命令未成功 — CGSession not found on this macOS") : "按设置跳过 skipped by config")\(displaysSlept ? " + 显示器睡眠 displays slept" : "")
        \(deferredLine)
        计时 Timings: \(timings)
        审计 Receipt \(receiptPersisted
            ? "appended to ledger/lockdown.json (\(ledger.count) rows)."
            : "COULD NOT BE PERSISTED — the preflight write succeeded but the final write failed; treat this run as evidence-incomplete.")
        """
        let acted = clipboardCleared || screenLocked || !unmounted.isEmpty || displaysSlept
        var metrics: [String: JSONValue] = [
            "elapsedMs": .int(elapsed),
            "clipboardCleared": .bool(clipboardCleared),
            "unmounted": .int(unmounted.count),
            "mountFailures": .int(mountFailures.count),
            "screenLocked": .bool(screenLocked),
            "displaysSlept": .bool(displaysSlept),
            "webhookStatus": webhook.status.map { JSONValue.int($0) } ?? .null,
            "modelInvolved": .bool(false),
            "steps": .int(steps.count),
            "accepted": .bool(true),
            "executed": .bool(acted),
            "receiptPersisted": .bool(receiptPersisted),
            "caller": .string(request.caller.kind.rawValue),
            "approvalRequired": .bool(plan.needsApproval),
            "deferredActions": .int(plan.deferred.count),
            "emergencyShortcut": .bool(config.emergencyLocalShortcut)
        ]
        if let authorization {
            metrics["approvalID"] = .string(authorization.id)
        }
        if let pendingApprovalID {
            metrics["approvalTicketID"] = .string(pendingApprovalID)
        }
        if let approvalError {
            metrics["approvalError"] = .string(approvalError)
        }
        return CommandResult(
            commandID: request.commandID,
            engine: .phantomSentinel,
            ok: acted,
            headline: acted
                ? "🔒 全面静默 · lockdown in \(elapsed) ms" + (plan.needsApproval ? " · 不可逆动作待审批 destructive steps deferred" : "")
                : (plan.needsApproval
                    ? "🔒 已锁定部分动作，不可逆动作待审批 · reversible steps only; destructive steps await approval"
                    : "🔒 静默失败 · lockdown performed no action"),
            body: acted || plan.needsApproval ? body : body + "\n\nNothing was disabled: check that this node is allowed to control the clipboard and that the screen-lock helper exists on this macOS build.",
            metrics: metrics
        )
    }

    /// Seconds left in the anti-repeat window. Shared by the trigger path and the
    /// status card so the number the owner reads is the number the gate enforces.
    static func sentinelCooldownRemaining(
        lastLockAt: Date?,
        cooldownSeconds: Int,
        now: Date = Date()
    ) -> TimeInterval {
        guard let lastLockAt else { return 0 }
        return max(0, TimeInterval(max(0, cooldownSeconds)) - now.timeIntervalSince(lastLockAt))
    }

    /// One refused trigger, uniform for both entry points. Writes no ledger row
    /// and arms no debounce: a refusal must not look like an execution in the
    /// audit trail, and it must not let a probing sender mask a real panic.
    func sentinelRefusal(
        _ refusal: SentinelLockdownRefusal,
        request: SentinelLockdownInvocation,
        cooldownRemaining: TimeInterval
    ) async -> CommandResult {
        await emit(
            .sentinel,
            "⛔ 哨兵闭锁被拒绝 / lockdown refused · \(refusal.code)",
            level: .warning,
            payload: [
                "refusal": .string(refusal.code),
                "caller": .string(request.caller.kind.rawValue),
                "triggerHash": .string(Digest.short(Data(request.trigger.utf8), length: 6)),
                "cooldownRemainingMs": .int(Int((cooldownRemaining * 1000).rounded()))
            ]
        )
        var metrics: [String: JSONValue] = [
            "refusal": .string(refusal.code),
            "accepted": .bool(false),
            "executed": .bool(false),
            "caller": .string(request.caller.kind.rawValue),
            "modelInvolved": .bool(false),
            "cooldownRemainingMs": .int(Int((cooldownRemaining * 1000).rounded())),
            "errorCategory": .string(PhantomSentinelError.lockdownRefused(code: refusal.code).category.rawValue)
        ]
        if case .cooldown(let seconds) = refusal {
            metrics["cooldownSeconds"] = .int(seconds)
        }
        return CommandResult(
            commandID: request.commandID,
            engine: .phantomSentinel,
            ok: false,
            deterministic: true,
            headline: "⛔ 锁定被拒绝 · lockdown refused (\(refusal.code))",
            body: refusal.detail + "\n未执行任何动作，也未写入回执 / nothing was executed and no receipt was written.",
            metrics: metrics
        )
    }

    /// Sentinel status without touching a model: config, mounted volumes, ledger.
    func sentinelStatus(document: NodeSettings, commandID: String?) async -> CommandResult {
        let volumes = await sentinelUnmountTargets(configured: [])
        let ledger = readLockdownLedger(limit: 5)
        let webhookConfigured = !document.sentinel.webhookURL.isEmpty
        let signed = webhookConfigured && !resolvedWebhookSecret(document.sentinel).isEmpty
        let cooldownRemaining = Self.sentinelCooldownRemaining(
            lastLockAt: document.sentinel.lastLockAt,
            cooldownSeconds: document.sentinel.cooldownSeconds
        )
        let gateAttached = sentinelApprovalGate != nil
        let irreversibleConfigured = document.sentinel.clipboardClear || !document.sentinel.unmountPaths.isEmpty
        let irreversiblePosture = document.sentinel.emergencyLocalShortcut
            ? "本机紧急快捷 已启用 / local emergency shortcut ENABLED"
            : (gateAttached
                ? "需手机端一次性审批 / one-shot phone approval required"
                : "审批通道未接入，不可逆动作一律推迟 / approval gate not wired — destructive steps deferred")
        return CommandResult(
            commandID: commandID,
            engine: .phantomSentinel,
            ok: true,
            headline: "哨兵就绪 · sentinel armed, \(ledger.count) recent lockdown(s)",
            body: """
            触发词 Triggers: \(document.sentinel.triggerPhrases.joined(separator: ", "))
            动作 Actions: clipboard \(document.sentinel.clipboardClear ? "clear" : "leave"), unmount \(document.sentinel.unmountPaths.isEmpty ? "removable volumes" : document.sentinel.unmountPaths.joined(separator: ", ")), lock \(document.sentinel.lockScreen ? "yes" : "no"), displays \(document.sentinel.sleepDisplays ? "sleep" : "leave")
            风险分级 Gating: reversible steps run after switch + allowlist + \(document.sentinel.cooldownSeconds)s cooldown; destructive steps → \(irreversiblePosture)
            冷却 Cooldown: \(document.sentinel.cooldownSeconds)s, remaining \(Int(cooldownRemaining.rounded()))s
            网络 Webhook: \(webhookConfigured ? (signed ? "configured + HMAC-SHA256 signing" : "configured but UNSIGNED — set webhookSecret so the receiver can reject replays") : "not configured (skipped cleanly)")
            上次 Last lock: \(document.sentinel.lastLockAt?.ppxISO8601 ?? "never")
            可卸载 volumes now: \(volumes.isEmpty ? "none mounted" : volumes.map { $0.mount }.joined(separator: ", "))

            最近 Recent:
            \(ledger.isEmpty ? "—" : ledger.reversed().map { "· \($0.triggeredAt.ppxISO8601) \($0.trigger) by \($0.caller ?? "legacy") in \($0.elapsedMs) ms (clipboard \($0.clipboardCleared ? "ok" : "no"), unmounted \($0.unmounted.count), screen \($0.screenLocked ? "locked" : "as-is")\(($0.deferredActions?.isEmpty == false) ? ", deferred \($0.deferredActions!.joined(separator: "+"))" : "")" }.joined(separator: "\n"))
            """,
            metrics: [
                "triggerPhrases": .int(document.sentinel.triggerPhrases.count),
                "clipboardClear": .bool(document.sentinel.clipboardClear),
                "lockScreen": .bool(document.sentinel.lockScreen),
                "unmountPaths": .int(document.sentinel.unmountPaths.count),
                "webhookConfigured": .bool(webhookConfigured),
                "webhookSigned": .bool(signed),
                "mountedTargets": .int(volumes.count),
                "recentLockdowns": .int(ledger.count),
                "cooldownSeconds": .int(document.sentinel.cooldownSeconds),
                "cooldownRemainingSeconds": .int(Int(cooldownRemaining.rounded())),
                "emergencyLocalShortcut": .bool(document.sentinel.emergencyLocalShortcut),
                "approvalGateAttached": .bool(gateAttached),
                "irreversibleConfigured": .bool(irreversibleConfigured),
                "irreversibleRequiresApproval": .bool(irreversibleConfigured && !document.sentinel.emergencyLocalShortcut),
                "modelInvolved": .bool(false)
            ]
        )
    }

    /// The effective webhook signing secret. A value still present in the
    /// settings document wins (rollback, un-migrated install, or a bare run);
    /// otherwise the store fills in what migration moved into the Keychain.
    /// An empty result is honest: the webhook is sent marked `unsigned`.
    func resolvedWebhookSecret(_ config: SentinelConfig) -> String {
        if !config.webhookSecret.isEmpty { return config.webhookSecret }
        return sentinelSecrets?.secret(for: SentinelWebhookSecret.reference) ?? ""
    }

    /// Volumes to unmount: exactly the configured ones when given, otherwise any
    /// removable/ejectable volume. The boot volume is never a target, and a
    /// configured path that resolves to `/` is dropped rather than trusted.
    func sentinelUnmountTargets(configured: [String]) async -> [Volume] {
        let mounted = await mountedVolumes()
        guard !configured.isEmpty else {
            return mounted.filter { $0.removable }
        }
        let requested = Set(configured.compactMap { path -> String? in
            guard let url = AppPaths.resolve(userPath: path) else { return nil }
            return url.standardizedFileURL.path
        })
        return mounted.filter { candidate in
            requested.contains { root in
                candidate.mount == root || candidate.mount.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            }
        }
    }

    /// Every currently mounted volume except the boot volume.
    ///
    /// `diskutil info -all -plist` parsed with `PropertyListSerialization`, one
    /// subprocess for the whole table. Reading the plist instead of scraping
    /// `diskutil list` output matters twice over: volume names carry spaces and
    /// non-ASCII text, and the lockdown path may not spend a second subprocess per
    /// disk. If `diskutil` is missing, the fallback enumerates `/Volumes` from
    /// `FileManager`, which needs no subprocess at all.
    func mountedVolumes() async -> [Volume] {
        if Shell.isPresent("diskutil") {
            let listing = await Shell.run("diskutil", ["info", "-all", "-plist"], timeout: 4)
            if listing.succeeded, let data = listing.stdout.data(using: .utf8),
               let table = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [[String: Any]] {
                var volumes: [Volume] = []
                for info in table {
                    guard let mount = info["MountPoint"] as? String, !mount.isEmpty, mount != "/" else { continue }
                    let device = (info["DeviceIdentifier"] as? String) ?? ""
                    let name = (info["VolumeName"] as? String) ?? (info["MediaName"] as? String) ?? device
                    let removable = (info["Removable"] as? Bool) ?? (info["Ejectable"] as? Bool) ?? false
                    volumes.append(Volume(device: device, mount: mount, name: name, removable: removable))
                }
                if !volumes.isEmpty { return volumes }
            }
        }
        let root = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        let entries = (try? AppPaths.fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return entries.compactMap { url -> Volume? in
            // The boot volume shows up here as a firmlink back to `/`; comparing
            // the resolved path is what keeps a panic button from unmounting the
            // running system.
            let resolved = url.resolvingSymlinksInPath().path
            guard resolved != "/", resolved.hasPrefix("/Volumes/") || !resolved.hasPrefix("/") else { return nil }
            return Volume(device: "", mount: url.path, name: url.lastPathComponent, removable: true)
        }
    }

    /// Unmount, then a whole-disk eject only if the volume-level unmount was
    /// refused. Never uses `force`: a forced unmount mid-write is how you corrupt
    /// somebody's archive during a panic button press.
    func unmount(volume: Volume) async -> (unmounted: Bool, note: String) {
        guard volume.mount != "/" else { return (false, "refused: boot volume") }
        guard Shell.isPresent("diskutil") else { return (false, "diskutil not available") }
        let first = await Shell.run("diskutil", ["unmount", volume.mount], timeout: 12)
        if first.succeeded {
            return (true, "unmounted")
        }
        guard !volume.device.isEmpty else {
            return (false, String(first.combinedOutput.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let second = await Shell.run("diskutil", ["unmountDisk", volume.device], timeout: 12)
        if second.succeeded {
            return (true, "ejected via unmountDisk")
        }
        return (false, String(second.combinedOutput.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Timestamped, HMAC-signed webhook POST.
    ///
    /// Signature is `HMAC-SHA256(secret, "<timestamp>.<sha256(body)>")`, sent as
    /// `X-PPX-Signature` with `X-PPX-Timestamp`, so the receiver can recompute the
    /// digest of the exact bytes it got and reject a replay once the timestamp
    /// window expires. This is a plain HTTPS POST to an address the owner typed —
    /// it is not a model call and it is capped at 1.5 seconds so a dead home
    /// automation box cannot delay a lockdown.
    func postLockdownWebhook(config: SentinelConfig, trigger: String) async -> (status: Int?, target: String?, outcome: String, elapsedMs: Int) {
        guard !config.webhookURL.isEmpty else {
            return (nil, nil, "not configured — skipped cleanly", 0)
        }
        let timestamp = Int(Date().timeIntervalSince1970)
        let payload: [String: JSONValue] = [
            "event": .string("popopx.lockdown"),
            "trigger": .string(trigger),
            "at": .string(Date().ppxISO8601),
            "timestamp": .int(timestamp),
            "clipboard": .bool(config.clipboardClear),
            "unmountTargets": .int(config.unmountPaths.count),
            "deterministic": .bool(true)
        ]
        guard let body = NodeJSON.encodeLine(payload) else {
            return (nil, nil, "payload encoding failed", 0)
        }
        var headers = ["X-PPX-Timestamp": String(timestamp)]
        let secret = resolvedWebhookSecret(config)
        if secret.isEmpty {
            headers["X-PPX-Signature"] = "unsigned"
        } else {
            let mac = HMAC<SHA256>.authenticationCode(
                for: Data("\(timestamp).\(Digest.sha256Hex(body))".utf8),
                using: SymmetricKey(data: Data(secret.utf8))
            )
            headers["X-PPX-Signature"] = "t=\(timestamp),v1=" + mac.map { String(format: "%02x", $0) }.joined()
        }
        let watch = Stopwatch()
        let response = await ENGNet.post(config.webhookURL, body: body, headers: headers, timeout: 1.5)
        let elapsed = watch.elapsedMs
        let host = ENGNet.url(config.webhookURL)?.host ?? "?"
        switch response {
        case .success(let result):
            return (result.status, host, "POST \(host) → \(result.status) in \(elapsed) ms", elapsed)
        case .failure(let error):
            return (nil, host, "POST \(host) failed: \(error) (after \(elapsed) ms)", elapsed)
        }
    }

    /// Lockdown ledger read, also used by the console's history card.
    func readLockdownLedger(limit: Int) -> [LockdownReceipt] {
        ENGFiles.readJSON([LockdownReceipt].self, at: lockdownLedgerURL)
            .map { Array($0.suffix(max(1, limit))) } ?? []
    }

    /// Vault ledger read for the console card.
    func readVaultLedger(limit: Int) -> [TimelockEnvelope] {
        ENGFiles.readJSON([TimelockEnvelope].self, at: vaultLedgerURL)
            .map { Array($0.suffix(max(1, limit))) } ?? []
    }

    /// Rebuilds an `AES.GCM.SealedBox` from the `combined` container written to
    /// disk. `combined` is nonce ‖ ciphertext ‖ tag, so the split is fixed-length
    /// and needs no framing of its own.
    static func gcmBox(_ combined: Data) -> AES.GCM.SealedBox? {
        guard combined.count > 28 else { return nil }
        let nonce = combined.subdata(in: 0..<12)
        let tag = combined.subdata(in: (combined.count - 16)..<combined.count)
        let ciphertext = combined.subdata(in: 12..<(combined.count - 16))
        return try? AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
    }

}
