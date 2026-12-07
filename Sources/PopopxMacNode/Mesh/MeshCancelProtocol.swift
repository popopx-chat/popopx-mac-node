//
//  MeshCancelProtocol.swift
//  PopopxMacNode — P3.1 (R-41): the signed remote-cancellation wire.
//
//  Cancellation is its own signed exchange, not a ledger edit: a cancel that
//  only touched the source's dispatch record would prove nothing about the
//  target. One request and one answer envelope travel between the same two
//  paired nodes as the dispatch they cancel:
//
//    CancelRequest          signed by the source; binds cancelID, request,
//                           task, execution, both node ids and a deadline.
//    CancelAcknowledgement  signed by the target; proves the request arrived
//                           and names when — even when the outcome is unknown.
//    TaskStopped            the target cancelled the local execution and says
//                           which execution it stopped.
//    CancellationRejected   a definitive refusal with a structured reason.
//    CancellationUnknown    the honest "I cannot confirm either way" — the
//                           task may have completed, never started, or already
//                           been cleaned up.
//
//  The source only records CANCELLED on TaskStopped; a lost answer records
//  CANCELLATION_UNKNOWN, never a stop it cannot prove.
//

import Foundation

public enum MeshCancelProtocol {
    public static let version = 1
    public static let replayWindowSeconds: TimeInterval = 120
    public static let cancelIDPrefix = "cancel-"
    public static let maximumReasonChars = 200
}

// MARK: - Request

public struct MeshCancelRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String { cancelID }
    public var protocolVersion: Int
    public var cancelID: String
    public var requestID: String
    public var taskID: String
    public var executionID: String?
    public var sourceNodeID: String
    public var targetNodeID: String
    public var reason: String
    public var issuedAt: Date
    public var deadlineAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshCancelProtocol.version,
        cancelID: String,
        requestID: String,
        taskID: String,
        executionID: String? = nil,
        sourceNodeID: String,
        targetNodeID: String,
        reason: String,
        issuedAt: Date,
        deadlineAt: Date,
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.cancelID = cancelID
        self.requestID = requestID
        self.taskID = taskID
        self.executionID = executionID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.reason = reason
        self.issuedAt = issuedAt
        self.deadlineAt = deadlineAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-cancel-request.v1", cancelID),
            ("request", requestID),
            ("task", taskID),
            ("execution", executionID ?? ""),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("reason", reason),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
            ("deadline", String(Int(deadlineAt.timeIntervalSince1970))),
        ])
    }
}

// MARK: - Answers

public struct MeshCancelAcknowledgement: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var cancelID: String
    public var requestID: String
    public var taskID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var receivedAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshCancelProtocol.version,
        cancelID: String,
        requestID: String,
        taskID: String,
        sourceNodeID: String,
        targetNodeID: String,
        receivedAt: Date,
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.cancelID = cancelID
        self.requestID = requestID
        self.taskID = taskID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.receivedAt = receivedAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-cancel-ack.v1", cancelID),
            ("request", requestID),
            ("task", taskID),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("receivedAt", String(Int(receivedAt.timeIntervalSince1970))),
        ])
    }
}

public struct MeshTaskStopped: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var cancelID: String
    public var requestID: String
    public var taskID: String
    /// The wire-level execution id of the dispatch that was stopped; nil when
    /// the cancel won before any execution id was assigned.
    public var executionID: String?
    public var sourceNodeID: String
    public var targetNodeID: String
    public var stoppedAt: Date
    public var detail: String
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshCancelProtocol.version,
        cancelID: String,
        requestID: String,
        taskID: String,
        executionID: String? = nil,
        sourceNodeID: String,
        targetNodeID: String,
        stoppedAt: Date,
        detail: String = "",
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.cancelID = cancelID
        self.requestID = requestID
        self.taskID = taskID
        self.executionID = executionID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.stoppedAt = stoppedAt
        self.detail = detail
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-task-stopped.v1", cancelID),
            ("request", requestID),
            ("task", taskID),
            ("execution", executionID ?? ""),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("stoppedAt", String(Int(stoppedAt.timeIntervalSince1970))),
            ("detail", detail),
        ])
    }
}

public enum MeshCancellationRejectionReason: String, Codable, Sendable, CaseIterable {
    case protocolRejected = "protocol_rejected"
    case badSignature = "bad_signature"
    case unknownSourceNode = "unknown_source_node"
    case wrongTarget = "wrong_target"
    case ownershipMismatch = "ownership_mismatch"
    case identityUnavailable = "identity_unavailable"

