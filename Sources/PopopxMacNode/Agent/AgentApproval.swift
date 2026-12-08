//
//  AgentApproval.swift
//  PopopxMacNode — P2-03: the unified approval gate.
//
//  Three policies, resolved server-side from facts the caller cannot dictate:
//
//   * `autoAllow`     — read-only / low-risk calls with no external side effect.
//   * `userApproval`  — sensitive or destructive risk, any unsafe-to-repeat
//                      side effect, and anything the capability lists in
//                      `requiresOwnerApprovalFor`.
//   * `explicitDeny`  — an inactive agent or lease, or a tool on the deny list.
//
//  An approval binds an immutable canonical request: request ID, agent,
//  device fingerprint, lease, tool, engine, parameter digest, capability
//  version and expiry. Redemption re-checks the binding *and* asks for fresh
//  agent/lease state, so an approval cannot survive a capability change, a
//  revoked agent, a swapped payload or a moved lease.
//
//  Receipts never travel to the requester: the console decision mints one
//  inside the node and the executor redeems it by request ID. A stolen
//  snapshot therefore cannot contain a replayable capability. Receipts are
//  process-scoped — a restart invalidates every pending approval, which is the
//  conservative failure direction.
//
//  ROUND_P4_1/R3: with a configured `AgentApprovalStore`, the same lifecycle
//  is recorded in SQLite: requests (with task ID, parameter digest,
//  capability version and timestamps), decisions, receipts and audit events.
//  `boot()` runs the store's mandatory restart invalidation and the gate
//  refuses to propose/decide while the store is unhealthy — a decision that
//  cannot be durably recorded must not mint a receipt. ID reuse is refused
//  against both memory and disk, so a fresh execution always gets a fresh
//  record and a fresh one-time receipt.
//

import CryptoKit
import Foundation

// MARK: - Policy

public enum AgentApprovalPolicy: String, Codable, Sendable, CaseIterable {
    case autoAllow
    case userApproval
    case explicitDeny
}

public struct AgentApprovalContext: Sendable, Equatable {
    public var agentID: String
    public var agentActive: Bool
    public var deviceFingerprint: String
    public var leaseID: String
    public var leaseActive: Bool
    public var toolID: String
    public var engine: String?
    public var parameterDigest: String
    public var capabilityVersion: Int
    public var risk: ToolRiskLevel
    public var externalSideEffect: ExternalSideEffectKind

    public init(
        agentID: String,
        agentActive: Bool,
        deviceFingerprint: String,
        leaseID: String,
        leaseActive: Bool,
        toolID: String,
        engine: String?,
        parameterDigest: String,
        capabilityVersion: Int,
        risk: ToolRiskLevel,
        externalSideEffect: ExternalSideEffectKind
    ) {
        self.agentID = agentID
        self.agentActive = agentActive
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.leaseActive = leaseActive
        self.toolID = toolID
        self.engine = engine
        self.parameterDigest = parameterDigest
        self.capabilityVersion = capabilityVersion
        self.risk = risk
        self.externalSideEffect = externalSideEffect
    }
}

public struct AgentApprovalPolicyResolver: Sendable {
    /// Tools whose effect is never acceptable through the agent surface, no
    /// matter the capability.
    public var denyListedTools: Set<String>
    /// Risk levels the policy lets through without an owner decision. Never
    /// include `sensitive`/`destructive` by default.
    public var autoAllowRiskLevels: Set<ToolRiskLevel>

    public init(
        denyListedTools: Set<String> = [],
        autoAllowRiskLevels: Set<ToolRiskLevel> = [.readOnly, .lowRisk]
    ) {
        self.denyListedTools = denyListedTools
        self.autoAllowRiskLevels = autoAllowRiskLevels
    }

    public func resolve(_ context: AgentApprovalContext) -> AgentApprovalPolicy {
        if !context.agentActive || !context.leaseActive {
            return .explicitDeny
        }
        if denyListedTools.contains(context.toolID) {
            return .explicitDeny
        }
        if context.externalSideEffect.isUnsafeToRepeat {
            return .userApproval
        }
        if context.risk.requiresOwnerApproval {
            return .userApproval
        }
        return autoAllowRiskLevels.contains(context.risk) ? .autoAllow : .userApproval
    }
}

