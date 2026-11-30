//
//  AgentLeaseManager.swift
//  PopopxMacNode — scoped, short-lived leases for external Agent Hosts
//  (OpenClaw, Linger, …) that drive `/api/engine/invoke` from outside the
//  owner's phone.
//
//  A lease is a bearer token with a name, a TTL and an engine allow-list.
//  The manager stores only `SHA-256(token)` — the plaintext exists exactly once,
//  in the issue response. Every invocation that presents a lease is checked for
//  existence, expiry, revocation and `engine ∈ allowed_engines`; a violation is
//  a `403` at the console route, never a silent downgrade.
//
//  Revocation is immediate because there is nothing to invalidate elsewhere:
//  the check reads this actor's in-memory table, and the table was rewritten
//  before the console answered.
//

import Foundation
import CryptoKit

public enum AgentLeaseError: Error, Equatable, Sendable {
    case unknownToken
    case expired(Date)
    case revoked(Date)
    case engineNotAllowed(engine: String, leaseID: String)
    case invalidRequest(String)

    public var message: String {
        switch self {
        case .unknownToken:
            return "租约无效 / the lease is not recognised"
        case let .expired(at):
            return "租约已于 \(Int(at.timeIntervalSince1970)) 过期 / the lease expired at \(Int(at.timeIntervalSince1970))"
        case let .revoked(at):
            return "租约已于 \(Int(at.timeIntervalSince1970)) 吊销 / the lease was revoked at \(Int(at.timeIntervalSince1970))"
        case let .engineNotAllowed(engine, leaseID):
            return "引擎 \(engine) 不在租约 \(leaseID) 白名单内 / engine \(engine) is not in lease \(leaseID)'s allow-list"
        case let .invalidRequest(detail):
            return detail
        }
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
    public var lastUsedAt: Date?
    public var useCount: Int
    public var tokenFingerprint: String
    public var tokenHash: String

    public init(
        id: String,
        label: String,
        engines: [EngineKind],
        createdAt: Date,
        expiresAt: Date,
        revokedAt: Date? = nil,
        lastUsedAt: Date? = nil,
        useCount: Int = 0,
        tokenFingerprint: String,
        tokenHash: String
    ) {
        self.id = id
        self.label = label
        self.engines = engines
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.lastUsedAt = lastUsedAt
        self.useCount = useCount
        self.tokenFingerprint = tokenFingerprint
        self.tokenHash = tokenHash
    }

    public func state(at moment: Date) -> String {
        if revokedAt != nil { return "revoked" }
        if moment >= expiresAt { return "expired" }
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
    public var lastUsedAt: Date?
    public var useCount: Int
    public var tokenFingerprint: String
    public var expiresInSeconds: Int

    public init(record: AgentLeaseRecord, at moment: Date) {
        self.id = record.id
        self.label = record.label
        self.engines = record.engines.map(\.rawValue)
        self.state = record.state(at: moment)
        self.createdAt = record.createdAt
        self.expiresAt = record.expiresAt
        self.revokedAt = record.revokedAt
        self.lastUsedAt = record.lastUsedAt
        self.useCount = record.useCount
        self.tokenFingerprint = record.tokenFingerprint
        self.expiresInSeconds = max(0, Int(record.expiresAt.timeIntervalSince(moment)))
    }
}

public struct AgentLeaseSnapshot: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var leases: [AgentLeaseRow]
    public var activeCount: Int
    public var boundary: String

    public init(enabled: Bool, leases: [AgentLeaseRow], activeCount: Int, boundary: String) {
        self.enabled = enabled
        self.leases = leases
        self.activeCount = activeCount
        self.boundary = boundary
    }

    public static let boundary =
        "仅存 SHA-256 哈希，明文只在签发那一刻返回一次 · 过期/吊销/越权引擎一律 403 · 吊销即时生效 / only the SHA-256 hash is stored and the plaintext is returned once · expired, revoked or out-of-scope engines are refused with 403 · revocation is immediate"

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

    public init(
        verb: String,
        label: String? = nil,
        ttlSeconds: Int? = nil,
        engines: [String]? = nil,
        leaseID: String? = nil
    ) {
        self.verb = verb
        self.label = label
        self.ttlSeconds = ttlSeconds
        self.engines = engines
        self.leaseID = leaseID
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

    private let ledgerURL: URL
    private let clock: @Sendable () -> Date
    private let fileManager = FileManager.default
    private var records: [AgentLeaseRecord]

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.ledgerURL = ledgerURL
        self.clock = now
        self.records = Self.load(at: ledgerURL)
    }

    // MARK: Issue

    public func issue(
        label rawLabel: String,
        ttlSeconds requestedTTL: Int,
        allowedEngines rawEngines: [String]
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
            tokenHash: Digest.sha256Hex(Data(token.utf8))
        )
        records.append(record)
        trim()
        persist()
        return AgentLeaseIssue(lease: AgentLeaseRow(record: record, at: now), token: token)
    }

