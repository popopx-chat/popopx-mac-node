//
//  PAPWorker.swift
//  PopopxMacNode — the PAP v1 worker execution endpoint.
//
//  One actor owns the whole execution side of the cross-product scheduler
//  contract: envelope validation (version → fields → target → replay window →
//  payload cap → digest → sender allow-list → Ed25519 → capability), local
//  execution, the signed callback, and capacity registration.
//
//  Trust model:
//
//    local       the dispatcher reached the console surface directly. The
//                bearer token already gated the transport; this layer requires
//                a valid Ed25519 self-signature and the full validation ladder.
//    registered  the task arrived through the registry relay. The sender key's
//                fingerprint must be on the operator's allow-list
//                (`config/pap_senders.json`) before a signature is trusted.
//
//  Failures are split in two on purpose: a rejected envelope never runs and
//  answers a typed `PAPValidationError`; an accepted task that fails mid-run
//  still answers a receipt and a `status: "failed"` callback, because the
//  dispatcher needs to hear about the failure it caused.
//

import CryptoKit
import Foundation

// MARK: - Transport seam

public struct PAPHTTPRequest: Sendable, Equatable {
    public var url: URL
    public var body: Data
    public var headers: [String: String]
    public var timeout: TimeInterval

    public init(url: URL, body: Data, headers: [String: String], timeout: TimeInterval) {
        self.url = url
        self.body = body
        self.headers = headers
        self.timeout = timeout
    }
}

public struct PAPHTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    public var body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public protocol PAPHTTPTransport: Sendable {
    func post(_ request: PAPHTTPRequest) async throws -> PAPHTTPResponse
}

public enum PAPTransportError: Error, Sendable, NodeStructuredError {
    case malformedResponse

    public var category: NodeErrorCategory { .externalDependency }
}

/// The real transport. Only used against `https` URLs or loopback `http`, which
/// the worker validates before a request is ever built.
public struct URLSessionPAPTransport: PAPHTTPTransport {
    public init() {}

    public func post(_ request: PAPHTTPRequest) async throws -> PAPHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeout
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.timeout
        configuration.timeoutIntervalForResource = request.timeout
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw PAPTransportError.malformedResponse
        }
        return PAPHTTPResponse(statusCode: http.statusCode, body: data)
    }
}

// MARK: - Configuration

public struct PAPWorkerConfiguration: Sendable, Equatable {
    public var nodeID: String
    /// Fingerprints (`ed25519:<32 hex>`) allowed to dispatch on the registered
    /// channel. Empty means the registered channel refuses every sender while
    /// the local channel keeps working.
    public var registeredSenderKeys: Set<String>
    public var replayWindowSeconds: TimeInterval
    public var maximumPayloadBytes: Int

    public init(
        nodeID: String,
        registeredSenderKeys: Set<String> = [],
        replayWindowSeconds: TimeInterval = PAPProtocol.replayWindowSeconds,
        maximumPayloadBytes: Int = PAPProtocol.maximumPayloadBytes
    ) {
        self.nodeID = nodeID
        self.registeredSenderKeys = registeredSenderKeys
        self.replayWindowSeconds = replayWindowSeconds
        self.maximumPayloadBytes = maximumPayloadBytes
    }
}

// MARK: - Worker

