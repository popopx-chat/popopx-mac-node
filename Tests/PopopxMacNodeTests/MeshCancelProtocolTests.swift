import XCTest
@testable import PopopxMacNode

/// P3.1 (R-41): the signed remote-cancellation wire. A cancel is its own
/// signed exchange — the target's validator approves only envelopes signed by
/// the source key it stored, binds every answer back to the request, and the
/// source accepts TaskStopped only from the paired key. Nothing here edits a
/// ledger; the runtime-level test proves the target actually stops.
final class MeshCancelProtocolTests: XCTestCase {
    private var base: URL!
    private var clock: TestClock!

    private let sourceNode = "cancel-source"
    private let targetNode = "cancel-target"

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeIdentity(_ name: String, nodeID: String) async throws -> NodeIdentityManager {
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clock = self.clock!
        let manager = NodeIdentityManager(
            ledgerURL: dir.appendingPathComponent("identity.json"),
            keyDirectory: dir.appendingPathComponent("keys", isDirectory: true),
            now: { clock.now }
        )
        _ = try await manager.ensureIdentity(nodeID: nodeID)
        return manager
    }

    private func signedRequest(
        _ source: NodeIdentityManager,
        requestID: String = "rtask-cancel-0001",
        taskID: String = "task-1",
        executionID: String? = "exec-1",
        targetNodeID: String? = nil,
        reason: String = "operator asked",
        issuedAt: Date? = nil,
        deadlineAt: Date? = nil
    ) async throws -> MeshCancelRequest {
        let now = issuedAt ?? clock.now
        var request = MeshCancelRequest(
            cancelID: MeshCancelProtocol.cancelIDPrefix + UUID().uuidString.lowercased(),
            requestID: requestID,
            taskID: taskID,
            executionID: executionID,
            sourceNodeID: sourceNode,
            targetNodeID: targetNodeID ?? targetNode,
            reason: reason,
            issuedAt: now,
            deadlineAt: deadlineAt ?? now.addingTimeInterval(MeshCancelProtocol.replayWindowSeconds)
        )
        request.signature = try await source.signPayload(request.signingBody)
        return request
    }

    private func signedAnswer(
        _ target: NodeIdentityManager,
        to request: MeshCancelRequest,
        outcome: String = "stopped",
        executionID: String? = "exec-1"
    ) async throws -> MeshCancelAnswer {
        var ack = MeshCancelAcknowledgement(
            cancelID: request.cancelID,
            requestID: request.requestID,
            taskID: request.taskID,
            sourceNodeID: request.sourceNodeID,
            targetNodeID: request.targetNodeID,
            receivedAt: clock.now
        )
        ack.signature = try await target.signPayload(ack.signingBody)
        switch outcome {
        case "stopped":
            var stopped = MeshTaskStopped(
                cancelID: request.cancelID,
                requestID: request.requestID,
                taskID: request.taskID,
                executionID: executionID,
                sourceNodeID: request.sourceNodeID,
                targetNodeID: request.targetNodeID,
                stoppedAt: clock.now,
                detail: "the local execution was cancelled"
            )
            stopped.signature = try await target.signPayload(stopped.signingBody)
            return MeshCancelAnswer(acknowledgement: ack, result: .stopped(stopped))
        case "rejected":
            var rejected = MeshCancellationRejected(
                cancelID: request.cancelID,
                requestID: request.requestID,
                taskID: request.taskID,
                sourceNodeID: request.sourceNodeID,
                targetNodeID: request.targetNodeID,
                reason: .ownershipMismatch,
                detail: "not this task",
                issuedAt: clock.now
            )
            rejected.signature = try await target.signPayload(rejected.signingBody)
            return MeshCancelAnswer(acknowledgement: ack, result: .rejected(rejected))
        default:
            var unknown = MeshCancellationUnknown(
                cancelID: request.cancelID,
                requestID: request.requestID,
                taskID: request.taskID,
                sourceNodeID: request.sourceNodeID,
                targetNodeID: request.targetNodeID,
                detail: "cannot confirm either way",
                issuedAt: clock.now
            )
            unknown.signature = try await target.signPayload(unknown.signingBody)
            return MeshCancelAnswer(acknowledgement: ack, result: .unknown(unknown))
        }
    }

    // MARK: - Target side

