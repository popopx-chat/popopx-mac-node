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

    // Durable state. Nil ledgers mean "process-local only" — the mode every
    // unit test that does not opt in uses, and the mode a caller gets by not
    // passing `ledgerDirectory`.
    private var dedupLedger: AgentJSONLedger<PAPMessageLedgerDocument>?
    private var outboxLedger: AgentJSONLedger<PAPCallbackOutboxDocument>?
    private var persistenceLoaded = false
    private var dedupRecords: [PAPMessageRecord] = []
    private var dedupIndex: Set<String> = []
    private var dedupReadOnly = false
    private var outbox = PAPCallbackOutboxDocument()
    private var outboxReadOnly = false
    private var persistenceWarning: String?
    private let dedupRetention: TimeInterval
    private let dedupCapacity: Int
    private let outboxCapacity: Int
    private let backoff: PAPCallbackBackoff

    public init(
        configuration: PAPWorkerConfiguration,
        privateKey: Curve25519.Signing.PrivateKey,
        transport: any PAPHTTPTransport,
        executors: [any PAPCapabilityExecuting],
        clock: @escaping @Sendable () -> Date = { Date() },
        ledgerDirectory: URL? = nil,
        dedupRetentionSeconds: TimeInterval = PAPMessageLedger.defaultRetentionSeconds,
        dedupCapacity: Int = PAPMessageLedger.defaultCapacity,
        outboxCapacity: Int = PAPCallbackOutbox.defaultCapacity,
        backoff: PAPCallbackBackoff = .standard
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
        if let ledgerDirectory {
            self.dedupLedger = AgentJSONLedger(
                url: ledgerDirectory.appendingPathComponent(PAPMessageLedger.fileName),
                schemaVersion: 1,
                makeEmpty: { .empty }
            )
            self.outboxLedger = AgentJSONLedger(
                url: ledgerDirectory.appendingPathComponent(PAPCallbackOutbox.fileName),
                schemaVersion: 1,
                makeEmpty: { .empty }
            )
        }
        self.dedupRetention = max(dedupRetentionSeconds, configuration.replayWindowSeconds * 2)
        self.dedupCapacity = max(1, dedupCapacity)
        self.outboxCapacity = max(1, outboxCapacity)
        self.backoff = backoff
    }

    // MARK: Reads

    public func snapshot() -> PAPWorkerSnapshot {
        ensurePersistenceLoaded(now: clock())
        return PAPWorkerSnapshot(
            nodeID: configuration.nodeID,
            nodeKey: publicKey,
            keyFingerprint: MeshCrypto.fingerprint(publicKeyBase64URL: publicKey),
            capabilities: capabilityStatuses(),
            counters: counters,
            recent: recent,
            lastRegistration: lastRegistration,
            dedupEntries: dedupIndex.count,
            outboxPending: outbox.entries.count,
            outboxAbandoned: outbox.abandoned,
            persistenceWarning: persistenceWarning
        )
    }

    // MARK: Task reception

    public func receive(
        _ envelope: PAPTaskEnvelope,
        channel: PAPTaskChannel
    ) async -> Result<PAPTaskReceipt, PAPValidationError> {
        let receivedAt = clock()
        ensurePersistenceLoaded(now: receivedAt)
        if dedupReadOnly {
            counters.rejected += 1
            return .failure(.stateUnavailable(
                "the message ledger is read-only; refusing to run without restart-safe deduplication"
            ))
        }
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
        // Durable write-ahead: the ID is on disk before the executor runs, so a
        // crash cannot turn a completed task into a runnable replay.
        if let refusal = recordMessageDurably(envelope.messageID, now: receivedAt) {
            counters.rejected += 1
            return .failure(refusal)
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
        guard !processedSet.contains(envelope.messageID),
              !dedupIndex.contains(envelope.messageID) else {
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
        ensurePersistenceLoaded(now: now)
        var record = PAPOutboxRecord(
            messageID: envelope.messageID,
            taskID: envelope.taskID,
            capability: capability.rawValue,
            status: status,
            result: result,
            errorCode: errorCode,
            callbackURL: url.absoluteString,
            metrics: metrics,
            createdAt: now,
            attempts: 0,
            nextAttemptAt: now,
            lastDetail: nil
        )
        // Write-ahead: the callback is on disk before the first POST, so a
        // crash can lose the answer but never the knowledge that it is owed.
        enqueueOutbox(record)
        let outcome = await postCallback(record, to: url, issuedAt: now)
        if outcome.delivered {
            counters.callbacksDelivered += 1
            removeOutbox(record.messageID)
            return PAPCallbackReport(
                attempted: true,
                delivered: true,
                statusCode: outcome.statusCode,
                detail: "回调已送达 / callback delivered"
            )
        }
        counters.callbacksFailed += 1
        if backoff.maximumAttempts <= 1 {
            abandonOutbox(record.messageID)
            return PAPCallbackReport(
                attempted: true,
                delivered: false,
                statusCode: outcome.statusCode,
                detail: "回调投递失败，重试预算为零 / callback failed; the retry budget is zero"
            )
        }
        record.attempts = 1
        record.lastDetail = outcome.detail
        record.nextAttemptAt = now.addingTimeInterval(backoff.delay(afterAttempt: 1))
        replaceOutbox(record)
        return PAPCallbackReport(
            attempted: true,
            delivered: false,
            statusCode: outcome.statusCode,
            detail: "回调投递失败，已进入重试队列（1/\(backoff.maximumAttempts)）/ callback failed; queued for retry (1/\(backoff.maximumAttempts))"
        )
    }

    /// Retries every callback whose backoff has elapsed. Each retry re-signs
    /// the callback with a fresh `issued_at`; the executor is never called
    /// again. The composition root drives this on a timer, and tests call it
    /// with an explicit `now`.
    @discardableResult
    public func drainOutbox(now: Date? = nil) async -> PAPOutboxDrainReport {
        let instant = now ?? clock()
        ensurePersistenceLoaded(now: instant)
        var attempted = 0
        var delivered = 0
        var abandonedNow = 0
        let due = outbox.entries.filter { $0.nextAttemptAt <= instant }
        for record in due {
            guard let url = try? Self.validatedCallbackURL(record.callbackURL) else {
                // The stored URL no longer passes policy: drop it loudly
                // instead of spending the retry budget on an impossible POST.
                attempted += 1
                abandonOutbox(record.messageID)
                abandonedNow += 1
                continue
            }
            attempted += 1
            let outcome = await postCallback(record, to: url, issuedAt: instant)
            if outcome.delivered {
                delivered += 1
                counters.callbacksDelivered += 1
                removeOutbox(record.messageID)
                continue
            }
            counters.callbacksFailed += 1
            var failed = record
            failed.attempts += 1
            failed.lastDetail = outcome.detail
            if failed.attempts >= backoff.maximumAttempts {
                abandonOutbox(record.messageID)
                abandonedNow += 1
            } else {
                failed.nextAttemptAt = instant.addingTimeInterval(backoff.delay(afterAttempt: failed.attempts))
                replaceOutbox(failed)
            }
        }
        return PAPOutboxDrainReport(
            attempted: attempted,
            delivered: delivered,
            abandoned: abandonedNow,
            stillPending: outbox.entries.count
        )
    }

    private struct CallbackPostOutcome {
        var delivered: Bool
        var statusCode: Int?
        var detail: String
    }

    private func postCallback(
        _ record: PAPOutboxRecord,
        to url: URL,
        issuedAt: Date
    ) async -> CallbackPostOutcome {
        var callback = PAPCallbackEnvelope(
            messageID: record.messageID,
            taskID: record.taskID,
            capability: record.capability,
            status: record.status,
            senderNode: configuration.nodeID,
            senderKey: publicKey,
            result: record.result,
            errorCode: record.errorCode,
            issuedAt: PAPProtocol.timestamp(issuedAt),
            metrics: record.metrics,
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
            return CallbackPostOutcome(
                delivered: delivered,
                statusCode: response.statusCode,
                detail: delivered
                    ? "回调已送达 / callback delivered"
                    : "回调端点应答 \(response.statusCode) / callback endpoint answered \(response.statusCode)"
            )
        } catch {
            return CallbackPostOutcome(
                delivered: false,
                statusCode: nil,
                detail: "回调传输失败 / callback transport failed"
            )
        }
    }

    // MARK: Durable state

    /// First actor-isolated call loads both ledgers. Load never throws; a
    /// warning (corrupt quarantine, newer schema, unreadable file) is kept for
    /// `snapshot()` and the console.
    private func ensurePersistenceLoaded(now: Date) {
        guard !persistenceLoaded else { return }
        persistenceLoaded = true
        guard let dedupLedger, let outboxLedger else { return }
        let loadedDedup = dedupLedger.load()
        let loadedOutbox = outboxLedger.load()
        dedupReadOnly = loadedDedup.readOnly
        outboxReadOnly = loadedOutbox.readOnly
        let warnings = [loadedDedup.warning, loadedOutbox.warning].compactMap { $0 }
        if !warnings.isEmpty {
            persistenceWarning = warnings.joined(separator: " · ")
        }

        let survivors = loadedDedup.state.entries.filter { $0.expiresAt > now }
        dedupRecords = survivors.sorted { $0.firstSeen < $1.firstSeen }
        // Deliberately no trim to `dedupCapacity`: dropping an unexpired ID
        // would reopen a replay slot. `recordMessageDurably` refuses new work
        // at the cap instead.
        dedupIndex = Set(dedupRecords.map(\.messageID))

        outbox = loadedOutbox.state
        if outbox.entries.count > outboxCapacity {
            let dropped = outbox.entries.count - outboxCapacity
            outbox.entries = Array(outbox.entries.suffix(outboxCapacity))
            outbox.abandoned += dropped
            persistOutbox()
        }
    }

    /// Persists `messageID` before the executor runs. A refusal means the node
    /// cannot prove once-only execution and must not run the task.
    private func recordMessageDurably(_ messageID: String, now: Date) -> PAPValidationError? {
        guard let dedupLedger else { return nil }
        pruneExpiredMessages(now: now)
        guard dedupRecords.count < dedupCapacity else {
            return .stateUnavailable(
                "the message ledger holds \(dedupRecords.count) unexpired IDs (cap \(dedupCapacity)); refusing to evict a replay guard"
            )
        }
        let record = PAPMessageRecord(
            messageID: messageID,
            firstSeen: now,
            expiresAt: now.addingTimeInterval(dedupRetention)
        )
        dedupRecords.append(record)
        dedupIndex.insert(messageID)
        do {
            try dedupLedger.save(PAPMessageLedgerDocument(entries: dedupRecords))
            return nil
        } catch {
            return .stateUnavailable("the message ledger could not be written: \(error)")
        }
    }

    private func pruneExpiredMessages(now: Date) {
        guard !dedupRecords.isEmpty else { return }
        let survivors = dedupRecords.filter { $0.expiresAt > now }
        guard survivors.count != dedupRecords.count else { return }
        dedupRecords = survivors
        dedupIndex = Set(survivors.map(\.messageID))
    }

    private func enqueueOutbox(_ record: PAPOutboxRecord) {
        if outbox.entries.count >= outboxCapacity {
            let dropped = outbox.entries.removeFirst()
            outbox.abandoned += 1
            persistenceWarning = "callback outbox at capacity; dropped \(dropped.messageID)"
        }
        outbox.entries.append(record)
        persistOutbox()
    }

    private func replaceOutbox(_ record: PAPOutboxRecord) {
        guard let index = outbox.entries.firstIndex(where: { $0.messageID == record.messageID }) else {
            enqueueOutbox(record)
            return
        }
        outbox.entries[index] = record
        persistOutbox()
    }

    private func removeOutbox(_ messageID: String) {
        guard outbox.entries.contains(where: { $0.messageID == messageID }) else { return }
        outbox.entries.removeAll { $0.messageID == messageID }
        persistOutbox()
    }

    private func abandonOutbox(_ messageID: String) {
        if outbox.entries.contains(where: { $0.messageID == messageID }) {
            outbox.entries.removeAll { $0.messageID == messageID }
            outbox.abandoned += 1
        }
        persistOutbox()
    }

    private func persistOutbox() {
        guard let outboxLedger else { return }
        if outboxReadOnly {
            persistenceWarning = "the callback outbox is read-only; retries live in memory only"
            return
        }
        do {
            try outboxLedger.save(outbox)
        } catch {
            persistenceWarning = "the callback outbox could not be written: \(error)"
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
