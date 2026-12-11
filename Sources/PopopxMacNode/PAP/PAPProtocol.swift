//
//  PAPProtocol.swift
//  PopopxMacNode — the PAP v1 cross-product worker contract.
//
//  PAP ("POPOPX Agent Protocol") is the wire contract this node speaks when a
//  scheduler — `popopx-service-suite` as the registry, `popopx-bot-studio` as
//  the dispatcher — hands it a compute task. The envelope is transport-neutral
//  JSON, versioned by the literal string `pap_version: "1.0"`, and every task,
//  callback and registration is signed with Ed25519 over a field=value body.
//
//  Two properties are deliberate and load-bearing:
//
//  1. The signing body is not JSON. Encoder upgrades cannot change the bytes a
//     signature covered (same rationale as `RemoteTaskProtocol`).
//  2. Results are content-free. A callback carries a digest, byte/character
//     counts and capability metadata — never the prompt, the generated answer
//     or the media bytes. `PAPExecutionOutput` has no field that can hold text,
//     so a plaintext leak is a type error, not a policy the code might forget.
//

import CryptoKit
import Foundation

// MARK: - Protocol constants

public enum PAPProtocol {
    /// The one wire version this build accepts and stamps.
    public static let version = "1.0"
    /// Same window as the remote-task protocol: a fresh envelope, ±120 s.
    public static let replayWindowSeconds: TimeInterval = 120
    /// Canonical payload JSON cap (media travels base64 inside it).
    public static let maximumPayloadBytes = 8_388_608
    /// Text fields (prompt / text) cap per task.
    public static let maximumTextCharacters = 65_536
    /// Callback and registration request timeout.
    public static let callbackTimeoutSeconds: TimeInterval = 5

    public static let messageIDPrefix = "pap-msg-"
    public static let taskIDPrefix = "pap-task-"

    /// Fixed ISO-8601 rendering: whole seconds, UTC. Signing covers this string,
    /// so the format may not drift between products.
    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    public static func parseTimestamp(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Canonical payload bytes: sorted keys, no whitespace. The digest that
    /// travels in `payload_sha256` is SHA-256 over exactly this rendering.
    public static func canonicalPayloadData(_ payload: PAPTaskPayload) throws -> Data {
        try NodeJSON.encoder().encode(payload)
    }

    public static func payloadDigest(_ payload: PAPTaskPayload) throws -> String {
        MeshCrypto.sha256Hex(String(decoding: try canonicalPayloadData(payload), as: UTF8.self))
    }
}

// MARK: - Capabilities

/// The three compute capabilities this node can advertise. The raw values are
/// the wire contract the registry and the dispatcher switch on — do not rename.
public enum PAPCapability: String, Codable, Sendable, CaseIterable, Equatable {
    case localLLM = "llm.inference"
    case summarization = "text.summarize"
    case mediaProcessing = "media.process"
}

// MARK: - Task envelope

/// The task body. Only the capability's executor reads these fields; the result
/// never repeats them.
public struct PAPTaskPayload: Codable, Sendable, Equatable {
    public var prompt: String
    public var text: String
    public var model: String
    public var mediaBase64: String

    public init(
        prompt: String = "",
        text: String = "",
        model: String = "",
        mediaBase64: String = ""
    ) {
        self.prompt = prompt
        self.text = text
        self.model = model
        self.mediaBase64 = mediaBase64
    }

    enum CodingKeys: String, CodingKey {
        case prompt
        case text
        case model
        case mediaBase64 = "media_base64"
    }
}

/// The PAP v1 task envelope. Wire keys are snake_case per the cross-product
/// contract; the digest binds the payload and the signature binds everything
/// else except itself.
public struct PAPTaskEnvelope: Codable, Sendable, Equatable {
    public var papVersion: String
    public var messageID: String
    public var taskID: String
    public var sender: String
    /// base64url Ed25519 public key of the sender. On the registered channel
    /// its fingerprint must be in this node's allow-list *before* a signature
    /// is even checked.
    public var senderKey: String
    /// Empty means "any worker"; a non-empty value must name this node.
    public var targetNode: String
    public var capability: String
    public var issuedAt: String
    public var callbackURL: String?
    public var payload: PAPTaskPayload
    public var payloadSHA256: String
    public var signature: String