    public var isSecurityRefusal: Bool {
        switch self {
        case .protocolRejected, .badSignature, .unknownSourceNode, .ownershipMismatch:
            return true
        case .wrongTarget, .identityUnavailable:
            return false
        }
    }
}

public struct MeshCancellationRejected: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var cancelID: String
    public var requestID: String
    public var taskID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var reason: MeshCancellationRejectionReason
    public var detail: String
    public var issuedAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshCancelProtocol.version,
        cancelID: String,
        requestID: String,
        taskID: String,
        sourceNodeID: String,
        targetNodeID: String,
        reason: MeshCancellationRejectionReason,
        detail: String,
        issuedAt: Date,
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.cancelID = cancelID
        self.requestID = requestID
        self.taskID = taskID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.reason = reason
        self.detail = detail
        self.issuedAt = issuedAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-cancellation-rejected.v1", cancelID),
            ("request", requestID),
            ("task", taskID),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("reason", reason.rawValue),
            ("detail", detail),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
        ])
    }
}

public struct MeshCancellationUnknown: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var cancelID: String
    public var requestID: String
    public var taskID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var detail: String
    public var issuedAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = MeshCancelProtocol.version,
        cancelID: String,
        requestID: String,
        taskID: String,
        sourceNodeID: String,
        targetNodeID: String,
        detail: String,
        issuedAt: Date,
        signature: MeshSignature = MeshSignature(keyVersion: 0, signature: "")
    ) {
        self.protocolVersion = protocolVersion
        self.cancelID = cancelID
        self.requestID = requestID
        self.taskID = taskID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.detail = detail
        self.issuedAt = issuedAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("mesh-cancellation-unknown.v1", cancelID),
            ("request", requestID),
            ("task", taskID),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("detail", detail),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
        ])
    }
}

/// What the target answers: the receipt acknowledgement plus exactly one
/// outcome. Each part carries its own signature so a partial tamper cannot
/// borrow the other half's authority.
public struct MeshCancelAnswer: Codable, Sendable, Equatable {
    public var acknowledgement: MeshCancelAcknowledgement
    public var result: MeshCancelResult

    public init(acknowledgement: MeshCancelAcknowledgement, result: MeshCancelResult) {
        self.acknowledgement = acknowledgement
        self.result = result
    }
}

public enum MeshCancelResult: Codable, Sendable, Equatable {
    case stopped(MeshTaskStopped)
    case rejected(MeshCancellationRejected)
    case unknown(MeshCancellationUnknown)
}

// MARK: - Validation

public enum MeshCancelValidationError: Error, Equatable, Sendable, NodeStructuredError {
    case unsupportedVersion(Int)
    case targetMismatch(String)
    case malformedField(String)
    case outsideReplayWindow(Date)
    case deadlineExpired(Date)
    case keyVersionMismatch(expected: Int, offered: Int)
    case badSignature
    case answerMismatch(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unsupportedVersion, .malformedField, .targetMismatch:
            return .userInput
        case .outsideReplayWindow, .deadlineExpired:
            return .nonRetryable
        case .keyVersionMismatch, .badSignature, .answerMismatch:
            return .securityViolation
        }
    }
}

public enum MeshCancelValidator {
    /// Target-side rules for the cancel request. The source key comes from the
    /// target's own registry record, never from the request.
    public static func validate(
        request: MeshCancelRequest,
        expectedTargetNodeID: String,
        sourcePublicKey: String,
        sourceKeyVersion: Int,
        now: Date,
        replayWindow: TimeInterval = MeshCancelProtocol.replayWindowSeconds
    ) throws {
        guard request.protocolVersion == MeshCancelProtocol.version else {
            throw MeshCancelValidationError.unsupportedVersion(request.protocolVersion)
        }
        guard request.targetNodeID == expectedTargetNodeID else {
            throw MeshCancelValidationError.targetMismatch(request.targetNodeID)
        }
        guard !request.cancelID.isEmpty, request.cancelID.count <= 80,
              !request.requestID.isEmpty, request.requestID.count <= 80,
              !request.taskID.isEmpty, request.taskID.count <= 80,
              !request.sourceNodeID.isEmpty else {
            throw MeshCancelValidationError.malformedField("cancel identity fields must be non-empty")
        }
        guard request.reason.count <= MeshCancelProtocol.maximumReasonChars else {
            throw MeshCancelValidationError.malformedField("the reason exceeds \(MeshCancelProtocol.maximumReasonChars) chars")
        }
        guard abs(now.timeIntervalSince(request.issuedAt)) <= replayWindow else {
            throw MeshCancelValidationError.outsideReplayWindow(request.issuedAt)
        }
        guard now < request.deadlineAt else {
            throw MeshCancelValidationError.deadlineExpired(request.deadlineAt)
        }
        guard request.signature.keyVersion == sourceKeyVersion else {
            throw MeshCancelValidationError.keyVersionMismatch(expected: sourceKeyVersion, offered: request.signature.keyVersion)
        }
        guard MeshCrypto.verify(
            body: request.signingBody,
            signatureBase64URL: request.signature.signature,
            publicKeyBase64URL: sourcePublicKey
        ) else {
            throw MeshCancelValidationError.badSignature
        }
    }

