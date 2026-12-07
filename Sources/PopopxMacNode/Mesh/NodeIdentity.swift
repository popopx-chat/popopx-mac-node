//
//  MeshNodeIdentity.swift
//  PopopxMacNode — P3-01: the node's own long-term identity.
//
//  A node identity is an Ed25519 keypair plus metadata. The private seed lives
//  in a 0600 file (never transmitted, never in a log); rotation produces a new
//  key version and retires the old one; revocation is sticky. Verification of
//  peer messages always happens against the public key recorded at pairing time
//  and only for the *active* key version of that record — a retired version is
//  never accepted again ("old key reactivation" is a refusal, not a warning).
//
//  Recovery policy: a revoked identity cannot be un-revoked. Recovery is a
//  fresh identity (new nodeID or continued version numbers) that must pair
//  from scratch — silently resurrecting a revoked key would defeat revocation.
//

import Foundation
import CryptoKit

// MARK: - Trust status

public enum NodeTrustStatus: String, Codable, Sendable, CaseIterable {
    case discovered
    case pairingPending
    case paired
    case trusted
    case suspended
    case revoked
    case offline

    public var isExecutable: Bool { self == .trusted }

    /// The one trust graph. `offline` is a reversible liveness overlay: return
    /// requires a fresh signed heartbeat and lands on the status recorded
    /// before the node went dark (the registry restores it explicitly).
    ///
    /// P3.1 (R-50): `trusted` and `suspended` may land on `paired` — a fresh
    /// operator-confirmed pairing that carries the peer's *new* key version
    /// replaces the stored key but never restores execution rights by itself;
    /// the record stays `paired` until an operator trusts it again.
    public func mayTransition(to next: NodeTrustStatus) -> Bool {
        if self == next { return true }
        switch self {
        case .discovered:
            return [.pairingPending, .offline, .revoked].contains(next)
        case .pairingPending:
            return [.paired, .revoked].contains(next)
        case .paired:
            return [.trusted, .suspended, .revoked, .offline].contains(next)
        case .trusted:
            return [.suspended, .revoked, .offline, .paired].contains(next)
        case .suspended:
            return [.trusted, .revoked, .offline, .paired].contains(next)
        case .offline:
            return [.discovered, .paired, .trusted, .suspended, .revoked].contains(next)
        case .revoked:
            return false
        }
    }
}

// MARK: - Models

public struct NodeKeyRecord: Codable, Sendable, Equatable {
    public var version: Int
    public var publicKey: String
    public var createdAt: Date
    public var retiredAt: Date?

    public init(version: Int, publicKey: String, createdAt: Date, retiredAt: Date? = nil) {
        self.version = version
        self.publicKey = publicKey
        self.createdAt = createdAt
        self.retiredAt = retiredAt
    }
}

public struct MeshNodeIdentity: Codable, Sendable, Equatable {
    public var nodeID: String
    public var deviceID: String
    public var publicKey: String
    public var keyVersion: Int
    public var nodeVersion: String
    public var platform: String
    public var capabilities: [String]
    public var createdAt: Date
    public var lastSeenAt: Date
    public var trustStatus: NodeTrustStatus
    public var revokedAt: Date?

    public init(
        nodeID: String,
        deviceID: String,
        publicKey: String,
        keyVersion: Int,
        nodeVersion: String,
        platform: String,
        capabilities: [String] = [],
        createdAt: Date,
        lastSeenAt: Date,
        trustStatus: NodeTrustStatus = .trusted,
        revokedAt: Date? = nil
    ) {
        self.nodeID = nodeID
        self.deviceID = deviceID
        self.publicKey = publicKey
        self.keyVersion = keyVersion
        self.nodeVersion = nodeVersion
        self.platform = platform
        self.capabilities = capabilities
        self.createdAt = createdAt
        self.lastSeenAt = lastSeenAt
        self.trustStatus = trustStatus
        self.revokedAt = revokedAt
    }

    public var fingerprint: String { MeshCrypto.fingerprint(publicKeyBase64URL: publicKey) }
}

public struct MeshSignature: Codable, Sendable, Equatable {
    public var keyVersion: Int
    public var signature: String

    public init(keyVersion: Int, signature: String) {
        self.keyVersion = keyVersion
        self.signature = signature
    }
}

public struct NodeVerificationFailure: Codable, Sendable, Equatable {
    public var at: Date
    public var peerNodeID: String
    public var detail: String
}

public enum NodeIdentityError: Error, Equatable, Sendable, NodeStructuredError {
    case identityMissing
    case identityRevoked
    case invalidNodeID(String)
    case keyUnavailable(Int)
    case keyVersionCollision(Int)
    case ledgerReadOnly(String)
    case recoveryRequiresRevocation

