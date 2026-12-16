//
//  AgentCapability.swift
//  PopopxMacNode — P2-01: agent identity, capabilities, grants and the
//  default-deny evaluator.
//
//  The model is deliberately server-side: an agent is a record the node
//  holds, a capability is a declaration the owner issues, and a grant is that
//  capability bound to one agent, one paired-device fingerprint and one live
//  Agent Lease. Nothing an agent sends can widen any of these — the pipeline
//  evaluates the request against the store, never against client claims.
//
//  Ten rules, all in `CapabilityEvaluator.evaluate`, each a typed denial:
//   1. the agent must exist and be active (server-verified identity),
//   2. an agent cannot escalate by request: the grant is the only source of
//      allowed engines/tools/operations,
//   3. the grant is bound to the agent ID — a grant presented for another
//      agent denies,
//   4. the grant is bound to the device fingerprint that authenticated,
//   5. the grant names one lease; a different or inactive lease denies,
//   6. expiry of the capability (and the lease via `leaseActive`) denies,
//   7. undelcared engines/tools/operations deny (default-deny),
//   8. payload budget and runs-per-hour budget deny when exceeded,
//   9. capability version binding lets an approval go stale safely, and
//  10. every denial carries its own case, so the audit trail can explain it
//      without parsing strings.
//
//  `evaluate` is pure. The registry re-reads state on every call and the
//  pipeline evaluates again at execution time, which is what keeps a TOCTOU
//  window from turning a stale "allowed" into a real run.
//

import Foundation

// MARK: - Identity

public enum AgentLifecycleStatus: String, Codable, Sendable, CaseIterable {
    case active
    case suspended
    case revoked

    /// `active ↔ suspended → revoked`. Revocation is terminal; a revoked
    /// agent is re-registered under a new ID, never revived, so an approval
    /// that names the old ID can never match a live record.
    public func mayTransition(to next: AgentLifecycleStatus) -> Bool {
        switch (self, next) {
        case (.active, .suspended), (.suspended, .active), (.active, .revoked), (.suspended, .revoked):
            return true
        case (.active, .active), (.suspended, .suspended), (.revoked, .revoked):
            return true
        default:
            return false
        }
    }
}

public struct AgentRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var version: String
    public var status: AgentLifecycleStatus
    public var suspendedReason: String?
    public var revokedAt: Date?
    public var registeredAt: Date
    /// Bumped on every grant issuance; approvals bind it, so a capability
    /// change makes every outstanding approval stale by construction.
    public var capabilityVersion: Int

    public init(
        id: String,
        name: String,
        version: String,
        status: AgentLifecycleStatus = .active,
        suspendedReason: String? = nil,
        revokedAt: Date? = nil,
        registeredAt: Date,
        capabilityVersion: Int = 0
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.status = status
        self.suspendedReason = suspendedReason
        self.revokedAt = revokedAt
        self.registeredAt = registeredAt
        self.capabilityVersion = capabilityVersion
    }
}

// MARK: - Scopes and budget

public struct AgentFileAccessScope: Codable, Sendable, Equatable {
    /// Absolute roots the agent may read. Empty = no file access at all.
    public var readRoots: [String]
    /// Absolute roots the agent may write. Empty = no writes.
    public var writeRoots: [String]
    public var maxWriteBytes: Int64

    public init(readRoots: [String] = [], writeRoots: [String] = [], maxWriteBytes: Int64 = 0) {
        self.readRoots = readRoots
        self.writeRoots = writeRoots
        self.maxWriteBytes = maxWriteBytes
    }

    /// Prefix check on standardised paths — one cell of defence, not a
    /// sandbox. Real file IO still runs inside `WorkspaceSandbox`; this scope
    /// only says whether the *capability* declared the path at all.
    public func allows(path raw: String, write: Bool) -> Bool {
        let path = NSString(string: raw).standardizingPath
        guard path.hasPrefix("/") else { return false }
        let roots = write ? writeRoots : readRoots
        for root in roots {
            let prefix = NSString(string: root).standardizingPath
            guard prefix.hasPrefix("/") else { continue }
            let base = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
            if path == base || path.hasPrefix(base + "/") { return true }
        }
        return false
    }
}

