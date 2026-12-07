//
//  RemoteTaskProtocol.swift
//  PopopxMacNode — P3-06: the versioned remote task wire.
//
//  One request struct and one response struct, both signed with the node
//  identity (Ed25519) and both carrying a sha256 digest of the payload they
//  describe. The payload itself is an opaque JSON *string*, parsed only by the
//  target's own tool layer — nothing here deserializes Swift objects from the
//  wire, so a hostile payload can at worst be rejected by schema validation.
//
//  Requests are replay-windowed (±120 s by default) and bound to one
//  (source, target) pair. The validator is a pure function so both ends run
//  the same rules; the target is the authoritative one.
//

import Foundation

public enum RemoteTaskProtocol {
    public static let version = 1
    public static let replayWindowSeconds: TimeInterval = 120
    public static let maximumPayloadBytes = 1_048_576
    public static let maximumOutputBytes = 4_194_304
    public static let maximumTimeoutSeconds = 3_600
    public static let requestIDPrefix = "rtask-"
}

public struct RemoteTaskResourceBudget: Codable, Sendable, Equatable {
    public var timeoutSeconds: Int
    public var maxOutputBytes: Int

    public init(timeoutSeconds: Int = 120, maxOutputBytes: Int = 262_144) {
        self.timeoutSeconds = timeoutSeconds
        self.maxOutputBytes = maxOutputBytes
    }

    public var isWithinProtocolBounds: Bool {
        timeoutSeconds >= 1
            && timeoutSeconds <= RemoteTaskProtocol.maximumTimeoutSeconds
            && maxOutputBytes >= 1
            && maxOutputBytes <= RemoteTaskProtocol.maximumOutputBytes
    }
}

public enum RemoteTaskStatus: String, Codable, Sendable, CaseIterable {
    case accepted
    case succeeded
    case failed
    case rejected
    case cancelled
    /// The dispatcher could not learn whether the target ran the task. The
    /// source must not blind-retry a non-idempotent task from this state.
    case indeterminate
}

public enum RemoteTaskErrorCode: String, Codable, Sendable, CaseIterable {
    case modeDenied = "mode_denied"
    case nodeNotTrusted = "node_not_trusted"
    case protocolRejected = "protocol_rejected"
    case leaseRefused = "lease_refused"
    case capabilityDenied = "capability_denied"
    case approvalRequired = "approval_required"
    case toolRefused = "tool_refused"
    case payloadRejected = "payload_rejected"
    case executionFailed = "execution_failed"
    case executionTimedOut = "execution_timed_out"
    case cancelled = "cancelled"
    case identityUnavailable = "identity_unavailable"
}

public struct RemoteExecutionReceipt: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var throughputEngine: String
    public var startedAt: Date
    public var finishedAt: Date
    public var outputBytes: Int
    public var deduplicated: Bool

    public init(
        id: String,
        throughputEngine: String,
        startedAt: Date,
        finishedAt: Date,
        outputBytes: Int,
        deduplicated: Bool = false
    ) {
        self.id = id
        self.throughputEngine = throughputEngine
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.outputBytes = outputBytes
        self.deduplicated = deduplicated
    }
}

