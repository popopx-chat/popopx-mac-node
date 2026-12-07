import XCTest
@testable import PopopxMacNode

/// P3-06: the signed, versioned remote task wire. These tests treat the
/// validator as the adversary-facing surface: version pinning, pair binding,
/// replay windows, deadlines, digests, key versions, signatures and the
/// response integrity contract. Positive controls differ from the failing
/// case in exactly one field.
final class RemoteTaskProtocolTests: XCTestCase {
    private var base: URL!
    private let sourceNode = "source-node-01"
    private let targetNode = "target-node-02"
    private var fixedNow: Date!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-protocol-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeIdentity(_ name: String, nodeID: String) async throws -> NodeIdentityManager {
        let stamp = fixedNow!
        let manager = NodeIdentityManager(
            ledgerURL: base.appendingPathComponent("\(name)/identity.json"),
            keyDirectory: base.appendingPathComponent("\(name)/keys", isDirectory: true),
            now: { stamp }
        )
        _ = try await manager.ensureIdentity(nodeID: nodeID)
        return manager
    }

    private func signedRequest(
        _ source: NodeIdentityManager,
        requestID: String = "rtask-test-0001",
        issuedAt: Date? = nil,
        deadlineAt: Date? = nil,
        toolID: String = "engine.shadow_cos.briefing",
        payload: String = #"{"topic":"morning"}"#,
        budget: RemoteTaskResourceBudget = RemoteTaskResourceBudget(),
        idempotencyKey: String? = nil
    ) async throws -> RemoteTaskRequest {
        let now = fixedNow!
        var request = RemoteTaskRequest.make(
            requestID: requestID,
            taskID: "task-\(requestID)",
            executionID: "execution-\(requestID)",
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            leaseToken: "ppx-lease-token-0001",
            capabilityVersion: 1,
            toolID: toolID,
            engineID: .shadowCos,
            payload: payload,
            resourceBudget: budget,
            deadlineAt: deadlineAt ?? now.addingTimeInterval(600),
            issuedAt: issuedAt ?? now,
            idempotencyKey: idempotencyKey
        )
        request.signature = try await source.signPayload(request.signingBody)
        return request
    }

    private func validate(
        _ request: RemoteTaskRequest,
        with source: NodeIdentityManager
    ) async throws -> Void {
        guard let identity = await source.current() else {
            throw NodeIdentityError.identityMissing
        }
        try RemoteTaskValidator.validate(
            request: request,
            expectedTargetNodeID: targetNode,
            sourcePublicKey: identity.publicKey,
            sourceKeyVersion: identity.keyVersion,
            now: fixedNow
        )
    }