    /// Source-side rules for the answer. Every part must bind to the request
    /// that was sent and verify against the target's paired key.
    public static func validate(
        answer: MeshCancelAnswer,
        against request: MeshCancelRequest,
        targetPublicKey: String,
        targetKeyVersion: Int,
        now: Date,
        replayWindow: TimeInterval = MeshCancelProtocol.replayWindowSeconds
    ) throws {
        let ack = answer.acknowledgement
        guard ack.protocolVersion == MeshCancelProtocol.version else {
            throw MeshCancelValidationError.unsupportedVersion(ack.protocolVersion)
        }
        guard ack.cancelID == request.cancelID,
              ack.requestID == request.requestID,
              ack.taskID == request.taskID,
              ack.sourceNodeID == request.sourceNodeID,
              ack.targetNodeID == request.targetNodeID else {
            throw MeshCancelValidationError.answerMismatch("the acknowledgement does not answer this cancel")
        }
        try validateSignature(body: ack.signingBody, signature: ack.signature, publicKey: targetPublicKey, keyVersion: targetKeyVersion)

        switch answer.result {
        case let .stopped(stopped):
            guard stopped.protocolVersion == MeshCancelProtocol.version,
                  stopped.cancelID == request.cancelID,
                  stopped.requestID == request.requestID,
                  stopped.taskID == request.taskID,
                  stopped.sourceNodeID == request.sourceNodeID,
                  stopped.targetNodeID == request.targetNodeID else {
                throw MeshCancelValidationError.answerMismatch("TaskStopped does not bind to this cancel")
            }
            if let asked = request.executionID, let stoppedID = stopped.executionID, asked != stoppedID {
                throw MeshCancelValidationError.answerMismatch("TaskStopped names a different execution")
            }
            try validateSignature(body: stopped.signingBody, signature: stopped.signature, publicKey: targetPublicKey, keyVersion: targetKeyVersion)
        case let .rejected(rejected):
            guard rejected.protocolVersion == MeshCancelProtocol.version,
                  rejected.cancelID == request.cancelID,
                  rejected.requestID == request.requestID,
                  rejected.taskID == request.taskID,
                  rejected.sourceNodeID == request.sourceNodeID,
                  rejected.targetNodeID == request.targetNodeID else {
                throw MeshCancelValidationError.answerMismatch("CancellationRejected does not bind to this cancel")
            }
            try validateSignature(body: rejected.signingBody, signature: rejected.signature, publicKey: targetPublicKey, keyVersion: targetKeyVersion)
        case let .unknown(unknown):
            guard unknown.protocolVersion == MeshCancelProtocol.version,
                  unknown.cancelID == request.cancelID,
                  unknown.requestID == request.requestID,
                  unknown.taskID == request.taskID,
                  unknown.sourceNodeID == request.sourceNodeID,
                  unknown.targetNodeID == request.targetNodeID else {
                throw MeshCancelValidationError.answerMismatch("CancellationUnknown does not bind to this cancel")
            }
            try validateSignature(body: unknown.signingBody, signature: unknown.signature, publicKey: targetPublicKey, keyVersion: targetKeyVersion)
        }
        _ = now
        _ = replayWindow
    }

    private static func validateSignature(
        body: String,
        signature: MeshSignature,
        publicKey: String,
        keyVersion: Int
    ) throws {
        guard signature.keyVersion == keyVersion else {
            throw MeshCancelValidationError.keyVersionMismatch(expected: keyVersion, offered: signature.keyVersion)
        }
        guard MeshCrypto.verify(
            body: body,
            signatureBase64URL: signature.signature,
            publicKeyBase64URL: publicKey
        ) else {
            throw MeshCancelValidationError.badSignature
        }
    }
}