// MARK: - Request / receipt

public struct AgentApprovalRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    /// The `AgentTask` this approval belongs to. Informational linkage only —
    /// it is persisted and shown in the inbox, and deliberately *not* part of
    /// `bindingDigest`, so existing bindings stay byte-identical.
    public var taskID: String?
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var toolID: String
    public var engine: String?
    public var parameterDigest: String
    public var capabilityVersion: Int
    public var risk: ToolRiskLevel
    public var sideEffect: ExternalSideEffectKind
    public var requestedAt: Date
    public var expiresAt: Date
    public var reason: String

    public init(
        id: String,
        taskID: String? = nil,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        toolID: String,
        engine: String?,
        parameterDigest: String,
        capabilityVersion: Int,
        risk: ToolRiskLevel,
        sideEffect: ExternalSideEffectKind,
        requestedAt: Date,
        expiresAt: Date,
        reason: String = ""
    ) {
        self.id = id
        self.taskID = taskID
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.toolID = toolID
        self.engine = engine
        self.parameterDigest = parameterDigest
        self.capabilityVersion = capabilityVersion
        self.risk = risk
        self.sideEffect = sideEffect
        self.requestedAt = requestedAt
        self.expiresAt = expiresAt
        self.reason = reason
    }

    /// The canonical binding the receipt signs. Any change to any field yields
    /// a different digest, which is what makes substitution detectable.
    public var bindingDigest: String {
        [
            "approval.v1",
            id,
            agentID,
            deviceFingerprint,
            leaseID,
            toolID,
            engine ?? "-",
            parameterDigest,
            String(capabilityVersion),
            String(Int(expiresAt.timeIntervalSince1970))
        ].joined(separator: "|")
    }
}

public struct AgentApprovalReceipt: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var requestID: String
    public var bindingDigest: String
    public var issuedAt: Date
    public var expiresAt: Date
    public var decidedBy: String
    public var signature: String
}

public struct AgentApprovalAuditEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var verb: String
    public var requestID: String
    public var agentID: String
    public var toolID: String
    public var outcome: String
    public var detail: String
}

// MARK: - Errors

public enum AgentApprovalError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case queueFull
    case unknownRequest(String)
    case duplicateRequest(String)
    case alreadyDecided(String)
    case denied(String)
    case expired(String)
    case receiptMissing(String)
    case receiptInvalid(String)
    case bindingMismatch(String)
    case parameterSubstitution
    case capabilityChanged(bound: Int, current: Int)
    case revokedAgent(String)
    case leaseInactive(String)
    case alreadyUsed(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownRequest, .duplicateRequest, .alreadyDecided:
            return .userInput
        case .queueFull:
            return .resourceExhausted
        case .denied, .revokedAgent, .leaseInactive, .capabilityChanged:
            return .permission
        case .expired:
            return .nonRetryable
        case .receiptMissing, .receiptInvalid, .bindingMismatch, .parameterSubstitution, .alreadyUsed:
            return .securityViolation
        case .ledgerReadOnly:
            return .permission
        }
    }
}

// MARK: - Signer

struct AgentApprovalSigner {
    static let receiptLength = 32
    let key: Data

    init() {
        key = TextKit.randomBytes(32)
    }

    func receipt(receiptID: String, bindingDigest: String, expiresAt: Date) -> String {
        let message = "agent-approval.v1|\(receiptID)|\(bindingDigest)|\(Int(expiresAt.timeIntervalSince1970))"
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: key)
        )
        return String(TextKit.base64URL(Data(mac)).prefix(Self.receiptLength))
    }

    func validate(_ candidate: String, receiptID: String, bindingDigest: String, expiresAt: Date) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Digest.matches(trimmed, receipt(receiptID: receiptID, bindingDigest: bindingDigest, expiresAt: expiresAt))
    }
}