    private func signedSuccessResponse(
        for request: RemoteTaskRequest,
        target: NodeIdentityManager,
        resultPayload: String? = "briefing ready",
        resultDigest: String? = nil,
        receipt: RemoteExecutionReceipt? = nil,
        status: RemoteTaskStatus = .succeeded,
        errorCode: RemoteTaskErrorCode? = nil
    ) async throws -> RemoteTaskResponse {
        let finished = fixedNow.addingTimeInterval(1)
        let defaultReceipt = RemoteExecutionReceipt(
            id: "receipt-1",
            throughputEngine: EngineKind.shadowCos.rawValue,
            startedAt: fixedNow,
            finishedAt: finished,
            outputBytes: resultPayload?.utf8.count ?? 0
        )
        var response = RemoteTaskResponse(
            requestID: request.requestID,
            taskID: request.taskID,
            executionID: request.executionID,
            targetNodeID: request.targetNodeID,
            status: status,
            inputDigest: request.inputDigest,
            resultPayload: resultPayload,
            resultDigest: resultDigest ?? resultPayload.map { MeshCrypto.sha256Hex($0) },
            receipt: receipt ?? defaultReceipt,
            errorCode: errorCode,
            issuedAt: finished,
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
        response.signature = try await target.signPayload(response.signingBody)
        return response
    }

    private func validate(
        _ response: RemoteTaskResponse,
        against request: RemoteTaskRequest,
        with target: NodeIdentityManager
    ) async throws -> Void {
        guard let identity = await target.current() else {
            throw NodeIdentityError.identityMissing
        }
        try RemoteTaskValidator.validate(
            response: response,
            against: request,
            targetPublicKey: identity.publicKey,
            targetKeyVersion: identity.keyVersion,
            now: fixedNow
        )
    }

    // MARK: - Request validation

    func testSignedRequestRoundtripVerifiesAndASwappedLeaseTokenIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let request = try await signedRequest(source)
        try await validate(request, with: source)

        // R-54: the token itself never appears in the body or any ledger, but
        // its digest is signed — swapping the bearer token breaks the
        // signature instead of riding an intact one.
        XCTAssertFalse(request.signingBody.contains("ppx-lease-token-0001"))
        XCTAssertTrue(request.signingBody.contains(MeshCrypto.sha256Hex("ppx-lease-token-0001")))
        var tokenSwapped = request
        tokenSwapped.leaseToken = "a-different-token"
        var caught: RemoteTaskValidationError?
        do {
            try await validate(tokenSwapped, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .badSignature)

        // Every signed field does invalidate it.
        var fieldSwapped = request
        fieldSwapped.toolID = "engine.shadow_cos.other"
        caught = nil
        do {
            try await validate(fieldSwapped, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .badSignature)
    }

    func testUnsupportedProtocolVersionIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        var request = try await signedRequest(source)
        request.protocolVersion = RemoteTaskProtocol.version + 1
        request.signature = try await source.signPayload(request.signingBody)

        var caught: RemoteTaskValidationError?
        do {
            try await validate(request, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .unsupportedVersion(RemoteTaskProtocol.version + 1))
    }

    func testARequestForAnotherTargetIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        var request = try await signedRequest(source)
        request.targetNodeID = "some-other-node-09"
        request.signature = try await source.signPayload(request.signingBody)

        var caught: RemoteTaskValidationError?
        do {
            try await validate(request, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .targetMismatch("some-other-node-09"))
    }

    func testReplayWindowIsTwoSidedAroundTheClock() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let now = fixedNow!

        // 119 s old: inside the window (positive control for the case below).
        let inside = try await signedRequest(source, issuedAt: now.addingTimeInterval(-119))
        try await validate(inside, with: source)

        // 121 s old: outside.
        let stale = try await signedRequest(source, requestID: "rtask-test-0002", issuedAt: now.addingTimeInterval(-121))
        var caughtStale: RemoteTaskValidationError?
        do {
            try await validate(stale, with: source)
        } catch let error as RemoteTaskValidationError {
            caughtStale = error
        }
        guard case let .outsideReplayWindow(stamp)? = caughtStale else {
            return XCTFail("expected outsideReplayWindow, got \(String(describing: caughtStale))")
        }
        XCTAssertEqual(stamp, now.addingTimeInterval(-121))

        // 121 s in the future: also outside — the window is symmetric.
        let fromFuture = try await signedRequest(source, requestID: "rtask-test-0003", issuedAt: now.addingTimeInterval(121))
        var caughtFuture: RemoteTaskValidationError?
        do {
            try await validate(fromFuture, with: source)
        } catch let error as RemoteTaskValidationError {
            caughtFuture = error
        }
        guard case .outsideReplayWindow? = caughtFuture else {
            return XCTFail("expected outsideReplayWindow, got \(String(describing: caughtFuture))")
        }
    }

    func testAnExpiredDeadlineIsRefusedEvenInsideTheReplayWindow() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let request = try await signedRequest(source, deadlineAt: fixedNow.addingTimeInterval(-1))
        var caught: RemoteTaskValidationError?
        do {
            try await validate(request, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        guard case .deadlineExpired? = caught else {
            return XCTFail("expected deadlineExpired, got \(String(describing: caught))")
        }
    }

    func testMalformedIdentityFieldsAreRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        var request = try await signedRequest(source)
        request.toolID = ""
        request.signature = try await source.signPayload(request.signingBody)
        var caught: RemoteTaskValidationError?
        do {
            try await validate(request, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        guard case .malformedField? = caught else {
            return XCTFail("expected malformedField, got \(String(describing: caught))")
        }
    }

    func testResourceBudgetOutsideProtocolBoundsIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)

        let zeroTimeout = try await signedRequest(
            source,
            requestID: "rtask-test-0010",
            budget: RemoteTaskResourceBudget(timeoutSeconds: 0, maxOutputBytes: 1024)
        )
        let hugeOutput = try await signedRequest(
            source,
            requestID: "rtask-test-0011",
            budget: RemoteTaskResourceBudget(
                timeoutSeconds: 60,
                maxOutputBytes: RemoteTaskProtocol.maximumOutputBytes + 1
            )
        )
        let hugeTimeout = try await signedRequest(
            source,
            requestID: "rtask-test-0012",
            budget: RemoteTaskResourceBudget(
                timeoutSeconds: RemoteTaskProtocol.maximumTimeoutSeconds + 1,
                maxOutputBytes: 1024
            )
        )
        for (request, label) in [(zeroTimeout, "zero timeout"), (hugeOutput, "huge output"), (hugeTimeout, "huge timeout")] {
            var caught: RemoteTaskValidationError?
            do {
                try await validate(request, with: source)
            } catch let error as RemoteTaskValidationError {
                caught = error
            }
            guard case .resourceBudgetInvalid? = caught else {
                return XCTFail("\(label): expected resourceBudgetInvalid, got \(String(describing: caught))")
            }
        }

        // Control: the boundary values themselves are legal.
        let atBounds = try await signedRequest(
            source,
            requestID: "rtask-test-0013",
            budget: RemoteTaskResourceBudget(
                timeoutSeconds: RemoteTaskProtocol.maximumTimeoutSeconds,
                maxOutputBytes: RemoteTaskProtocol.maximumOutputBytes
            )
        )
        try await validate(atBounds, with: source)
    }

    func testPayloadCapIsEnforced() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let oversizedPayload = "{\"blob\":\"" + String(repeating: "a", count: RemoteTaskProtocol.maximumPayloadBytes) + "\"}"
        let request = try await signedRequest(source, payload: oversizedPayload)

        var caught: RemoteTaskValidationError?
        do {
            try await validate(request, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        guard case .resourceBudgetInvalid? = caught else {
            return XCTFail("expected resourceBudgetInvalid, got \(String(describing: caught))")
        }
    }

    func testATamperedPayloadIsCaughtByTheDigest() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        var request = try await signedRequest(source)
        request.payload = #"{"topic":"midnight"}"#

        var caught: RemoteTaskValidationError?
        do {
            try await validate(request, with: source)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .digestMismatch)
    }

    func testKeyVersionMismatchAndForeignKeySignaturesAreRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let thirdParty = try await makeIdentity("third", nodeID: "third-node-03")
        let request = try await signedRequest(source)

        let currentSource = await source.current()
        let sourceIdentity = try XCTUnwrap(currentSource)
        var caughtVersion: RemoteTaskValidationError?
        do {
            try RemoteTaskValidator.validate(
                request: request,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: sourceIdentity.publicKey,
                sourceKeyVersion: sourceIdentity.keyVersion + 1,
                now: fixedNow
            )
        } catch let error as RemoteTaskValidationError {
            caughtVersion = error
        }
        XCTAssertEqual(caughtVersion, .keyVersionMismatch(expected: sourceIdentity.keyVersion + 1, offered: sourceIdentity.keyVersion))

        // Correct version, wrong key: the signature cannot verify.
        let currentForeign = await thirdParty.current()
        let foreignIdentity = try XCTUnwrap(currentForeign)
        var caughtKey: RemoteTaskValidationError?
        do {
            try RemoteTaskValidator.validate(
                request: request,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: foreignIdentity.publicKey,
                sourceKeyVersion: sourceIdentity.keyVersion,
                now: fixedNow
            )
        } catch let error as RemoteTaskValidationError {
            caughtKey = error
        }
        XCTAssertEqual(caughtKey, .badSignature)
    }