public struct RemoteTaskRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String { requestID }
    public var protocolVersion: Int
    public var requestID: String
    public var taskID: String
    public var executionID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    /// The bearer token travels inside the (encrypted) transport; it is never
    /// part of any signing body.
    public var leaseToken: String
    public var capabilityVersion: Int
    public var toolID: String
    public var engineID: EngineKind
    public var inputSchemaVersion: Int
    /// Opaque JSON object text. Parsed only by the target's tool preparation.
    public var payload: String
    public var inputDigest: String
    public var resourceBudget: RemoteTaskResourceBudget
    public var deadlineAt: Date
    public var issuedAt: Date
    public var idempotencyKey: String?
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = RemoteTaskProtocol.version,
        requestID: String,
        taskID: String,
        executionID: String,
        sourceNodeID: String,
        targetNodeID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        leaseToken: String,
        capabilityVersion: Int,
        toolID: String,
        engineID: EngineKind,
        inputSchemaVersion: Int,
        payload: String,
        inputDigest: String,
        resourceBudget: RemoteTaskResourceBudget,
        deadlineAt: Date,
        issuedAt: Date,
        idempotencyKey: String? = nil,
        signature: MeshSignature
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.taskID = taskID
        self.executionID = executionID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.leaseToken = leaseToken
        self.capabilityVersion = capabilityVersion
        self.toolID = toolID
        self.engineID = engineID
        self.inputSchemaVersion = inputSchemaVersion
        self.payload = payload
        self.inputDigest = inputDigest
        self.resourceBudget = resourceBudget
        self.deadlineAt = deadlineAt
        self.issuedAt = issuedAt
        self.idempotencyKey = idempotencyKey
        self.signature = signature
    }

    /// Builds the unsigned skeleton with a correct payload digest; the caller
    /// signs `signingBody` with the source identity and assigns the signature.
    public static func make(
        requestID: String = RemoteTaskProtocol.requestIDPrefix + UUID().uuidString.lowercased(),
        taskID: String,
        executionID: String,
        sourceNodeID: String,
        targetNodeID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        leaseToken: String,
        capabilityVersion: Int,
        toolID: String,
        engineID: EngineKind,
        inputSchemaVersion: Int = 1,
        payload: String,
        resourceBudget: RemoteTaskResourceBudget,
        deadlineAt: Date,
        issuedAt: Date,
        idempotencyKey: String? = nil
    ) -> RemoteTaskRequest {
        RemoteTaskRequest(
            requestID: requestID,
            taskID: taskID,
            executionID: executionID,
            sourceNodeID: sourceNodeID,
            targetNodeID: targetNodeID,
            agentID: agentID,
            deviceFingerprint: deviceFingerprint,
            leaseID: leaseID,
            leaseToken: leaseToken,
            capabilityVersion: capabilityVersion,
            toolID: toolID,
            engineID: engineID,
            inputSchemaVersion: inputSchemaVersion,
            payload: payload,
            inputDigest: MeshCrypto.sha256Hex(payload),
            resourceBudget: resourceBudget,
            deadlineAt: deadlineAt,
            issuedAt: issuedAt,
            idempotencyKey: idempotencyKey,
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("remote-task-request.v1", requestID),
            ("task", taskID),
            ("execution", executionID),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("agent", agentID),
            ("device", deviceFingerprint),
            ("lease", leaseID),
            // R-54: only the digest is signed — the bearer token itself must
            // still never appear in a ledger or log — but binding the digest
            // means a swapped token no longer rides an intact signature.
            ("leaseTokenDigest", MeshCrypto.sha256Hex(leaseToken)),
            ("capabilityVersion", String(capabilityVersion)),
            ("tool", toolID),
            ("engine", engineID.rawValue),
            ("schema", String(inputSchemaVersion)),
            ("payloadDigest", inputDigest),
            ("timeout", String(resourceBudget.timeoutSeconds)),
            ("maxOutput", String(resourceBudget.maxOutputBytes)),
            ("deadline", String(Int(deadlineAt.timeIntervalSince1970))),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
            ("idempotencyKey", idempotencyKey ?? ""),
        ])
    }
}