    enum CodingKeys: String, CodingKey {
        case papVersion = "pap_version"
        case messageID = "message_id"
        case taskID = "task_id"
        case sender
        case senderKey = "sender_key"
        case targetNode = "target_node"
        case capability
        case issuedAt = "issued_at"
        case callbackURL = "callback_url"
        case payload
        case payloadSHA256 = "payload_sha256"
        case signature
    }

    public init(
        papVersion: String = PAPProtocol.version,
        messageID: String,
        taskID: String,
        sender: String,
        senderKey: String,
        targetNode: String,
        capability: String,
        issuedAt: String,
        callbackURL: String?,
        payload: PAPTaskPayload,
        payloadSHA256: String,
        signature: String
    ) {
        self.papVersion = papVersion
        self.messageID = messageID
        self.taskID = taskID
        self.sender = sender
        self.senderKey = senderKey
        self.targetNode = targetNode
        self.capability = capability
        self.issuedAt = issuedAt
        self.callbackURL = callbackURL
        self.payload = payload
        self.payloadSHA256 = payloadSHA256
        self.signature = signature
    }

    /// Unsigned skeleton with a correct payload digest. The caller signs
    /// `signingBody` with the sender key and assigns `signature`.
    public static func make(
        papVersion: String = PAPProtocol.version,
        messageID: String = PAPProtocol.messageIDPrefix + UUID().uuidString.lowercased(),
        taskID: String = PAPProtocol.taskIDPrefix + UUID().uuidString.lowercased(),
        sender: String,
        senderKey: String,
        targetNode: String = "",
        capability: PAPCapability,
        issuedAt: Date,
        callbackURL: String? = nil,
        payload: PAPTaskPayload
    ) -> PAPTaskEnvelope {
        PAPTaskEnvelope(
            papVersion: papVersion,
            messageID: messageID,
            taskID: taskID,
            sender: sender,
            senderKey: senderKey,
            targetNode: targetNode,
            capability: capability.rawValue,
            issuedAt: PAPProtocol.timestamp(issuedAt),
            callbackURL: callbackURL,
            payload: payload,
            payloadSHA256: (try? PAPProtocol.payloadDigest(payload)) ?? "",
            signature: ""
        )
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("pap-task.v1", messageID),
            ("papVersion", papVersion),
            ("task", taskID),
            ("sender", sender),
            ("senderKey", senderKey),
            ("target", targetNode),
            ("capability", capability),
            ("issuedAt", issuedAt),
            ("callback", callbackURL ?? ""),
            ("payloadSHA256", payloadSHA256),
        ])
    }
}

// MARK: - Result, timing and callback

public enum PAPTaskStatus: String, Codable, Sendable, Equatable {
    case succeeded
    case failed
}

/// The structured, content-free result. Every field is a digest, a count or a
/// capability descriptor — there is deliberately no member that can carry
/// prompt text, generated output or media bytes.
public struct PAPTaskResult: Codable, Sendable, Equatable {
    public var outputSHA256: String
    public var outputBytes: Int
    public var outputCharacters: Int
    public var fields: [String: JSONValue]

    public init(
        outputSHA256: String,
        outputBytes: Int,
        outputCharacters: Int,
        fields: [String: JSONValue] = [:]
    ) {
        self.outputSHA256 = outputSHA256
        self.outputBytes = outputBytes
        self.outputCharacters = outputCharacters
        self.fields = fields
    }

    enum CodingKeys: String, CodingKey {
        case outputSHA256 = "output_sha256"
        case outputBytes = "output_bytes"
        case outputCharacters = "output_characters"
        case fields
    }
}

