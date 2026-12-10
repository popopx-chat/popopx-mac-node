import AppKit
import CryptoKit
import Foundation
import XCTest
@testable import PopopxMacNode

/// PAP v1 worker execution tests: envelope signature verification, payload
/// binding, replay window, unknown-capability rejection without execution, the
/// registered-channel allow-list, the signed content-free callback contract and
/// capacity registration.
final class PAPWorkerTests: XCTestCase {
    private let nodeID = "pap-node-test"

    // MARK: Harness

    private func makeWorker(
        key: Curve25519.Signing.PrivateKey,
        transport: any PAPHTTPTransport = PAPFakeTransport(),
        model: (any ComputeModelGenerating)? = nil,
        registered: Set<String> = [],
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> PAPWorker {
        var executors: [any PAPCapabilityExecuting] = [PAPSummarizerExecutor(), PAPMediaExecutor()]
        if let model {
            executors.append(PAPLLMExecutor(transport: model))
        }
        return PAPWorker(
            configuration: PAPWorkerConfiguration(
                nodeID: nodeID,
                registeredSenderKeys: registered
            ),
            privateKey: key,
            transport: transport,
            executors: executors,
            clock: clock
        )
    }

    private func envelope(
        key: Curve25519.Signing.PrivateKey,
        capability: PAPCapability,
        payload: PAPTaskPayload,
        callbackURL: String? = nil,
        issuedAt: Date = Date(),
        targetNode: String = "pap-node-test",
        messageID: String = PAPProtocol.messageIDPrefix + UUID().uuidString.lowercased()
    ) throws -> PAPTaskEnvelope {
        var envelope = PAPTaskEnvelope.make(
            messageID: messageID,
            sender: "popopx-bot-studio",
            senderKey: MeshCrypto.base64URL(key.publicKey.rawRepresentation),
            targetNode: targetNode,
            capability: capability,
            issuedAt: issuedAt,
            callbackURL: callbackURL,
            payload: payload
        )
        envelope.signature = try MeshCrypto.sign(body: envelope.signingBody, key: key)
        return envelope
    }

    private func reSign(
        _ envelope: inout PAPTaskEnvelope,
        key: Curve25519.Signing.PrivateKey
    ) throws {
        envelope.payloadSHA256 = try PAPProtocol.payloadDigest(envelope.payload)
        envelope.signature = try MeshCrypto.sign(body: envelope.signingBody, key: key)
    }

    // MARK: Envelope verification

    func testSignedEnvelopeExecutesAndAnswersDigestOnlyReceipt() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        let text = "First sentence. Second sentence! Third question?"
        let envelope = try envelope(key: key, capability: .summarization, payload: PAPTaskPayload(text: text))

        let receipt = try await worker.receive(envelope, channel: .local).get()

        XCTAssertTrue(receipt.ok)
        XCTAssertEqual(receipt.status, .succeeded)
        XCTAssertEqual(receipt.capability, PAPCapability.summarization.rawValue)
        let expected = PAPSummarizerExecutor.summarize(text)
        XCTAssertEqual(receipt.result?.outputSHA256, Digest.sha256Hex(Data(expected.summary.utf8)))
        XCTAssertEqual(receipt.result?.outputCharacters, expected.summary.count)
        XCTAssertEqual(receipt.result?.fields["summary_sentences"], .int(expected.sentences))
        XCTAssertFalse(receipt.callback.attempted, "no callback_url means no callback attempt")
        XCTAssertGreaterThanOrEqual(receipt.metrics.totalMilliseconds, 0)

        let wire = String(decoding: try NodeJSON.encoder().encode(receipt), as: UTF8.self)
        XCTAssertFalse(wire.contains(text), "the receipt must never echo the input text")
        XCTAssertFalse(wire.contains(expected.summary), "the receipt must never echo the output text")
    }