public struct RemoteTaskResponse: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var requestID: String
    public var taskID: String
    public var executionID: String
    public var targetNodeID: String
    public var status: RemoteTaskStatus
    public var inputDigest: String
    public var resultPayload: String?
    public var resultDigest: String?
    public var receipt: RemoteExecutionReceipt?
    public var errorCode: RemoteTaskErrorCode?
    public var errorDetail: String?
    public var issuedAt: Date
    public var signature: MeshSignature

    public init(
        protocolVersion: Int = RemoteTaskProtocol.version,
        requestID: String,
        taskID: String,
        executionID: String,
        targetNodeID: String,
        status: RemoteTaskStatus,
        inputDigest: String,
        resultPayload: String? = nil,
        resultDigest: String? = nil,
        receipt: RemoteExecutionReceipt? = nil,
        errorCode: RemoteTaskErrorCode? = nil,
        errorDetail: String? = nil,
        issuedAt: Date,
        signature: MeshSignature
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.taskID = taskID
        self.executionID = executionID
        self.targetNodeID = targetNodeID
        self.status = status
        self.inputDigest = inputDigest
        self.resultPayload = resultPayload
        self.resultDigest = resultDigest
        self.receipt = receipt
        self.errorCode = errorCode
        self.errorDetail = errorDetail == nil ? nil : String(errorDetail!.prefix(240))
        self.issuedAt = issuedAt
        self.signature = signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("remote-task-response.v1", requestID),
            ("task", taskID),
            ("execution", executionID),
            ("target", targetNodeID),
            ("status", status.rawValue),
            ("inputDigest", inputDigest),
            ("resultDigest", resultDigest ?? ""),
            ("receipt", receipt?.id ?? ""),
            ("errorCode", errorCode?.rawValue ?? ""),
            ("issuedAt", String(Int(issuedAt.timeIntervalSince1970))),
        ])
    }

    /// Builds an unsigned refusal. The executor signs it before it leaves the
    /// target, so even a rejection proves which node produced it.
    public static func rejection(
        of request: RemoteTaskRequest,
        targetNodeID: String,
        status: RemoteTaskStatus = .rejected,
        code: RemoteTaskErrorCode,
        detail: String,
        issuedAt: Date
    ) -> RemoteTaskResponse {
        RemoteTaskResponse(
            requestID: request.requestID,
            taskID: request.taskID,
            executionID: request.executionID,
            targetNodeID: targetNodeID,
            status: status,
            inputDigest: request.inputDigest,
            errorCode: code,
            errorDetail: detail,
            issuedAt: issuedAt,
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
    }
}

public enum RemoteTaskValidationError: Error, Equatable, Sendable, NodeStructuredError {
    case unsupportedVersion(Int)
    case targetMismatch(String)
    case outsideReplayWindow(Date)
    case deadlineExpired(Date)
    case malformedField(String)
    case resourceBudgetInvalid(String)
    case digestMismatch
    case keyVersionMismatch(expected: Int, offered: Int)
    case badSignature
    case responseMismatch(String)
    case resultDigestMismatch

    public var category: NodeErrorCategory {
        switch self {
        case .unsupportedVersion, .malformedField, .resourceBudgetInvalid, .responseMismatch:
            return .userInput
        case .targetMismatch, .outsideReplayWindow, .deadlineExpired:
            return .nonRetryable
        case .digestMismatch, .keyVersionMismatch, .badSignature, .resultDigestMismatch:
            return .securityViolation
        }
    }
}