/// Wall-clock timing the callback contract requires. `queue_ms` is the gap
/// between receipt and execution start; `execution_ms` is the executor call;
/// `total_ms` is the whole handler.
public struct PAPTimingMetrics: Codable, Sendable, Equatable {
    public var receivedAt: String
    public var startedAt: String
    public var finishedAt: String
    public var queueMilliseconds: Int
    public var executionMilliseconds: Int
    public var totalMilliseconds: Int

    public init(
        receivedAt: String,
        startedAt: String,
        finishedAt: String,
        queueMilliseconds: Int,
        executionMilliseconds: Int,
        totalMilliseconds: Int
    ) {
        self.receivedAt = receivedAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.queueMilliseconds = queueMilliseconds
        self.executionMilliseconds = executionMilliseconds
        self.totalMilliseconds = totalMilliseconds
    }

    enum CodingKeys: String, CodingKey {
        case receivedAt = "received_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case queueMilliseconds = "queue_ms"
        case executionMilliseconds = "execution_ms"
        case totalMilliseconds = "total_ms"
    }

    public static func between(received: Date, started: Date, finished: Date) -> PAPTimingMetrics {
        func milliseconds(_ interval: TimeInterval) -> Int {
            max(0, Int((interval * 1000).rounded()))
        }
        return PAPTimingMetrics(
            receivedAt: PAPProtocol.timestamp(received),
            startedAt: PAPProtocol.timestamp(started),
            finishedAt: PAPProtocol.timestamp(finished),
            queueMilliseconds: milliseconds(started.timeIntervalSince(received)),
            executionMilliseconds: milliseconds(finished.timeIntervalSince(started)),
            totalMilliseconds: milliseconds(finished.timeIntervalSince(received))
        )
    }
}

/// The signed answer a worker POSTs to the dispatcher's callback URL. Signed
/// with the worker's own key so the receiver can prove origin, not just content.
public struct PAPCallbackEnvelope: Codable, Sendable, Equatable {
    public var papVersion: String
    public var messageID: String
    public var taskID: String
    public var capability: String
    public var status: PAPTaskStatus
    public var senderNode: String
    public var senderKey: String
    public var result: PAPTaskResult?
    public var errorCode: String?
    public var issuedAt: String
    public var metrics: PAPTimingMetrics
    public var signature: String

    public init(
        papVersion: String = PAPProtocol.version,
        messageID: String,
        taskID: String,
        capability: String,
        status: PAPTaskStatus,
        senderNode: String,
        senderKey: String,
        result: PAPTaskResult?,
        errorCode: String?,
        issuedAt: String,
        metrics: PAPTimingMetrics,
        signature: String
    ) {
        self.papVersion = papVersion
        self.messageID = messageID
        self.taskID = taskID
        self.capability = capability
        self.status = status
        self.senderNode = senderNode
        self.senderKey = senderKey
        self.result = result
        self.errorCode = errorCode
        self.issuedAt = issuedAt
        self.metrics = metrics
        self.signature = signature
    }

    enum CodingKeys: String, CodingKey {
        case papVersion = "pap_version"
        case messageID = "message_id"
        case taskID = "task_id"
        case capability
        case status
        case senderNode = "sender_node"
        case senderKey = "sender_key"
        case result
        case errorCode = "error_code"
        case issuedAt = "issued_at"
        case metrics
        case signature
    }

    public var signingBody: String {
        MeshCrypto.signingBody([
            ("pap-callback.v1", messageID),
            ("papVersion", papVersion),
            ("task", taskID),
            ("capability", capability),
            ("status", status.rawValue),
            ("sender", senderNode),
            ("senderKey", senderKey),
            ("resultSHA256", result?.outputSHA256 ?? ""),
            ("error", errorCode ?? ""),
            ("issuedAt", issuedAt),
            ("queueMs", String(metrics.queueMilliseconds)),
            ("executionMs", String(metrics.executionMilliseconds)),
            ("totalMs", String(metrics.totalMilliseconds)),
        ])
    }
}