public struct AgentNetworkAccessScope: Codable, Sendable, Equatable {
    /// Exact hosts or `*.example.com` wildcards. `"*"` is refused at issue
    /// time — an "all hosts" capability is an escalation, not a declaration.
    public var allowedHosts: [String]
    public var allowLoopback: Bool
    /// Outbound writes with an external side effect (webhook, mail, publish).
    /// When `false`, the evaluator refuses `network.post` outright.
    public var allowsExternalSideEffects: Bool

    public init(allowedHosts: [String] = [], allowLoopback: Bool = false, allowsExternalSideEffects: Bool = false) {
        self.allowedHosts = allowedHosts
        self.allowLoopback = allowLoopback
        self.allowsExternalSideEffects = allowsExternalSideEffects
    }

    public func allows(host raw: String) -> Bool {
        let host = raw.lowercased()
        guard !host.isEmpty else { return false }
        let loopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
        if loopback { return allowLoopback }
        for entry in allowedHosts.map({ $0.lowercased() }) {
            if entry == host { return true }
            if entry.hasPrefix("*.") {
                let suffix = String(entry.dropFirst())
                if host.hasSuffix(suffix) && host.count > suffix.count { return true }
            }
        }
        return false
    }
}

public struct AgentResourceBudget: Codable, Sendable, Equatable {
    public var maxRunsPerHour: Int
    public var maxRuntimeSeconds: Int
    public var maxPayloadBytes: Int

    public init(maxRunsPerHour: Int = 60, maxRuntimeSeconds: Int = 300, maxPayloadBytes: Int = 1_048_576) {
        self.maxRunsPerHour = maxRunsPerHour
        self.maxRuntimeSeconds = maxRuntimeSeconds
        self.maxPayloadBytes = maxPayloadBytes
    }
}

// MARK: - Capability and grant

/// One declared, versioned grant of abilities. The registry assigns `version`;
/// callers cannot choose it.
public struct AgentCapability: Codable, Sendable, Equatable {
    public var version: Int
    public var engines: [EngineKind]
    public var tools: [String]
    public var operations: [String]
    public var fileScope: AgentFileAccessScope
    public var networkScope: AgentNetworkAccessScope
    public var budget: AgentResourceBudget
    /// Tools or operation names for which the approval gate must ask the
    /// owner even when the rest of the evaluation is green.
    public var requiresOwnerApprovalFor: [String]
    public var expiresAt: Date?

    public init(
        version: Int = 0,
        engines: [EngineKind] = [],
        tools: [String] = [],
        operations: [String] = ["engine.invoke"],
        fileScope: AgentFileAccessScope = AgentFileAccessScope(),
        networkScope: AgentNetworkAccessScope = AgentNetworkAccessScope(),
        budget: AgentResourceBudget = AgentResourceBudget(),
        requiresOwnerApprovalFor: [String] = [],
        expiresAt: Date? = nil
    ) {
        self.version = version
        self.engines = engines
        self.tools = tools
        self.operations = operations
        self.fileScope = fileScope
        self.networkScope = networkScope
        self.budget = budget
        self.requiresOwnerApprovalFor = requiresOwnerApprovalFor
        self.expiresAt = expiresAt
    }
}

public struct CapabilityGrant: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var capability: AgentCapability
    public var issuedAt: Date
    public var revokedAt: Date?

    public init(
        id: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        capability: AgentCapability,
        issuedAt: Date,
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.capability = capability
        self.issuedAt = issuedAt
        self.revokedAt = revokedAt
    }
}

// MARK: - Evaluation