    func testAProperlySignedCancelPassesTargetValidation() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let currentValue = await source.current()
        let current = try XCTUnwrap(currentValue)
        let request = try await signedRequest(source)
        try MeshCancelValidator.validate(
            request: request,
            expectedTargetNodeID: targetNode,
            sourcePublicKey: current.publicKey,
            sourceKeyVersion: current.keyVersion,
            now: clock.now
        )
    }

    func testTheReplayWindowAndTheDeadlineAreEnforced() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let currentValue = await source.current()
        let current = try XCTUnwrap(currentValue)

        let stale = try await signedRequest(source, issuedAt: clock.now.addingTimeInterval(-MeshCancelProtocol.replayWindowSeconds - 5))
        do {
            try MeshCancelValidator.validate(
                request: stale,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: current.publicKey,
                sourceKeyVersion: current.keyVersion,
                now: clock.now
            )
            XCTFail("a stale cancel was replayed successfully")
        } catch let error as MeshCancelValidationError {
            guard case .outsideReplayWindow = error else { return XCTFail("unexpected refusal \(error)") }
        }

        let expired = try await signedRequest(
            source,
            deadlineAt: clock.now.addingTimeInterval(-1)
        )
        do {
            try MeshCancelValidator.validate(
                request: expired,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: current.publicKey,
                sourceKeyVersion: current.keyVersion,
                now: clock.now
            )
            XCTFail("a cancel past its deadline was accepted")
        } catch let error as MeshCancelValidationError {
            guard case .deadlineExpired = error else { return XCTFail("unexpected refusal \(error)") }
        }
    }

    func testAFieldChangedAfterSigningBreaksTheSignature() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let currentValue = await source.current()
        let current = try XCTUnwrap(currentValue)
        var request = try await signedRequest(source)
        request.taskID = "task-other"

        do {
            try MeshCancelValidator.validate(
                request: request,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: current.publicKey,
                sourceKeyVersion: current.keyVersion,
                now: clock.now
            )
            XCTFail("a cancel with a swapped task id verified")
        } catch let error as MeshCancelValidationError {
            XCTAssertEqual(error, .badSignature)
        }
    }

    func testACancelForAnotherTargetIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let currentValue = await source.current()
        let current = try XCTUnwrap(currentValue)
        let request = try await signedRequest(source, targetNodeID: "some-other-node")
        do {
            try MeshCancelValidator.validate(
                request: request,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: current.publicKey,
                sourceKeyVersion: current.keyVersion,
                now: clock.now
            )
            XCTFail("a cancel addressed elsewhere was accepted")
        } catch let error as MeshCancelValidationError {
            XCTAssertEqual(error, .targetMismatch("some-other-node"))
        }
    }

    func testAKeyVersionMismatchIsRefusedBeforeTheSignatureIsTrusted() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let currentValue = await source.current()
        let current = try XCTUnwrap(currentValue)
        _ = try await source.rotateKey()
        // Signed with version 2 while the target still stores version 1.
        let request = try await signedRequest(source)
        do {
            try MeshCancelValidator.validate(
                request: request,
                expectedTargetNodeID: targetNode,
                sourcePublicKey: current.publicKey,
                sourceKeyVersion: 1,
                now: clock.now
            )
            XCTFail("a version-2 cancel verified against a version-1 record")
        } catch let error as MeshCancelValidationError {
            XCTAssertEqual(error, .keyVersionMismatch(expected: 1, offered: 2))
        }
    }

    // MARK: - Source side

    func testEverySignedAnswerShapeBindsToItsRequest() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let targetValue = await target.current()
        let targetRecord = try XCTUnwrap(targetValue)
        let request = try await signedRequest(source)

        for outcome in ["stopped", "rejected", "unknown"] {
            let answer = try await signedAnswer(target, to: request, outcome: outcome)
            try MeshCancelValidator.validate(
                answer: answer,
                against: request,
                targetPublicKey: targetRecord.publicKey,
                targetKeyVersion: targetRecord.keyVersion,
                now: clock.now
            )
        }
    }

    func testAnAnswerForAnotherTaskIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let targetValue = await target.current()
        let targetRecord = try XCTUnwrap(targetValue)
        let request = try await signedRequest(source)

        var answer = try await signedAnswer(target, to: request)
        answer.acknowledgement.taskID = "task-other"
        do {
            try MeshCancelValidator.validate(
                answer: answer,
                against: request,
                targetPublicKey: targetRecord.publicKey,
                targetKeyVersion: targetRecord.keyVersion,
                now: clock.now
            )
            XCTFail("an acknowledgement for another task passed")
        } catch let error as MeshCancelValidationError {
            guard case .answerMismatch = error else { return XCTFail("unexpected refusal \(error)") }
        }
    }

    func testATaskStoppedNamingAnotherExecutionIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let targetValue = await target.current()
        let targetRecord = try XCTUnwrap(targetValue)
        let request = try await signedRequest(source, executionID: "exec-1")
        let answer = try await signedAnswer(target, to: request, executionID: "exec-other")
        do {
            try MeshCancelValidator.validate(
                answer: answer,
                against: request,
                targetPublicKey: targetRecord.publicKey,
                targetKeyVersion: targetRecord.keyVersion,
                now: clock.now
            )
            XCTFail("a TaskStopped naming a different execution passed")
        } catch let error as MeshCancelValidationError {
            guard case .answerMismatch = error else { return XCTFail("unexpected refusal \(error)") }
        }
    }

    func testAnAnswerSignedByANonPairedKeyIsRefused() async throws {
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let impostor = try await makeIdentity("impostor", nodeID: "cancel-impostor")
        let targetValue = await target.current()
        let targetRecord = try XCTUnwrap(targetValue)
        let request = try await signedRequest(source)
        let answer = try await signedAnswer(impostor, to: request)
        do {
            try MeshCancelValidator.validate(
                answer: answer,
                against: request,
                targetPublicKey: targetRecord.publicKey,
                targetKeyVersion: targetRecord.keyVersion,
                now: clock.now
            )
            XCTFail("an answer signed by an unpaired key passed")
        } catch let error as MeshCancelValidationError {
            XCTAssertEqual(error, .badSignature)
        }
    }
}
