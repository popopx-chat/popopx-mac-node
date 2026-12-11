import CryptoKit
import Foundation
import XCTest
@testable import PopopxMacNode

/// Sprint 1 durability: the `message_id` ledger survives a restart (a replayed
/// envelope is refused by a freshly launched worker), a failed callback is
/// persisted and redelivered with backoff without re-running the task, and an
/// unusable ledger makes the worker refuse rather than run without a guard.
final class PAPDurabilityTests: XCTestCase {
    private let nodeID = "pap-node-durability"

    // MARK: Harness

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-pap-durability-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeWorker(
        key: Curve25519.Signing.PrivateKey,
        transport: any PAPHTTPTransport,
        ledgerDirectory: URL?,
        model: (any ComputeModelGenerating)? = nil,
        backoff: PAPCallbackBackoff = .standard
    ) -> PAPWorker {
        var executors: [any PAPCapabilityExecuting] = [PAPSummarizerExecutor(), PAPMediaExecutor()]
        if let model {
            executors.append(PAPLLMExecutor(transport: model))
        }
        return PAPWorker(
            configuration: PAPWorkerConfiguration(nodeID: nodeID),
            privateKey: key,
            transport: transport,
            executors: executors,
            ledgerDirectory: ledgerDirectory,
            backoff: backoff
        )
    }

    private func envelope(
        key: Curve25519.Signing.PrivateKey,
        capability: PAPCapability,
        payload: PAPTaskPayload,
        callbackURL: String? = nil,
        messageID: String
    ) throws -> PAPTaskEnvelope {
        var envelope = PAPTaskEnvelope.make(
            messageID: messageID,
            sender: "popopx-bot-studio",
            senderKey: MeshCrypto.base64URL(key.publicKey.rawRepresentation),
            targetNode: nodeID,
            capability: capability,
            issuedAt: Date(),
            callbackURL: callbackURL,
            payload: payload
        )
        envelope.signature = try MeshCrypto.sign(body: envelope.signingBody, key: key)
        return envelope
    }

    // MARK: Restart-safe deduplication

    func testReplayAfterRestartIsRefusedByThePersistedLedger() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let directory = makeDirectory()
        let messageID = PAPProtocol.messageIDPrefix + "restart-\(UUID().uuidString.lowercased())"
        let counter = PAPDurabilityCounter()
        let model = PAPDurabilityModel(reply: "answer", failure: false, counter: counter)