public struct PAPCallbackReport: Codable, Sendable, Equatable {
    public var attempted: Bool
    public var delivered: Bool
    public var statusCode: Int?
    public var detail: String

    public init(attempted: Bool, delivered: Bool, statusCode: Int?, detail: String) {
        self.attempted = attempted
        self.delivered = delivered
        self.statusCode = statusCode
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case attempted
        case delivered
        case statusCode = "status_code"
        case detail
    }
}

/// The synchronous answer on the authenticated dispatch channel. `ok` covers
/// acceptance + execution; a transport-valid task that failed mid-run answers
/// 200 with `status: "failed"` and a structured `error_code`.
public struct PAPTaskReceipt: Codable, Sendable, Equatable {
    public var ok: Bool
    public var papVersion: String
    public var messageID: String
    public var taskID: String
    public var capability: String
    public var status: PAPTaskStatus
    public var result: PAPTaskResult?
    public var errorCode: String?
    public var detail: String
    public var metrics: PAPTimingMetrics
    public var callback: PAPCallbackReport

    public init(
        ok: Bool,
        papVersion: String = PAPProtocol.version,
        messageID: String,
        taskID: String,
        capability: String,
        status: PAPTaskStatus,
        result: PAPTaskResult?,
        errorCode: String?,
        detail: String,
        metrics: PAPTimingMetrics,
        callback: PAPCallbackReport
    ) {
        self.ok = ok
        self.papVersion = papVersion
        self.messageID = messageID
        self.taskID = taskID
        self.capability = capability
        self.status = status
        self.result = result
        self.errorCode = errorCode
        self.detail = detail
        self.metrics = metrics
        self.callback = callback
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case papVersion = "pap_version"
        case messageID = "message_id"
        case taskID = "task_id"
        case capability
        case status
        case result
        case errorCode = "error_code"
        case detail
        case metrics
        case callback
    }
}

// MARK: - Channel

/// Where a task arrived. `local` means the dispatcher reached this node's
/// console surface directly (bearer token plus a valid self-signature);
/// `registered` means the task came through the registry relay, which must be
/// signed by a key whose fingerprint is on this node's allow-list.
public enum PAPTaskChannel: String, Codable, Sendable, Equatable {
    case local
    case registered
}

// MARK: - Registration

public struct PAPCapabilityStatus: Codable, Sendable, Equatable {
    public var capability: String
    public var available: Bool
    public var detail: String

    public init(capability: String, available: Bool, detail: String) {
        self.capability = capability
        self.available = available
        self.detail = detail
    }
}

public struct PAPCapabilityReport: Codable, Sendable, Equatable {
    public var papVersion: String
    public var nodeID: String
    public var nodeKey: String
    public var capabilities: [PAPCapabilityStatus]

    public init(papVersion: String = PAPProtocol.version, nodeID: String, nodeKey: String, capabilities: [PAPCapabilityStatus]) {
        self.papVersion = papVersion
        self.nodeID = nodeID
        self.nodeKey = nodeKey
        self.capabilities = capabilities
    }

    enum CodingKeys: String, CodingKey {
        case papVersion = "pap_version"
        case nodeID = "node_id"
        case nodeKey = "node_key"
        case capabilities
    }
}

/// What the worker POSTs to `popopx-service-suite` to advertise its capacity.
/// The capabilities are signed in sorted order; a verifier must use the same
/// ordering.
public struct PAPRegistrationEnvelope: Codable, Sendable, Equatable {
    public var papVersion: String
    public var nodeID: String
    public var nodeKey: String
    public var endpoint: String
    public var capabilities: [PAPCapabilityStatus]
    public var issuedAt: String
    public var signature: String