public enum CapabilityDenial: String, Codable, Sendable, CaseIterable {
    case agentUnknown
    case agentSuspended
    case agentRevoked
    case grantMissing
    case grantAgentMismatch
    case grantRevoked
    case capabilityExpired
    case deviceMismatch
    case leaseBindingMismatch
    case leaseInactive
    case capabilityVersionStale
    case operationNotAllowed
    case engineNotAllowed
    case toolNotAllowed
    case payloadTooLarge
    case budgetExhausted
    case fileScopeViolation
    case networkScopeViolation

    public var summary: String {
        switch self {
        case .agentUnknown: return "agent identity is not registered"
        case .agentSuspended: return "agent is suspended"
        case .agentRevoked: return "agent is revoked"
        case .grantMissing: return "no capability grant exists"
        case .grantAgentMismatch: return "the grant belongs to another agent"
        case .grantRevoked: return "the capability grant is revoked"
        case .capabilityExpired: return "the capability has expired"
        case .deviceMismatch: return "the device fingerprint does not match the grant"
        case .leaseBindingMismatch: return "the request lease is not the grant's lease"
        case .leaseInactive: return "the agent lease is not active"
        case .capabilityVersionStale: return "the capability changed after this request bound its version"
        case .operationNotAllowed: return "the operation is not declared in the capability"
        case .engineNotAllowed: return "the engine is not allowed by the capability"
        case .toolNotAllowed: return "the tool is not allowed by the capability"
        case .payloadTooLarge: return "the payload exceeds the capability budget"
        case .budgetExhausted: return "the run budget for this hour is exhausted"
        case .fileScopeViolation: return "the path is outside the declared file scope"
        case .networkScopeViolation: return "the host is outside the declared network scope"
        }
    }
}

public struct CapabilityRequest: Sendable, Equatable {
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    /// Result of `AgentLeaseManager.authorize` for the same lease, at the same
    /// moment. The evaluator never talks to the lease store itself.
    public var leaseActive: Bool
    public var operation: String
    public var engine: EngineKind?
    public var toolID: String?
    public var payloadBytes: Int
    public var runsInLastHour: Int
    public var filePath: String?
    public var fileWrite: Bool
    public var networkHost: String?
    /// From the tool descriptor / approval policy: the call itself demands an
    /// owner decision even if the capability is otherwise green.
    public var requiresApproval: Bool
    /// Set when this request redeems an approval; the approval binds the
    /// capability version it was granted under.
    public var capabilityVersionSeen: Int?

    public init(
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        leaseActive: Bool,
        operation: String,
        engine: EngineKind? = nil,
        toolID: String? = nil,
        payloadBytes: Int = 0,
        runsInLastHour: Int = 0,
        filePath: String? = nil,
        fileWrite: Bool = false,
        networkHost: String? = nil,
        requiresApproval: Bool = false,
        capabilityVersionSeen: Int? = nil
    ) {
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.leaseActive = leaseActive
        self.operation = operation
        self.engine = engine
        self.toolID = toolID
        self.payloadBytes = payloadBytes
        self.runsInLastHour = runsInLastHour
        self.filePath = filePath
        self.fileWrite = fileWrite
        self.networkHost = networkHost
        self.requiresApproval = requiresApproval
        self.capabilityVersionSeen = capabilityVersionSeen
    }
}

public enum CapabilityDecision: Sendable, Equatable {
    case allowed(approvalRequired: Bool)
    case denied(CapabilityDenial, detail: String)
}

public struct CapabilityEvaluator: Sendable {
    public init() {}

