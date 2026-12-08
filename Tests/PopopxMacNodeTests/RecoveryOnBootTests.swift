import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-08/F04 + F05: what the two stores do with a previous process's
/// leftovers. Both resolutions are opt-in flags; these gates pin the flag-on
/// behaviour (the honest record) and the flag-off behaviour (the raw ledger).
final class RecoveryOnBootTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var tasksURL: URL { root.appendingPathComponent("agent-tasks.json") }
    private var dedupURL: URL { root.appendingPathComponent("agent-idempotency.json") }

    // MARK: - F05: orphaned task reconciliation

    func testReconcileOnBootClosesOrphanedTasks() async throws {
        let store = AgentTaskStore(ledgerURL: tasksURL)
        let task = try await store.create(
            requestID: "req-1", agentID: "agent", toolID: "tool",
            engine: nil, leaseID: "lease")
        _ = try await store.transition(id: task.id, to: .queued)
        _ = try await store.transition(id: task.id, to: .running)

        let reopened = AgentTaskStore(ledgerURL: tasksURL, reconcileOnBoot: true)
        let reconciled = await reopened.reconciledOnBootCount()
        XCTAssertEqual(reconciled, 1)
        let record = await reopened.task(task.id)
        XCTAssertEqual(record?.state, .failed)
        XCTAssertNotNil(record?.finishedAt)
        XCTAssertTrue(record?.failureReason?.contains("进程重启") == true,
                      "the failure reason must say why: \(record?.failureReason ?? "nil")")
        XCTAssertEqual(record?.progress.last?.state, .failed)
        XCTAssertEqual(record?.progress.last?.note, "reconciled on boot")

        // The resolution is persisted, not an in-memory view.
        let third = AgentTaskStore(ledgerURL: tasksURL)
        let settled = await third.task(task.id)
        XCTAssertEqual(settled?.state, .failed)
    }

    func testReconcileOnBootLeavesTerminalTasksAlone() async throws {
        let store = AgentTaskStore(ledgerURL: tasksURL)
        let task = try await store.create(
            requestID: "req-1", agentID: "agent", toolID: "tool",
            engine: nil, leaseID: "lease")
        _ = try await store.transition(id: task.id, to: .queued)
        _ = try await store.transition(id: task.id, to: .running)
        _ = try await store.transition(id: task.id, to: .succeeded)

        let reopened = AgentTaskStore(ledgerURL: tasksURL, reconcileOnBoot: true)
        let reconciled = await reopened.reconciledOnBootCount()
        XCTAssertEqual(reconciled, 0, "a settled task must never be rewritten")
        let record = await reopened.task(task.id)
        XCTAssertEqual(record?.state, .succeeded)
    }

    func testReconcileFlagOffKeepsTheRawLedger() async throws {
        let store = AgentTaskStore(ledgerURL: tasksURL)
        let task = try await store.create(
            requestID: "req-1", agentID: "agent", toolID: "tool",
            engine: nil, leaseID: "lease")
        _ = try await store.transition(id: task.id, to: .queued)
        _ = try await store.transition(id: task.id, to: .running)

        let reopened = AgentTaskStore(ledgerURL: tasksURL)
        let record = await reopened.task(task.id)
        XCTAssertEqual(record?.state, .running,
                       "without the flag the library must not rewrite the ledger")
        let count = await reopened.reconciledOnBootCount()
        XCTAssertEqual(count, 0)
    }

    // MARK: - F04: interrupted in-flight submissions

    private func beginKeyed(
        _ store: DeduplicationStore,
        key: String,
        digest: String,
        sideEffect: ExternalSideEffectKind
    ) async throws -> DeduplicationBegin {
        try await store.begin(
            key: IdempotencyKey(key)!,
            requestDigest: digest,
            executionID: "exec-\(UUID().uuidString)",
            agentID: "agent",
            toolID: "tool",
            sideEffect: sideEffect)
    }

    func testRecoveredInFlightIsClosedAsOutcomeUnknown() async throws {
        let first = DeduplicationStore(ledgerURL: dedupURL)
        let begun = try await beginKeyed(first, key: "mail-1", digest: "digest-1", sideEffect: .email)
        guard case .fresh(attempt: 1) = begun else {
            return XCTFail("expected a fresh begin, got \(begun)")
        }

        let reopened = DeduplicationStore(ledgerURL: dedupURL, recoverInterruptedInFlight: true)
        let recovered = await reopened.recoveredInFlightCount()
        XCTAssertEqual(recovered, 1)
        let receipt = await reopened.receipt(forKey: "mail-1")
        XCTAssertEqual(receipt?.state, .failed)
        XCTAssertTrue(receipt?.detail.contains("结果未知") == true,
                      "the receipt must say the outcome is unknown: \(receipt?.detail ?? "nil")")

        // Unsafe replay is now refused by name, not attempted twice.
        let replay = try await beginKeyed(reopened, key: "mail-1", digest: "digest-1", sideEffect: .email)
        guard case .duplicateFailedRefused = replay else {
            return XCTFail("an unsafe replay must be refused, got \(replay)")
        }
    }

    func testRecoveredInFlightForSafeWorkMayRetry() async throws {
        let first = DeduplicationStore(ledgerURL: dedupURL)
        _ = try await beginKeyed(first, key: "sync-1", digest: "digest-1", sideEffect: .none)

        let reopened = DeduplicationStore(ledgerURL: dedupURL, recoverInterruptedInFlight: true)
        let recovered = await reopened.recoveredInFlightCount()
        XCTAssertEqual(recovered, 1)
        let replay = try await beginKeyed(reopened, key: "sync-1", digest: "digest-1", sideEffect: .none)
        guard case .fresh(attempt: 2) = replay else {
            return XCTFail("safe work may retry after recovery, got \(replay)")
        }
    }

    func testRecoveryFlagOffKeepsTheInFlightClaim() async throws {
        let first = DeduplicationStore(ledgerURL: dedupURL)
        _ = try await beginKeyed(first, key: "mail-1", digest: "digest-1", sideEffect: .email)

        let reopened = DeduplicationStore(ledgerURL: dedupURL)
        let recovered = await reopened.recoveredInFlightCount()
        XCTAssertEqual(recovered, 0)
        let replay = try await beginKeyed(reopened, key: "mail-1", digest: "digest-1", sideEffect: .email)
        guard case .duplicateInFlight = replay else {
            return XCTFail("without the flag the entry still reads in-flight, got \(replay)")
        }
    }
}
