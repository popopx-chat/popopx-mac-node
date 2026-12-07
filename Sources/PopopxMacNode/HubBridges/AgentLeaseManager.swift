//
//  AgentLeaseManager.swift
//  PopopxMacNode — scoped, short-lived leases for external Agent Hosts
//  (OpenClaw, Linger, …) that drive `/api/engine/invoke` from outside the
//  owner's phone.
//
//  A lease is a bearer token with a name, a TTL, an engine allow-list and a
//  lifecycle (active → frozen ↔ active → revoked; expired by the clock). The
//  manager stores only `SHA-256(token)` — the plaintext exists exactly once, in
//  the issue response. Every invocation that presents a lease is checked for
//  existence, expiry, revocation, freezing and `engine ∈ allowed_engines`; a
//  violation is a `403` at the console route, never a silent downgrade.
//
//  Persistence is transactional through `AgentLeaseLedgerStoring`:
//
//  * `issue` / `resume` / `renew` persist *before* they answer — a token the
//    caller never receives must not exist anywhere, and a widening of authority
//    that could not be written must not happen at all;
//  * `revoke` / `freeze` apply in memory first and persist second — a failed
//    write keeps the restrictive state in this process (fail closed) but the
//    call still throws, because a revocation that did not reach the disk is
//    not a completed revocation;
//  * usage telemetry on `authorize` is best-effort: a failed write never
//    refuses an otherwise valid call, and it is reported through
//    `persistenceHealthy` instead of being swallowed.
//
//  Trust model: the token hash is the only credential. `source`, `agentName`
//  and any device context are audit metadata stamped by the issuing side —
//  they are never an authorization input, and a caller cannot assert them.
//

import Foundation
import CryptoKit

public enum AgentLeaseError: Error, Equatable, Sendable {
    case unknownToken
    case expired(Date)
    case revoked(Date)
    case frozen(Date)
    case engineNotAllowed(engine: String, leaseID: String)
    case invalidRequest(String)
    case persistenceFailed(String)
    /// P3-04: a local console lease is not a remote-execution credential.
    case remoteScopeRequired(String)
    case remoteScopeMismatch(field: String)
    case toolNotAllowed(tool: String, leaseID: String)
    case notYetValid(Date)

    public var message: String {
        switch self {
        case .unknownToken:
            return "租约无效 / the lease is not recognised"
        case let .expired(at):
            return "租约已于 \(Int(at.timeIntervalSince1970)) 过期 / the lease expired at \(Int(at.timeIntervalSince1970))"
        case let .revoked(at):
            return "租约已于 \(Int(at.timeIntervalSince1970)) 吊销 / the lease was revoked at \(Int(at.timeIntervalSince1970))"
        case let .frozen(at):
            return "租约已于 \(Int(at.timeIntervalSince1970)) 冻结 / the lease was frozen at \(Int(at.timeIntervalSince1970))"
        case let .engineNotAllowed(engine, leaseID):
            return "引擎 \(engine) 不在租约 \(leaseID) 白名单内 / engine \(engine) is not in lease \(leaseID)'s allow-list"
        case let .invalidRequest(detail):
            return detail
        case let .persistenceFailed(detail):
            return "租约账本持久化失败 / the lease ledger could not be persisted: \(detail)"
        case let .remoteScopeRequired(leaseID):
            return "租约 \(leaseID) 未绑定远程节点，不能用于远程执行 / lease \(leaseID) carries no remote scope and cannot authorize remote execution"
        case let .remoteScopeMismatch(field):
            return "远程租约的 \(field) 与本请求不匹配 / the remote lease's \(field) does not match this request"
        case let .toolNotAllowed(tool, leaseID):
            return "工具 \(tool) 不在租约 \(leaseID) 的远程范围内 / tool \(tool) is outside lease \(leaseID)'s remote scope"
        case let .notYetValid(at):
            return "租约在 \(Int(at.timeIntervalSince1970)) 才生效 / the lease is not valid before \(Int(at.timeIntervalSince1970))"
        }
    }
}

/// P3-04: the binding that turns a local bearer lease into a remote-execution
/// lease. Every field is an authorization input on the *target*: the target
/// re-checks source, target, engine, tool and the capability version locally —
/// the source node's claim is never enough. `skewToleranceSeconds` bounds how
/// much clock difference the target accepts around expiry/validity.
public struct RemoteLeaseScope: Codable, Sendable, Equatable {
    public static let maximumSkewSeconds = 120

    public var sourceNodeID: String
    public var targetNodeID: String
    public var toolIDs: [String]
    public var capabilityVersion: Int
    public var skewToleranceSeconds: Int

    public init(
        sourceNodeID: String,
        targetNodeID: String,
        toolIDs: [String],
        capabilityVersion: Int,
        skewToleranceSeconds: Int = 30
    ) {
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.toolIDs = toolIDs
        self.capabilityVersion = capabilityVersion
        self.skewToleranceSeconds = skewToleranceSeconds
    }
}

