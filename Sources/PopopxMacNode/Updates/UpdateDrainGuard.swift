//
//  UpdateDrainGuard.swift
//  PopopxMacNode — defer the Sparkle relaunch until the execution runtime drains.
//
//  Replacing the app bundle and relaunching kills whatever the node is doing;
//  model inference (MLX/Ollama) cannot be physically interrupted, so a restart
//  mid-run burns the whole task. The guard therefore asks one question before
//  every install/relaunch: are there non-terminal execution tasks?
//
//  * Any active task defers the install. `running` and `awaitingApproval` are
//    reported separately because they are the brief's named cases; every other
//    non-terminal state (queued, ready, cancelling, …) blocks too — "the queue
//    drained" means no active records, not two of them.
//  * The deferral and the release are audited once per transition. A ledger
//    that cannot be written fails the *release* closed: the install stays
//    deferred and the console says why, because an unrecorded relaunch is
//    exactly the action the audit trail exists for. Entering the deferral (the
//    safe direction) never depends on the ledger.
//  * A forced install (owner's explicit confirmation) is also audited first;
//    if the ledger refuses, the force is not armed and the refusal is surfaced.
//
//  The guard is a pure actor over an injected probe and audit closure, so the
//  deferral rules are unit-testable without Sparkle, a runtime or a ledger.
//

import Foundation

/// One observation of the execution runtime. Counts describe non-terminal
/// records; `taskIDs` is capped by the caller's probe so the audit row and the
/// console card stay small.
public struct UpdateDrainSnapshot: Codable, Sendable, Equatable {
    public var running: Int
    public var awaitingApproval: Int
    public var otherActive: Int
    public var taskIDs: [String]

    public init(running: Int = 0, awaitingApproval: Int = 0, otherActive: Int = 0, taskIDs: [String] = []) {
        self.running = running
        self.awaitingApproval = awaitingApproval
        self.otherActive = otherActive
        self.taskIDs = taskIDs
    }

    public static let empty = UpdateDrainSnapshot()

    public var blockingCount: Int { running + awaitingApproval + otherActive }
    public var isEmpty: Bool { blockingCount == 0 }

    public var summary: String {
        "running=\(running) awaitingApproval=\(awaitingApproval) otherActive=\(otherActive)"
    }
}

public enum UpdateDrainDecision: Sendable, Equatable {
    case proceed
    case proceedForced
    case deferred(blockingCount: Int, reason: String)
}

public struct UpdateDrainState: Codable, Sendable, Equatable {
    public var snapshot: UpdateDrainSnapshot
    public var deferred: Bool
    public var deferredSince: String?
    public var forcedArmed: Bool

    public init(snapshot: UpdateDrainSnapshot, deferred: Bool, deferredSince: String?, forcedArmed: Bool) {
        self.snapshot = snapshot
        self.deferred = deferred
        self.deferredSince = deferredSince
        self.forcedArmed = forcedArmed
    }
}

public actor UpdateDrainGuard {
    public typealias Probe = @Sendable () async -> UpdateDrainSnapshot
    /// Returns `true` only when the event reached the audit stream (or an
    /// auditor that accepted it). `false` is a refused write.
    public typealias Audit = @Sendable (SparkleUpdateAuditEvent) async -> Bool

    public static let reasonActiveTasks = "active_tasks"
    public static let reasonAuditUnavailable = "audit_ledger_unavailable"

    private let probe: Probe
    private let audit: Audit
    private let clock: @Sendable () -> Date
    private var latest = UpdateDrainSnapshot.empty
    private var deferred = false
    private var deferredSince: Date?
    private var forcedArmed = false

    public init(
        probe: @escaping Probe,
        audit: @escaping Audit,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.probe = probe
        self.audit = audit
        self.clock = clock
    }

    @discardableResult
    public func refresh() async -> UpdateDrainSnapshot {
        latest = await probe()
        return latest
    }

    public func state() -> UpdateDrainState {
        UpdateDrainState(
            snapshot: latest,
            deferred: deferred,
            deferredSince: deferredSince.map { PrivacyStamp.iso($0) },
            forcedArmed: forcedArmed
        )
    }

    /// Arms a forced install. Fail-closed: `false` means the force audit could
    /// not be written, so the override was not granted.
    @discardableResult
    public func force(pendingVersion: String? = nil) async -> Bool {
        let wrote = await audit(SparkleUpdateAuditEvent(
            at: PrivacyStamp.iso(clock()),
            kind: .installForced,
            detail: "owner forced the update install / 机主强制安装更新",
            evidence: [
                "pending_version": pendingVersion ?? "",
                "blocking": "\(latest.blockingCount)",
                "task_ids": latest.taskIDs.joined(separator: ",")
            ]
        ))
        guard wrote else { return false }
        forcedArmed = true
        return true
    }

    /// Probes the runtime anew and decides. The Sparkle delegate is synchronous
    /// on the main actor, so it uses the overload below with a cached snapshot;
    /// the app's tick loop uses this one to keep that cache fresh.
    public func evaluate(pendingVersion: String? = nil) async -> UpdateDrainDecision {
        let snapshot = await refresh()
        return await evaluate(snapshot: snapshot, pendingVersion: pendingVersion)
    }

    /// Decides against an already-observed snapshot.
    public func evaluate(snapshot: UpdateDrainSnapshot, pendingVersion: String? = nil) async -> UpdateDrainDecision {
        latest = snapshot

        if forcedArmed {
            forcedArmed = false
            deferred = false
            deferredSince = nil
            return .proceedForced
        }

        guard snapshot.isEmpty else {
            if !deferred {
                // Entering the deferral is the safe direction: audit best-effort,
                // never let a broken ledger turn a deferral into an install.
                _ = await audit(SparkleUpdateAuditEvent(
                    at: PrivacyStamp.iso(clock()),
                    kind: .installDeferred,
                    detail: "update install deferred until the execution queue drains / 活跃任务未排空，推迟安装",
                    evidence: [
                        "pending_version": pendingVersion ?? "",
                        "blocking": "\(snapshot.blockingCount)",
                        "task_ids": snapshot.taskIDs.joined(separator: ","),
                        "counts": snapshot.summary
                    ]
                ))
                deferred = true
                deferredSince = clock()
            }
            return .deferred(blockingCount: snapshot.blockingCount, reason: Self.reasonActiveTasks)
        }

        if deferred {
            // Releasing the install is the dangerous direction: it must be
            // recorded before it proceeds, or it does not proceed at all.
            let wrote = await audit(SparkleUpdateAuditEvent(
                at: PrivacyStamp.iso(clock()),
                kind: .installReleased,
                detail: "execution queue drained; update install released / 活跃任务已排空，放行安装",
                evidence: [
                    "pending_version": pendingVersion ?? "",
                    "deferred_since": deferredSince.map { PrivacyStamp.iso($0) } ?? ""
                ]
            ))
            guard wrote else {
                return .deferred(blockingCount: 0, reason: Self.reasonAuditUnavailable)
            }
            deferred = false
            deferredSince = nil
        }

        return .proceed
    }
}
