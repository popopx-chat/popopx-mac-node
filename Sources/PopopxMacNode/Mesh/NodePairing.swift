//
//  NodePairing.swift
//  PopopxMacNode — P3-02: node pairing and trust establishment.
//
//  Flow (both sides sign; a human confirms):
//
//    1. guest  → request    {sourceNodeID, targetNodeID, publicKey, keyVersion, nonce, expiry}
//    2. host   → challenge  {requestID, challengeNonce, host publicKey/keyVersion}
//    3. guest  → proof      Ed25519 over `pairing-proof.v1|requestID|challengeNonce|sourceNodeID`
//    4. human  approves on the host, typing the fingerprint they see out of band
//    5. host   → credential Ed25519(signed by host) over the binding body
//    6. guest  verifies credential against the host key from the challenge
//
//  Guarantees (each one has a test):
//   * discovery never creates a pairing; only a completed credential does.
//   * requests expire (default 300 s) and are one-shot — a replay is refused
//     even across a restart (consumed ids are persisted, bounded).
//   * approval requires the operator to confirm the fingerprint of the
//     requesting key; a MITM-substituted key cannot pass that check unless the
//     human was fooled on both screens.
//   * revocation is sticky; re-pairing after revocation is only accepted with a
//     higher keyVersion (the peer rotated), never with the old key.
//   * a pairing conveys trust only — the credential carries no execution fields.
//

import Foundation
import CryptoKit

public enum PairingProtocol {
    public static let version = 1
    public static let sessionTTLSeconds: TimeInterval = 300
    public static let credentialTTLSeconds: TimeInterval = 30 * 86_400
    public static let consumedIDLimit = 128
}

public struct PairingRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String { requestID }
    public var protocolVersion: Int
    public var requestID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var sourceDeviceID: String
    public var publicKey: String
    public var keyVersion: Int
    public var nonce: String
    public var issuedAt: Date
    public var expiresAt: Date

    public init(
        protocolVersion: Int = PairingProtocol.version,
        requestID: String,
        sourceNodeID: String,
        targetNodeID: String,
        sourceDeviceID: String,
        publicKey: String,
        keyVersion: Int,
        nonce: String,
        issuedAt: Date,
        expiresAt: Date
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.sourceDeviceID = sourceDeviceID
        self.publicKey = publicKey
        self.keyVersion = keyVersion
        self.nonce = nonce
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }
}

public struct PairingChallenge: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var requestID: String
    public var targetNodeID: String
    public var challengeNonce: String
    public var targetPublicKey: String
    public var targetKeyVersion: Int
    public var issuedAt: Date
    public var expiresAt: Date

    public init(
        protocolVersion: Int = PairingProtocol.version,
        requestID: String,
        targetNodeID: String,
        challengeNonce: String,
        targetPublicKey: String,
        targetKeyVersion: Int,
        issuedAt: Date,
        expiresAt: Date
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.targetNodeID = targetNodeID
        self.challengeNonce = challengeNonce
        self.targetPublicKey = targetPublicKey
        self.targetKeyVersion = targetKeyVersion
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }

    public var targetFingerprint: String { MeshCrypto.fingerprint(publicKeyBase64URL: targetPublicKey) }
}

public struct PairingProof: Codable, Sendable, Equatable {
    public var requestID: String
    public var challengeNonce: String
    public var signature: MeshSignature

    public init(requestID: String, challengeNonce: String, signature: MeshSignature) {
        self.requestID = requestID
        self.challengeNonce = challengeNonce
        self.signature = signature
    }
}

public struct NodeCredential: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var protocolVersion: Int
    public var sourceNodeID: String
    public var targetNodeID: String
    public var sourcePublicKey: String
    public var sourceKeyVersion: Int
    public var issuedAt: Date
    public var expiresAt: Date
    public var targetKeyVersion: Int
    public var signature: String

    public init(
        id: String,
        protocolVersion: Int = PairingProtocol.version,
        sourceNodeID: String,
        targetNodeID: String,
        sourcePublicKey: String,
        sourceKeyVersion: Int,
        issuedAt: Date,
        expiresAt: Date,
        targetKeyVersion: Int,
        signature: String
    ) {
        self.id = id
        self.protocolVersion = protocolVersion
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.sourcePublicKey = sourcePublicKey
        self.sourceKeyVersion = sourceKeyVersion
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.targetKeyVersion = targetKeyVersion
        self.signature = signature
    }

    public var bindingBody: String {
        MeshCrypto.signingBody([
            ("pairing-credential.v1", id),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("sourcePublicKey", sourcePublicKey),
            ("sourceKeyVersion", String(sourceKeyVersion)),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
            ("expiresAt", String(Int(expiresAt.timeIntervalSince1970))),
            ("targetKeyVersion", String(targetKeyVersion)),
        ])
    }
}