    public func evaluate(
        _ request: CapabilityRequest,
        agent: AgentRecord?,
        grant: CapabilityGrant?,
        now: Date
    ) -> CapabilityDecision {
        guard let agent else {
            return .denied(.agentUnknown, detail: "no agent record for \(request.agentID)")
        }
        switch agent.status {
        case .revoked:
            return .denied(.agentRevoked, detail: "agent \(agent.id) was revoked")
        case .suspended:
            return .denied(.agentSuspended, detail: "agent \(agent.id) is suspended")
        case .active:
            break
        }
        guard let grant else {
            return .denied(.grantMissing, detail: "no grant for agent \(agent.id)")
        }
        guard grant.agentID == agent.id else {
            return .denied(.grantAgentMismatch, detail: "grant \(grant.id) names \(grant.agentID)")
        }
        if grant.revokedAt != nil {
            return .denied(.grantRevoked, detail: "grant \(grant.id) is revoked")
        }
        let capability = grant.capability
        if let expiresAt = capability.expiresAt, now >= expiresAt {
            return .denied(.capabilityExpired, detail: "capability expired at \(expiresAt)")
        }
        guard !request.deviceFingerprint.isEmpty,
              request.deviceFingerprint == grant.deviceFingerprint else {
            return .denied(.deviceMismatch, detail: "device fingerprint does not match grant \(grant.id)")
        }
        guard request.leaseID == grant.leaseID else {
            return .denied(.leaseBindingMismatch, detail: "request lease \(request.leaseID) ≠ grant lease \(grant.leaseID)")
        }
        guard request.leaseActive else {
            return .denied(.leaseInactive, detail: "lease \(request.leaseID) is not active")
        }
        if let seen = request.capabilityVersionSeen, seen != capability.version {
            return .denied(.capabilityVersionStale, detail: "request bound capability v\(seen), current v\(capability.version)")
        }
        guard capability.operations.contains(request.operation) else {
            return .denied(.operationNotAllowed, detail: "operation \(request.operation) is not declared")
        }
        if let engine = request.engine, !capability.engines.contains(engine) {
            return .denied(.engineNotAllowed, detail: "engine \(engine.rawValue) is not in the capability")
        }
        if let toolID = request.toolID, !capability.tools.contains(toolID) {
            return .denied(.toolNotAllowed, detail: "tool \(toolID) is not in the capability")
        }
        guard request.payloadBytes <= capability.budget.maxPayloadBytes else {
            return .denied(.payloadTooLarge, detail: "payload \(request.payloadBytes) B > budget \(capability.budget.maxPayloadBytes) B")
        }
        guard request.runsInLastHour < capability.budget.maxRunsPerHour else {
            return .denied(.budgetExhausted, detail: "\(request.runsInLastHour) runs in the last hour ≥ \(capability.budget.maxRunsPerHour)")
        }
        if let path = request.filePath, !capability.fileScope.allows(path: path, write: request.fileWrite) {
            return .denied(.fileScopeViolation, detail: "path is outside the \(request.fileWrite ? "write" : "read") scope")
        }
        if let host = request.networkHost, !capability.networkScope.allows(host: host) {
            return .denied(.networkScopeViolation, detail: "host \(host) is outside the declared scope")
        }
        if request.operation == "network.post", !capability.networkScope.allowsExternalSideEffects {
            return .denied(.networkScopeViolation, detail: "external side effects are not declared")
        }
        let toolNeedsApproval: Bool
        if let toolID = request.toolID {
            toolNeedsApproval = capability.requiresOwnerApprovalFor.contains(toolID)
        } else {
            toolNeedsApproval = false
        }
        let approvalRequired = request.requiresApproval
            || capability.requiresOwnerApprovalFor.contains(request.operation)
            || toolNeedsApproval
        return .allowed(approvalRequired: approvalRequired)
    }
}

// MARK: - Audit

public struct CapabilityAuditEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var verb: String
    public var agentID: String?
    public var grantID: String?
    public var outcome: String
    public var detail: String

    public init(
        at: Date,
        verb: String,
        agentID: String? = nil,
        grantID: String? = nil,
        outcome: String,
        detail: String = ""
    ) {
        self.at = at
        self.verb = verb
        self.agentID = agentID
        self.grantID = grantID
        self.outcome = outcome
        self.detail = detail
    }
}