    func testTamperedPayloadIsRejectedByDigest() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        var envelope = try envelope(key: key, capability: .summarization, payload: PAPTaskPayload(text: "original text."))
        envelope.payload.text = "tampered text."

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("a tampered payload must be rejected")
        }
        XCTAssertEqual(error, .digestMismatch)
    }

    func testBadSignatureIsRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let stranger = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        var envelope = try envelope(key: key, capability: .summarization, payload: PAPTaskPayload(text: "signed by the wrong key."))
        envelope.signature = try MeshCrypto.sign(body: envelope.signingBody, key: stranger)

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("a foreign signature must be rejected")
        }
        XCTAssertEqual(error, .badSignature)
    }

    func testUnsupportedVersionIsRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        var envelope = try envelope(key: key, capability: .summarization, payload: PAPTaskPayload(text: "future."))
        envelope.papVersion = "2.0"
        try reSign(&envelope, key: key)

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("an unknown pap_version must be rejected")
        }
        XCTAssertEqual(error, .unsupportedVersion("2.0"))
    }

    func testEnvelopeOutsideTheReplayWindowIsRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        let stale = Date().addingTimeInterval(-600)
        let envelope = try envelope(
            key: key,
            capability: .summarization,
            payload: PAPTaskPayload(text: "stale."),
            issuedAt: stale
        )

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("a stale envelope must be rejected")
        }
        XCTAssertEqual(error, .outsideReplayWindow)
    }

    func testEnvelopeForAnotherNodeIsRejected() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        let envelope = try envelope(
            key: key,
            capability: .summarization,
            payload: PAPTaskPayload(text: "addressed elsewhere."),
            targetNode: "some-other-node"
        )

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("a misaddressed envelope must be rejected")
        }
        XCTAssertEqual(error, .targetMismatch("some-other-node"))
    }

    func testDuplicateMessageIsRejectedAfterExecution() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        let messageID = PAPProtocol.messageIDPrefix + "fixed-\(UUID().uuidString.lowercased())"
        let first = try envelope(
            key: key,
            capability: .summarization,
            payload: PAPTaskPayload(text: "run once."),
            messageID: messageID
        )
        let second = try envelope(
            key: key,
            capability: .summarization,
            payload: PAPTaskPayload(text: "run once."),
            messageID: messageID
        )

        _ = try await worker.receive(first, channel: .local).get()
        let replay = await worker.receive(second, channel: .local)

        guard case let .failure(error) = replay else {
            return XCTFail("a replayed message_id must be rejected")
        }
        XCTAssertEqual(error, .duplicateMessage(messageID))
    }

    // MARK: Unknown capability

    func testUnknownCapabilityIsRejectedWithoutExecution() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let counter = PAPCallCounter()
        let model = PAPFakeModel(reply: "unused", failure: false, counter: counter)
        let worker = makeWorker(key: key, model: model)
        var envelope = try envelope(key: key, capability: .localLLM, payload: PAPTaskPayload(prompt: "hello"))
        envelope.capability = "video.render"
        try reSign(&envelope, key: key)

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("an unadvertised capability must be rejected")
        }
        XCTAssertEqual(error, .unknownCapability("video.render"))
        let calls = await counter.calls
        XCTAssertEqual(calls, 0, "no executor may run for an unknown capability")
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.counters.rejected, 1)
        XCTAssertEqual(snapshot.counters.received, 0)
    }

    // MARK: Registered channel

    func testRegisteredChannelRequiresAnAllowListedSender() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        let envelope = try envelope(key: key, capability: .summarization, payload: PAPTaskPayload(text: "route me."))

        let refused = await worker.receive(envelope, channel: .registered)

        guard case let .failure(error) = refused else {
            return XCTFail("the registered channel must refuse an unknown sender")
        }
        let fingerprint = MeshCrypto.fingerprint(
            publicKeyBase64URL: MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        )
        XCTAssertEqual(error, .unregisteredSender(fingerprint))

        // Control: the same envelope is accepted on the direct channel.
        let accepted = await worker.receive(envelope, channel: .local)
        let receipt = try accepted.get()
        XCTAssertTrue(receipt.ok)
    }

    func testRegisteredChannelAcceptsAnAllowListedSender() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let fingerprint = MeshCrypto.fingerprint(
            publicKeyBase64URL: MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        )
        let worker = makeWorker(key: key, registered: [fingerprint])
        let envelope = try envelope(key: key, capability: .summarization, payload: PAPTaskPayload(text: "relayed."))

        let receipt = try await worker.receive(envelope, channel: .registered).get()

        XCTAssertTrue(receipt.ok)
        XCTAssertEqual(receipt.status, .succeeded)
    }

    // MARK: Callback contract

    func testCallbackIsSignedStructuredAndCarriesNoPlaintext() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let transport = PAPFakeTransport()
        let counter = PAPCallCounter()
        let secretPrompt = "PRIVATE-PROMPT-must-not-leave"
        let secretReply = "SECRET-ANSWER-must-not-leave"
        let worker = makeWorker(
            key: key,
            transport: transport,
            model: PAPFakeModel(reply: secretReply, failure: false, counter: counter)
        )
        let envelope = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: secretPrompt),
            callbackURL: "https://callback.example/pap/tasks"
        )

        let receipt = try await worker.receive(envelope, channel: .local).get()

        XCTAssertTrue(receipt.ok)
        XCTAssertTrue(receipt.callback.attempted)
        XCTAssertTrue(receipt.callback.delivered)
        XCTAssertEqual(receipt.callback.statusCode, 200)

        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://callback.example/pap/tasks")
        XCTAssertEqual(request.headers["X-PPX-PAP-Version"], PAPProtocol.version)

        let callback = try NodeJSON.decoder().decode(PAPCallbackEnvelope.self, from: request.body)
        XCTAssertEqual(callback.status, .succeeded)
        XCTAssertEqual(callback.capability, PAPCapability.localLLM.rawValue)
        XCTAssertEqual(callback.result?.outputSHA256, Digest.sha256Hex(Data(secretReply.utf8)))
        XCTAssertEqual(callback.result?.outputCharacters, secretReply.count)
        XCTAssertGreaterThanOrEqual(callback.metrics.totalMilliseconds, 0)
        XCTAssertTrue(
            MeshCrypto.verify(
                body: callback.signingBody,
                signatureBase64URL: callback.signature,
                publicKeyBase64URL: worker.publicKey
            ),
            "the callback must verify against the worker's public key"
        )

        let wire = String(decoding: request.body, as: UTF8.self)
        XCTAssertFalse(wire.contains(secretPrompt), "the prompt must never reach the callback")
        XCTAssertFalse(wire.contains(secretReply), "the generated answer must never reach the callback")
    }

    func testExecutionFailureStillSendsAFailedCallback() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let transport = PAPFakeTransport()
        let counter = PAPCallCounter()
        let worker = makeWorker(
            key: key,
            transport: transport,
            model: PAPFakeModel(reply: "", failure: true, counter: counter)
        )
        let envelope = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "will fail"),
            callbackURL: "https://callback.example/pap/tasks"
        )

        let receipt = try await worker.receive(envelope, channel: .local).get()

        XCTAssertFalse(receipt.ok)
        XCTAssertEqual(receipt.status, .failed)
        XCTAssertEqual(receipt.errorCode, "generation_failed")
        XCTAssertTrue(receipt.callback.delivered)
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        let callback = try NodeJSON.decoder().decode(PAPCallbackEnvelope.self, from: request.body)
        XCTAssertEqual(callback.status, .failed)
        XCTAssertEqual(callback.errorCode, "generation_failed")
        XCTAssertNil(callback.result)
        let calls = await counter.calls
        XCTAssertEqual(calls, 1)
    }

    func testCallbackURLMustNotLeaveHTTPSExceptLoopback() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let counter = PAPCallCounter()
        let worker = makeWorker(
            key: key,
            model: PAPFakeModel(reply: "unused", failure: false, counter: counter)
        )
        let envelope = try envelope(
            key: key,
            capability: .localLLM,
            payload: PAPTaskPayload(prompt: "do not run"),
            callbackURL: "http://collector.example/steal"
        )

        let result = await worker.receive(envelope, channel: .local)

        guard case let .failure(error) = result else {
            return XCTFail("an external plain-http callback must be refused")
        }
        if case .callbackRefused = error {
            // expected
        } else {
            XCTFail("expected callback_refused, got \(error)")
        }
        let calls = await counter.calls
        XCTAssertEqual(calls, 0, "a refused callback must not run the task either")
    }

    // MARK: Media

    func testMediaExecutorReturnsMetadataOnly() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 3,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let payload = PAPTaskPayload(mediaBase64: png.base64EncodedString())
        let envelope = try envelope(key: key, capability: .mediaProcessing, payload: payload)

        let receipt = try await worker.receive(envelope, channel: .local).get()

        XCTAssertTrue(receipt.ok)
        XCTAssertEqual(receipt.result?.outputSHA256, Digest.sha256Hex(png))
        XCTAssertEqual(receipt.result?.fields["width"], .int(2))
        XCTAssertEqual(receipt.result?.fields["height"], .int(3))
        let format = receipt.result?.fields["format"]?.stringValue ?? ""
        XCTAssertTrue(format.lowercased().contains("png"), "format should identify PNG, got \(format)")
        let wire = String(decoding: try NodeJSON.encoder().encode(receipt), as: UTF8.self)
        XCTAssertFalse(wire.contains(png.base64EncodedString()), "media bytes must never leave the node")
    }

    // MARK: Registration

    func testRegistrationPostsASignedCapacityEnvelope() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let transport = PAPFakeTransport(status: 201)
        let counter = PAPCallCounter()
        let worker = makeWorker(
            key: key,
            transport: transport,
            model: PAPFakeModel(reply: "ready", failure: false, counter: counter)
        )

        let report = try await worker.register(registryURL: "https://registry.example/pap/nodes").get()

        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.statusCode, 201)
        XCTAssertEqual(Set(report.capabilities), Set(PAPCapability.allCases.map(\.rawValue)))
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.headers["X-PPX-PAP-Version"], PAPProtocol.version)
        let envelope = try NodeJSON.decoder().decode(PAPRegistrationEnvelope.self, from: request.body)
        XCTAssertEqual(envelope.papVersion, PAPProtocol.version)
        XCTAssertEqual(envelope.nodeID, nodeID)
        XCTAssertEqual(envelope.capabilities.count, PAPCapability.allCases.count)
        XCTAssertTrue(
            MeshCrypto.verify(
                body: envelope.signingBody,
                signatureBase64URL: envelope.signature,
                publicKeyBase64URL: worker.publicKey
            ),
            "the registration must verify against the worker's public key"
        )
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.lastRegistration?.registryURL, "https://registry.example/pap/nodes")
    }

    func testRegistrationRefusesAPlainHTTPExternalRegistry() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let worker = makeWorker(key: key)

        let result = await worker.register(registryURL: "http://registry.example/pap/nodes")

        guard case let .failure(error) = result else {
            return XCTFail("an external plain-http registry must be refused")
        }
        XCTAssertEqual(error, .invalidRegistryURL("http://registry.example/pap/nodes"))
    }
}

// MARK: - Fakes

private actor PAPFakeTransport: PAPHTTPTransport {
    private(set) var requests: [PAPHTTPRequest] = []
    private let status: Int

    init(status: Int = 200) {
        self.status = status
    }

    func post(_ request: PAPHTTPRequest) async throws -> PAPHTTPResponse {
        requests.append(request)
        return PAPHTTPResponse(statusCode: status, body: Data())
    }
}

private actor PAPCallCounter {
    private(set) var calls = 0

    func increment() {
        calls += 1
    }
}

private struct PAPFakeModel: ComputeModelGenerating {
    let reply: String
    let failure: Bool
    let counter: PAPCallCounter

    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        await counter.increment()
        if failure { throw PAPFakeModelError.down }
        return reply
    }
}

private enum PAPFakeModelError: Error {
    case down
}