public struct PairingRecord: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable {
        case inbound
        case outbound
    }

    public var peerNodeID: String
    public var peerPublicKey: String
    public var peerKeyVersion: Int
    public var peerFingerprint: String
    public var credentialID: String
    public var role: Role
    public var pairedAt: Date
    public var revokedAt: Date?
    public var credentialExpiresAt: Date?
    /// Key versions previously paired and since revoked. Re-pairing with any of
    /// these is refused even after rotation, so a stolen old key never revives.
    public var revokedKeyVersions: [Int]

    public var isRevoked: Bool { revokedAt != nil }
}

public enum PairingError: Error, Equatable, Sendable, NodeStructuredError {
    case protocolVersionUnsupported(Int)
    case targetMismatch(String)
    case expired(Date)
    case unknownSession(String)
    case duplicateRequest(String)
    case replayRefused(String)
    case proofInvalid
    case approvalRequired
    case fingerprintMismatch
    /// P3.1 (R-50): the guest's operator did not confirm the host identity
    /// carried by the challenge — first contact is never implicitly trusted.
    case hostFingerprintMismatch
    case peerRevoked(String)
    case staleKeyVersion(offered: Int, current: Int)
    case credentialInvalid(String)
    case identityUnavailable
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .protocolVersionUnsupported, .targetMismatch, .expired, .unknownSession,
             .duplicateRequest, .replayRefused, .proofInvalid, .approvalRequired,
             .fingerprintMismatch, .hostFingerprintMismatch, .staleKeyVersion,
             .credentialInvalid, .identityUnavailable:
            return .securityViolation
        case .peerRevoked, .ledgerReadOnly:
            return .permission
        }
    }
}

/// Decision events the runtime mirrors into the mesh audit chain (R-53).
public enum PairingEvent: Sendable, Equatable {
    /// Host side: an approved session minted the pairing record.
    case pairingCreated(peerNodeID: String, requestID: String)
    /// Guest side: the operator confirmed the host fingerprint and the record
    /// was persisted.
    case pairingConfirmed(peerNodeID: String)
    case pairingRevoked(peerNodeID: String)
}

// MARK: - Manager