    // MARK: - Response validation

    func testAWellFormedSuccessResponseValidatesAgainstTheRequest() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let request = try await signedRequest(source)
        let response = try await signedSuccessResponse(for: request, target: target)
        try await validate(response, against: request, with: target)
    }

    func testResponseMustEchoThisRequestPairAndInputDigest() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let request = try await signedRequest(source)

        var wrongTask = try await signedSuccessResponse(for: request, target: target)
        wrongTask.taskID = "task-someone-else"
        wrongTask.signature = try await target.signPayload(wrongTask.signingBody)
        var caughtTask: RemoteTaskValidationError?
        do {
            try await validate(wrongTask, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caughtTask = error
        }
        guard case .responseMismatch? = caughtTask else {
            return XCTFail("expected responseMismatch, got \(String(describing: caughtTask))")
        }

        var wrongDigest = try await signedSuccessResponse(for: request, target: target)
        wrongDigest.inputDigest = MeshCrypto.sha256Hex("other input")
        wrongDigest.signature = try await target.signPayload(wrongDigest.signingBody)
        var caughtDigest: RemoteTaskValidationError?
        do {
            try await validate(wrongDigest, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caughtDigest = error
        }
        guard case .responseMismatch? = caughtDigest else {
            return XCTFail("expected responseMismatch, got \(String(describing: caughtDigest))")
        }
    }

    func testASuccessWithoutAReceiptOrWithAWrongResultDigestIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let request = try await signedRequest(source)

        // Correct payload, digest of different bytes.
        var corrupted = try await signedSuccessResponse(
            for: request,
            target: target,
            resultDigest: MeshCrypto.sha256Hex("something else"),
            receipt: nil
        )
        // Provide the receipt so the digest check is the one that fires.
        corrupted.receipt = RemoteExecutionReceipt(
            id: "receipt-1",
            throughputEngine: EngineKind.shadowCos.rawValue,
            startedAt: fixedNow,
            finishedAt: fixedNow,
            outputBytes: 14
        )
        corrupted.signature = try await target.signPayload(corrupted.signingBody)
        var caughtDigest: RemoteTaskValidationError?
        do {
            try await validate(corrupted, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caughtDigest = error
        }
        XCTAssertEqual(caughtDigest, .resultDigestMismatch)

        // A success with no receipt is malformed regardless of its payload.
        var receiptless = try await signedSuccessResponse(for: request, target: target)
        receiptless.receipt = nil
        receiptless.signature = try await target.signPayload(receiptless.signingBody)
        var caughtReceipt: RemoteTaskValidationError?
        do {
            try await validate(receiptless, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caughtReceipt = error
        }
        guard case .responseMismatch? = caughtReceipt else {
            return XCTFail("expected responseMismatch, got \(String(describing: caughtReceipt))")
        }
    }

    func testADeduplicatedReplayCarriesADigestButNoPayload() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let request = try await signedRequest(source, idempotencyKey: "idem-1")

        let receipt = RemoteExecutionReceipt(
            id: "receipt-original",
            throughputEngine: EngineKind.shadowCos.rawValue,
            startedAt: fixedNow,
            finishedAt: fixedNow,
            outputBytes: 0,
            deduplicated: true
        )
        let replay = try await signedSuccessResponse(
            for: request,
            target: target,
            resultPayload: nil,
            resultDigest: MeshCrypto.sha256Hex("original result"),
            receipt: receipt
        )
        try await validate(replay, against: request, with: target)

        // But a deduplicated replay without any digest is refused.
        var emptyDigest = replay
        emptyDigest.resultDigest = ""
        emptyDigest.signature = try await target.signPayload(emptyDigest.signingBody)
        var caught: RemoteTaskValidationError?
        do {
            try await validate(emptyDigest, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .resultDigestMismatch)
    }

    func testAFailureWithoutAStructuredCodeIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let request = try await signedRequest(source)

        var failure = try await signedSuccessResponse(
            for: request,
            target: target,
            status: .failed,
            errorCode: nil
        )
        failure.signature = try await target.signPayload(failure.signingBody)
        var caught: RemoteTaskValidationError?
        do {
            try await validate(failure, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        guard case .responseMismatch? = caught else {
            return XCTFail("expected responseMismatch, got \(String(describing: caught))")
        }

        // Control: the same failure with a code passes.
        let coded = try await signedSuccessResponse(
            for: request,
            target: target,
            status: .failed,
            errorCode: .executionFailed
        )
        try await validate(coded, against: request, with: target)
    }

    func testAResponseSignedByAnyOtherKeyIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let request = try await signedRequest(source)

        var forged = try await signedSuccessResponse(for: request, target: target)
        forged.signature = try await source.signPayload(forged.signingBody)

        var caught: RemoteTaskValidationError?
        do {
            try await validate(forged, against: request, with: target)
        } catch let error as RemoteTaskValidationError {
            caught = error
        }
        XCTAssertEqual(caught, .badSignature)
    }

    // MARK: - Payload parsing

    func testPayloadObjectAcceptsExactlyOneJSONObject() throws {
        let object = try RemoteTaskValidator.payloadObject(#"{"topic":"morning","count":2}"#)
        XCTAssertEqual(object["topic"], .string("morning"))

        for (payload, label) in [
            ("[1,2,3]", "array"),
            ("\"just a string\"", "string"),
            ("42", "number"),
            ("not json", "garbage"),
            ("", "empty"),
        ] {
            XCTAssertThrowsError(try RemoteTaskValidator.payloadObject(payload), label) { error in
                guard case RemoteTaskValidationError.malformedField? = error as? RemoteTaskValidationError else {
                    return XCTFail("\(label): unexpected error \(error)")
                }
            }
        }
    }

    func testErrorCodesAreStableWireValues() {
        XCTAssertEqual(RemoteTaskErrorCode.modeDenied.rawValue, "mode_denied")
        XCTAssertEqual(RemoteTaskErrorCode.nodeNotTrusted.rawValue, "node_not_trusted")
        XCTAssertEqual(RemoteTaskErrorCode.protocolRejected.rawValue, "protocol_rejected")
        XCTAssertEqual(RemoteTaskErrorCode.leaseRefused.rawValue, "lease_refused")
        XCTAssertEqual(RemoteTaskErrorCode.capabilityDenied.rawValue, "capability_denied")
        XCTAssertEqual(RemoteTaskErrorCode.approvalRequired.rawValue, "approval_required")
        XCTAssertEqual(RemoteTaskErrorCode.toolRefused.rawValue, "tool_refused")
        XCTAssertEqual(RemoteTaskErrorCode.payloadRejected.rawValue, "payload_rejected")
        XCTAssertEqual(RemoteTaskErrorCode.executionFailed.rawValue, "execution_failed")
        XCTAssertEqual(RemoteTaskErrorCode.executionTimedOut.rawValue, "execution_timed_out")
        XCTAssertEqual(RemoteTaskErrorCode.cancelled.rawValue, "cancelled")
        XCTAssertEqual(RemoteTaskErrorCode.identityUnavailable.rawValue, "identity_unavailable")
        XCTAssertEqual(RemoteTaskStatus.indeterminate.rawValue, "indeterminate")
    }
}