        let first = makeWorker(
            key: key,
            transport: PAPOutboxTransport(),
            ledgerDirectory: directory,
            model: model
        )
        let original = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "run exactly once"),
            messageID: messageID
        )
        _ = try await first.receive(original, channel: .local).get()
        let firstSnapshot = await first.snapshot()
        XCTAssertEqual(firstSnapshot.dedupEntries, 1)
        let firstCalls = await counter.calls
        XCTAssertEqual(firstCalls, 1)

        // A new process (new actor, same directory) with the same message_id.
        let restarted = makeWorker(
            key: key,
            transport: PAPOutboxTransport(),
            ledgerDirectory: directory,
            model: model
        )
        let replay = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "run exactly once"),
            messageID: messageID
        )
        let result = await restarted.receive(replay, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("a restart must not forget a processed message_id")
        }
        XCTAssertEqual(error, .duplicateMessage(messageID))
        let callsAfterReplay = await counter.calls
        XCTAssertEqual(callsAfterReplay, 1, "the replay must not execute the task again")
        let restartedSnapshot = await restarted.snapshot()
        XCTAssertEqual(restartedSnapshot.dedupEntries, 1)
    }

    func testWithoutALedgerTheSameIdRunsAgainInAFreshProcess() async throws {
        // Control for the restart test: the mechanism is the ledger, not the
        // message text or any other property of the envelope.
        let key = Curve25519.Signing.PrivateKey()
        let messageID = PAPProtocol.messageIDPrefix + "control-\(UUID().uuidString.lowercased())"
        let counter = PAPDurabilityCounter()
        let model = PAPDurabilityModel(reply: "answer", failure: false, counter: counter)

        let first = makeWorker(key: key, transport: PAPOutboxTransport(), ledgerDirectory: nil, model: model)
        let original = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "same id"),
            messageID: messageID
        )
        _ = try await first.receive(original, channel: .local).get()

        let second = makeWorker(key: key, transport: PAPOutboxTransport(), ledgerDirectory: nil, model: model)
        let again = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "same id"),
            messageID: messageID
        )
        _ = try await second.receive(again, channel: .local).get()

        let calls = await counter.calls
        XCTAssertEqual(calls, 2, "without a ledger a fresh process cannot know the ID")
    }

    // MARK: Callback outbox

    func testFailedCallbackIsQueuedAndRedeliveredWithoutReexecution() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let directory = makeDirectory()
        let transport = PAPOutboxTransport(failuresBeforeSuccess: 1)
        let counter = PAPDurabilityCounter()
        let model = PAPDurabilityModel(reply: "secret-answer", failure: false, counter: counter)
        let worker = makeWorker(
            key: key,
            transport: transport,
            ledgerDirectory: directory,
            model: model,
            backoff: PAPCallbackBackoff(delays: [0], maximumAttempts: 3)
        )
        let envelope = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "secret-prompt"),
            callbackURL: "https://callback.example/pap/tasks",
            messageID: PAPProtocol.messageIDPrefix + "outbox-\(UUID().uuidString.lowercased())"
        )

        let receipt = try await worker.receive(envelope, channel: .local).get()
        XCTAssertTrue(receipt.ok)
        XCTAssertTrue(receipt.callback.attempted)
        XCTAssertFalse(receipt.callback.delivered, "the first POST failed")
        var snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.outboxPending, 1)
        XCTAssertEqual(snapshot.counters.callbacksFailed, 1)
        let callsAfterReceive = await counter.calls
        XCTAssertEqual(callsAfterReceive, 1, "execution happens once, before the callback")

        // First drain at a time that is due; the transport now succeeds.
        let report = await worker.drainOutbox(now: Date().addingTimeInterval(60))
        XCTAssertEqual(report.attempted, 1)
        XCTAssertEqual(report.delivered, 1)
        XCTAssertEqual(report.stillPending, 0)
        snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.outboxPending, 0)
        XCTAssertEqual(snapshot.counters.callbacksDelivered, 1)
        let callsAfterDrain = await counter.calls
        XCTAssertEqual(callsAfterDrain, 1, "a callback retry must never re-execute the task")

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2, "one failed attempt plus one successful retry")
        let retried = try XCTUnwrap(requests.last)
        XCTAssertEqual(retried.url.absoluteString, "https://callback.example/pap/tasks")
        XCTAssertEqual(retried.headers["X-PPX-PAP-Message"], envelope.messageID)
        let callback = try NodeJSON.decoder().decode(PAPCallbackEnvelope.self, from: retried.body)
        XCTAssertEqual(callback.status, .succeeded)
        XCTAssertEqual(callback.result?.outputSHA256, Digest.sha256Hex(Data("secret-answer".utf8)))
        XCTAssertTrue(
            MeshCrypto.verify(
                body: callback.signingBody,
                signatureBase64URL: callback.signature,
                publicKeyBase64URL: worker.publicKey
            ),
            "the retried callback must carry a fresh valid signature"
        )
        let wire = String(decoding: retried.body, as: UTF8.self)
        XCTAssertFalse(wire.contains("secret-prompt"))
        XCTAssertFalse(wire.contains("secret-answer"))
    }

    func testOutboxSurvivesARestartAndDeliversOnce() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let directory = makeDirectory()
        let failing = PAPOutboxTransport(failuresBeforeSuccess: .max)
        let counter = PAPDurabilityCounter()
        let model = PAPDurabilityModel(reply: "durable-answer", failure: false, counter: counter)
        let first = makeWorker(
            key: key,
            transport: failing,
            ledgerDirectory: directory,
            model: model,
            backoff: PAPCallbackBackoff(delays: [0], maximumAttempts: 3)
        )
        let envelope = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "offline"),
            callbackURL: "https://callback.example/pap/tasks",
            messageID: PAPProtocol.messageIDPrefix + "restart-outbox-\(UUID().uuidString.lowercased())"
        )
        let receipt = try await first.receive(envelope, channel: .local).get()
        XCTAssertFalse(receipt.callback.delivered)
        let firstPending = await first.snapshot().outboxPending
        XCTAssertEqual(firstPending, 1)
        let firstOffsets = await failing.attemptTimes

        // Restart: a new actor with a working transport, same directory.
        let recovery = PAPOutboxTransport()
        let restarted = makeWorker(
            key: key,
            transport: recovery,
            ledgerDirectory: directory,
            model: model,
            backoff: PAPCallbackBackoff(delays: [0], maximumAttempts: 3)
        )
        let report = await restarted.drainOutbox(now: Date().addingTimeInterval(3_600))
        XCTAssertEqual(report.delivered, 1, "the persisted outbox must be recovered on restart")
        XCTAssertEqual(report.stillPending, 0)
        let restartedPending = await restarted.snapshot().outboxPending
        XCTAssertEqual(restartedPending, 0)
        let callsAfterRecovery = await counter.calls
        XCTAssertEqual(callsAfterRecovery, 1, "recovery delivers the callback, never the task")

        let recoveredRequests = await recovery.requests
        XCTAssertEqual(recoveredRequests.count, 1)
        let callback = try NodeJSON.decoder().decode(PAPCallbackEnvelope.self, from: try XCTUnwrap(recoveredRequests.first).body)
        XCTAssertEqual(callback.messageID, envelope.messageID)
        XCTAssertEqual(callback.result?.outputSHA256, Digest.sha256Hex(Data("durable-answer".utf8)))
        XCTAssertEqual(firstOffsets.count, 1, "the first process attempted exactly once")
    }

    func testRetryBudgetIsExhaustedAndCounted() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let directory = makeDirectory()
        let transport = PAPOutboxTransport(failuresBeforeSuccess: .max)
        let worker = makeWorker(
            key: key,
            transport: transport,
            ledgerDirectory: directory,
            backoff: PAPCallbackBackoff(delays: [0], maximumAttempts: 2)
        )
        let envelope = try envelope(
            key: key,
            capability: .summarization,
            payload: PAPTaskPayload(text: "One. Two."),
            callbackURL: "https://callback.example/pap/tasks",
            messageID: PAPProtocol.messageIDPrefix + "abandon-\(UUID().uuidString.lowercased())"
        )
        _ = try await worker.receive(envelope, channel: .local).get()
        let pendingAfterReceive = await worker.snapshot().outboxPending
        XCTAssertEqual(pendingAfterReceive, 1)

        let report = await worker.drainOutbox(now: Date().addingTimeInterval(60))
        XCTAssertEqual(report.attempted, 1)
        XCTAssertEqual(report.delivered, 0)
        XCTAssertEqual(report.abandoned, 1)
        XCTAssertEqual(report.stillPending, 0)
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.outboxAbandoned, 1)
        XCTAssertEqual(snapshot.outboxPending, 0)
        let attempts = await transport.attemptTimes
        XCTAssertEqual(attempts.count, 2, "the immediate attempt plus the one retry the budget allows")
    }

    // MARK: Fail-closed ledger

    func testUnreadableLedgerSchemaRefusesToRunInsteadOfRunningUnguarded() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let directory = makeDirectory()
        // A newer schema makes the ledger read-only: the node must not execute
        // while it cannot persist the ID.
        let future = """
        {"schema_version": 99, "saved_at": \(Int(Date().timeIntervalSince1970)), "payload": {"entries": []}}
        """
        try Data(future.utf8).write(to: directory.appendingPathComponent(PAPMessageLedger.fileName))
        let counter = PAPDurabilityCounter()
        let model = PAPDurabilityModel(reply: "must not run", failure: false, counter: counter)
        let worker = makeWorker(
            key: key,
            transport: PAPOutboxTransport(),
            ledgerDirectory: directory,
            model: model
        )
        let envelope = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "guarded"),
            messageID: PAPProtocol.messageIDPrefix + "readonly-\(UUID().uuidString.lowercased())"
        )

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("a read-only ledger must refuse the task")
        }
        if case .stateUnavailable = error {
            // expected
        } else {
            XCTFail("expected state_unavailable, got \(error)")
        }
        let callsAfterRefusal = await counter.calls
        XCTAssertEqual(callsAfterRefusal, 0, "no executor may run without a durable dedup guard")
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.counters.received, 0)
        XCTAssertEqual(snapshot.counters.rejected, 1)
        XCTAssertNotNil(snapshot.persistenceWarning)
    }

    func testLedgerDocumentsAreWrittenWithOwnerOnlyPermissions() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let directory = makeDirectory()
        let worker = makeWorker(key: key, transport: PAPOutboxTransport(), ledgerDirectory: directory)
        let envelope = try envelope(
            key: key,
            capability: .summarization,
            payload: PAPTaskPayload(text: "Write a ledger. Then stop."),
            messageID: PAPProtocol.messageIDPrefix + "perm-\(UUID().uuidString.lowercased())"
        )
        _ = try await worker.receive(envelope, channel: .local).get()

        let messageFile = directory.appendingPathComponent(PAPMessageLedger.fileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: messageFile.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let document = try NodeJSON.decoder().decode(LedgerEnvelope.self, from: Data(contentsOf: messageFile))
        XCTAssertEqual(document.payload.entries.map(\.messageID), [envelope.messageID])
        XCTAssertGreaterThan(
            try XCTUnwrap(document.payload.entries.first?.expiresAt),
            Date().addingTimeInterval(3_600),
            "the ID must be retained far beyond the wire replay window"
        )
    }
}