    // MARK: Authorize

    /// Called by the console route before an external Agent Host request reaches
    /// an engine. Every rejection is a 403 upstream.
    public func authorize(token: String, engine: EngineKind) throws -> AgentLeaseRow {
        let now = clock()
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.tokenPrefix) else { throw AgentLeaseError.unknownToken }
        let digest = Digest.sha256Hex(Data(trimmed.utf8))
        guard let index = records.firstIndex(where: { Digest.matches($0.tokenHash, digest) }) else {
            throw AgentLeaseError.unknownToken
        }
        let record = records[index]
        if let revokedAt = record.revokedAt { throw AgentLeaseError.revoked(revokedAt) }
        guard now < record.expiresAt else { throw AgentLeaseError.expired(record.expiresAt) }
        guard record.engines.contains(engine) else {
            throw AgentLeaseError.engineNotAllowed(engine: engine.rawValue, leaseID: record.id)
        }
        records[index].lastUsedAt = now
        records[index].useCount += 1
        persist()
        return AgentLeaseRow(record: records[index], at: now)
    }

    // MARK: Revoke

    @discardableResult
    public func revoke(id: String) -> AgentLeaseRow? {
        let now = clock()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return nil }
        if records[index].revokedAt == nil {
            records[index].revokedAt = now
            persist()
        }
        return AgentLeaseRow(record: records[index], at: now)
    }

    @discardableResult
    public func revokeAll() -> Int {
        let now = clock()
        var count = 0
        for index in records.indices where records[index].revokedAt == nil {
            records[index].revokedAt = now
            count += 1
        }
        if count > 0 { persist() }
        return count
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
            boundary: AgentLeaseSnapshot.boundary
        )
    }

    /// The console's one control surface. `issue` is the only verb whose answer
    /// carries a token.
    public func control(_ request: AgentLeaseControlRequest) -> AgentLeaseControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch verb {
        case "issue":
            do {
                let engines = request.engines ?? []
                let ttl = request.ttlSeconds ?? Self.ttlPresets[0]
                let issued = try issue(
                    label: request.label ?? "",
                    ttlSeconds: ttl,
                    allowedEngines: engines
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
                return failure(verb: verb, detail: error.message)
            } catch {
                return failure(verb: verb, detail: String(describing: error))
            }
        case "revoke":
            guard let id = request.leaseID, !id.isEmpty else {
                return failure(verb: verb, detail: "缺少 leaseID / the lease id is missing")
            }
            guard let row = revoke(id: id) else {
                return failure(verb: verb, detail: "未知租约 / no such lease: \(id)")
            }
            return AgentLeaseControlReport(
                ok: true,
                verb: verb,
                outcome: "revoked",
                detail: "租约 \(row.id) 已即时吊销 / lease \(row.id) is revoked, effective now",
                leases: snapshot()
            )
        case "revokeall", "revoke_all":
            let count = revokeAll()
            return AgentLeaseControlReport(
                ok: true,
                verb: "revokeAll",
                outcome: "revoked",
                detail: "已吊销 \(count) 个租约 / \(count) leases revoked",
                leases: snapshot()
            )
        default:
            return failure(verb: verb, detail: "未知操作 / unknown verb: \(TextKit.truncate(verb, to: 24))")
        }
    }

    // MARK: Persistence

    private func failure(verb: String, detail: String) -> AgentLeaseControlReport {
        AgentLeaseControlReport(ok: false, verb: verb, outcome: "refused", detail: detail, leases: snapshot())
    }

    /// Oldest first out, terminal leases before live ones.
    private func trim() {
        guard records.count > Self.recordLimit else { return }
        let now = clock()
        let sorted = records.sorted { lhs, rhs in
            let lhsLive = lhs.state(at: now) == "active"
            let rhsLive = rhs.state(at: now) == "active"
            if lhsLive != rhsLive { return !lhsLive }
            return lhs.createdAt < rhs.createdAt
        }
        let keep = Set(sorted.suffix(Self.recordLimit).map(\.id))
        records = records.filter { keep.contains($0.id) }
    }

    private func persist() {
        try? fileManager.createDirectory(
            at: ledgerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = NodeJSON.encodePretty(records) {
            try? data.write(to: ledgerURL, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ledgerURL.path)
        }
    }

    private static func load(at url: URL) -> [AgentLeaseRecord] {
        guard let data = try? Data(contentsOf: url),
              let list = NodeJSON.decode([AgentLeaseRecord].self, from: data) else {
            return []
        }
        return Array(list.suffix(recordLimit))
    }
}
