//
//  MeshRevocationProtocol.swift
//  PopopxMacNode — P3.1 (R-52): signed revocation and key-rotation propagation.
//
//  Revocation is enforced locally first — the source's registry entry and
//  lease scope are updated before anything is sent — and only then told to the
//  peer, as a signed notice with a replay window. Delivery is not assumed: the
//  notice lives in a persisted outbox until the peer's signed acknowledgement
//  says it was applied. An unreachable peer therefore leaves an honest
//  "propagation incomplete" record instead of a false claim that the peer
//  already revoked.
//
//  The target never trusts the notice's prose: the sender's signature is
//  checked against the target's own registry record, the subject must exist,
//  and every application is idempotent state-machine work (revoke is sticky,
//  suspend is reversible by a fresh pairing only).
//

import Foundation

public enum MeshRevocationProtocol {
    public static let version = 1
    public static let replayWindowSeconds: TimeInterval = 120
    public static let noticeIDPrefix = "revocation-"
    public static let maximumReasonChars = 200
}

public enum MeshRevocationKind: String, Codable, Sendable, CaseIterable {
    /// The sender revoked the named node; the receiver applies the same sticky
    /// revocation locally and cancels that node's in-flight tasks.
    case nodeRevoked = "node_revoked"
    /// The sender revoked a remote lease; the receiver revokes its local copy.
    case leaseRevoked = "lease_revoked"
    /// The sender rotated its signing key; the receiver suspends the sender
    /// until an explicit re-pairing confirms the new key.
    case keyRotated = "key_rotated"
}

public struct MeshRevocationNotice: Codable, Sendable, Equatable, Identifiable {
    public var id: String { noticeID }
    public var protocolVersion: Int
    public var noticeID: String
    public var kind: MeshRevocationKind
    public var sourceNodeID: String
    public var targetNodeID: String
    /// `nodeRevoked`: the node the sender revoked.
    public var revokedNodeID: String?
    /// `leaseRevoked`: the lease the sender revoked.
    public var leaseID: String?
    /// `keyRotated`: the sender's new key version.
    public var keyVersion: Int?
    public var reason: String
    public var issuedAt: Date
    public var expiresAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshRevocationProtocol.version,
        noticeID: String,
        kind: MeshRevocationKind,
        sourceNodeID: String,
        targetNodeID: String,
        revokedNodeID: String? = nil,
        leaseID: String? = nil,
        keyVersion: Int? = nil,
        reason: String,
        issuedAt: Date,
        expiresAt: Date,
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.noticeID = noticeID
        self.kind = kind
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.revokedNodeID = revokedNodeID
        self.leaseID = leaseID
        self.keyVersion = keyVersion
        self.reason = reason
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-revocation-notice.v1", noticeID),
            ("kind", kind.rawValue),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("node", revokedNodeID ?? ""),
            ("lease", leaseID ?? ""),
            ("keyVersion", keyVersion.map(String.init) ?? ""),
            ("reason", reason),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
            ("expiresAt", String(Int(expiresAt.timeIntervalSince1970))),
        ])
    }
}

public struct MeshRevocationAcknowledgement: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var noticeID: String
    /// The original sender of the notice.
    public var sourceNodeID: String
    /// The acknowledging (receiving) node.
    public var targetNodeID: String
    /// `true` only after the notice's effect is persisted locally.
    public var applied: Bool
    public var detail: String
    public var receivedAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshRevocationProtocol.version,
        noticeID: String,
        sourceNodeID: String,
        targetNodeID: String,
        applied: Bool,
        detail: String,
        receivedAt: Date,
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.noticeID = noticeID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.applied = applied
        self.detail = detail
        self.receivedAt = receivedAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-revocation-ack.v1", noticeID),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("applied", applied ? "true" : "false"),
            ("detail", detail),
            ("receivedAt", String(Int(receivedAt.timeIntervalSince1970))),
        ])
    }
}

public enum MeshRevocationValidationError: Error, Equatable, Sendable, NodeStructuredError {
    case unsupportedVersion(Int)
    case targetMismatch(String)
    case malformedField(String)
    case outsideReplayWindow(Date)
    case expired(Date)
    case keyVersionMismatch(expected: Int, offered: Int)
    case badSignature
    case acknowledgementMismatch(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unsupportedVersion, .malformedField, .targetMismatch:
            return .userInput
        case .outsideReplayWindow, .expired:
            return .nonRetryable
        case .keyVersionMismatch, .badSignature, .acknowledgementMismatch:
            return .securityViolation
        }
    }
}