/// Mirrors the `AgentJSONLedger` on-disk envelope. Decoding the payload
/// document directly from the file would fail on the envelope keys.
private struct LedgerEnvelope: Decodable {
    var schemaVersion: Int
    var payload: PAPMessageLedgerDocument

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case payload
    }
}

// MARK: - Fakes

private actor PAPOutboxTransport: PAPHTTPTransport {
    private(set) var requests: [PAPHTTPRequest] = []
    private(set) var attemptTimes: [Date] = []
    private var failuresRemaining: Int

    init(failuresBeforeSuccess: Int = 0) {
        self.failuresRemaining = failuresBeforeSuccess
    }

    func post(_ request: PAPHTTPRequest) async throws -> PAPHTTPResponse {
        requests.append(request)
        attemptTimes.append(Date())
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw PAPDurabilityTransportError.offline
        }
        return PAPHTTPResponse(statusCode: 200, body: Data())
    }
}

private enum PAPDurabilityTransportError: Error {
    case offline
}

private actor PAPDurabilityCounter {
    private(set) var calls = 0

    func increment() {
        calls += 1
    }
}

private struct PAPDurabilityModel: ComputeModelGenerating {
    let reply: String
    let failure: Bool
    let counter: PAPDurabilityCounter

    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        await counter.increment()
        if failure { throw PAPDurabilityTransportError.offline }
        return reply
    }
}