public actor PAPWorker {
    public static let recentLimit = 8
    private static let processedLimit = 512

    private let configuration: PAPWorkerConfiguration
    private let privateKey: Curve25519.Signing.PrivateKey
    public nonisolated let publicKey: String
    public nonisolated let nodeID: String
    private let transport: any PAPHTTPTransport
    private let executors: [PAPCapability: any PAPCapabilityExecuting]
    private let clock: @Sendable () -> Date

    private var processedOrder: [String] = []
    private var processedSet: Set<String> = []
    private var recent: [PAPExecutionRecord] = []
    private var counters = PAPWorkerCounters()
    private var lastRegistration: PAPRegistrationReport?

    public init(
        configuration: PAPWorkerConfiguration,
        privateKey: Curve25519.Signing.PrivateKey,
        transport: any PAPHTTPTransport,
        executors: [any PAPCapabilityExecuting],
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.privateKey = privateKey
        self.publicKey = MeshCrypto.base64URL(privateKey.publicKey.rawRepresentation)
        self.nodeID = configuration.nodeID
        self.transport = transport
        var registry: [PAPCapability: any PAPCapabilityExecuting] = [:]
        for executor in executors {
            registry[executor.capability] = executor
        }
        self.executors = registry
        self.clock = clock
    }

    // MARK: Reads

    public func snapshot() -> PAPWorkerSnapshot {
        PAPWorkerSnapshot(
            nodeID: configuration.nodeID,
            nodeKey: publicKey,
            keyFingerprint: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
            capabilities: capabilityStatuses(),
            counters: counters,
            recent: recent,
            lastRegistration: lastRegistration
        )
    }

    // MARK: Task reception

    public func receive(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel
    ) async -> Result<PAPTaskReceipt, PAPValidationError> {
        let receivedAt = clock()
        let callbackURL: URL?
        do {
            callbackURL = try validate(envelope, channel: channel, now: receivedAt)
        } catch let error as PAPValidationError {
            counters.rejected += 1
            return .failure(error)
        } catch {
            counters.rejected += 1
            return .failure(.malformedField("unexpected validation failure"))
        }
        // Validation guarantees this cast and the executor's presence.
        guard let capability = PAPCapability(rawValue: envelope.capability),
              let executor = executors[capability] else {
            counters.rejected += 1
            return .failure(.unknownCapability(envelope.capability))
        }
        counters.received += 1
        remember(envelope.messageID)

        let startedAt = clock()
        let outcome: PAPExecutionOutput
        do {
            outcome = try await executor.execute(envelope.payload)
        } catch {
            let finishedAt = clock()
            let metrics = PAPTimingMetrics.between(received: receivedAt, started: startedAt, finished: finishedAt)
            let code = (error as? PAPExecutionError)?.code ?? "execution_failed"
            let callbackReport = await deliverCallback(
                envelope: envelope,
                capability: capability,
                status: .failed,
                result: nil,
                errorCode: code,
                metrics: metrics,
                to: callbackURL,
                now: finishedAt
            )
            counters.failed += 1
            let receipt = PAPTaskReceipt(
                ok: false,
                messageID: envelope.messageID,
                taskID: envelope.taskID,
                capability: capability.rawValue,
                status: .failed,
                result: nil,
                errorCode: code,
                detail: "任务执行失败 / task execution failed",
                metrics: metrics,
                callback: callbackReport
            )
            record(receipt, channel: channel)
            return .success(receipt)
        }

        let finishedAt = clock()
        let metrics = PAPTimingMetrics.between(received: receivedAt, started: startedAt, finished: finishedAt)
        let result = PAPTaskResult(
            outputSHA256: outcome.outputSHA256,
            outputBytes: outcome.outputBytes,
            outputCharacters: outcome.outputCharacters,
            fields: outcome.fields
        )
        let callbackReport = await deliverCallback(
            envelope: envelope,
            capability: capability,
            status: .succeeded,
            result: result,
            errorCode: nil,
            metrics: metrics,
            to: callbackURL,
            now: finishedAt
        )
        counters.succeeded += 1
        let receipt = PAPTaskReceipt(
            ok: true,
            messageID: envelope.messageID,
            taskID: envelope.taskID,
            capability: capability.rawValue,
            status: .succeeded,
            result: result,
            errorCode: nil,
            detail: "已完成，结果仅含摘要与耗时 / completed; the result is a digest, never content",
            metrics: metrics,
            callback: callbackReport
        )
        record(receipt, channel: channel)
        return .success(receipt)
    }

    // MARK: Capacity registration

    public func register(registryURL: String) async -> Result<PAPRegistrationReport, PAPValidationError> {
        let url: URL
        do {
            url = try Self.validatedRegistryURL(registryURL)
        } catch let error as PAPValidationError {
            return .failure(error)
        } catch {
            return .failure(.invalidRegistryURL(registryURL))
        }
        let now = clock()
        let statuses = capabilityStatuses()
        var envelope = PAPRegistrationEnvelope(
            nodeID: configuration.nodeID,
            nodeKey: publicKey,
            endpoint: url.absoluteString,
            capabilities: statuses,
            issuedAt: PAPProtocol.timestamp(now),
            signature: ""
        )
        do {
            envelope.signature = try MeshCrypto.sign(body: envelope.signingBody, key: privateKey)
            let body = try NodeJSON.encoder().encode(envelope)
            let response = try await transport.post(PAPHTTPRequest(
                url: url,
                body: body,
                headers: [
                    "Content-Type": "application/json",
                    "X-PPX-PAP-Version": PAPProtocol.version
                ],
                timeout: PAPProtocol.callbackTimeoutSeconds
            ))
            let accepted = (200..<300).contains(response.statusCode)
            let report = PAPRegistrationReport(
                ok: accepted,
                registryURL: url.absoluteString,
                statusCode: response.statusCode,
                detail: accepted
                    ? "算力已注册 / capacity registered"
                    : "注册端点应答 \(response.statusCode) / registry answered \(response.statusCode)",
                capabilities: statuses.map(\.capability),
                issuedAt: PAPProtocol.timestamp(now)
            )
            lastRegistration = report
            return .success(report)
        } catch {
            // Signing cannot realistically fail; a thrown transport error is
            // reported honestly instead of claiming the capacity is registered.
            let report = PAPRegistrationReport(
                ok: false,
                registryURL: url.absoluteString,
                statusCode: nil,
                detail: "注册传输失败 / registration transport failed",
                capabilities: statuses.map(\.capability),
                issuedAt: PAPProtocol.timestamp(now)
            )
            lastRegistration = report
            return .success(report)
        }
    }

    // MARK: Validation

    /// Full ladder. Returns the parsed callback URL on success.
    private func validate(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel,
        now: Date
    ) throws -> URL? {
        guard envelope.papVersion == PAPProtocol.version else {
            throw PAPValidationError.unsupportedVersion(envelope.papVersion)
        }
        guard !envelope.messageID.isEmpty, envelope.messageID.count <= 80,
              !envelope.taskID.isEmpty, envelope.taskID.count <= 80,
              !envelope.sender.isEmpty, envelope.sender.count <= 80 else {
            throw PAPValidationError.malformedField("message_id, task_id and sender are required (≤80 characters)")
        }
        if !envelope.targetNode.isEmpty, envelope.targetNode != configuration.nodeID {
            throw PAPValidationError.targetMismatch(envelope.targetNode)
        }
        guard let issuedAt = PAPProtocol.parseTimestamp(envelope.issuedAt) else {
            throw PAPValidationError.malformedField("issued_at must be ISO-8601 UTC with whole seconds")
        }
        guard abs(now.timeIntervalSince(issuedAt)) <= configuration.replayWindowSeconds else {
            throw PAPValidationError.outsideReplayWindow
        }
        let payloadData: Data
        do {
            payloadData = try PAPProtocol.canonicalPayloadData(envelope.payload)
        } catch {
            throw PAPValidationError.malformedField("payload cannot be canonicalised")
        }
        guard payloadData.count <= configuration.maximumPayloadBytes else {
            throw PAPValidationError.payloadTooLarge(payloadData.count)
        }
        let digest = MeshCrypto.sha256Hex(String(decoding: payloadData, as: UTF8.self))
        guard digest == envelope.payloadSHA256 else {
            throw PAPValidationError.digestMismatch
        }
        if channel == .registered {
            let fingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: envelope.senderKey)
            guard configuration.registeredSenderKeys.contains(fingerprint) else {
                throw PAPValidationError.unregisteredSender(fingerprint)
            }
        }
        guard MeshCrypto.verify(
            body: envelope.signingBody,
            signatureBase64URL: envelope.signature,
            publicKeyBase64URL: envelope.senderKey
        ) else {
            throw PAPValidationError.badSignature
        }
        guard PAPCapability(rawValue: envelope.capability) != nil else {
            throw PAPValidationError.unknownCapability(envelope.capability)
        }
        guard !processedSet.contains(envelope.messageID) else {
            throw PAPValidationError.duplicateMessage(envelope.messageID)
        }
        return try Self.validatedCallbackURL(envelope.callbackURL)
    }

    static func validatedCallbackURL(_ raw: String?) throws -> URL? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        guard let url = httpsOrLoopbackURL(raw) else {
            throw PAPValidationError.callbackRefused("callback_url 必须为 https（回环 http 除外）/ callback_url must be https (loopback http is allowed)")
        }
        return url
    }

    static func validatedRegistryURL(_ raw: String) throws -> URL {
        guard let url = httpsOrLoopbackURL(raw) else {
            throw PAPValidationError.invalidRegistryURL(raw)
        }
        return url
    }

    private static func httpsOrLoopbackURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if scheme == "https" { return url }
        if scheme == "http",
           host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return url
        }
        return nil
    }

    // MARK: Callback

    private func deliverCallback(
        envelope: PAPTaskEnvelope,
        capability: PAPCapability,
        status: PAPTaskStatus,
        result: PAPTaskResult?,
        errorCode: String?,
        metrics: PAPTimingMetrics,
        to url: URL?,
        now: Date
    ) async -> PAPCallbackReport {
        guard let url else {
            return PAPCallbackReport(
                attempted: false,
                delivered: false,
                statusCode: nil,
                detail: "信封未携带 callback_url / no callback_url in the envelope"
            )
        }
        var callback = PAPCallbackEnvelope(
            messageID: envelope.messageID,
            taskID: envelope.taskID,
            capability: capability.rawValue,
            status: status,
            senderNode: configuration.nodeID,
            senderKey: publicKey,
            result: result,
            errorCode: errorCode,
            issuedAt: PAPProtocol.timestamp(now),
            metrics: metrics,
            signature: ""
        )
        do {
            callback.signature = try MeshCrypto.sign(body: callback.signingBody, key: privateKey)
            let body = try NodeJSON.encoder().encode(callback)
            let response = try await transport.post(PAPHTTPRequest(
                url: url,
                body: body,
                headers: [
                    "Content-Type": "application/json",
                    "X-PPX-PAP-Version": PAPProtocol.version,
                    "X-PPX-PAP-Message": callback.messageID
                ],
                timeout: PAPProtocol.callbackTimeoutSeconds
            ))
            let delivered = (200..<300).contains(response.statusCode)
            if delivered {
                counters.callbacksDelivered += 1
            } else {
                counters.callbacksFailed += 1
            }
            return PAPCallbackReport(
                attempted: true,
                delivered: delivered,
                statusCode: response.statusCode,
                detail: delivered
                    ? "回调已送达 / callback delivered"
                    : "回调端点应答 \(response.statusCode) / callback endpoint answered \(response.statusCode)"
            )
        } catch {
            counters.callbacksFailed += 1
            return PAPCallbackReport(
                attempted: true,
                delivered: false,
                statusCode: nil,
                detail: "回调传输失败 / callback transport failed"
            )
        }
    }

    // MARK: Bookkeeping

    private func capabilityStatuses() -> [PAPCapabilityStatus] {
        PAPCapability.allCases.map { capability in
            guard let executor = executors[capability] else {
                return PAPCapabilityStatus(
                    capability: capability.rawValue,
                    available: false,
                    detail: "not assembled"
                )
            }
            return PAPCapabilityStatus(
                capability: capability.rawValue,
                available: executor.isAvailable,
                detail: executor.availabilityDetail
            )
        }
    }

    private func remember(_ messageID: String) {
        processedSet.insert(messageID)
        processedOrder.append(messageID)
        while processedOrder.count > Self.processedLimit {
            let evicted = processedOrder.removeFirst()
            processedSet.remove(evicted)
        }
    }

    private func record(_ receipt: PAPTaskReceipt, channel: PAPTaskChannel) {
        let entry = PAPExecutionRecord(
            messageID: receipt.messageID,
            taskID: receipt.taskID,
            capability: receipt.capability,
            channel: channel.rawValue,
            status: receipt.status,
            metrics: receipt.metrics,
            callbackDelivered: receipt.callback.delivered
        )
        recent.insert(entry, at: 0)
        if recent.count > Self.recentLimit {
            recent.removeLast(recent.count - Self.recentLimit)
        }
    }
}