    public init(
        papVersion: String = PAPProtocol.version,
        nodeID: String,
        nodeKey: String,
        endpoint: String,
        capabilities: [PAPCapabilityStatus],
        issuedAt: String,
        signature: String
    ) {
        self.papVersion = papVersion
        self.nodeID = nodeID
        self.nodeKey = nodeKey
        self.endpoint = endpoint
        self.capabilities = capabilities
        self.issuedAt = issuedAt
        self.signature = signature
    }

    enum CodingKeys: String, CodingKey {
        case papVersion = "pap_version"
        case nodeID = "node_id"
        case nodeKey = "node_key"
        case endpoint
        case capabilities
        case issuedAt = "issued_at"
        case signature
    }

    public var signingBody: String {
        var fields: [(String, String)] = [
            ("pap-registration.v1", nodeID),
            ("papVersion", papVersion),
            ("nodeKey", nodeKey),
            ("endpoint", endpoint),
            ("issuedAt", issuedAt),
        ]
        for descriptor in capabilities.sorted(by: { $0.capability < $1.capability }) {
            fields.append(("capability", "\(descriptor.capability)=\(descriptor.available ? "available" : "unavailable")"))
        }
        return MeshCrypto.signingBody(fields)
    }
}

/// The console route body for `POST /api/pap/v1/registration`.
public struct PAPRegistrationRequest: Codable, Sendable, Equatable {
    public var registryURL: String

    public init(registryURL: String) {
        self.registryURL = registryURL
    }

    enum CodingKeys: String, CodingKey {
        case registryURL = "registry_url"
    }
}

public struct PAPRegistrationReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var registryURL: String
    public var statusCode: Int?
    public var detail: String
    public var capabilities: [String]
    public var issuedAt: String

    public init(
        ok: Bool,
        registryURL: String,
        statusCode: Int?,
        detail: String,
        capabilities: [String],
        issuedAt: String
    ) {
        self.ok = ok
        self.registryURL = registryURL
        self.statusCode = statusCode
        self.detail = detail
        self.capabilities = capabilities
        self.issuedAt = issuedAt
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case registryURL = "registry_url"
        case statusCode = "status_code"
        case detail
        case capabilities
        case issuedAt = "issued_at"
    }
}

// MARK: - Snapshot (console read model)

public struct PAPWorkerCounters: Codable, Sendable, Equatable {
    public var received: Int
    public var succeeded: Int
    public var failed: Int
    public var rejected: Int
    public var callbacksDelivered: Int
    public var callbacksFailed: Int

    public init(
        received: Int = 0,
        succeeded: Int = 0,
        failed: Int = 0,
        rejected: Int = 0,
        callbacksDelivered: Int = 0,
        callbacksFailed: Int = 0
    ) {
        self.received = received
        self.succeeded = succeeded
        self.failed = failed
        self.rejected = rejected
        self.callbacksDelivered = callbacksDelivered
        self.callbacksFailed = callbacksFailed
    }

    public static let zero = PAPWorkerCounters()

    enum CodingKeys: String, CodingKey {
        case received
        case succeeded
        case failed
        case rejected
        case callbacksDelivered = "callbacks_delivered"
        case callbacksFailed = "callbacks_failed"
    }
}

public struct PAPExecutionRecord: Codable, Sendable, Equatable {
    public var messageID: String
    public var taskID: String
    public var capability: String
    public var channel: String
    public var status: PAPTaskStatus
    public var metrics: PAPTimingMetrics
    public var callbackDelivered: Bool

    public init(
        messageID: String,
        taskID: String,
        capability: String,
        channel: String,
        status: PAPTaskStatus,
        metrics: PAPTimingMetrics,
        callbackDelivered: Bool
    ) {
        self.messageID = messageID
        self.taskID = taskID
        self.capability = capability
        self.channel = channel
        self.status = status
        self.metrics = metrics
        self.callbackDelivered = callbackDelivered
    }

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case taskID = "task_id"
        case capability
        case channel
        case status
        case metrics
        case callbackDelivered = "callback_delivered"
    }
}

