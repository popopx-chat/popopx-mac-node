//
//  NodeRegistry.swift
//  PopopxMacNode — P3-03: the node registry.
//
//  The registry is a projection of *peers*: discovered metadata, pairing-derived
//  identity, self-reported load/health, and liveness. It never creates trust on
//  its own — `observe` writes `discovered`, pairing writes `paired`, and only an
//  explicit operator action writes `trusted`.
//
//  Every state update after pairing must be a `NodeHeartbeat` signed by the
//  peer's paired key at the paired key version. An unsigned or forged heartbeat
//  is refused and counted; it never mutates the record.
//
//  Liveness is an overlay, not revocation: a node that misses heartbeats for
//  `offlineAfterSeconds` becomes `offline` (the trust it had is remembered in
//  `trustBeforeOffline`) and a fresh signed heartbeat restores exactly that
//  status. Short network blips therefore degrade availability without ever
//  changing trust.
//

import Foundation

public struct NodeResourceProfile: Codable, Sendable, Equatable {
    public var cpuCores: Int
    public var memoryBytes: Int64
    public var diskFreeBytes: Int64
    public var hasGPU: Bool
    public var networkClass: String

    public init(cpuCores: Int, memoryBytes: Int64, diskFreeBytes: Int64, hasGPU: Bool, networkClass: String) {
        self.cpuCores = cpuCores
        self.memoryBytes = memoryBytes
        self.diskFreeBytes = diskFreeBytes
        self.hasGPU = hasGPU
        self.networkClass = networkClass
    }

    public static let unknown = NodeResourceProfile(cpuCores: 0, memoryBytes: 0, diskFreeBytes: 0, hasGPU: false, networkClass: "unknown")
}

public struct NodeLoad: Codable, Sendable, Equatable {
    public var activeTasks: Int
    public var queuedTasks: Int

    public init(activeTasks: Int = 0, queuedTasks: Int = 0) {
        self.activeTasks = activeTasks
        self.queuedTasks = queuedTasks
    }

    public static let idle = NodeLoad()
}

public enum MeshNodeHealthState: String, Codable, Sendable, CaseIterable {
    case healthy
    case degraded
    case offline
    case unknown
}

public struct NodeRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { nodeID }
    public var nodeID: String
    public var deviceID: String
    public var publicKey: String
    public var keyVersion: Int
    public var nodeVersion: String
    public var platform: String
    public var engines: [String]
    public var tools: [String]
    public var resourceProfile: NodeResourceProfile
    public var load: NodeLoad
    public var health: MeshNodeHealthState
    public var protocolVersion: Int
    public var lastSeenAt: Date
    public var trustStatus: NodeTrustStatus
    public var trustBeforeOffline: NodeTrustStatus?
    public var fingerprint: String
    public var pairedAt: Date?
    public var revokedAt: Date?

    public var isRevoked: Bool { revokedAt != nil }
    public var isTrusted: Bool { trustStatus == .trusted && !isRevoked }
}

public struct NodeHeartbeat: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var nodeID: String
    public var keyVersion: Int
    public var sentAt: Date
    public var load: NodeLoad
    public var selfReportedHealth: MeshNodeHealthState
    public var engines: [String]
    public var tools: [String]
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = 1,
        nodeID: String,
        keyVersion: Int,
        sentAt: Date,
        load: NodeLoad,
        selfReportedHealth: MeshNodeHealthState,
        engines: [String],
        tools: [String],
        signature: MeshSignature
    ) {
        self.protocolVersion = protocolVersion
        self.nodeID = nodeID
        self.keyVersion = keyVersion
        self.sentAt = sentAt
        self.load = load
        self.selfReportedHealth = selfReportedHealth
        self.engines = engines
        self.tools = tools
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("node-heartbeat.v1", nodeID),
            ("keyVersion", String(keyVersion)),
            ("sentAt", String(Int(sentAt.timeIntervalSince1970))),
            ("activeTasks", String(load.activeTasks)),
            ("queuedTasks", String(load.queuedTasks)),
            ("health", selfReportedHealth.rawValue),
            ("engines", engines.sorted().joined(separator: ",")),
            ("tools", tools.sorted().joined(separator: ",")),
        ])
    }
}

public enum NodeRegistryError: Error, Equatable, Sendable, NodeStructuredError {
    case unknownNode(String)
    case identityChanged(String)
    case revokedNode(String)
    case invalidTransition(String)
    case heartbeatRejected(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownNode: return .userInput
        case .identityChanged, .heartbeatRejected: return .securityViolation
        case .revokedNode, .ledgerReadOnly: return .permission
        case .invalidTransition: return .nonRetryable
        }
    }
}