public enum MeshRevocationValidator {
    /// Receiver-side rules. The sender's key comes from the receiver's own
    /// registry record; a notice never introduces a key.
    public static func validate(
        notice: MeshRevocationNotice,
        expectedTargetNodeID: String,
        sourcePublicKey: String,
        sourceKeyVersion: Int,
        now: Date,
        replayWindow: TimeInterval = MeshRevocationProtocol.replayWindowSeconds
    ) throws {
        guard notice.protocolVersion == MeshRevocationProtocol.version else {
            throw MeshRevocationValidationError.unsupportedVersion(notice.protocolVersion)
        }
        guard notice.targetNodeID == expectedTargetNodeID else {
            throw MeshRevocationValidationError.targetMismatch(notice.targetNodeID)
        }
        guard !notice.noticeID.isEmpty, notice.noticeID.count <= 96,
              !notice.sourceNodeID.isEmpty,
              !notice.sourceNodeID.isEmpty else {
            throw MeshRevocationValidationError.malformedField("notice identity fields must be non-empty")
        }
        guard notice.reason.count <= MeshRevocationProtocol.maximumReasonChars else {
            throw MeshRevocationValidationError.malformedField("the reason exceeds \(MeshRevocationProtocol.maximumReasonChars) chars")
        }
        switch notice.kind {
        case .nodeRevoked:
            guard let node = notice.revokedNodeID, !node.isEmpty, node.count <= 64 else {
                throw MeshRevocationValidationError.malformedField("node_revoked requires a revoked node id")
            }
        case .leaseRevoked:
            guard let lease = notice.leaseID, !lease.isEmpty, lease.count <= 96 else {
                throw MeshRevocationValidationError.malformedField("lease_revoked requires a lease id")
            }
        case .keyRotated:
            guard let version = notice.keyVersion, version >= 1 else {
                throw MeshRevocationValidationError.malformedField("key_rotated requires the new key version")
            }
        }
        guard abs(now.timeIntervalSince(notice.issuedAt)) <= replayWindow else {
            throw MeshRevocationValidationError.outsideReplayWindow(notice.issuedAt)
        }
        guard now < notice.expiresAt else {
            throw MeshRevocationValidationError.expired(notice.expiresAt)
        }
        guard notice.signature.keyVersion == sourceKeyVersion else {
            throw MeshRevocationValidationError.keyVersionMismatch(expected: sourceKeyVersion, offered: notice.signature.keyVersion)
        }
        guard MeshCrypto.verify(
            body: notice.signingBody,
            signatureBase64URL: notice.signature.signature,
            publicKeyBase64URL: sourcePublicKey
        ) else {
            throw MeshRevocationValidationError.badSignature
        }
    }

    /// Sender-side rules for the peer's acknowledgement.
    public static func validate(
        acknowledgement: MeshRevocationAcknowledgement,
        against notice: MeshRevocationNotice,
        targetPublicKey: String,
        targetKeyVersion: Int
    ) throws {
        guard acknowledgement.protocolVersion == MeshRevocationProtocol.version else {
            throw MeshRevocationValidationError.unsupportedVersion(acknowledgement.protocolVersion)
        }
        guard acknowledgement.noticeID == notice.noticeID,
              acknowledgement.sourceNodeID == notice.sourceNodeID,
              acknowledgement.targetNodeID == notice.targetNodeID else {
            throw MeshRevocationValidationError.acknowledgementMismatch("the acknowledgement does not answer this notice")
        }
        guard acknowledgement.signature.keyVersion == targetKeyVersion else {
            throw MeshRevocationValidationError.keyVersionMismatch(expected: targetKeyVersion, offered: acknowledgement.signature.keyVersion)
        }
        guard MeshCrypto.verify(
            body: acknowledgement.signingBody,
            signatureBase64URL: acknowledgement.signature.signature,
            publicKeyBase64URL: targetPublicKey
        ) else {
            throw MeshRevocationValidationError.badSignature
        }
    }
}
