//
//  SentinelEventCollector.swift
//  PopopxMacNode — structured sentinel events with an audited decision.
//
//  `phantom_sentinel` executes a deterministic lockdown; it is not an event
//  collector. This actor is: services record what happened (`kind`,
//  `severity`, `subject`, `evidence`), the collector applies the first
//  matching rule and persists the event *and* the decision before returning.
//
//  Actions are the brief's four: LOG_ONLY, ALERT, PAUSE_TASK and
//  BLOCK_OPERATION. Rule matching is exact-kind only and independent of rule
//  order: a wildcard never preempts an exact rule, so an unmatched event
//  always reaches the severity fallback — critical events block,
//  warning/notice alert, info logs — and an unrecognized attack is loud
//  rather than silent. A decision that cannot be persisted throws: callers
//  must treat an unrecorded action as a refusal, never as a pass.
//

import Foundation

public enum SentinelSeverity: String, Codable, Sendable, CaseIterable, Equatable {
    case info
    case notice
    case warning
    case critical
}

public enum SentinelAction: String, Codable, Sendable, CaseIterable, Equatable {
    case logOnly = "LOG_ONLY"
    case alert = "ALERT"
    case pauseTask = "PAUSE_TASK"
    case blockOperation = "BLOCK_OPERATION"
}

public struct SentinelEvent: Codable, Sendable, Equatable {
    public var id: String
    public var at: Date
    public var kind: String
    public var severity: SentinelSeverity
    public var subject: String
    public var detail: String
    public var evidence: [String: String]

    public init(
        id: String = "evt-\(UUID().uuidString)",
        at: Date,
        kind: String,
        severity: SentinelSeverity,
        subject: String,
        detail: String,
        evidence: [String: String] = [:]
    ) {
        self.id = id
        self.at = at
        self.kind = kind
        self.severity = severity
        self.subject = subject
        self.detail = detail
        self.evidence = evidence
    }
}

public struct SentinelRule: Codable, Sendable, Equatable {
    public var kind: String
    public var action: SentinelAction
    public var reason: String

    public init(kind: String, action: SentinelAction, reason: String) {
        self.kind = kind
        self.action = action
        self.reason = reason
    }

    public static let standard: [SentinelRule] = [
        SentinelRule(kind: "integrity_violation", action: .blockOperation, reason: "integrity violation blocks the operation"),
        SentinelRule(kind: "path_escape_attempt", action: .blockOperation, reason: "resource escaped its sandbox"),
        SentinelRule(kind: "credential_replay", action: .blockOperation, reason: "a one-time credential was replayed"),
        SentinelRule(kind: "policy_denial", action: .alert, reason: "zero-trust policy denied a request"),
        SentinelRule(kind: "auth_failure", action: .alert, reason: "sender authentication failed"),
        SentinelRule(kind: "task_timeout", action: .alert, reason: "a task overran its deadline"),
        SentinelRule(kind: "step_failed", action: .alert, reason: "an execution step failed"),
        SentinelRule(kind: "plan_refused", action: .alert, reason: "a plan was refused before execution")
    ]
}

public struct SentinelDecision: Codable, Sendable, Equatable {
    public var eventID: String
    public var action: SentinelAction
    public var rule: String
    public var reason: String
}

public struct SentinelAuditEntry: Codable, Sendable, Equatable {
    public var event: SentinelEvent
    public var decision: SentinelDecision
    public var recordedAt: Date
}

public enum SentinelError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case invalidEvent(String)
    case ledgerUnavailable(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidEvent: return .userInput
        case .ledgerUnavailable: return .permission
        }
    }

    public var description: String {
        switch self {
        case let .invalidEvent(detail): return "sentinel: invalid event (\(detail))"
        case let .ledgerUnavailable(detail): return "sentinel: audit ledger unavailable (\(detail))"
        }
    }
}

public actor SentinelEventCollector {
    public static let auditCapacity = 512

    private struct LedgerState: Codable {
        var entries: [SentinelAuditEntry]
    }

    private let ledger: AgentJSONLedger<LedgerState>?
    private let rules: [SentinelRule]
    private let clock: @Sendable () -> Date
    private let ledgerReadOnly: Bool
    private let ledgerWarning: String?
    private var entries: [SentinelAuditEntry]

    public init(
        ledgerURL: URL? = nil,
        rules: [SentinelRule] = SentinelRule.standard,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.rules = rules
        self.clock = clock
        if let ledgerURL {
            let ledger = AgentJSONLedger<LedgerState>(
                url: ledgerURL,
                schemaVersion: 1,
                makeEmpty: { LedgerState(entries: []) }
            )
            self.ledger = ledger
            let loaded = ledger.load()
            self.entries = loaded.state.entries
            self.ledgerReadOnly = loaded.readOnly
            self.ledgerWarning = loaded.warning
        } else {
            self.ledger = nil
            self.ledgerReadOnly = false
            self.ledgerWarning = nil
            self.entries = []
        }
    }

    public func warning() -> String? { ledgerWarning }

    /// Applies the rule table and persists event + decision together. Throws
    /// when the audit trail cannot be written, so the caller refuses instead
    /// of acting on an unrecorded decision.
    public func record(_ event: SentinelEvent) throws -> SentinelDecision {
        guard !event.kind.isEmpty else {
            throw SentinelError.invalidEvent("kind is empty")
        }
        let decision = decide(event)
        let now = clock()
        var next = entries
        next.append(SentinelAuditEntry(event: event, decision: decision, recordedAt: now))
        if next.count > Self.auditCapacity {
            next.removeFirst(next.count - Self.auditCapacity)
        }
        try persist(next)
        entries = next
        return decision
    }

    public func auditTrail(limit: Int = 50) -> [SentinelAuditEntry] {
        Array(entries.suffix(max(0, limit)))
    }

    public func actionCounts() -> [SentinelAction: Int] {
        var counts: [SentinelAction: Int] = [:]
        for entry in entries { counts[entry.decision.action, default: 0] += 1 }
        return counts
    }

    public func eventCount() -> Int { entries.count }

    private func decide(_ event: SentinelEvent) -> SentinelDecision {
        // Exact-kind match only. A `"*"` rule is deliberately not honored:
        // matching it here would let rule order decide the action and would
        // make the severity fallback unreachable for unknown kinds.
        if let rule = rules.first(where: { $0.kind == event.kind }) {
            return SentinelDecision(
                eventID: event.id,
                action: rule.action,
                rule: rule.kind,
                reason: rule.reason
            )
        }
        // Fail loud, not silent: without an exact rule the severity decides.
        let action: SentinelAction
        switch event.severity {
        case .critical: action = .blockOperation
        case .warning, .notice: action = .alert
        case .info: action = .logOnly
        }
        return SentinelDecision(
            eventID: event.id,
            action: action,
            rule: "severity:\(event.severity.rawValue)",
            reason: "no rule matched; severity fallback"
        )
    }

    private func persist(_ next: [SentinelAuditEntry]) throws {
        guard let ledger else { return }
        guard !ledgerReadOnly else {
            throw SentinelError.ledgerUnavailable(ledgerWarning ?? "ledger is read-only")
        }
        do {
            try ledger.save(LedgerState(entries: next))
        } catch {
            throw SentinelError.ledgerUnavailable("\(error)")
        }
    }
}