public actor NodePairingManager {
    struct Session {
        var request: PairingRequest
        var challenge: PairingChallenge
        var proofVerified: Bool
        var mode: String  // pending | denied
    }

    struct LedgerState: Codable {
        var records: [PairingRecord]
        var consumedRequestIDs: [String]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let identityManager: NodeIdentityManager
    private let modeGate: MeshModeGate
    private let clock: @Sendable () -> Date
    private var records: [PairingRecord]
    private var consumed: [String]
    private var sessions: [String: Session] = [:]
    private let writesBlocked: Bool
    private let warning: String?
    private var eventObserver: (@Sendable (PairingEvent) async -> Void)?

    public init(
        ledgerURL: URL,
        identityManager: NodeIdentityManager,
        modeGate: MeshModeGate,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(records: [], consumedRequestIDs: []) }
        )
        self.ledger = ledger
        self.identityManager = identityManager
        self.modeGate = modeGate
        self.clock = now
        let loaded = ledger.load()
        self.records = loaded.state.records
        self.consumed = loaded.state.consumedRequestIDs
        self.writesBlocked = loaded.readOnly
        self.warning = loaded.warning
    }

    public func ledgerWarning() -> String? { warning }

    public func setEventObserver(_ observer: @escaping @Sendable (PairingEvent) async -> Void) {
        eventObserver = observer
    }

    private func emit(_ event: PairingEvent) async {
        guard let observer = eventObserver else { return }
        await observer(event)
    }

    // MARK: Reads

    public func pairingRecord(peerNodeID: String) -> PairingRecord? {
        records.last { $0.peerNodeID == peerNodeID }
    }

    public func allPairingRecords() -> [PairingRecord] { records }

    public func isPaired(peerNodeID: String, at moment: Date? = nil) -> Bool {
        guard let record = pairingRecord(peerNodeID: peerNodeID), record.revokedAt == nil else { return false }
        if let expiresAt = record.credentialExpiresAt, (moment ?? clock()) >= expiresAt { return false }
        return true
    }

    // MARK: Guest side

    /// Builds the request. The caller keeps the request; the host answers with a
    /// challenge bound to `requestID` and the request's nonce.
    public func makeRequest(targetNodeID: String) async throws -> PairingRequest {
        try await modeGate.requireAtLeast(.trustedNodeManagement)
        guard let identity = await identityManager.current(), identity.revokedAt == nil else {
            throw PairingError.identityUnavailable
        }
        let now = clock()
        return PairingRequest(
            requestID: "pair-\(UUID().uuidString.lowercased())",
            sourceNodeID: identity.nodeID,
            targetNodeID: targetNodeID,
            sourceDeviceID: identity.deviceID,
            publicKey: identity.publicKey,
            keyVersion: identity.keyVersion,
            nonce: MeshCrypto.randomToken(),
            issuedAt: now,
            expiresAt: now.addingTimeInterval(PairingProtocol.sessionTTLSeconds)
        )
    }

    /// Validates the host's challenge and signs the proof. The challenge itself
    /// must name this request, this source node and the request's target.
    public func answer(challenge: PairingChallenge, for request: PairingRequest) async throws -> PairingProof {
        let now = clock()
        guard challenge.protocolVersion == PairingProtocol.version else {
            throw PairingError.protocolVersionUnsupported(challenge.protocolVersion)
        }
        guard challenge.requestID == request.requestID,
              challenge.targetNodeID == request.targetNodeID,
              challenge.challengeNonce.count >= 16 else {
            throw PairingError.credentialInvalid("the challenge does not answer this request")
        }
        guard now < challenge.expiresAt else {
            throw PairingError.expired(challenge.expiresAt)
        }
        let body = MeshCrypto.signingBody([
            ("pairing-proof.v1", request.requestID),
            ("challengeNonce", challenge.challengeNonce),
            ("source", request.sourceNodeID),
        ])
        let signature = try await identityManager.signPayload(body)
        return PairingProof(requestID: request.requestID, challengeNonce: challenge.challengeNonce, signature: signature)
    }

    /// Guest accepts the host's credential: signature by the host key from the
    /// challenge, every binding field equal to what the guest asked for.
    ///
    /// P3.1 (R-50): the guest's operator must explicitly confirm the host
    /// identity shown with the challenge. `confirmingHostFingerprint` is what
    /// the human read off the host's trusted screen; it must equal the
    /// challenge's own fingerprint (which in turn is recomputed from the
    /// challenge key), so first contact is never implicitly trusted.
    @discardableResult
    public func accept(
        credential: NodeCredential,
        for request: PairingRequest,
        challenge: PairingChallenge,
        confirmingHostFingerprint hostFingerprintSeen: String
    ) async throws -> PairingRecord {
        try await modeGate.requireAtLeast(.trustedNodeManagement)
        guard challenge.protocolVersion == PairingProtocol.version else {
            throw PairingError.protocolVersionUnsupported(challenge.protocolVersion)
        }
        guard challenge.requestID == request.requestID,
              challenge.targetNodeID == request.targetNodeID else {
            throw PairingError.credentialInvalid("the challenge does not answer this request")
        }
        guard clock() < challenge.expiresAt else {
            throw PairingError.expired(challenge.expiresAt)
        }
        let challengeFingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: challenge.targetPublicKey)
        guard challenge.targetFingerprint == challengeFingerprint else {
            throw PairingError.credentialInvalid("the challenge fingerprint does not match its key")
        }
        guard hostFingerprintSeen == challengeFingerprint else {
            throw PairingError.hostFingerprintMismatch
        }
        guard credential.protocolVersion == PairingProtocol.version else {
            throw PairingError.protocolVersionUnsupported(credential.protocolVersion)
        }
        guard MeshCrypto.verify(
            body: credential.bindingBody,
            signatureBase64URL: credential.signature,
            publicKeyBase64URL: challenge.targetPublicKey
        ) else {
            throw PairingError.credentialInvalid("the credential is not signed by the pairing host")
        }
        guard credential.sourceNodeID == request.sourceNodeID,
              credential.targetNodeID == request.targetNodeID,
              credential.sourcePublicKey == request.publicKey,
              credential.sourceKeyVersion == request.keyVersion,
              credential.targetKeyVersion == challenge.targetKeyVersion else {
            throw PairingError.credentialInvalid("the credential names a different pair")
        }
        let record = PairingRecord(
            peerNodeID: credential.targetNodeID,
            peerPublicKey: challenge.targetPublicKey,
            peerKeyVersion: challenge.targetKeyVersion,
            peerFingerprint: challenge.targetFingerprint,
            credentialID: credential.id,
            role: .outbound,
            pairedAt: clock(),
            revokedAt: nil,
            credentialExpiresAt: credential.expiresAt,
            revokedKeyVersions: []
        )
        try store(record)
        await emit(.pairingConfirmed(peerNodeID: record.peerNodeID))
        return record
    }

    // MARK: Host side

    /// Step 2. Validates the request, refuses replays (requestID is one-shot and
    /// persisted), and answers with a challenge carrying the host's identity so
    /// the guest can verify the eventual credential.
    public func receiveRequest(_ request: PairingRequest) async throws -> PairingChallenge {
        try await modeGate.requireAtLeast(.trustedNodeManagement)
        guard request.protocolVersion == PairingProtocol.version else {
            throw PairingError.protocolVersionUnsupported(request.protocolVersion)
        }
        guard let identity = await identityManager.current(), identity.revokedAt == nil else {
            throw PairingError.identityUnavailable
        }
        guard request.targetNodeID == identity.nodeID else {
            throw PairingError.targetMismatch(request.targetNodeID)
        }
        let now = clock()
        guard now < request.expiresAt else {
            throw PairingError.expired(request.expiresAt)
        }
        guard sessions[request.requestID] == nil, !consumed.contains(request.requestID) else {
            // A consumed id is a replay; a live session id is a duplicate start.
            throw consumed.contains(request.requestID)
                ? PairingError.replayRefused(request.requestID)
                : PairingError.duplicateRequest(request.requestID)
        }
        if let existing = pairingRecord(peerNodeID: request.sourceNodeID) {
            if existing.isRevoked {
                // Only a rotated key may attempt re-pairing, and never a key
                // version that was itself revoked.
                guard request.keyVersion > existing.peerKeyVersion,
                      !existing.revokedKeyVersions.contains(request.keyVersion) else {
                    throw PairingError.peerRevoked(request.sourceNodeID)
                }
            } else {
                guard request.keyVersion >= existing.peerKeyVersion else {
                    throw PairingError.staleKeyVersion(offered: request.keyVersion, current: existing.peerKeyVersion)
                }
            }
        }
        let challenge = PairingChallenge(
            requestID: request.requestID,
            targetNodeID: identity.nodeID,
            challengeNonce: MeshCrypto.randomToken(24),
            targetPublicKey: identity.publicKey,
            targetKeyVersion: identity.keyVersion,
            issuedAt: now,
            expiresAt: min(request.expiresAt, now.addingTimeInterval(PairingProtocol.sessionTTLSeconds))
        )
        sessions[request.requestID] = Session(request: request, challenge: challenge, proofVerified: false, mode: "pending")
        return challenge
    }

    /// Step 3 verification. The proof must be signed by the key *in the
    /// request*; that is TOFU until the human confirms the fingerprint below.
    public func submitProof(_ proof: PairingProof) throws {
        guard var session = sessions[proof.requestID], session.mode == "pending" else {
            throw PairingError.unknownSession(proof.requestID)
        }
        let now = clock()
        guard now < session.challenge.expiresAt else {
            sessions.removeValue(forKey: proof.requestID)
            throw PairingError.expired(session.challenge.expiresAt)
        }
        guard proof.challengeNonce == session.challenge.challengeNonce else {
            throw PairingError.proofInvalid
        }
        let body = MeshCrypto.signingBody([
            ("pairing-proof.v1", session.request.requestID),
            ("challengeNonce", session.challenge.challengeNonce),
            ("source", session.request.sourceNodeID),
        ])
        guard proof.signature.keyVersion == session.request.keyVersion,
              MeshCrypto.verify(
                  body: body,
                  signatureBase64URL: proof.signature.signature,
                  publicKeyBase64URL: session.request.publicKey
              ) else {
            throw PairingError.proofInvalid
        }
        session.proofVerified = true
        sessions[proof.requestID] = session
    }

    /// Step 4+5. The human decision: `fingerprintSeen` is what the operator
    /// reads off the trusted screen; it must equal the requesting key's
    /// fingerprint. Mints the credential (no execution fields) and persists the
    /// pairing record.
    @discardableResult
    public func approve(requestID: String, operator operatorName: String, fingerprintSeen: String) async throws -> NodeCredential {
        try await modeGate.requireAtLeast(.trustedNodeManagement)
        guard let session = sessions[requestID], session.mode == "pending" else {
            throw PairingError.unknownSession(requestID)
        }
        let now = clock()
        guard now < session.challenge.expiresAt else {
            sessions.removeValue(forKey: requestID)
            throw PairingError.expired(session.challenge.expiresAt)
        }
        guard session.proofVerified else {
            throw PairingError.approvalRequired
        }
        guard let identity = await identityManager.current(), identity.revokedAt == nil else {
            throw PairingError.identityUnavailable
        }
        let expected = MeshCrypto.fingerprint(publicKeyBase64URL: session.request.publicKey)
        guard fingerprintSeen == expected else {
            throw PairingError.fingerprintMismatch
        }
        let operatorClean = operatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !operatorClean.isEmpty else {
            throw PairingError.approvalRequired
        }
        let credentialID = "credential-\(MeshCrypto.randomToken(12))"
        let credential = NodeCredential(
            id: credentialID,
            sourceNodeID: session.request.sourceNodeID,
            targetNodeID: identity.nodeID,
            sourcePublicKey: session.request.publicKey,
            sourceKeyVersion: session.request.keyVersion,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(PairingProtocol.credentialTTLSeconds),
            targetKeyVersion: identity.keyVersion,
            signature: ""
        )
        let signature = try await identityManager.signPayload(credential.bindingBody)
        var signed = credential
        signed.signature = signature.signature
        signed.targetKeyVersion = identity.keyVersion

        let previous = pairingRecord(peerNodeID: signed.sourceNodeID)
        var revokedVersions = previous?.revokedKeyVersions ?? []
        if let previous, previous.isRevoked { revokedVersions.append(previous.peerKeyVersion) }
        let record = PairingRecord(
            peerNodeID: signed.sourceNodeID,
            peerPublicKey: signed.sourcePublicKey,
            peerKeyVersion: signed.sourceKeyVersion,
            peerFingerprint: expected,
            credentialID: signed.id,
            role: .inbound,
            pairedAt: now,
            revokedAt: nil,
            credentialExpiresAt: signed.expiresAt,
            revokedKeyVersions: Array(Set(revokedVersions)).sorted()
        )
        try store(record, consumingRequestID: requestID)
        sessions.removeValue(forKey: requestID)
        await emit(.pairingCreated(peerNodeID: signed.sourceNodeID, requestID: requestID))
        return signed
    }

    @discardableResult
    public func deny(requestID: String, operator operatorName: String) throws -> PairingRecord? {
        guard var session = sessions[requestID] else {
            throw PairingError.unknownSession(requestID)
        }
        session.mode = "denied"
        sessions[requestID] = session
        consumed.append(requestID)
        trimConsumed()
        try persist(records: records, consumed: consumed)
        return pairingRecord(peerNodeID: session.request.sourceNodeID)
    }

    /// Sticky revocation of a peer. The stored peer key version joins
    /// `revokedKeyVersions`, so not even a replay of the old key can re-pair.
    @discardableResult
    public func revokePeer(peerNodeID: String) async throws -> PairingRecord? {
        guard let index = records.lastIndex(where: { $0.peerNodeID == peerNodeID }) else {
            return nil
        }
        if records[index].revokedAt != nil { return records[index] }
        var next = records
        next[index].revokedAt = clock()
        if !next[index].revokedKeyVersions.contains(next[index].peerKeyVersion) {
            next[index].revokedKeyVersions.append(next[index].peerKeyVersion)
        }
        try persist(records: next, consumed: consumed)
        records = next
        await emit(.pairingRevoked(peerNodeID: peerNodeID))
        return records[index]
    }

    // MARK: Persistence

    private func store(_ record: PairingRecord, consumingRequestID: String? = nil) throws {
        var next = records.filter { $0.peerNodeID != record.peerNodeID }
        next.append(record)
        var nextConsumed = consumed
        if let requestID = consumingRequestID, !nextConsumed.contains(requestID) {
            nextConsumed.append(requestID)
            if nextConsumed.count > PairingProtocol.consumedIDLimit {
                nextConsumed.removeFirst(nextConsumed.count - PairingProtocol.consumedIDLimit)
            }
        }
        try persist(records: next, consumed: nextConsumed)
        records = next
        consumed = nextConsumed
    }

    private func persist(records: [PairingRecord], consumed: [String]) throws {
        guard !writesBlocked else {
            throw PairingError.ledgerReadOnly(warning ?? "pairing ledger is read-only")
        }
        do {
            try ledger.save(LedgerState(records: records, consumedRequestIDs: consumed))
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
    }

    private func trimConsumed() {
        if consumed.count > PairingProtocol.consumedIDLimit {
            consumed.removeFirst(consumed.count - PairingProtocol.consumedIDLimit)
        }
    }
}
