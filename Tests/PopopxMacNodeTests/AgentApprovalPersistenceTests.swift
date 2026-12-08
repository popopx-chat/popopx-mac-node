import Foundation
import SQLite3
import XCTest
@testable import PopopxMacNode

/// ROUND_P4_1/R3: the durable approval lifecycle. Every assertion below runs
/// the real gate against a real SQLite database in a temp directory — the
/// point is that a restart can never revive a pending approval or a one-time
/// receipt, and that the history survives even though the decision does not.
final class AgentApprovalPersistenceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-approval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var storeURL: URL { root.appendingPathComponent("agent-approvals.sqlite3") }

    private func makeRequest(
        id: String = "req-1",
        taskID: String? = "task-9",
        now: Date = Date(),
        expiresIn: TimeInterval = 300,
        parameterDigest: String = "digest-params",
        capabilityVersion: Int = 3
    ) -> AgentApprovalRequest {
        AgentApprovalRequest(
            id: id,
            taskID: taskID,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            toolID: "engine.mail.send",
            engine: EngineKind.shadowCos.rawValue,
            parameterDigest: parameterDigest,
            capabilityVersion: capabilityVersion,
            risk: .sensitive,
            sideEffect: .email,
            requestedAt: now,
            expiresAt: now.addingTimeInterval(expiresIn),
            reason: "sending mail"
        )
    }

    private func matchingContext() -> AgentApprovalContext {
        AgentApprovalContext(
            agentID: "agent.alpha",
            agentActive: true,
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            leaseActive: true,
            toolID: "engine.mail.send",
            engine: EngineKind.shadowCos.rawValue,
            parameterDigest: "digest-params",
            capabilityVersion: 3,
            risk: .sensitive,
            externalSideEffect: .email
        )
    }

    // MARK: Cross-restart invalidation

    func testPendingApprovalsDieAndReceiptsNeverReviveAcrossRestart() async throws {
        // Process 1: one approved request (receipt minted, not redeemed) and
        // one still-pending request.
        let storeA = AgentApprovalStore(url: storeURL)
        let gateA = AgentApprovalGate(store: storeA)
        let firstBoot = await gateA.boot()
        XCTAssertEqual(firstBoot, ApprovalBootInvalidationReport(pendingInvalidated: 0, receiptsInvalidated: 0))

        try await gateA.propose(makeRequest(id: "req-approved"))
        let receipt = try await gateA.decide(requestID: "req-approved", verb: "approved")
        XCTAssertNotNil(receipt)
        try await gateA.propose(makeRequest(id: "req-pending"))
        await storeA.close()

        // Process 2: the same database, a fresh gate.
        let storeB = AgentApprovalStore(url: storeURL)
        let gateB = AgentApprovalGate(store: storeB)
        let secondBoot = await gateB.boot()
        XCTAssertEqual(secondBoot?.pendingInvalidated, 1, "the leftover pending request must be invalidated")
        XCTAssertEqual(secondBoot?.receiptsInvalidated, 1, "the unconsumed receipt must be invalidated")

        // Nothing pending survives, and the old receipt is not redeemable: the
        // fresh process has no memory of either request.
        let pending = await gateB.pending()
        XCTAssertTrue(pending.isEmpty)
        do {
            try await gateB.redeem(requestID: "req-approved", context: matchingContext())
            XCTFail("a one-time receipt must never survive a restart")
        } catch let error as AgentApprovalError {
            guard case .unknownRequest = error else {
                return XCTFail("expected unknownRequest, got \(error)")
            }
        }

        // The persisted rows say what happened to them.
        let rows = await storeB.recentRequests(limit: 10)
        let approvedRow = rows.first { $0.id == "req-approved" }
        let pendingRow = rows.first { $0.id == "req-pending" }
        XCTAssertEqual(approvedRow?.state, .approved, "an approved decision stays recorded as approved")
        XCTAssertEqual(pendingRow?.state, .invalidated, "a leftover pending request is invalidated, not silently dropped")
        XCTAssertEqual(pendingRow?.invalidationReason, "process restart")
        XCTAssertNotNil(pendingRow?.invalidatedAt)
        let receiptRow = await storeB.receiptRow(id: try XCTUnwrap(receipt?.id))
        XCTAssertNotNil(receiptRow)
        XCTAssertNil(receiptRow?.consumedAt, "the receipt was never redeemed")
        XCTAssertNotNil(receiptRow?.invalidatedAt, "but the restart invalidated it")

        // A stale id is never re-admitted; a fresh id gets a fresh record and
        // a fresh receipt.
        do {
            try await gateB.propose(makeRequest(id: "req-approved"))
            XCTFail("id reuse across restarts must be refused")
        } catch let error as AgentApprovalError {
            guard case .duplicateRequest = error else {
                return XCTFail("expected duplicateRequest, got \(error)")
            }
        }
        try await gateB.propose(makeRequest(id: "req-approved-2"))
        let freshReceipt = try await gateB.decide(requestID: "req-approved-2", verb: "approved")
        let fresh = try XCTUnwrap(freshReceipt)
        XCTAssertNotEqual(fresh.id, receipt?.id, "a new approval must mint a new receipt")
        await storeB.close()
    }

    func testBootInvalidationIsAuditedOnDisk() async throws {
        let storeA = AgentApprovalStore(url: storeURL)
        let gateA = AgentApprovalGate(store: storeA)
        await gateA.boot()
        try await gateA.propose(makeRequest(id: "req-1"))
        await storeA.close()

        let storeB = AgentApprovalStore(url: storeURL)
        let gateB = AgentApprovalGate(store: storeB)
        let report = await gateB.boot()
        XCTAssertEqual(report?.pendingInvalidated, 1)

        let audit = await storeB.auditRows(limit: 50)
        XCTAssertTrue(
            audit.contains { $0.verb == "bootInvalidate" && $0.detail.contains("pending=1") },
            "the restart invalidation must be a durable audit row, saw \(audit.map { "\($0.verb)/\($0.detail)" })"
        )
        await storeB.close()
    }

    // MARK: History on disk

    func testHistoryRecordsTaskIDDigestVersionAndTimestamps() async throws {
        let store = AgentApprovalStore(url: storeURL)
        let gate = AgentApprovalGate(store: store)
        await gate.boot()
        let proposedAt = Date()
        try await gate.propose(makeRequest(
            id: "req-history",
            taskID: "task-77",
            now: proposedAt,
            parameterDigest: "digest-abc",
            capabilityVersion: 5))
        _ = try await gate.decide(requestID: "req-history", verb: "denied")

        let rows = await store.recentRequests(limit: 5)
        let row = try XCTUnwrap(rows.first { $0.id == "req-history" })
        XCTAssertEqual(row.taskID, "task-77")
        XCTAssertEqual(row.parameterDigest, "digest-abc")
        XCTAssertEqual(row.capabilityVersion, 5)
        XCTAssertEqual(row.state, .denied)
        XCTAssertEqual(row.decidedBy, "console")
        XCTAssertNotNil(row.decidedAt)
        XCTAssertEqual(row.requestedAt.timeIntervalSince1970,
                       proposedAt.timeIntervalSince1970, accuracy: 0.001)

        let audit = await store.auditRows(limit: 50)
        XCTAssertTrue(audit.contains { $0.verb == "propose" && $0.requestID == "req-history" })
        XCTAssertTrue(audit.contains { $0.verb == "decide" && $0.outcome == "denied" })
        await store.close()
    }

    func testRedemptionConsumptionIsPersisted() async throws {
        let store = AgentApprovalStore(url: storeURL)
        let gate = AgentApprovalGate(store: store)
        await gate.boot()
        try await gate.propose(makeRequest(id: "req-1"))
        let decided = try await gate.decide(requestID: "req-1", verb: "approved")
        let receipt = try XCTUnwrap(decided)

        try await gate.redeem(requestID: "req-1", context: matchingContext())

        let row = await store.receiptRow(id: receipt.id)
        XCTAssertNotNil(row?.consumedAt, "consumption must land on disk")
        let audit = await store.auditRows(limit: 50)
        XCTAssertTrue(audit.contains { $0.verb == "redeem" && $0.outcome == "ok" })
        await store.close()
    }

    // MARK: Custody

    func testDatabaseAndDirectoryAreOwnerOnly() async throws {
        let store = AgentApprovalStore(url: storeURL)
        let gate = AgentApprovalGate(store: store)
        await gate.boot()
        try await gate.propose(makeRequest(id: "req-1"))
        await store.close()

        var status = stat()
        XCTAssertEqual(lstat(storeURL.path, &status), 0)
        XCTAssertEqual(status.st_mode & 0o777, 0o600, "the approval ledger must be owner-only")
        var directory = stat()
        XCTAssertEqual(lstat(root.path, &directory), 0)
        XCTAssertEqual(directory.st_mode & 0o777, 0o700, "the enclosing directory must be owner-only")
    }

    func testSymlinkedDatabasePathIsRefused() async throws {
        let target = root.appendingPathComponent("elsewhere.sqlite3")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: storeURL, withDestinationURL: target)

        let store = AgentApprovalStore(url: storeURL)
        let writable = await store.isWritable
        XCTAssertFalse(writable, "a symlinked database path must not be trusted")
        let reason = await store.failureReason
        XCTAssertTrue(reason.contains("symbolic link"), "reason was \(reason)")

        // The gate fails closed rather than admitting an unrecorded request.
        let gate = AgentApprovalGate(store: store)
        do {
            try await gate.propose(makeRequest(id: "req-1"))
            XCTFail("proposing against an unhealthy store must refuse")
        } catch let error as AgentApprovalError {
            guard case .ledgerReadOnly = error else {
                return XCTFail("expected ledgerReadOnly, got \(error)")
            }
        }
        await store.close()
    }

    func testFutureSchemaRefusesWritesButKeepsReads() async throws {
        // Stamp a schema newer than this build, as a downgraded binary would
        // find it.
        try await {
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(storeURL.path, &handle), SQLITE_OK)
            defer { sqlite3_close(handle) }
            let sql = "PRAGMA user_version = \(AgentApprovalStore.schemaVersion + 1);"
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
            sqlite3_exec(handle, "CREATE TABLE approval_requests (id TEXT PRIMARY KEY);", nil, nil, nil)
        }()

        let store = AgentApprovalStore(url: storeURL)
        let writable = await store.isWritable
        XCTAssertFalse(writable)
        let rows = await store.recentRequests(limit: 5)
        XCTAssertTrue(rows.isEmpty, "reads stay available (empty here), writes are refused")
        await store.close()
    }
}
