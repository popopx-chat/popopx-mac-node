//
//  SentinelLockdownPolicy.swift
//  PopopxMacNode — the gate order a `phantom_sentinel` lockdown must pass before
//  it may touch the machine.
//
//  The state machine is pure. `preflight` answers whether a trigger may proceed
//  at all — engine switch, paired allowlist, then the debounce window — and
//  `plan` splits the configured steps into what may run now and what waits for
//  the owner's one-shot approval. The engine executes only what the plan
//  permits, so a refused trigger cannot clear a clipboard "just a little".
//
//  Irreversible steps (`clear_clipboard`, `unmount_volume`) are data or storage
//  the owner cannot undo with one click, so they default to approval-gated. The
//  owner may opt out explicitly with `SentinelConfig.emergencyLocalShortcut`;
//  the receipt records that posture either way.
//

import Foundation

/// One local step a lockdown can perform.
public enum SentinelLockdownAction: String, CaseIterable, Sendable, Hashable {
    case clearClipboard = "clear_clipboard"
    case unmountVolume = "unmount_volume"
    case lockScreen = "lock_screen"
    case sleepDisplay = "sleep_display"

    /// Irreversible: data or storage that does not come back with one click.
    public var isIrreversible: Bool {
        switch self {
        case .clearClipboard, .unmountVolume: return true
        case .lockScreen, .sleepDisplay: return false
        }
    }
}

/// Who asked. A device must be on the paired-key whitelist; the console is the
/// owner at the machine, behind the loopback bearer-token boundary.
public enum SentinelCaller: Sendable, Equatable {
    case pairedDevice(publicKey: String)
    case localConsole

    public var kind: SentinelCallerKind {
        switch self {
        case .pairedDevice: return .pairedDevice
        case .localConsole: return .localConsole
        }
    }
}

public enum SentinelCallerKind: String, Sendable, Equatable {
    case pairedDevice = "paired_device"
    case localConsole = "local_console"
}

/// Why a lockdown trigger was refused before it could act.
public enum SentinelLockdownRefusal: Sendable, Equatable {
    case engineDisabled
    case unpairedSender
    case cooldown(remainingSeconds: Int)
    case approvalInvalid(String)
    case approvalUnavailable
    case auditUnavailable

    public var code: String {
        switch self {
        case .engineDisabled: return "engine_disabled"
        case .unpairedSender: return "unpaired_sender"
        case .cooldown: return "cooldown"
        case .approvalInvalid: return "approval_invalid"
        case .approvalUnavailable: return "approval_unavailable"
        case .auditUnavailable: return "audit_unavailable"
        }
    }

    public var detail: String {
        switch self {
        case .engineDisabled:
            return "Phantom Sentinel 已关闭，锁定指令被拒绝 / the engine is switched off; the lock trigger was refused"
        case .unpairedSender:
            return "调用方不在已配对设备白名单内 / the sender is not on the paired-device whitelist"
        case .cooldown(let seconds):
            return "冷却防抖窗口内重复触发 / repeated trigger inside the \(seconds) s debounce window"
        case .approvalInvalid(let reason):
            return "审批回执无效，未执行任何不可逆动作 / the approval receipt is invalid; no irreversible action ran: \(reason)"
        case .approvalUnavailable:
            return "审批门控不可用，拒绝执行不可逆动作 / the approval gate is not assembled; irreversible actions were refused"
        case .auditUnavailable:
            return "审计账本不可写，拒绝执行锁定 / the lockdown audit ledger is unwritable; the trigger was refused before any step ran"
        }
    }
}

/// What one accepted trigger may do now, and what waits for approval.
public struct SentinelLockdownPlan: Sendable, Equatable {
    public var execute: [SentinelLockdownAction]
    public var deferred: [SentinelLockdownAction]

    public init(execute: [SentinelLockdownAction], deferred: [SentinelLockdownAction]) {
        self.execute = execute
        self.deferred = deferred
    }