public enum RemoteTaskValidator {
    /// The target-side rules. `sourcePublicKey`/`sourceKeyVersion` come from the
    /// target's own pairing record — never from the request itself.
    public static func validate(
        request: RemoteTaskRequest,
        expectedTargetNodeID: String,
        sourcePublicKey: String,
        sourceKeyVersion: Int,
        now: Date,
        replayWindow: TimeInterval = RemoteTaskProtocol.replayWindowSeconds
    ) throws {
        guard request.protocolVersion == RemoteTaskProtocol.version else {
            throw RemoteTaskValidationError.unsupportedVersion(request.protocolVersion)
        }
        guard request.targetNodeID == expectedTargetNodeID else {
            throw RemoteTaskValidationError.targetMismatch(request.targetNodeID)
        }
        guard !request.requestID.isEmpty, request.requestID.count <= 80,
              !request.taskID.isEmpty, !request.agentID.isEmpty,
              !request.deviceFingerprint.isEmpty, !request.leaseID.isEmpty,
              !request.toolID.isEmpty else {
            throw RemoteTaskValidationError.malformedField("identity fields must be non-empty")
        }
        let issuedDelta = abs(now.timeIntervalSince(request.issuedAt))
        guard issuedDelta <= replayWindow else {
            throw RemoteTaskValidationError.outsideReplayWindow(request.issuedAt)
        }
        guard now < request.deadlineAt else {
            throw RemoteTaskValidationError.deadlineExpired(request.deadlineAt)
        }
        guard request.resourceBudget.isWithinProtocolBounds else {
            throw RemoteTaskValidationError.resourceBudgetInvalid("budget outside protocol bounds")
        }
        guard request.payload.utf8.count <= RemoteTaskProtocol.maximumPayloadBytes else {
            throw RemoteTaskValidationError.resourceBudgetInvalid("payload exceeds the protocol cap")
        }
        guard MeshCrypto.sha256Hex(request.payload) == request.inputDigest else {
            throw RemoteTaskValidationError.digestMismatch
        }
        guard request.signature.keyVersion == sourceKeyVersion else {
            throw RemoteTaskValidationError.keyVersionMismatch(expected: sourceKeyVersion, offered: request.signature.keyVersion)
        }
        guard MeshCrypto.verify(
            body: request.signingBody,
            signatureBase64URL: request.signature.signature,
            publicKeyBase64URL: sourcePublicKey
        ) else {
            throw RemoteTaskValidationError.badSignature
        }
    }

    /// The source-side rules for the target's answer: identity fields must
    /// match, a success must carry a payload whose digest matches, and the
    /// signature must verify against the *target's* paired key.
    public static func validate(
        response: RemoteTaskResponse,
        against request: RemoteTaskRequest,
        targetPublicKey: String,
        targetKeyVersion: Int,
        now: Date
    ) throws {
        guard response.protocolVersion == RemoteTaskProtocol.version else {
            throw RemoteTaskValidationError.unsupportedVersion(response.protocolVersion)
        }
        guard response.requestID == request.requestID,
              response.taskID == request.taskID,
              response.executionID == request.executionID,
              response.targetNodeID == request.targetNodeID else {
            throw RemoteTaskValidationError.responseMismatch("the response does not answer this request")
        }
        guard response.inputDigest == request.inputDigest else {
            throw RemoteTaskValidationError.responseMismatch("input digest echo differs")
        }
        if response.status == .succeeded {
            guard let receipt = response.receipt else {
                throw RemoteTaskValidationError.responseMismatch("a success carries an execution receipt")
            }
            if receipt.deduplicated {
                // A deduplicated replay does not resend the result bytes; the
                // digest names the original execution's result instead.
                guard let digest = response.resultDigest, !digest.isEmpty else {
                    throw RemoteTaskValidationError.resultDigestMismatch
                }
            } else {
                guard let payload = response.resultPayload,
                      let digest = response.resultDigest,
                      digest == MeshCrypto.sha256Hex(payload) else {
                    throw RemoteTaskValidationError.resultDigestMismatch
                }
            }
        }
        if response.status == .failed || response.status == .rejected {
            guard response.errorCode != nil else {
                throw RemoteTaskValidationError.responseMismatch("a terminal failure carries a structured error code")
            }
        }
        guard response.signature.keyVersion == targetKeyVersion else {
            throw RemoteTaskValidationError.keyVersionMismatch(expected: targetKeyVersion, offered: response.signature.keyVersion)
        }
        guard MeshCrypto.verify(
            body: response.signingBody,
            signatureBase64URL: response.signature.signature,
            publicKeyBase64URL: targetPublicKey
        ) else {
            throw RemoteTaskValidationError.badSignature
        }
        _ = now
    }

    /// Parses the opaque payload into an object. Only our own `JSONValue`
    /// decoder runs here; no Swift type is decoded from the wire.
    public static func payloadObject(_ payload: String) throws -> [String: JSONValue] {
        guard let data = payload.data(using: .utf8),
              let value = try? NodeJSON.decoder().decode(JSONValue.self, from: data),
              case let .object(fields) = value else {
            throw RemoteTaskValidationError.malformedField("the payload must be one JSON object")
        }
        return fields
    }
}