/// One lease as the console, the phone and the ledger see it. `tokenHash` is
/// the only stored form of the secret and is never part of `AgentLeaseRow`.
public struct AgentLeaseRecord: Codable, Sendable, Equatable {
    public var id: String
    public var label: String
    public var engines: [EngineKind]
    public var createdAt: Date
    public var expiresAt: Date
    public var revokedAt: Date?
    public var frozenAt: Date?
    public var renewedAt: Date?
    public var lastUsedAt: Date?
    public var useCount: Int
    public var tokenFingerprint: String
    public var tokenHash: String
    /// Bumped on every mutation; the ledger's merge uses it to order
    /// concurrent writers.
    public var version: Int
    /// Who issued the lease (`console`, `phone`, …). Audit metadata, never an
    /// authorization input.
    public var source: String
    public var agentName: String?
    /// Present only for mesh leases. `nil` means a purely local console lease,
    /// which `authorizeRemote` refuses outright.
    public var remoteScope: RemoteLeaseScope?

    public init(
        id: String,
        label: String,
        engines: [EngineKind],
        createdAt: Date,
        expiresAt: Date,
        revokedAt: Date? = nil,
        frozenAt: Date? = nil,
        renewedAt: Date? = nil,
        lastUsedAt: Date? = nil,
        useCount: Int = 0,
        tokenFingerprint: String,
        tokenHash: String,
        version: Int = 1,
        source: String = "console",
        agentName: String? = nil,
        remoteScope: RemoteLeaseScope? = nil
    ) {
        self.id = id
        self.label = label
        self.engines = engines
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.frozenAt = frozenAt
        self.renewedAt = renewedAt
        self.lastUsedAt = lastUsedAt
        self.useCount = useCount
        self.tokenFingerprint = tokenFingerprint
        self.tokenHash = tokenHash
        self.version = version
        self.source = source
        self.agentName = agentName
        self.remoteScope = remoteScope
    }

    /// Hand-written decoding: a ledger written before schema 2 has none of the
    /// lifecycle fields, and losing the owner's leases to a decode failure is
    /// exactly the upgrade hazard this file exists to prevent.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        engines = try container.decode([EngineKind].self, forKey: .engines)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        revokedAt = try container.decodeIfPresent(Date.self, forKey: .revokedAt)
        frozenAt = try container.decodeIfPresent(Date.self, forKey: .frozenAt)
        renewedAt = try container.decodeIfPresent(Date.self, forKey: .renewedAt)
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
        tokenFingerprint = try container.decode(String.self, forKey: .tokenFingerprint)
        tokenHash = try container.decode(String.self, forKey: .tokenHash)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "legacy"
        agentName = try container.decodeIfPresent(String.self, forKey: .agentName)
        remoteScope = try container.decodeIfPresent(RemoteLeaseScope.self, forKey: .remoteScope)
    }

    enum CodingKeys: String, CodingKey {
        case id, label, engines, createdAt, expiresAt, revokedAt, frozenAt, renewedAt
        case lastUsedAt, useCount, tokenFingerprint, tokenHash, version, source, agentName, remoteScope
    }

    public func state(at moment: Date) -> String {
        if revokedAt != nil { return "revoked" }
        if moment >= expiresAt { return "expired" }
        if frozenAt != nil { return "frozen" }
        return "active"
    }
}

/// The public projection: no hash, no plaintext.
public struct AgentLeaseRow: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var engines: [String]
    public var state: String
    public var createdAt: Date
    public var expiresAt: Date
    public var revokedAt: Date?
    public var frozenAt: Date?
    public var renewedAt: Date?
    public var lastUsedAt: Date?
    public var useCount: Int
    public var tokenFingerprint: String
    public var expiresInSeconds: Int
    public var version: Int
    public var source: String
    public var remoteScope: RemoteLeaseScope?

    public init(record: AgentLeaseRecord, at moment: Date) {
        self.id = record.id
        self.label = record.label
        self.engines = record.engines.map(\.rawValue)
        self.state = record.state(at: moment)
        self.createdAt = record.createdAt
        self.expiresAt = record.expiresAt
        self.revokedAt = record.revokedAt
        self.frozenAt = record.frozenAt
        self.renewedAt = record.renewedAt
        self.lastUsedAt = record.lastUsedAt
        self.useCount = record.useCount
        self.tokenFingerprint = record.tokenFingerprint
        self.expiresInSeconds = max(0, Int(record.expiresAt.timeIntervalSince(moment)))
        self.version = record.version
        self.source = record.source
        self.remoteScope = record.remoteScope
    }
}

public struct AgentLeaseSnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var leases: [AgentLeaseRow]
    public var activeCount: Int
    public var boundary: String
    /// `false` after a persistence failure or when writes are walled off; the
    /// console renders it instead of pretending the ledger is healthy.
    public var persistenceHealthy: Bool
    /// Quarantine notice / incompatible schema / last persistence error.
    public var ledgerWarning: String?
    /// The newest persisted-or-pending lifecycle events, newest last.
    public var audit: [AgentLeaseAuditEvent]

    public init(
        enabled: Bool,
        leases: [AgentLeaseRow],
        activeCount: Int,
        boundary: String,
        persistenceHealthy: Bool = true,
        ledgerWarning: String? = nil,
        audit: [AgentLeaseAuditEvent] = []
    ) {
        self.enabled = enabled
        self.leases = leases
        self.activeCount = activeCount
        self.boundary = boundary
        self.persistenceHealthy = persistenceHealthy
        self.ledgerWarning = ledgerWarning
        self.audit = audit
    }

    public static let boundary =
        "仅存 SHA-256 哈希，明文只在签发那一刻返回一次 · 过期/吊销/冻结/越权引擎一律 403 · 吊销立即落盘，写失败会如实报错 / only the SHA-256 hash is stored and the plaintext is returned once · expired, revoked, frozen or out-of-scope engines are refused with 403 · revocation is persisted before success is reported"

    public static let disabled = AgentLeaseSnapshot(
        enabled: false,
        leases: [],
        activeCount: 0,
        boundary: boundary
    )
}