    public var needsApproval: Bool { !deferred.isEmpty }
    public var executesIrreversible: Bool { execute.contains(where: \.isIrreversible) }
}

public enum SentinelLockdownPolicy {
    /// The authorization order, as one function so it cannot drift between the
    /// SMP entry point and the console button path:
    /// ① engine explicitly enabled → ② caller on the paired allowlist →
    /// ③ cooldown debounce (skipped only when the owner's approval is being
    /// redeemed — that is consent, not a stray trigger).
    public static func preflight(
        engineEnabled: Bool,
        caller: SentinelCallerKind,
        authenticated: Bool,
        allowlisted: Bool,
        cooldownRemainingSeconds: Int,
        approvalPresented: Bool
    ) -> SentinelLockdownRefusal? {
        guard engineEnabled else { return .engineDisabled }
        switch caller {
        case .pairedDevice:
            guard authenticated, allowlisted else { return .unpairedSender }
        case .localConsole:
            // The console's identity is the per-launch bearer token on the
            // loopback socket; there is no device key to compare.
            break
        }
        if !approvalPresented, cooldownRemainingSeconds > 0 {
            return .cooldown(remainingSeconds: cooldownRemainingSeconds)
        }
        return nil
    }

    /// Splits the configured steps. Reversible protection runs as soon as the
    /// preflight passed; irreversible steps run only under a consumed one-shot
    /// approval or the owner's explicit emergency shortcut.
    public static func plan(
        clipboardClear: Bool,
        unmountTargetCount: Int,
        lockScreen: Bool,
        sleepDisplays: Bool,
        emergencyShortcut: Bool,
        approvalAuthorized: Bool
    ) -> SentinelLockdownPlan {
        var execute: [SentinelLockdownAction] = []
        var deferred: [SentinelLockdownAction] = []
        let irreversibleAllowed = emergencyShortcut || approvalAuthorized
        if clipboardClear {
            if irreversibleAllowed { execute.append(.clearClipboard) } else { deferred.append(.clearClipboard) }
        }
        if unmountTargetCount > 0 {
            if irreversibleAllowed { execute.append(.unmountVolume) } else { deferred.append(.unmountVolume) }
        }
        if lockScreen { execute.append(.lockScreen) }
        if sleepDisplays { execute.append(.sleepDisplay) }
        return SentinelLockdownPlan(execute: execute, deferred: deferred)
    }
}

/// The binding an irreversible lockdown is approved under: one kind for the
/// whole domain, a target naming the exact steps, and a digest that dies if the
/// sentinel configuration is edited between the card and the execution.
public enum SentinelLockdownApproval {
    public static let kind = "sentinel.lockdown"

    public static func target(_ actions: [SentinelLockdownAction]) -> String {
        let names = Set(actions.filter(\.isIrreversible).map(\.rawValue)).sorted()
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    /// Binds the approval to the action set and the *configured* unmount paths.
    /// The resolved volume list is not part of the digest: which removable
    /// disks happen to be mounted at execution time is not something the owner
    /// can meaningfully approve in advance, but a config edit after the card
    /// invalidates the receipt.
    public static func digest(
        actions: [SentinelLockdownAction],
        configuredUnmountPaths: [String]
    ) -> String {
        Digest.sha256Hex(
            "sentinel.lockdown.v1|\(target(actions))|\(configuredUnmountPaths.sorted().joined(separator: "\n"))"
        )
    }
}

/// The `{"approvalId": …, "approvalReceipt": …}` pair a redelivered trigger
/// carries after the owner approved the card on the phone.
public struct SentinelApprovalClaim: Sendable, Equatable {
    public let id: String
    public let receipt: String

    public init?(payload: JSONValue) {
        guard case .object(let fields) = payload else { return nil }
        guard let id = fields["approvalId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let receipt = fields["approvalReceipt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, !receipt.isEmpty else { return nil }
        self.id = String(id.prefix(128))
        self.receipt = String(receipt.prefix(256))
    }
}
