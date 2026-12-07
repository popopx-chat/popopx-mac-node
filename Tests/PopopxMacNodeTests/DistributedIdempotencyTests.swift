import XCTest
@testable import PopopxMacNode

/// P3-07: the dispatch ledger is the honest bookkeeper. These tests exercise
/// the state machine edges, the write-ahead ordering, cancellation semantics,
/// retry attempt accounting and restart recovery — the places where an
/// optimistic bookkeeping bug would later read as "it must have failed".
final class DistributedIdempotencyTests: XCTestCase {
    private var base: URL!
    private var clock: TestClock!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func ledgerURL(_ name: String = "dispatches.json") -> URL {
        base.appendingPathComponent(name)
    }

    private func makeLedger(_ name: String = "dispatches.json") -> MeshTaskLedger {
        let clock = self.clock!
        return MeshTaskLedger(ledgerURL: ledgerURL(name), now: { clock.now })
    }

    @discardableResult
    private func begin(
        _ ledger: MeshTaskLedger,
        requestID: String = "rtask-ledger-0001",
        idempotencyKey: String? = nil
    ) async throws -> MeshDispatchRecord {
        try await ledger.begin(
            requestID: requestID,
            taskID: "task-1",
            sourceNodeID: "source-node-01",
            targetNodeID: "target-node-02",
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capabilityVersion: 3,
            toolID: "engine.shadow_cos.briefing",
            engineID: EngineKind.shadowCos.rawValue,
            idempotencyKey: idempotencyKey,
            inputDigest: MeshCrypto.sha256Hex("payload"),
            timeoutSeconds: 120,
            maxOutputBytes: 262_144,
            deadlineAt: clock.now.addingTimeInterval(120)
        )
    }

    func testBeginIsWriteAheadAndDuplicateLiveIDsAreRefused() async throws {
        let ledger = makeLedger()
        let record = try await begin(ledger, idempotencyKey: "idem-1")
        XCTAssertEqual(record.state, .queued)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertEqual(record.idempotencyKey, "idem-1")
        XCTAssertEqual(record.capabilityVersion, 3)
        XCTAssertEqual(record.inputDigest, MeshCrypto.sha256Hex("payload"))

        do {
            _ = try await begin(ledger)
            XCTFail("the same request ID must not be recorded twice")
        } catch let error as MeshLedgerError {
            XCTAssertEqual(error, .duplicateRequest("rtask-ledger-0001"))
        }

        // The record is on disk in `queued` before any transport exists; a
        // later reopen would (correctly) recover it as indeterminate.
        let raw = try String(contentsOf: ledgerURL(), encoding: .utf8)
        XCTAssertTrue(raw.contains("rtask-ledger-0001"))
        XCTAssertTrue(raw.contains("\"queued\""))
    }

    func testTheStateMachineRefusesIllegalEdges() async throws {
        let ledger = makeLedger()
        try await begin(ledger)

        // Completion without dispatch.
        do {
            _ = try await ledger.complete(requestID: "rtask-ledger-0001", state: .succeeded, resultDigest: "x", errorCode: nil, detail: "")
            XCTFail("queued → succeeded skips the attempt")
        } catch let error as MeshLedgerError {
            guard case .invalidTransition = error else { return XCTFail("unexpected error \(error)") }
        }

        try await ledger.markDispatched(requestID: "rtask-ledger-0001")
        do {
            _ = try await ledger.markDispatched(requestID: "rtask-ledger-0001")
            XCTFail("a dispatch is recorded once per attempt")
        } catch let error as MeshLedgerError {
            guard case .invalidTransition = error else { return XCTFail("unexpected error \(error)") }
        }
        do {
            _ = try await ledger.complete(requestID: "rtask-ledger-0001", state: .indeterminate, resultDigest: nil, errorCode: nil, detail: "")
            XCTFail("completion must name a terminal state")
        } catch let error as MeshLedgerError {
            guard case .invalidTransition = error else { return XCTFail("unexpected error \(error)") }
        }

        try await ledger.complete(requestID: "rtask-ledger-0001", state: .failed, resultDigest: nil, errorCode: "execution_failed", detail: "engine said no")
        do {
            _ = try await ledger.markIndeterminate(requestID: "rtask-ledger-0001", detail: "late")
            XCTFail("a terminal record cannot be reopened")
        } catch let error as MeshLedgerError {
            guard case .invalidTransition = error else { return XCTFail("unexpected error \(error)") }
        }

        do {
            _ = try await ledger.markIndeterminate(requestID: "rtask-missing", detail: "x")
            XCTFail("unknown ids must be refused")
        } catch let error as MeshLedgerError {
            XCTAssertEqual(error, .unknownRequest("rtask-missing"))
        }
    }