public struct PAPWorkerSnapshot: Codable, Sendable, Equatable {
    public var papVersion: String
    public var nodeID: String
    public var nodeKey: String
    public var keyFingerprint: String
    public var capabilities: [PAPCapabilityStatus]
    public var counters: PAPWorkerCounters
    public var recent: [PAPExecutionRecord]
    public var lastRegistration: PAPRegistrationReport?
    /// IDs the durable message ledger still remembers. Non-zero after a
    /// restart proves the deduplication state survived.
    public var dedupEntries: Int
    /// Callbacks waiting for a retry right now.
    public var outboxPending: Int
    /// Callbacks dropped after exhausting the retry budget, cumulative.
    public var outboxAbandoned: Int
    /// A load-time warning from either ledger (corrupt quarantine, newer
    /// schema, unwritable). Nil means both documents loaded cleanly.
    public var persistenceWarning: String?

    public init(
        papVersion: String = PAPProtocol.version,
        nodeID: String,
        nodeKey: String,
        keyFingerprint: String,
        capabilities: [PAPCapabilityStatus],
        counters: PAPWorkerCounters,
        recent: [PAPExecutionRecord],
        lastRegistration: PAPRegistrationReport?,
        dedupEntries: Int = 0,
        outboxPending: Int = 0,
        outboxAbandoned: Int = 0,
        persistenceWarning: String? = nil
    ) {
        self.papVersion = papVersion
        self.nodeID = nodeID
        self.nodeKey = nodeKey
        self.keyFingerprint = keyFingerprint
        self.capabilities = capabilities
        self.counters = counters
        self.recent = recent
        self.lastRegistration = lastRegistration
        self.dedupEntries = dedupEntries
        self.outboxPending = outboxPending
        self.outboxAbandoned = outboxAbandoned
        self.persistenceWarning = persistenceWarning
    }

    /// Served by `GET /api/pap/v1/capabilities`; the same numbers the
    /// registration envelope advertises.
    public var capabilityReport: PAPCapabilityReport {
        PAPCapabilityReport(papVersion: papVersion, nodeID: nodeID, nodeKey: nodeKey, capabilities: capabilities)
    }

    public static let empty = PAPWorkerSnapshot(
        nodeID: "",
        nodeKey: "",
        keyFingerprint: "",
        capabilities: [],
        counters: .zero,
        recent: [],
        lastRegistration: nil
    )

    enum CodingKeys: String, CodingKey {
        case papVersion = "pap_version"
        case nodeID = "node_id"
        case nodeKey = "node_key"
        case keyFingerprint = "key_fingerprint"
        case capabilities
        case counters
        case recent
        case lastRegistration = "last_registration"
        case dedupEntries = "dedup_entries"
        case outboxPending = "outbox_pending"
        case outboxAbandoned = "outbox_abandoned"
        case persistenceWarning = "persistence_warning"
    }
}

// MARK: - Errors