/// Issue response: the only place in the whole system a plaintext token exists
/// outside a request that already presented it.
public struct AgentLeaseIssue: Sendable, Equatable {
    public var lease: AgentLeaseRow
    public var token: String

    public init(lease: AgentLeaseRow, token: String) {
        self.lease = lease
        self.token = token
    }
}

public struct AgentLeaseControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var label: String?
    public var ttlSeconds: Int?
    public var engines: [String]?
    public var leaseID: String?
    /// Stamped by the issuing surface (`console`, `phone`, …). Audit metadata.
    public var source: String?
    public var agentName: String?

    public init(
        verb: String,
        label: String? = nil,
        ttlSeconds: Int? = nil,
        engines: [String]? = nil,
        leaseID: String? = nil,
        source: String? = nil,
        agentName: String? = nil
    ) {
        self.verb = verb
        self.label = label
        self.ttlSeconds = ttlSeconds
        self.engines = engines
        self.leaseID = leaseID
        self.source = source
        self.agentName = agentName
    }
}

public struct AgentLeaseControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var outcome: String
    public var detail: String
    public var token: String?
    public var leases: AgentLeaseSnapshot

    public init(
        ok: Bool,
        verb: String,
        outcome: String,
        detail: String,
        token: String? = nil,
        leases: AgentLeaseSnapshot
    ) {
        self.ok = ok
        self.verb = verb
        self.outcome = outcome
        self.detail = detail
        self.token = token
        self.leases = leases
    }
}