// MARK: - Gate

public actor AgentApprovalGate {
    public static let pendingLimit = 32
    public static let auditLimit = 256
    public static let defaultLifetimeSeconds: TimeInterval = 300

    private struct Decision {
        var verb: String      // approved | denied
        var at: Date
        var by: String
    }

    private let clock: @Sendable () -> Date
    private let signer = AgentApprovalSigner()
    private let store: AgentApprovalStore?
    private var bootReport: ApprovalBootInvalidationReport?
    private var requests: [String: AgentApprovalRequest] = [:]
    private var decisions: [String: Decision] = [:]
    private var receipts: [String: AgentApprovalReceipt] = [:]
    private var usedReceipts: Set<String> = []
    private var audit: [AgentApprovalAuditEvent] = []

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        store: AgentApprovalStore? = nil
    ) {
        self.clock = now
        self.store = store
    }

    /// Runs the store's mandatory restart invalidation: every leftover
    /// `pending` request and every unconsumed receipt from a previous process
    /// is marked invalidated on disk before this gate serves anything. Call
    /// exactly once per process start; with no store this is a no-op that
    /// returns nil.
    @discardableResult
    public func boot() async -> ApprovalBootInvalidationReport? {
        guard let store else { return nil }
        let report = await store.bootInvalidation(at: clock())
        bootReport = report
        let event = note(
            "boot", requestID: "-", agentID: "-", toolID: "-", outcome: "invalidated",
            detail: "pending=\(report.pendingInvalidated) receipts=\(report.receiptsInvalidated)")
        await persist(event)
        return report
    }

    public var lastBootReport: ApprovalBootInvalidationReport? { bootReport }

    // MARK: Proposal

    @discardableResult
    public func propose(_ request: AgentApprovalRequest) async throws -> AgentApprovalRequest {
        let now = clock()
        guard !request.id.isEmpty, request.id.count <= 80 else {
            throw AgentApprovalError.invalidRequest("request id must be 1–80 characters")
        }
        guard !request.agentID.isEmpty, !request.toolID.isEmpty, !request.deviceFingerprint.isEmpty,
              !request.leaseID.isEmpty, !request.parameterDigest.isEmpty else {
            throw AgentApprovalError.invalidRequest("the approval binding is incomplete")
        }
        guard request.expiresAt > now else {
            throw AgentApprovalError.invalidRequest("the approval request has already expired")
        }
        if requests[request.id] != nil {
            throw AgentApprovalError.duplicateRequest(request.id)
        }
        await purgeExpired(now: now)
        guard requests.count < Self.pendingLimit else {
            throw AgentApprovalError.queueFull
        }
        if let store {
            // A decision that cannot be durably recorded must not be admitted:
            // fail closed at the proposal point, never mint an unrecorded
            // pending request.
            guard await store.isWritable else {
                throw AgentApprovalError.ledgerReadOnly(await store.failureReason)
            }
            if await store.requestExists(id: request.id) {
                // An id from a previous process is never re-admitted: a fresh
                // execution must produce a fresh record and a fresh receipt.
                throw AgentApprovalError.duplicateRequest(request.id)
            }
            if let failure = await store.insertRequest(request) {
                throw AgentApprovalError.ledgerReadOnly(failure)
            }
        }
        requests[request.id] = request
        let event = note("propose", request, outcome: "pending", detail: "risk=\(request.risk.rawValue) sideEffect=\(request.sideEffect.rawValue)")
        await persist(event)
        return request
    }

    public func request(_ id: String) -> AgentApprovalRequest? {
        requests[id]
    }

    public func pending() -> [AgentApprovalRequest] {
        let now = clock()
        return requests.values
            .filter { decisions[$0.id] == nil && now < $0.expiresAt }
            .sorted { $0.requestedAt < $1.requestedAt }
    }

    public func receipt(forRequest id: String) -> AgentApprovalReceipt? {
        receipts[id]
    }

    // MARK: Decision (console path only)

    @discardableResult
    public func decide(requestID: String, verb: String, by: String = "console") async throws -> AgentApprovalReceipt? {
        let now = clock()
        guard let request = requests[requestID] else {
            throw AgentApprovalError.unknownRequest(requestID)
        }
        guard decisions[requestID] == nil else {
            throw AgentApprovalError.alreadyDecided(requestID)
        }
        guard now < request.expiresAt else {
            throw AgentApprovalError.expired(requestID)
        }
        switch verb {
        case "approved", "approve":
            let receiptID = "receipt-\(TextKit.randomToken(bytes: 12))"
            let receipt = AgentApprovalReceipt(
                id: receiptID,
                requestID: request.id,
                bindingDigest: request.bindingDigest,
                issuedAt: now,
                expiresAt: min(request.expiresAt, now.addingTimeInterval(Self.defaultLifetimeSeconds)),
                decidedBy: by,
                signature: signer.receipt(
                    receiptID: receiptID,
                    bindingDigest: request.bindingDigest,
                    expiresAt: min(request.expiresAt, now.addingTimeInterval(Self.defaultLifetimeSeconds))
                )
            )
            if let store {
                // Persist before committing memory: an approved decision that
                // could not be recorded must not hand out a receipt.
                guard await store.isWritable else {
                    throw AgentApprovalError.ledgerReadOnly(await store.failureReason)
                }
                if let failure = await store.insertReceipt(receipt) {
                    throw AgentApprovalError.ledgerReadOnly(failure)
                }
                if let failure = await store.markDecided(
                    requestID: requestID, state: .approved, by: by, at: now
                ) {
                    await store.deleteReceipt(id: receipt.id)
                    throw AgentApprovalError.ledgerReadOnly(failure)
                }
            }
            decisions[requestID] = Decision(verb: "approved", at: now, by: by)
            receipts[requestID] = receipt
            let event = note("decide", request, outcome: "approved", detail: "by=\(by)")
            await persist(event)
            return receipt
        case "denied", "deny":
            if let store {
                guard await store.isWritable else {
                    throw AgentApprovalError.ledgerReadOnly(await store.failureReason)
                }
                if let failure = await store.markDecided(
                    requestID: requestID, state: .denied, by: by, at: now
                ) {
                    throw AgentApprovalError.ledgerReadOnly(failure)
                }
            }
            decisions[requestID] = Decision(verb: "denied", at: now, by: by)
            let event = note("decide", request, outcome: "denied", detail: "by=\(by)")
            await persist(event)
            return nil
        default:
            throw AgentApprovalError.invalidRequest("verb must be approved or denied")
        }
    }

    // MARK: Redemption (execution re-entry)

    /// Redeems the receipt stored for `requestID`. The context must be rebuilt
    /// from live state at execution time: a stale allow from a previous
    /// evaluation is exactly what this call exists to catch.
    @discardableResult
    public func redeem(requestID: String, context: AgentApprovalContext) async throws -> AgentApprovalReceipt {
        let now = clock()
        guard let request = requests[requestID] else {
            throw AgentApprovalError.unknownRequest(requestID)
        }
        if let decision = decisions[requestID], decision.verb == "denied" {
            await persist(note("redeem", request, outcome: "refused", detail: "denied earlier"))
            throw AgentApprovalError.denied(requestID)
        }
        guard let receipt = receipts[requestID] else {
            throw AgentApprovalError.receiptMissing(requestID)
        }
        guard !usedReceipts.contains(receipt.id) else {
            await persist(note("redeem", request, outcome: "refused", detail: "receipt already used"))
            throw AgentApprovalError.alreadyUsed(receipt.id)
        }
        guard now < receipt.expiresAt, now < request.expiresAt else {
            await persist(note("redeem", request, outcome: "refused", detail: "approval expired"))
            throw AgentApprovalError.expired(requestID)
        }
        guard signer.validate(
            receipt.signature,
            receiptID: receipt.id,
            bindingDigest: receipt.bindingDigest,
            expiresAt: receipt.expiresAt
        ) else {
            await persist(note("redeem", request, outcome: "refused", detail: "receipt signature invalid"))
            throw AgentApprovalError.receiptInvalid(receipt.id)
        }
        guard receipt.bindingDigest == request.bindingDigest else {
            throw AgentApprovalError.bindingMismatch(requestID)
        }
        guard context.agentID == request.agentID,
              context.deviceFingerprint == request.deviceFingerprint,
              context.leaseID == request.leaseID,
              context.toolID == request.toolID,
              context.engine == request.engine else {
            await persist(note("redeem", request, outcome: "refused", detail: "binding fields moved"))
            throw AgentApprovalError.bindingMismatch(requestID)
        }
        guard context.parameterDigest == request.parameterDigest else {
            await persist(note("redeem", request, outcome: "refused", detail: "parameter digest changed"))
            throw AgentApprovalError.parameterSubstitution
        }
        guard context.capabilityVersion == request.capabilityVersion else {
            await persist(note("redeem", request, outcome: "refused", detail: "capability v\(request.capabilityVersion) → v\(context.capabilityVersion)"))
            throw AgentApprovalError.capabilityChanged(bound: request.capabilityVersion, current: context.capabilityVersion)
        }
        guard context.agentActive else {
            await persist(note("redeem", request, outcome: "refused", detail: "agent not active"))
            throw AgentApprovalError.revokedAgent(request.agentID)
        }
        guard context.leaseActive else {
            await persist(note("redeem", request, outcome: "refused", detail: "lease not active"))
            throw AgentApprovalError.leaseInactive(request.leaseID)
        }
        // One-shot: consume only after every check passed, so a failed
        // redemption does not burn the owner's approval. The in-memory
        // consumption below is authoritative for this process; the persisted
        // mark is best-effort because a write failure here must not strand an
        // already-approved execution — the next boot invalidates every
        // unconsumed receipt anyway, so cross-process replay stays closed.
        usedReceipts.insert(receipt.id)
        if let store {
            _ = await store.markConsumed(receiptID: receipt.id, at: now)
        }
        await persist(note("redeem", request, outcome: "ok", detail: "receipt \(receipt.id) consumed"))
        return receipt
    }

    // MARK: Audit

    public func auditEvents(limit: Int = 50) -> [AgentApprovalAuditEvent] {
        Array(audit.suffix(max(0, limit)))
    }

    private func purgeExpired(now: Date) async {
        let stale = requests.values.filter { now >= $0.expiresAt && decisions[$0.id] == nil }
        guard !stale.isEmpty else { return }
        for request in stale {
            requests[request.id] = nil
        }
        if let store {
            await store.markExpired(requestIDs: stale.map(\.id), at: now)
        }
    }

    @discardableResult
    private func note(
        _ verb: String,
        _ request: AgentApprovalRequest,
        outcome: String,
        detail: String
    ) -> AgentApprovalAuditEvent {
        note(verb, requestID: request.id, agentID: request.agentID, toolID: request.toolID, outcome: outcome, detail: detail)
    }

    @discardableResult
    private func note(
        _ verb: String,
        requestID: String,
        agentID: String,
        toolID: String,
        outcome: String,
        detail: String
    ) -> AgentApprovalAuditEvent {
        let event = AgentApprovalAuditEvent(
            at: clock(),
            verb: verb,
            requestID: requestID,
            agentID: agentID,
            toolID: toolID,
            outcome: outcome,
            detail: TextKit.truncate(detail, to: 200)
        )
        audit.append(event)
        if audit.count > Self.auditLimit {
            audit.removeFirst(audit.count - Self.auditLimit)
        }
        return event
    }

    /// Mirrors one in-memory audit event to the durable ledger. Best-effort for
    /// refusal traces; propose/decide gate on the store separately, so a
    /// decision is never minted on an unhealthy store.
    private func persist(_ event: AgentApprovalAuditEvent) async {
        guard let store else { return }
        _ = await store.appendAudit(event)
    }
}