public actor NodeRegistry {
    struct LedgerState: Codable {
        var records: [NodeRecord]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    public let offlineAfterSeconds: TimeInterval
    private var records: [NodeRecord]
    private let writesBlocked: Bool
    private let warning: String?
    private var rejectedHeartbeats: Int = 0
    private var lastRejection: String?

    public init(
        ledgerURL: URL,
        offlineAfterSeconds: TimeInterval = 90,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(records: []) }
        )
        self.ledger = ledger
        self.clock = now
        self.offlineAfterSeconds = offlineAfterSeconds
        let loaded = ledger.load()
        self.records = loaded.state.records
        self.writesBlocked = loaded.readOnly
        self.warning = loaded.warning
    }

    public func ledgerWarning() -> String? { warning }

    public func heartbeatRejections() -> (count: Int, last: String?) {
        (rejectedHeartbeats, lastRejection)
    }

    // MARK: Reads

    public func record(nodeID: String) -> NodeRecord? {
        records.first { $0.nodeID == nodeID }
    }

    public func allRecords() -> [NodeRecord] {
        records.sorted { $0.nodeID < $1.nodeID }
    }

    public func trustedRecords() -> [NodeRecord] {
        allRecords().filter { $0.isTrusted }
    }

    // MARK: Discovery (never grants trust)

    @discardableResult
    public func observe(
        nodeID: String,
        deviceID: String,
        publicKey: String,
        keyVersion: Int,
        nodeVersion: String,
        platform: String,
        protocolVersion: Int = 1
    ) throws -> NodeRecord {
        let now = clock()
        if let existing = record(nodeID: nodeID) {
            guard !existing.isRevoked else { throw NodeRegistryError.revokedNode(nodeID) }
            if existing.publicKey != publicKey || existing.keyVersion != keyVersion {
                // Identity replacement is only legitimate through re-pairing;
                // discovery must never silently swap the key of a known node.
                throw NodeRegistryError.identityChanged(nodeID)
            }
            return existing
        }
        let record = NodeRecord(
            nodeID: nodeID,
            deviceID: deviceID,
            publicKey: publicKey,
            keyVersion: keyVersion,
            nodeVersion: nodeVersion,
            platform: platform,
            engines: [],
            tools: [],
            resourceProfile: .unknown,
            load: .idle,
            health: .unknown,
            protocolVersion: protocolVersion,
            lastSeenAt: now,
            trustStatus: .discovered,
            trustBeforeOffline: nil,
            fingerprint: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
            pairedAt: nil,
            revokedAt: nil
        )
        try insert(record)
        return record
    }

    // MARK: Trust lifecycle (operator-driven)

    /// Called after a completed pairing (credential verified by the pairing
    /// manager). Moves discovered/pairingPending/offline → paired. It does not
    /// grant execution: `trusted` is a separate operator step.
    @discardableResult
    public func adoptPairing(
        pairing: PairingRecord,
        deviceID: String,
        nodeVersion: String,
        platform: String,
        protocolVersion: Int = 1
    ) throws -> NodeRecord {
        let now = clock()
        var base = record(nodeID: pairing.peerNodeID) ?? NodeRecord(
            nodeID: pairing.peerNodeID,
            deviceID: deviceID,
            publicKey: pairing.peerPublicKey,
            keyVersion: pairing.peerKeyVersion,
            nodeVersion: nodeVersion,
            platform: platform,
            engines: [],
            tools: [],
            resourceProfile: .unknown,
            load: .idle,
            health: .unknown,
            protocolVersion: protocolVersion,
            lastSeenAt: now,
            trustStatus: .discovered,
            trustBeforeOffline: nil,
            fingerprint: pairing.peerFingerprint,
            pairedAt: nil,
            revokedAt: nil
        )
        guard !base.isRevoked else { throw NodeRegistryError.revokedNode(base.nodeID) }
        // A fresh or merely discovered peer completes pairing through the
        // pairingPending edge; every other origin must hold a legal edge on its
        // own. The intermediate status is never persisted on its own — the
        // record lands as `paired` in the same write.
        var intermediate = base.trustStatus
        if intermediate == .discovered {
            guard intermediate.mayTransition(to: .pairingPending) else {
                throw NodeRegistryError.invalidTransition("\(intermediate.rawValue) → pairingPending")
            }
            intermediate = .pairingPending
        }
        guard intermediate.mayTransition(to: .paired) else {
            throw NodeRegistryError.invalidTransition("\(base.trustStatus.rawValue) → paired")
        }
        base.publicKey = pairing.peerPublicKey
        base.keyVersion = pairing.peerKeyVersion
        base.fingerprint = pairing.peerFingerprint
        base.deviceID = deviceID
        base.nodeVersion = nodeVersion
        base.platform = platform
        base.protocolVersion = protocolVersion
        base.trustStatus = .paired
        base.pairedAt = now
        base.lastSeenAt = now
        base.trustBeforeOffline = nil
        try insert(base)
        return base
    }

    @discardableResult
    public func markTrusted(nodeID: String, operator operatorName: String) throws -> NodeRecord {
        let name = operatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw NodeRegistryError.invalidTransition("trusting a node requires a named operator")
        }
        guard var record = record(nodeID: nodeID) else { throw NodeRegistryError.unknownNode(nodeID) }
        guard !record.isRevoked else { throw NodeRegistryError.revokedNode(nodeID) }
        guard record.trustStatus.mayTransition(to: .trusted) else {
            throw NodeRegistryError.invalidTransition("\(record.trustStatus.rawValue) → trusted")
        }
        record.trustStatus = .trusted
        record.trustBeforeOffline = nil
        try insert(record)
        return record
    }

    @discardableResult
    public func suspend(nodeID: String) throws -> NodeRecord {
        guard var record = record(nodeID: nodeID) else { throw NodeRegistryError.unknownNode(nodeID) }
        guard !record.isRevoked else { throw NodeRegistryError.revokedNode(nodeID) }
        guard record.trustStatus.mayTransition(to: .suspended) else {
            throw NodeRegistryError.invalidTransition("\(record.trustStatus.rawValue) → suspended")
        }
        record.trustStatus = .suspended
        try insert(record)
        return record
    }

    /// Sticky. A revoked node record refuses every later update until the peer
    /// re-pairs with a rotated key (which goes through `adoptPairing` after a
    /// fresh pairing credential).
    @discardableResult
    public func revokeNode(nodeID: String, reason: String) throws -> NodeRecord {
        guard var record = record(nodeID: nodeID) else { throw NodeRegistryError.unknownNode(nodeID) }
        if record.isRevoked { return record }
        record.revokedAt = clock()
        record.trustStatus = .revoked
        record.health = .offline
        record.trustBeforeOffline = nil
        try insert(record)
        return record
    }

    // MARK: Authenticated updates

    /// The only path that mutates load/health/engines/tools after pairing. The
    /// signature must verify against the stored public key at the stored key
    /// version; a key-version mismatch means the peer rotated and must re-pair
    /// — the registry never follows the new key on its own.
    @discardableResult
    public func applyHeartbeat(_ heartbeat: NodeHeartbeat) throws -> NodeRecord {
        guard var record = record(nodeID: heartbeat.nodeID) else {
            rejectedHeartbeats += 1
            lastRejection = "unknown node \(heartbeat.nodeID)"
            throw NodeRegistryError.unknownNode(heartbeat.nodeID)
        }
        guard !record.isRevoked else {
            rejectedHeartbeats += 1
            lastRejection = "revoked node \(heartbeat.nodeID)"
            throw NodeRegistryError.revokedNode(heartbeat.nodeID)
        }
        guard record.trustStatus != .discovered, record.trustStatus != .pairingPending else {
            rejectedHeartbeats += 1
            lastRejection = "unpaired node \(heartbeat.nodeID)"
            throw NodeRegistryError.heartbeatRejected("node \(heartbeat.nodeID) is not paired")
        }
        guard heartbeat.keyVersion == record.keyVersion else {
            rejectedHeartbeats += 1
            lastRejection = "key version \(heartbeat.keyVersion) ≠ paired \(record.keyVersion)"
            throw NodeRegistryError.identityChanged(heartbeat.nodeID)
        }
        guard MeshCrypto.verify(
            body: heartbeat.signingBody,
            signatureBase64URL: heartbeat.signature.signature,
            publicKeyBase64URL: record.publicKey
        ) else {
            rejectedHeartbeats += 1
            lastRejection = "bad signature for \(heartbeat.nodeID)"
            throw NodeRegistryError.heartbeatRejected("heartbeat signature invalid")
        }
        let now = clock()
        record.lastSeenAt = max(record.lastSeenAt, heartbeat.sentAt)
        record.load = heartbeat.load
        record.engines = heartbeat.engines
        record.tools = heartbeat.tools
        if record.trustStatus == .offline {
            let restored = record.trustBeforeOffline ?? .paired
            record.trustStatus = restored
            record.trustBeforeOffline = nil
        }
        record.health = heartbeat.selfReportedHealth
        try insert(record)
        _ = now
        return record
    }

    /// Availability sweep. Missed heartbeats are an availability problem, never
    /// a trust change: the prior status is remembered and restored by the next
    /// signed heartbeat.
    @discardableResult
    public func refreshAvailability() throws -> [NodeRecord] {
        let now = clock()
        var changed: [NodeRecord] = []
        for index in records.indices {
            let record = records[index]
            guard !record.isRevoked,
                  record.trustStatus != .offline,
                  record.trustStatus != .discovered,
                  record.trustStatus != .pairingPending else { continue }
            if now.timeIntervalSince(record.lastSeenAt) > offlineAfterSeconds {
                var next = record
                next.trustBeforeOffline = record.trustStatus
                next.trustStatus = .offline
                next.health = .offline
                records[index] = next
                changed.append(next)
            }
        }
        if !changed.isEmpty {
            try persist(records)
        }
        return changed
    }

    // MARK: Persistence

    private func insert(_ record: NodeRecord) throws {
        var next = records.filter { $0.nodeID != record.nodeID }
        next.append(record)
        try persist(next)
        records = next
    }

    private func persist(_ next: [NodeRecord]) throws {
        guard !writesBlocked else {
            throw NodeRegistryError.ledgerReadOnly(warning ?? "node registry ledger is read-only")
        }
        do {
            try ledger.save(LedgerState(records: next))
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
    }
}