    func testCancelIsOnlyClaimedWhereItIsProvable() async throws {
        let ledger = makeLedger()
        try await begin(ledger, requestID: "rtask-ledger-1001")
        let cancelled = try await ledger.cancel(requestID: "rtask-ledger-1001")
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.detail, "cancelled before dispatch")

        do {
            _ = try await ledger.markDispatched(requestID: "rtask-ledger-1001")
            XCTFail("a cancelled record must never be dispatched")
        } catch let error as MeshLedgerError {
            guard case .invalidTransition = error else { return XCTFail("unexpected error \(error)") }
        }

        try await begin(ledger, requestID: "rtask-ledger-1002")
        try await ledger.markDispatched(requestID: "rtask-ledger-1002")
        let inFlightCancel = try await ledger.cancel(requestID: "rtask-ledger-1002")
        XCTAssertEqual(inFlightCancel.state, .indeterminate, "a cancel cannot prove an in-flight task stopped")
        XCTAssertTrue(inFlightCancel.detail.contains("may still be running"))
    }

    func testARetryIsANewAttemptOnTheSameRecord() async throws {
        let ledger = makeLedger()
        try await begin(ledger, idempotencyKey: "idem-retry")
        try await ledger.markDispatched(requestID: "rtask-ledger-0001")
        try await ledger.markIndeterminate(requestID: "rtask-ledger-0001", detail: "transport died")

        let retried = try await ledger.beginRetryAttempt(requestID: "rtask-ledger-0001")
        XCTAssertEqual(retried.state, .dispatched)
        XCTAssertEqual(retried.attempts, 2)
        XCTAssertEqual(retried.idempotencyKey, "idem-retry")

        let done = try await ledger.complete(
            requestID: "rtask-ledger-0001",
            state: .succeeded,
            resultDigest: MeshCrypto.sha256Hex("result"),
            errorCode: nil,
            detail: ""
        )
        XCTAssertEqual(done.state, .succeeded)
        XCTAssertEqual(done.attempts, 2)

        // Only indeterminate records can start a retry.
        do {
            _ = try await ledger.beginRetryAttempt(requestID: "rtask-ledger-0001")
            XCTFail("a terminal record cannot be retried")
        } catch let error as MeshLedgerError {
            guard case .invalidTransition = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testARestartTurnsEveryNonTerminalRecordIndeterminate() async throws {
        let name = "restart.json"
        let ledger = makeLedger(name)
        try await begin(ledger, requestID: "rtask-restart-queued")
        try await begin(ledger, requestID: "rtask-restart-dispatched")
        try await ledger.markDispatched(requestID: "rtask-restart-dispatched")
        try await begin(ledger, requestID: "rtask-restart-done")
        try await ledger.markDispatched(requestID: "rtask-restart-done")
        try await ledger.complete(
            requestID: "rtask-restart-done",
            state: .succeeded,
            resultDigest: "digest",
            errorCode: nil,
            detail: ""
        )

        let recovered = makeLedger(name)
        let queued = await recovered.record(requestID: "rtask-restart-queued")
        let dispatched = await recovered.record(requestID: "rtask-restart-dispatched")
        let done = await recovered.record(requestID: "rtask-restart-done")
        XCTAssertEqual(queued?.state, .indeterminate)
        XCTAssertEqual(dispatched?.state, .indeterminate)
        XCTAssertTrue(queued?.detail.contains("restarted") == true)
        XCTAssertEqual(done?.state, .succeeded, "a terminal record survives a restart untouched")
        XCTAssertEqual(done?.resultDigest, "digest")

        // The recovery is persisted: a second reopen sees the same picture.
        let reopenedAgain = makeLedger(name)
        let queuedAgain = await reopenedAgain.record(requestID: "rtask-restart-queued")
        XCTAssertEqual(queuedAgain?.state, .indeterminate)
    }

    func testANewerSchemaMakesTheLedgerReadOnly() async throws {
        let url = ledgerURL("future.json")
        try Data(#"{"schema_version": 9, "payload": {"records": []}}"#.utf8).write(to: url)

        let ledger = makeLedger("future.json")
        let warning = await ledger.ledgerWarning()
        XCTAssertNotNil(warning, "a newer schema must warn")
        do {
            _ = try await begin(ledger)
            XCTFail("a read-only ledger must refuse new dispatches")
        } catch let error as MeshLedgerError {
            guard case .ledgerReadOnly = error else { return XCTFail("unexpected error \(error)") }
        }
    }
}