// MARK: - Errors

public enum AgentCapabilityError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case duplicateAgent(String)
    case unknownAgent(String)
    case unknownGrant(String)
    case invalidStatusTransition(from: String, to: String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .duplicateAgent, .unknownAgent, .unknownGrant:
            return .userInput
        case .invalidStatusTransition:
            return .nonRetryable
        case .ledgerReadOnly:
            return .permission
        }
    }
}

// MARK: - Registry

/// Durable store for agents, grants and the capability audit trail. Every
/// mutation persists first and answers only after the write landed; a broken
/// ledger refuses writes instead of serving a grant that vanishes on restart.
public actor AgentCapabilityRegistry {
    public static let auditLimit = 256
    public static let grantLimit = 256

    struct LedgerState: Codable {
        var agents: [AgentRecord]
        var grants: [CapabilityGrant]
        var audit: [CapabilityAuditEvent]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var agents: [AgentRecord]
    private var grants: [CapabilityGrant]
    private var audit: [CapabilityAuditEvent]
    private let ledgerWarning: String?
    private var writesBlocked: Bool
    private var persistenceHealthy: Bool
    private var lastPersistenceError: String?
    private let evaluator = CapabilityEvaluator()

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(agents: [], grants: [], audit: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        self.agents = loaded.state.agents
        self.grants = loaded.state.grants
        self.audit = Array(loaded.state.audit.suffix(Self.auditLimit))
        self.ledgerWarning = loaded.warning
        self.writesBlocked = loaded.readOnly
        self.persistenceHealthy = !loaded.readOnly
        self.lastPersistenceError = loaded.readOnly ? loaded.warning : nil
    }

    public var persistenceWarning: String? { ledgerWarning }
    public func healthy() -> Bool { persistenceHealthy }
    public func warning() -> String? { ledgerWarning }

    // MARK: Reads

    public func agent(_ id: String) -> AgentRecord? {
        agents.first { $0.id == id }
    }

    public func grant(_ id: String) -> CapabilityGrant? {
        grants.first { $0.id == id }
    }

    public func grants(forAgent agentID: String) -> [CapabilityGrant] {
        grants.filter { $0.agentID == agentID }
    }

    public func allAgents() -> [AgentRecord] { agents }

    public func allGrants() -> [CapabilityGrant] { grants }

    public func auditEvents(limit: Int = 50) -> [CapabilityAuditEvent] {
        Array(audit.suffix(max(0, limit)))
    }

    // MARK: Mutations

    public func registerAgent(
        id rawID: String,
        name rawName: String,
        version: String = "1.0.0",
        source: String = "console"
    ) throws -> AgentRecord {
        let now = clock()
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.count <= 80, !name.isEmpty, name.count <= 80 else {
            throw AgentCapabilityError.invalidRequest("agent id/name must be 1–80 characters")
        }
        guard !agents.contains(where: { $0.id == id }) else {
            throw AgentCapabilityError.duplicateAgent(id)
        }
        let record = AgentRecord(id: id, name: name, version: TextKit.truncate(version, to: 40), registeredAt: now)
        var next = agents
        next.append(record)
        try persist(
            agents: next,
            grants: grants,
            events: [CapabilityAuditEvent(
                at: now, verb: "register", agentID: id, outcome: "ok",
                detail: "name=\(name) source=\(source)"
            )]
        )
        return record
    }

    public func setAgentStatus(
        id: String,
        status: AgentLifecycleStatus,
        reason: String? = nil,
        source: String = "console"
    ) throws -> AgentRecord {
        let now = clock()
        guard let index = agents.firstIndex(where: { $0.id == id }) else {
            throw AgentCapabilityError.unknownAgent(id)
        }
        let current = agents[index]
        guard current.status.mayTransition(to: status) else {
            throw AgentCapabilityError.invalidStatusTransition(from: current.status.rawValue, to: status.rawValue)
        }
        var next = agents
        next[index].status = status
        next[index].suspendedReason = status == .suspended ? reason : nil
        next[index].revokedAt = status == .revoked ? (current.revokedAt ?? now) : current.revokedAt
        try persist(
            agents: next,
            grants: grants,
            events: [CapabilityAuditEvent(
                at: now, verb: "status", agentID: id, outcome: status.rawValue,
                detail: reason ?? "source=\(source)"
            )]
        )
        return next[index]
    }

    /// Issues a grant. The capability version is assigned here from the
    /// agent's counter, so "capability changed" is observable to approvals
    /// without trusting the caller to bump anything.
    @discardableResult
    public func issueGrant(
        agentID: String,
        deviceFingerprint rawFingerprint: String,
        leaseID rawLease: String,
        capability: AgentCapability,
        source: String = "console"
    ) throws -> CapabilityGrant {
        let now = clock()
        guard let index = agents.firstIndex(where: { $0.id == agentID }) else {
            throw AgentCapabilityError.unknownAgent(agentID)
        }
        guard agents[index].status == .active else {
            throw AgentCapabilityError.invalidRequest("agent \(agentID) is \(agents[index].status.rawValue); a grant needs an active agent")
        }
        let fingerprint = rawFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fingerprint.isEmpty, fingerprint.count <= 128 else {
            throw AgentCapabilityError.invalidRequest("device fingerprint must be 1–128 characters")
        }
        let leaseID = rawLease.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !leaseID.isEmpty, leaseID.count <= 80 else {
            throw AgentCapabilityError.invalidRequest("lease id must be 1–80 characters")
        }
        guard !capability.engines.isEmpty || !capability.tools.isEmpty else {
            throw AgentCapabilityError.invalidRequest("a capability declares at least one engine or tool")
        }
        guard !capability.operations.isEmpty else {
            throw AgentCapabilityError.invalidRequest("a capability declares at least one operation")
        }
        guard capability.budget.maxRunsPerHour > 0,
              capability.budget.maxRuntimeSeconds > 0,
              capability.budget.maxPayloadBytes > 0,
              capability.budget.maxPayloadBytes <= 8 * 1_048_576 else {
            throw AgentCapabilityError.invalidRequest("budget values must be positive (payload ≤ 8 MiB)")
        }
        guard !capability.networkScope.allowedHosts.contains("*") else {
            throw AgentCapabilityError.invalidRequest("a wildcard host scope is an escalation; declare concrete hosts")
        }
        let version = max(0, agents[index].capabilityVersion) + 1
        var declared = capability
        declared.version = version
        let grant = CapabilityGrant(
            id: "grant-\(TextKit.fingerprint("\(agentID)|\(fingerprint)|\(leaseID)|\(version)|\(now)", length: 10))",
            agentID: agentID,
            deviceFingerprint: fingerprint,
            leaseID: leaseID,
            capability: declared,
            issuedAt: now
        )
        var nextAgents = agents
        nextAgents[index].capabilityVersion = version
        var nextGrants = grants
        nextGrants.append(grant)
        if nextGrants.count > Self.grantLimit {
            nextGrants.removeFirst(nextGrants.count - Self.grantLimit)
        }
        try persist(
            agents: nextAgents,
            grants: nextGrants,
            events: [CapabilityAuditEvent(
                at: now, verb: "grant", grantID: grant.id, outcome: "ok",
                detail: "engines=\(declared.engines.map(\.rawValue).joined(separator: ",")) tools=\(declared.tools.joined(separator: ",")) v\(version) source=\(source)"
            )]
        )
        return nextGrants.last { $0.id == grant.id } ?? grant
    }

    public func revokeGrant(id: String, source: String = "console") throws -> CapabilityGrant {
        let now = clock()
        guard let index = grants.firstIndex(where: { $0.id == id }) else {
            throw AgentCapabilityError.unknownGrant(id)
        }
        var next = grants
        if next[index].revokedAt == nil {
            next[index].revokedAt = now
            try persist(
                agents: agents,
                grants: next,
                events: [CapabilityAuditEvent(
                    at: now, verb: "revokeGrant", agentID: next[index].agentID,
                    grantID: id, outcome: "ok", detail: "source=\(source)"
                )]
            )
        }
        return next.first { $0.id == id } ?? next[index]
    }

    /// Records one audit entry through the same hardened write path. Used by
    /// the pipeline for deny decisions; verb and detail are bounded by callers.
    public func recordAudit(
        verb: String,
        agentID: String? = nil,
        grantID: String? = nil,
        outcome: String,
        detail: String = ""
    ) {
        let event = CapabilityAuditEvent(
            at: clock(), verb: TextKit.truncate(verb, to: 60),
            agentID: agentID, grantID: grantID,
            outcome: TextKit.truncate(outcome, to: 40),
            detail: TextKit.truncate(detail, to: 240)
        )
        do {
            try persist(agents: agents, grants: grants, events: [event])
        } catch {
            // A deny decision must not be lost because the ledger is down:
            // `persist` already kept the event in memory (with the failure
            // alongside it) and `persistenceHealthy` now reports the problem.
        }
    }

    /// Evaluates against the live records. Re-reads on every call; no cached
    /// decisions.
    public func evaluate(_ request: CapabilityRequest) -> CapabilityDecision {
        let operative = bestGrant(for: request.agentID)
        // With no unrevoked grant left, pass the newest revoked one so the
        // evaluator still reports .grantRevoked instead of .grantMissing.
        let grant = operative ?? grants.last { $0.agentID == request.agentID }
        return evaluator.evaluate(
            request,
            agent: agent(request.agentID),
            grant: grant,
            now: clock()
        )
    }

    /// The evaluator needs one grant; the most recent unrevoked grant for the
    /// agent is the operative one (grants supersede, they do not accumulate).
    public func bestGrant(for agentID: String) -> CapabilityGrant? {
        grants.last { $0.agentID == agentID && $0.revokedAt == nil }
    }

    // MARK: Persistence

    private func persist(
        agents: [AgentRecord],
        grants: [CapabilityGrant],
        events: [CapabilityAuditEvent]
    ) throws {
        guard !writesBlocked else {
            throw AgentCapabilityError.ledgerReadOnly(ledgerWarning ?? "ledger is read-only")
        }
        var nextAudit = audit
        nextAudit.append(contentsOf: events)
        if nextAudit.count > Self.auditLimit {
            nextAudit.removeFirst(nextAudit.count - Self.auditLimit)
        }
        let state = LedgerState(
            agents: agents.sorted { $0.registeredAt < $1.registeredAt },
            grants: grants,
            audit: nextAudit
        )
        do {
            try ledger.save(state)
        } catch let error as PersistenceError {
            persistenceHealthy = false
            lastPersistenceError = error.description
            notePersistence(events: events, error: error)
            throw error
        } catch {
            persistenceHealthy = false
            lastPersistenceError = "\(error)"
            notePersistence(events: events, error: PersistenceError.writeFailed("\(error)"))
            throw PersistenceError.writeFailed("\(error)")
        }
        self.agents = state.agents
        self.grants = state.grants
        self.audit = nextAudit
        persistenceHealthy = true
        lastPersistenceError = nil
    }

    private func notePersistence(events: [CapabilityAuditEvent], error: PersistenceError) {
        var nextAudit = audit
        nextAudit.append(contentsOf: events)
        nextAudit.append(CapabilityAuditEvent(
            at: clock(), verb: "persist", outcome: "failed",
            detail: TextKit.truncate(error.description, to: 240)
        ))
        if nextAudit.count > Self.auditLimit {
            nextAudit.removeFirst(nextAudit.count - Self.auditLimit)
        }
        audit = nextAudit
    }
}