public actor AgentLeaseManager {
    public static let recordLimit = 64
    public static let minimumTTLSeconds = 300
    public static let maximumTTLSeconds = 7 * 86_400
    public static let tokenPrefix = "ppxlease-"
    public static let ttlPresets = [3_600, 86_400]

    private let ledger: any AgentLeaseLedgerStoring
    private let clock: @Sendable () -> Date
    private var records: [AgentLeaseRecord]
    private var audit: [AgentLeaseAuditEvent]
    private let ledgerWarning: String?
    private var writesBlocked: Bool
    private var persistenceHealthy: Bool
    private var lastPersistenceError: String?

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(ledger: FileAgentLeaseLedger(url: ledgerURL), now: now)
    }

    public init(ledger: any AgentLeaseLedgerStoring, now: @escaping @Sendable () -> Date = { Date() }) {
        self.ledger = ledger
        self.clock = now
        var loaded = AgentLeaseLedgerState.empty
        var warning: String?
        var blocked = false
        do {
            let result = try ledger.load()
            loaded = result.state
            warning = result.warning
            blocked = result.readOnly
        } catch {
            // Unknown disk state: start empty, refuse every write, and say so.
            warning = "ledger 不可读，已按空账本启动并暂停写入 / the ledger is unreadable; started empty and blocked writes: \(error)"
            blocked = true
        }
        self.records = Self.trimmed(loaded.records, at: clock())
        self.audit = Array(loaded.audit.suffix(AgentLeaseLedgerState.auditLimit))
        self.ledgerWarning = warning
        self.writesBlocked = blocked
        self.persistenceHealthy = !blocked
        self.lastPersistenceError = nil
    }

    // MARK: Issue

    public func issue(
        label rawLabel: String,
        ttlSeconds requestedTTL: Int,
        allowedEngines rawEngines: [String],
        source rawSource: String? = nil,
        agentName rawAgent: String? = nil
    ) throws -> AgentLeaseIssue {
        try issueRecord(
            label: rawLabel,
            ttlSeconds: requestedTTL,
            allowedEngines: rawEngines,
            remoteScope: nil,
            verb: "issue",
            source: rawSource,
            agentName: rawAgent
        )
    }

    /// P3-04: a lease that names the pair it authorizes. The target node
    /// re-checks every scope field locally in `authorizeRemote`; carrying the
    /// token is necessary but never sufficient.
    public func issueRemote(
        label rawLabel: String,
        ttlSeconds requestedTTL: Int,
        allowedEngines rawEngines: [String],
        sourceNodeID: String,
        targetNodeID: String,
        toolIDs rawToolIDs: [String],
        capabilityVersion: Int,
        skewToleranceSeconds: Int = 30,
        source rawSource: String? = nil,
        agentName rawAgent: String? = nil
    ) throws -> AgentLeaseIssue {
        let scope = try Self.validatedRemoteScope(
            sourceNodeID: sourceNodeID,
            targetNodeID: targetNodeID,
            toolIDs: rawToolIDs,
            capabilityVersion: capabilityVersion,
            skewToleranceSeconds: skewToleranceSeconds
        )
        return try issueRecord(
            label: rawLabel,
            ttlSeconds: requestedTTL,
            allowedEngines: rawEngines,
            remoteScope: scope,
            verb: "issueRemote",
            source: rawSource,
            agentName: rawAgent
        )
    }

    private func issueRecord(
        label rawLabel: String,
        ttlSeconds requestedTTL: Int,
        allowedEngines rawEngines: [String],
        remoteScope: RemoteLeaseScope?,
        verb: String,
        source rawSource: String?,
        agentName rawAgent: String?
    ) throws -> AgentLeaseIssue {
        let now = clock()
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 60 else {
            throw AgentLeaseError.invalidRequest("租约名称需为 1–60 字符 / the label must be 1–60 characters")
        }
        guard requestedTTL >= Self.minimumTTLSeconds, requestedTTL <= Self.maximumTTLSeconds else {
            throw AgentLeaseError.invalidRequest(
                "TTL 需在 \(Self.minimumTTLSeconds)–\(Self.maximumTTLSeconds) 秒之间 / the TTL must be between \(Self.minimumTTLSeconds) and \(Self.maximumTTLSeconds) seconds"
            )
        }
        var engines: [EngineKind] = []
        for raw in rawEngines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let engine = EngineKind(rawValue: trimmed) else {
                throw AgentLeaseError.invalidRequest("未知引擎 / unknown engine: \(TextKit.truncate(trimmed, to: 40))")
            }
            if !engines.contains(engine) { engines.append(engine) }
        }
        guard !engines.isEmpty else {
            throw AgentLeaseError.invalidRequest("至少选择一个引擎 / at least one engine must be allowed")
        }

        let token = Self.tokenPrefix + TextKit.base64URL(TextKit.randomBytes(32))
        let record = AgentLeaseRecord(
            id: "lease-\(TextKit.fingerprint(token, length: 10))",
            label: label,
            engines: engines,
            createdAt: now,
            expiresAt: now.addingTimeInterval(TimeInterval(requestedTTL)),
            tokenFingerprint: TextKit.fingerprint(token, length: 12),
            tokenHash: Digest.sha256Hex(Data(token.utf8)),
            source: Self.normalisedSource(rawSource),
            agentName: rawAgent.map { TextKit.truncate($0.trimmingCharacters(in: .whitespacesAndNewlines), to: 60) },
            remoteScope: remoteScope
        )
        var next = records
        next.append(record)
        next = Self.trimmed(next, at: now)
        // Persist-first: a token the caller never receives must not exist, and
        // a successful answer must mean the record is on disk.
        try persist(next, events: [AgentLeaseAuditEvent(
            at: now,
            verb: verb,
            leaseID: record.id,
            outcome: "ok",
            detail: remoteScope.map { scope in
                "engines=\(engines.map(\.rawValue).joined(separator: ",")) ttl=\(requestedTTL)s remote=\(scope.sourceNodeID)->\(scope.targetNodeID) tools=\(scope.toolIDs.joined(separator: ","))"
            } ?? "engines=\(engines.map(\.rawValue).joined(separator: ",")) ttl=\(requestedTTL)s",
            source: record.source
        )])
        let persisted = records.first { $0.id == record.id } ?? record
        return AgentLeaseIssue(lease: AgentLeaseRow(record: persisted, at: now), token: token)
    }

    private static func validatedRemoteScope(
        sourceNodeID: String,
        targetNodeID: String,
        toolIDs rawToolIDs: [String],
        capabilityVersion: Int,
        skewToleranceSeconds: Int
    ) throws -> RemoteLeaseScope {
        let nodeIDPattern = "^[a-z0-9][a-z0-9-]{7,63}$"
        let source = sourceNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard source.range(of: nodeIDPattern, options: .regularExpression) != nil,
              target.range(of: nodeIDPattern, options: .regularExpression) != nil else {
            throw AgentLeaseError.invalidRequest("远程租约要求合法的小写 nodeID / a remote lease requires lowercase node ids (8–64 chars of [a-z0-9-])")
        }
        guard source != target else {
            throw AgentLeaseError.invalidRequest("远程租约的源与目标必须是不同节点 / a remote lease must name two different nodes")
        }
        var tools: [String] = []
        for raw in rawToolIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 64 else {
                throw AgentLeaseError.invalidRequest("工具 ID 需为 1–64 字符 / tool ids must be 1–64 characters")
            }
            if !tools.contains(trimmed) { tools.append(trimmed) }
        }
        guard !tools.isEmpty else {
            throw AgentLeaseError.invalidRequest("远程租约必须至少列出一个工具 / a remote lease must allow at least one tool")
        }
        guard capabilityVersion >= 1 else {
            throw AgentLeaseError.invalidRequest("capabilityVersion 必须 ≥ 1 / capabilityVersion must be at least 1")
        }
        guard skewToleranceSeconds >= 0, skewToleranceSeconds <= RemoteLeaseScope.maximumSkewSeconds else {
            throw AgentLeaseError.invalidRequest("skew 允许 0–\(RemoteLeaseScope.maximumSkewSeconds) 秒 / skew tolerance must be 0–\(RemoteLeaseScope.maximumSkewSeconds) seconds")
        }
        return RemoteLeaseScope(
            sourceNodeID: source,
            targetNodeID: target,
            toolIDs: tools,
            capabilityVersion: capabilityVersion,
            skewToleranceSeconds: skewToleranceSeconds
        )
    }

    // MARK: Authorize

    /// Called by the console route before an external Agent Host request reaches
    /// an engine. Every rejection is a 403 upstream.
    public func authorize(token: String, engine: EngineKind) throws -> AgentLeaseRow {
        let now = clock()
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.tokenPrefix) else {
            note(verb: "authorize", outcome: "refused", detail: "prefix mismatch", source: "engine")
            throw AgentLeaseError.unknownToken
        }
        let digest = Digest.sha256Hex(Data(trimmed.utf8))
        guard let index = records.firstIndex(where: { Digest.matches($0.tokenHash, digest) }) else {
            note(verb: "authorize", outcome: "refused", detail: "unknown token", source: "engine")
            throw AgentLeaseError.unknownToken
        }
        let record = records[index]
        if let revokedAt = record.revokedAt {
            note(verb: "authorize", leaseID: record.id, outcome: "refused", detail: "revoked", source: "engine")
            throw AgentLeaseError.revoked(revokedAt)
        }
        guard now < record.expiresAt else {
            note(verb: "authorize", leaseID: record.id, outcome: "refused", detail: "expired", source: "engine")
            throw AgentLeaseError.expired(record.expiresAt)
        }
        if let frozenAt = record.frozenAt {
            note(verb: "authorize", leaseID: record.id, outcome: "refused", detail: "frozen", source: "engine")
            throw AgentLeaseError.frozen(frozenAt)
        }
        guard record.engines.contains(engine) else {
            note(verb: "authorize", leaseID: record.id, outcome: "refused", detail: "engine \(engine.rawValue) not allowed", source: "engine")
            throw AgentLeaseError.engineNotAllowed(engine: engine.rawValue, leaseID: record.id)
        }
        records[index].lastUsedAt = now
        records[index].useCount += 1
        // Captured before `persist` because a successful write adopts the
        // merged array, whose ordering is the store's, not this index's.
        let row = AgentLeaseRow(record: records[index], at: now)
        // Usage telemetry is not an authorization gate: a failed write is
        // reported through `persistenceHealthy`, never turned into a refusal.
        do {
            try persist(records, events: [])
        } catch {
            // persist() already recorded the error and audit event.
        }
        return row
    }

    /// P3-04 target-side check. Runs on the node that is about to execute and
    /// re-derives everything locally: the record must exist, carry a remote
    /// scope naming exactly this pair, and allow this engine and tool. A local
    /// console lease is refused — possession of a token alone never authorizes
    /// remote execution. Revocation is checked before any skew grace.
    public func authorizeRemote(
        token: String,
        sourceNodeID: String,
        targetNodeID: String,
        toolID: String,
        engine: EngineKind
    ) throws -> AgentLeaseRow {
        let now = clock()
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.tokenPrefix) else {
            note(verb: "authorizeRemote", outcome: "refused", detail: "prefix mismatch", source: "mesh-target")
            throw AgentLeaseError.unknownToken
        }
        let digest = Digest.sha256Hex(Data(trimmed.utf8))
        guard let index = records.firstIndex(where: { Digest.matches($0.tokenHash, digest) }) else {
            note(verb: "authorizeRemote", outcome: "refused", detail: "unknown token", source: "mesh-target")
            throw AgentLeaseError.unknownToken
        }
        let record = records[index]
        guard let scope = record.remoteScope else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "local lease presented for remote execution", source: "mesh-target")
            throw AgentLeaseError.remoteScopeRequired(record.id)
        }
        if let revokedAt = record.revokedAt {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "revoked", source: "mesh-target")
            throw AgentLeaseError.revoked(revokedAt)
        }
        let skew = TimeInterval(scope.skewToleranceSeconds)
        guard now < record.expiresAt.addingTimeInterval(skew) else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "expired", source: "mesh-target")
            throw AgentLeaseError.expired(record.expiresAt)
        }
        guard now.addingTimeInterval(skew) >= record.createdAt else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "not yet valid", source: "mesh-target")
            throw AgentLeaseError.notYetValid(record.createdAt)
        }
        if let frozenAt = record.frozenAt {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "frozen", source: "mesh-target")
            throw AgentLeaseError.frozen(frozenAt)
        }
        guard scope.sourceNodeID == sourceNodeID else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "source mismatch", source: "mesh-target")
            throw AgentLeaseError.remoteScopeMismatch(field: "sourceNodeID")
        }
        guard scope.targetNodeID == targetNodeID else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "target mismatch", source: "mesh-target")
            throw AgentLeaseError.remoteScopeMismatch(field: "targetNodeID")
        }
        guard record.engines.contains(engine) else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "engine \(engine.rawValue) not allowed", source: "mesh-target")
            throw AgentLeaseError.engineNotAllowed(engine: engine.rawValue, leaseID: record.id)
        }
        guard scope.toolIDs.contains(toolID) else {
            note(verb: "authorizeRemote", leaseID: record.id, outcome: "refused", detail: "tool \(toolID) outside scope", source: "mesh-target")
            throw AgentLeaseError.toolNotAllowed(tool: toolID, leaseID: record.id)
        }
        records[index].lastUsedAt = now
        records[index].useCount += 1
        let row = AgentLeaseRow(record: records[index], at: now)
        do {
            try persist(records, events: [])
        } catch {
            // Usage telemetry is never an authorization gate; persist() already
            // recorded the failure and marked the ledger unhealthy.
        }
        return row
    }

    // MARK: Revoke

    /// Applies the revocation in memory first (fail closed) and persists it
    /// second; on a persistence failure the call throws — success is only
    /// reported once the ledger write completed.
    @discardableResult
    public func revoke(id: String, source: String = "console") throws -> AgentLeaseRow? {
        let now = clock()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            note(verb: "revoke", leaseID: id, outcome: "refused", detail: "no such lease", source: source)
            return nil
        }
        if records[index].revokedAt != nil {
            return AgentLeaseRow(record: records[index], at: now)
        }
        records[index].revokedAt = now
        records[index].version += 1
        try persist(records, events: [AgentLeaseAuditEvent(
            at: now,
            verb: "revoke",
            leaseID: id,
            outcome: "ok",
            detail: "revoked",
            source: source
        )])
        guard let updated = records.first(where: { $0.id == id }) else { return nil }
        return AgentLeaseRow(record: updated, at: now)
    }

    @discardableResult
    public func revokeAll(source: String = "console") throws -> Int {
        let now = clock()
        var count = 0
        for index in records.indices where records[index].revokedAt == nil {
            records[index].revokedAt = now
            records[index].version += 1
            count += 1
        }
        if count > 0 {
            try persist(records, events: [AgentLeaseAuditEvent(
                at: now,
                verb: "revokeAll",
                outcome: "ok",
                detail: "\(count) leases revoked",
                source: source
            )])
        }
        return count
    }

    /// P3-04: revoking a node cascades to every lease that names it on either
    /// side. Fail-closed like `revoke`/`revokeAll`: the in-memory revocation is
    /// applied even when the write fails, and the failure is thrown.
    @discardableResult
    public func revokeForNode(_ nodeID: String, source: String = "mesh") throws -> Int {
        let now = clock()
        var count = 0
        for index in records.indices where records[index].revokedAt == nil {
            guard let scope = records[index].remoteScope,
                  scope.sourceNodeID == nodeID || scope.targetNodeID == nodeID else { continue }
            records[index].revokedAt = now
            records[index].version += 1
            count += 1
        }
        if count > 0 {
            try persist(records, events: [AgentLeaseAuditEvent(
                at: now,
                verb: "revokeForNode",
                outcome: "ok",
                detail: "\(count) leases revoked for node \(TextKit.truncate(nodeID, to: 64))",
                source: source
            )])
        }
        return count
    }

    // MARK: Freeze / resume / renew

    /// A frozen lease keeps its record and token hash but refuses every call
    /// until an explicit `resume`. Fail-closed like `revoke`: the freeze is
    /// applied in memory even when the write fails, and the failure is thrown.
    @discardableResult
    public func freeze(id: String, source: String = "console") throws -> AgentLeaseRow? {
        let now = clock()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            note(verb: "freeze", leaseID: id, outcome: "refused", detail: "no such lease", source: source)
            return nil
        }
        if let revokedAt = records[index].revokedAt {
            throw AgentLeaseError.revoked(revokedAt)
        }
        if records[index].frozenAt != nil {
            return AgentLeaseRow(record: records[index], at: now)
        }
        records[index].frozenAt = now
        records[index].version += 1
        try persist(records, events: [AgentLeaseAuditEvent(
            at: now,
            verb: "freeze",
            leaseID: id,
            outcome: "ok",
            detail: "frozen",
            source: source
        )])
        guard let updated = records.first(where: { $0.id == id }) else { return nil }
        return AgentLeaseRow(record: updated, at: now)
    }

    /// Persist-first: a widening of authority that could not be written must
    /// not exist in memory either.
    @discardableResult
    public func resume(id: String, source: String = "console") throws -> AgentLeaseRow? {
        let now = clock()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            note(verb: "resume", leaseID: id, outcome: "refused", detail: "no such lease", source: source)
            return nil
        }
        if let revokedAt = records[index].revokedAt {
            throw AgentLeaseError.revoked(revokedAt)
        }
        guard now < records[index].expiresAt else {
            throw AgentLeaseError.expired(records[index].expiresAt)
        }
        guard records[index].frozenAt != nil else {
            return AgentLeaseRow(record: records[index], at: now)
        }
        var next = records
        next[index].frozenAt = nil
        next[index].version += 1
        try persist(next, events: [AgentLeaseAuditEvent(
            at: now,
            verb: "resume",
            leaseID: id,
            outcome: "ok",
            detail: "resumed",
            source: source
        )])
        guard let updated = records.first(where: { $0.id == id }) else { return nil }
        return AgentLeaseRow(record: updated, at: now)
    }

    /// Extends the expiry from *now*. Persist-first, same rule as `resume`.
    @discardableResult
    public func renew(id: String, ttlSeconds requestedTTL: Int, source: String = "console") throws -> AgentLeaseRow? {
        let now = clock()
        guard requestedTTL >= Self.minimumTTLSeconds, requestedTTL <= Self.maximumTTLSeconds else {
            throw AgentLeaseError.invalidRequest(
                "TTL 需在 \(Self.minimumTTLSeconds)–\(Self.maximumTTLSeconds) 秒之间 / the TTL must be between \(Self.minimumTTLSeconds) and \(Self.maximumTTLSeconds) seconds"
            )
        }
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            note(verb: "renew", leaseID: id, outcome: "refused", detail: "no such lease", source: source)
            return nil
        }
        if let revokedAt = records[index].revokedAt {
            throw AgentLeaseError.revoked(revokedAt)
        }
        var next = records
        next[index].expiresAt = now.addingTimeInterval(TimeInterval(requestedTTL))
        next[index].renewedAt = now
        next[index].version += 1
        try persist(next, events: [AgentLeaseAuditEvent(
            at: now,
            verb: "renew",
            leaseID: id,
            outcome: "ok",
            detail: "ttl=\(requestedTTL)s",
            source: source
        )])
        guard let updated = records.first(where: { $0.id == id }) else { return nil }
        return AgentLeaseRow(record: updated, at: now)
    }

    // MARK: Presentation

    public func snapshot() -> AgentLeaseSnapshot {
        let now = clock()
        let rows = records
            .sorted { $0.createdAt > $1.createdAt }
            .map { AgentLeaseRow(record: $0, at: now) }
        return AgentLeaseSnapshot(
            enabled: true,
            leases: rows,
            activeCount: rows.filter { $0.state == "active" }.count,
            boundary: AgentLeaseSnapshot.boundary,
            persistenceHealthy: persistenceHealthy && !writesBlocked,
            ledgerWarning: ledgerWarning ?? lastPersistenceError.map {
                "最近一次持久化失败 / last persistence failure: \($0)"
            },
            audit: Array(audit.suffix(20))
        )
    }

    /// The console's one control surface. `issue` is the only verb whose answer
    /// carries a token.
    public func control(_ request: AgentLeaseControlRequest) -> AgentLeaseControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = Self.normalisedSource(request.source)
        switch verb {
        case "issue":
            do {
                let engines = request.engines ?? []
                let ttl = request.ttlSeconds ?? Self.ttlPresets[0]
                let issued = try issue(
                    label: request.label ?? "",
                    ttlSeconds: ttl,
                    allowedEngines: engines,
                    source: source,
                    agentName: request.agentName
                )
                return AgentLeaseControlReport(
                    ok: true,
                    verb: verb,
                    outcome: "issued",
                    detail: "已签发 \(issued.lease.id)，明文令牌只显示这一次 / issued \(issued.lease.id); the plaintext token is shown once",
                    token: issued.token,
                    leases: snapshot()
                )
            } catch let error as AgentLeaseError {
                return failure(verb: verb, detail: error.message, source: source)
            } catch {
                return failure(verb: verb, detail: String(describing: error), source: source)
            }
        case "revoke":
            guard let id = request.leaseID, !id.isEmpty else {
                return failure(verb: verb, detail: "缺少 leaseID / the lease id is missing", source: source)
            }
            do {
                guard let row = try revoke(id: id, source: source) else {
                    return failure(verb: verb, detail: "未知租约 / no such lease: \(id)", source: source)
                }
                return AgentLeaseControlReport(
                    ok: true,
                    verb: verb,
                    outcome: "revoked",
                    detail: "租约 \(row.id) 已吊销并落盘 / lease \(row.id) is revoked and persisted",
                    leases: snapshot()
                )
            } catch let error as AgentLeaseError {
                return failure(verb: verb, detail: Self.persistenceNote(error), source: source)
            } catch {
                return failure(verb: verb, detail: String(describing: error), source: source)
            }
        case "revokeall", "revoke_all":
            do {
                let count = try revokeAll(source: source)
                return AgentLeaseControlReport(
                    ok: true,
                    verb: "revokeAll",
                    outcome: "revoked",
                    detail: "已吊销 \(count) 个租约并落盘 / \(count) leases revoked and persisted",
                    leases: snapshot()
                )
            } catch let error as AgentLeaseError {
                return failure(verb: verb, detail: Self.persistenceNote(error), source: source)
            } catch {
                return failure(verb: verb, detail: String(describing: error), source: source)
            }
        case "freeze":
            guard let id = request.leaseID, !id.isEmpty else {
                return failure(verb: verb, detail: "缺少 leaseID / the lease id is missing", source: source)
            }
            do {
                guard let row = try freeze(id: id, source: source) else {
                    return failure(verb: verb, detail: "未知租约 / no such lease: \(id)", source: source)
                }
                return AgentLeaseControlReport(
                    ok: true,
                    verb: verb,
                    outcome: "frozen",
                    detail: "租约 \(row.id) 已冻结并落盘 / lease \(row.id) is frozen and persisted",
                    leases: snapshot()
                )
            } catch let error as AgentLeaseError {
                return failure(verb: verb, detail: Self.persistenceNote(error), source: source)
            } catch {
                return failure(verb: verb, detail: String(describing: error), source: source)
            }
        case "resume":
            guard let id = request.leaseID, !id.isEmpty else {
                return failure(verb: verb, detail: "缺少 leaseID / the lease id is missing", source: source)
            }
            do {
                guard let row = try resume(id: id, source: source) else {
                    return failure(verb: verb, detail: "未知租约 / no such lease: \(id)", source: source)
                }
                return AgentLeaseControlReport(
                    ok: true,
                    verb: verb,
                    outcome: "resumed",
                    detail: "租约 \(row.id) 已恢复 / lease \(row.id) is resumed",
                    leases: snapshot()
                )
            } catch let error as AgentLeaseError {
                return failure(verb: verb, detail: error.message, source: source)
            } catch {
                return failure(verb: verb, detail: String(describing: error), source: source)
            }
        case "renew":
            guard let id = request.leaseID, !id.isEmpty else {
                return failure(verb: verb, detail: "缺少 leaseID / the lease id is missing", source: source)
            }
            do {
                let ttl = request.ttlSeconds ?? Self.ttlPresets[0]
                guard let row = try renew(id: id, ttlSeconds: ttl, source: source) else {
                    return failure(verb: verb, detail: "未知租约 / no such lease: \(id)", source: source)
                }
                return AgentLeaseControlReport(
                    ok: true,
                    verb: verb,
                    outcome: "renewed",
                    detail: "租约 \(row.id) 已续期 \(ttl)s / lease \(row.id) renewed for \(ttl)s",
                    leases: snapshot()
                )
            } catch let error as AgentLeaseError {
                return failure(verb: verb, detail: error.message, source: source)
            } catch {
                return failure(verb: verb, detail: String(describing: error), source: source)
            }
        default:
            return failure(verb: verb, detail: "未知操作 / unknown verb: \(TextKit.truncate(verb, to: 24))", source: source)
        }
    }

    // MARK: Persistence

    private func failure(verb: String, detail: String, source: String) -> AgentLeaseControlReport {
        note(verb: verb, outcome: "refused", detail: detail, source: source)
        return AgentLeaseControlReport(ok: false, verb: verb, outcome: "refused", detail: detail, leases: snapshot())
    }

    /// Appends an event to the in-memory audit tail. Refusals are surfaced in
    /// the snapshot and travel to disk with the next successful mutation; they
    /// never trigger a write of their own (an attacker must not be able to
    /// force disk traffic by spraying bad tokens).
    private func note(verb: String, leaseID: String = "", outcome: String, detail: String, source: String) {
        audit.append(AgentLeaseAuditEvent(
            at: clock(),
            verb: verb,
            leaseID: leaseID,
            outcome: outcome,
            detail: TextKit.truncate(detail, to: 120),
            source: source
        ))
        audit = Self.bounded(audit)
    }

    /// Persists a candidate state. On success adopts the merged state the store
    /// returned; on failure records the error, marks the ledger unhealthy and
    /// throws — the caller decides whether that failure is fatal to the request.
    private func persist(_ next: [AgentLeaseRecord], events: [AgentLeaseAuditEvent]) throws {
        let candidate = AgentLeaseLedgerState(
            schemaVersion: AgentLeaseLedgerState.currentSchemaVersion,
            records: next,
            audit: Self.bounded(audit + events)
        )
        guard !writesBlocked else {
            let reason = ledgerWarning ?? "ledger 为只读 / the ledger is read-only"
            lastPersistenceError = reason
            persistenceHealthy = false
            throw AgentLeaseError.persistenceFailed(reason)
        }
        do {
            let persisted = try ledger.save(candidate)
            records = Self.trimmed(persisted.records, at: clock())
            audit = Self.bounded(persisted.audit)
            persistenceHealthy = true
            lastPersistenceError = nil
        } catch {
            let detail = String(describing: error)
            lastPersistenceError = detail
            persistenceHealthy = false
            audit = Self.bounded(candidate.audit + [AgentLeaseAuditEvent(
                at: clock(),
                verb: "persist",
                outcome: "failed",
                detail: TextKit.truncate(detail, to: 160),
                source: ""
            )])
            throw AgentLeaseError.persistenceFailed(detail)
        }
    }

    private static func persistenceNote(_ error: AgentLeaseError) -> String {
        if case .persistenceFailed = error {
            return error.message + "（本进程内限制状态已生效；重启可能按磁盘旧状态恢复，请修复后重试 / the restriction is live in this process; a restart may reload the older on-disk state unless the write succeeds）"
        }
        return error.message
    }

    private static func bounded(_ events: [AgentLeaseAuditEvent]) -> [AgentLeaseAuditEvent] {
        events.count > AgentLeaseLedgerState.auditLimit
            ? Array(events.suffix(AgentLeaseLedgerState.auditLimit))
            : events
    }

    private static func normalisedSource(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "console" }
        return TextKit.truncate(trimmed, to: 40)
    }

    /// Oldest first out, terminal leases before live ones.
    private static func trimmed(_ input: [AgentLeaseRecord], at now: Date) -> [AgentLeaseRecord] {
        guard input.count > recordLimit else { return input }
        let sorted = input.sorted { lhs, rhs in
            let lhsState = lhs.state(at: now)
            let rhsState = rhs.state(at: now)
            let lhsLive = lhsState == "active" || lhsState == "frozen"
            let rhsLive = rhsState == "active" || rhsState == "frozen"
            if lhsLive != rhsLive { return !lhsLive }
            return lhs.createdAt < rhs.createdAt
        }
        let keep = Set(sorted.suffix(recordLimit).map(\.id))
        return input.filter { keep.contains($0.id) }
    }
}