    public var category: NodeErrorCategory {
        switch self {
        case .identityMissing, .keyUnavailable: return .nonRetryable
        case .identityRevoked, .ledgerReadOnly: return .permission
        case .invalidNodeID, .recoveryRequiresRevocation: return .userInput
        case .keyVersionCollision: return .nonRetryable
        }
    }
}

// MARK: - Manager

public actor NodeIdentityManager {
    public static let failureLimit = 64
    static let nodeIDPattern = "^[a-z0-9][a-z0-9-]{7,63}$"

    struct LedgerState: Codable {
        var identity: MeshNodeIdentity?
        var keyRing: [NodeKeyRecord]
        var failures: [NodeVerificationFailure]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let keys: MeshKeyFileStore
    private let clock: @Sendable () -> Date
    private let warning: String?
    private var identity: MeshNodeIdentity?
    private var keyRing: [NodeKeyRecord]
    private var failures: [NodeVerificationFailure]
    private let writesBlocked: Bool

    public init(
        ledgerURL: URL,
        keyDirectory: URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(identity: nil, keyRing: [], failures: []) }
        )
        self.ledger = ledger
        self.keys = MeshKeyFileStore(directory: keyDirectory)
        self.clock = now
        let loaded = ledger.load()
        self.identity = loaded.state.identity
        self.keyRing = loaded.state.keyRing
        self.failures = loaded.state.failures
        self.writesBlocked = loaded.readOnly
        self.warning = loaded.warning
    }

    public func ledgerWarning() -> String? { warning }

    // MARK: Reads

    public func current() -> MeshNodeIdentity? { identity }

    public func activeKeyVersion() -> Int? { identity?.keyVersion }

    public func keyRecord(version: Int) -> NodeKeyRecord? {
        keyRing.first { $0.version == version }
    }

    public func allKeyRecords() -> [NodeKeyRecord] { keyRing }

    public func recordedFailures() -> [NodeVerificationFailure] { failures }

    // MARK: Lifecycle

    /// Creates the identity on first run, or answers the stored one. A stored
    /// identity whose seed file is missing is a refusal — the key is never
    /// silently regenerated for an existing identity.
    @discardableResult
    public func ensureIdentity(
        nodeID requestedNodeID: String,
        deviceID requestedDeviceID: String? = nil,
        platform: String = "macOS",
        nodeVersion: String = NodeVersion.current.semanticString
    ) throws -> MeshNodeIdentity {
        if let existing = identity {
            return existing
        }
        let nodeID = requestedNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard nodeID.range(of: Self.nodeIDPattern, options: .regularExpression) != nil else {
            throw NodeIdentityError.invalidNodeID("node id must be 8–64 lowercase characters from [a-z0-9-]")
        }
        let now = clock()
        let seed = try keys.loadOrCreateSeed(version: 1)
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let publicKey = MeshCrypto.base64URL(privateKey.publicKey.rawRepresentation)
        let deviceID = requestedDeviceID ?? "mesh-device-\(MeshCrypto.randomToken(9))"
        let identity = MeshNodeIdentity(
            nodeID: nodeID,
            deviceID: deviceID,
            publicKey: publicKey,
            keyVersion: 1,
            nodeVersion: nodeVersion,
            platform: platform,
            createdAt: now,
            lastSeenAt: now
        )
        let record = NodeKeyRecord(version: 1, publicKey: publicKey, createdAt: now)
        try persist(identity: identity, keyRing: [record], failures: failures)
        self.identity = identity
        self.keyRing = [record]
        return identity
    }

    public func signPayload(_ body: String) throws -> MeshSignature {
        guard let identity else { throw NodeIdentityError.identityMissing }
        guard identity.revokedAt == nil else { throw NodeIdentityError.identityRevoked }
        guard keys.seedExists(version: identity.keyVersion) else {
            throw NodeIdentityError.keyUnavailable(identity.keyVersion)
        }
        let seed = try keys.loadOrCreateSeed(version: identity.keyVersion)
        guard let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
            throw NodeIdentityError.keyUnavailable(identity.keyVersion)
        }
        let signature = try MeshCrypto.sign(body: body, key: privateKey)
        return MeshSignature(keyVersion: identity.keyVersion, signature: signature)
    }

    /// Rotates to a fresh key version. The old version is retired in the same
    /// persisted write, so no window exists where both versions are accepted;
    /// the old seed file is removed afterwards. Peers must re-pair against the
    /// new version — an old-key message is refused, not downgraded.
    public func rotateKey() throws -> MeshNodeIdentity {
        guard var identity else { throw NodeIdentityError.identityMissing }
        guard identity.revokedAt == nil else { throw NodeIdentityError.identityRevoked }
        let now = clock()
        let nextVersion = identity.keyVersion + 1
        guard !keys.seedExists(version: nextVersion) else {
            throw NodeIdentityError.keyVersionCollision(nextVersion)
        }
        let seed = try keys.loadOrCreateSeed(version: nextVersion)
        guard let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
            throw NodeIdentityError.keyUnavailable(nextVersion)
        }
        let publicKey = MeshCrypto.base64URL(privateKey.publicKey.rawRepresentation)
        var nextRing = keyRing
        for index in nextRing.indices where nextRing[index].retiredAt == nil {
            nextRing[index].retiredAt = now
        }
        nextRing.append(NodeKeyRecord(version: nextVersion, publicKey: publicKey, createdAt: now))
        identity.keyVersion = nextVersion
        identity.publicKey = publicKey
        identity.lastSeenAt = now
        do {
            try persist(identity: identity, keyRing: nextRing, failures: failures)
        } catch {
            keys.deleteSeed(version: nextVersion)
            throw error
        }
        self.identity = identity
        self.keyRing = nextRing
        keys.deleteSeed(version: nextVersion - 1)
        return identity
    }

    /// Sticky: revocation is terminal for this identity. `replacementIdentity`
    /// is the only forward path, and it is a fresh identity that must pair
    /// from scratch.
    @discardableResult
    public func revokeIdentity() throws -> MeshNodeIdentity {
        guard var identity else { throw NodeIdentityError.identityMissing }
        if identity.revokedAt != nil { return identity }
        let now = clock()
        identity.revokedAt = now
        identity.lastSeenAt = now
        try persist(identity: identity, keyRing: keyRing, failures: failures)
        self.identity = identity
        return identity
    }

    /// Recovery for a revoked node: a new identity under a new node id, with
    /// key versions continuing upward so any stale pairing that remembered a
    /// retired version still fails its version check.
    public func replacementIdentity(
        newNodeID: String,
        deviceID requestedDeviceID: String? = nil,
        platform: String = "macOS",
        nodeVersion: String = NodeVersion.current.semanticString
    ) throws -> MeshNodeIdentity {
        guard let previous = identity, previous.revokedAt != nil else {
            throw NodeIdentityError.recoveryRequiresRevocation
        }
        let nodeID = newNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard nodeID.range(of: Self.nodeIDPattern, options: .regularExpression) != nil else {
            throw NodeIdentityError.invalidNodeID("node id must be 8–64 lowercase characters from [a-z0-9-]")
        }
        let now = clock()
        let nextVersion = previous.keyVersion + 1
        guard !keys.seedExists(version: nextVersion) else {
            throw NodeIdentityError.keyVersionCollision(nextVersion)
        }
        let seed = try keys.loadOrCreateSeed(version: nextVersion)
        guard let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
            throw NodeIdentityError.keyUnavailable(nextVersion)
        }
        let publicKey = MeshCrypto.base64URL(privateKey.publicKey.rawRepresentation)
        var nextRing = keyRing
        for index in nextRing.indices where nextRing[index].retiredAt == nil {
            nextRing[index].retiredAt = now
        }
        nextRing.append(NodeKeyRecord(version: nextVersion, publicKey: publicKey, createdAt: now))
        let identity = MeshNodeIdentity(
            nodeID: nodeID,
            deviceID: requestedDeviceID ?? "mesh-device-\(MeshCrypto.randomToken(9))",
            publicKey: publicKey,
            keyVersion: nextVersion,
            nodeVersion: nodeVersion,
            platform: platform,
            createdAt: now,
            lastSeenAt: now
        )
        try persist(identity: identity, keyRing: nextRing, failures: failures)
        self.identity = identity
        self.keyRing = nextRing
        return identity
    }

    /// Records an identity-verification failure (forged signatures, wrong key
    /// version, unknown peer). Bounded; persisted so restarts keep the trail.
    public func recordVerificationFailure(peerNodeID: String, detail: String) throws {
        var next = failures
        next.append(NodeVerificationFailure(at: clock(), peerNodeID: String(peerNodeID.prefix(64)), detail: String(detail.prefix(200))))
        if next.count > Self.failureLimit {
            next.removeFirst(next.count - Self.failureLimit)
        }
        try persist(identity: identity, keyRing: keyRing, failures: next)
        failures = next
    }

    // MARK: Persistence

    private func persist(
        identity: MeshNodeIdentity?,
        keyRing: [NodeKeyRecord],
        failures: [NodeVerificationFailure]
    ) throws {
        guard !writesBlocked else {
            throw NodeIdentityError.ledgerReadOnly(warning ?? "mesh identity ledger is read-only")
        }
        do {
            try ledger.save(LedgerState(identity: identity, keyRing: keyRing, failures: failures))
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
    }
}