public enum PAPValidationError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case unsupportedVersion(String)
    case malformedField(String)
    case payloadTooLarge(Int)
    case digestMismatch
    case outsideReplayWindow
    case targetMismatch(String)
    case unknownCapability(String)
    case unregisteredSender(String)
    case badSignature
    case duplicateMessage(String)
    case callbackRefused(String)
    case invalidRegistryURL(String)
    /// The worker's own durable state (the `message_id` ledger) cannot honor a
    /// once-only guarantee. Refusing to run is the fail-closed answer: running
    /// without restart-safe deduplication could execute the task twice.
    case stateUnavailable(String)

    public var code: String {
        switch self {
        case .unsupportedVersion: return "unsupported_version"
        case .malformedField: return "malformed_field"
        case .payloadTooLarge: return "payload_too_large"
        case .digestMismatch: return "digest_mismatch"
        case .outsideReplayWindow: return "outside_replay_window"
        case .targetMismatch: return "target_mismatch"
        case .unknownCapability: return "unknown_capability"
        case .unregisteredSender: return "unregistered_sender"
        case .badSignature: return "bad_signature"
        case .duplicateMessage: return "duplicate_message"
        case .callbackRefused: return "callback_refused"
        case .invalidRegistryURL: return "invalid_registry_url"
        case .stateUnavailable: return "state_unavailable"
        }
    }

    public var category: NodeErrorCategory {
        switch self {
        case .unsupportedVersion, .malformedField, .payloadTooLarge, .targetMismatch,
             .unknownCapability, .duplicateMessage, .invalidRegistryURL:
            return .userInput
        case .outsideReplayWindow:
            return .nonRetryable
        case .digestMismatch, .badSignature, .unregisteredSender, .callbackRefused:
            return .securityViolation
        case .stateUnavailable:
            return .externalDependency
        }
    }

    public var description: String {
        switch self {
        case let .unsupportedVersion(version):
            return "unsupported_version: pap_version \(version) is not \(PAPProtocol.version)"
        case let .malformedField(field):
            return "malformed_field: \(field)"
        case let .payloadTooLarge(bytes):
            return "payload_too_large: \(bytes) bytes exceeds the protocol cap"
        case .digestMismatch:
            return "digest_mismatch: payload_sha256 does not match the payload"
        case .outsideReplayWindow:
            return "outside_replay_window: issued_at is outside the ±\(Int(PAPProtocol.replayWindowSeconds)) s window"
        case let .targetMismatch(target):
            return "target_mismatch: the envelope names \(target)"
        case let .unknownCapability(capability):
            return "unknown_capability: this node does not execute \(capability)"
        case let .unregisteredSender(fingerprint):
            return "unregistered_sender: \(fingerprint) is not on the registered-channel allow-list"
        case .badSignature:
            return "bad_signature: Ed25519 verification failed"
        case let .duplicateMessage(messageID):
            return "duplicate_message: \(messageID) already ran"
        case let .callbackRefused(detail):
            return "callback_refused: \(detail)"
        case let .invalidRegistryURL(value):
            return "invalid_registry_url: \(value)"
        case let .stateUnavailable(detail):
            return "state_unavailable: \(detail)"
        }
    }
}

/// Facade-level answer for the console routes. Maps to 503 (`unavailable`)
/// or 403/400 (`refused`, by category) in `LocalWebConsoleServer`.
public enum PAPSurfaceFailure: Error, Equatable, Sendable, NodeStructuredError {
    case unavailable(String)
    case refused(String, category: NodeErrorCategory)

    public var category: NodeErrorCategory {
        switch self {
        case .unavailable: return .externalDependency
        case let .refused(_, category): return category
        }
    }
}

// MARK: - Executor output

/// What an executor may hand back. The type has no text member on purpose:
/// the raw prompt, the generated answer and the media bytes are digested and
/// discarded, so no callback can carry them by accident.
public struct PAPExecutionOutput: Sendable, Equatable {
    public var outputSHA256: String
    public var outputBytes: Int
    public var outputCharacters: Int
    public var fields: [String: JSONValue]

    public init(
        outputSHA256: String,
        outputBytes: Int,
        outputCharacters: Int,
        fields: [String: JSONValue] = [:]
    ) {
        self.outputSHA256 = outputSHA256
        self.outputBytes = outputBytes
        self.outputCharacters = outputCharacters
        self.fields = fields
    }
}

public enum PAPExecutionError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidPayload(String)
    case generationFailed(String)
    case mediaInvalid(String)

    public var code: String {
        switch self {
        case .invalidPayload: return "invalid_payload"
        case .generationFailed: return "generation_failed"
        case .mediaInvalid: return "media_invalid"
        }
    }

    public var category: NodeErrorCategory {
        switch self {
        case .invalidPayload, .mediaInvalid: return .userInput
        case .generationFailed: return .externalDependency
        }
    }
}
