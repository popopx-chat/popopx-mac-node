import XCTest
@testable import PopopxMacNode

/// P1-08 graceful shutdown and crash recovery: the scheduler refuses work once
/// shutdown begins, the in-flight journal records admitted jobs and is cleared
/// by clean finalize, a crash leaves rows the next boot classifies (never
/// replays), and the daemon stop path escalates SIGTERM→SIGKILL only when SIGTERM
/// is ignored.
final class ComputeShutdownRecoveryTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-shutdown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: Helpers

    private var journalURL: URL {
        base.appendingPathComponent("ledger/inflight.json")
    }

    private func journalLoad() throws -> ComputeJobJournalLoad {
        try FileComputeJobJournal(url: journalURL).load()
    }

    private func makeManager(
        model: (any ComputeModelGenerating)? = nil,
        automation: (any ComputeAutomationExecuting)? = nil,
        profile: ComputeProfile = .personalNode
    ) -> ComputeManager {
        ComputeManager(
            dependencies: ComputeDependencies(
                workspacesDirectory: base.appendingPathComponent("workspaces", isDirectory: true),
                ledgerURL: base.appendingPathComponent("ledger/compute.json"),
                signer: ComputeReceiptSigner(key: Data("test-key-0123456789".utf8)),
                model: model,
                automation: automation,
                loadProvider: { ComputeDependencies.neutralLoad }
            ),
            config: ComputeConfig(
                enabled: true,
                profile: profile,
                defaultRetention: .zeroRetention,
                allowLocalModel: true
            )
        )
    }

    private func modelRequest(_ taskID: String) -> ComputeJobRequest {
        ComputeJobRequest(
            taskID: taskID,
            worker: .localModel,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "x")
        )
    }

    private func fileRequest(_ taskID: String) -> ComputeJobRequest {
        ComputeJobRequest(
            taskID: taskID,
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "x", files: [ComputeSeedFile(name: "a.txt", text: "hello")])
        )
    }

    private func automationRequest(_ taskID: String) -> ComputeJobRequest {
        ComputeJobRequest(
            taskID: taskID,
            worker: .automation,
            retention: .zeroRetention,
            permissions: .readOnly,
            payload: ComputeJobPayload(automationServer: "server", automationTool: "tool")
        )
    }

    private func waitForSnapshot(
        _ manager: ComputeManager,
        timeout: TimeInterval = 5,
        _ predicate: (ComputeSnapshot) -> Bool
    ) async -> ComputeSnapshot? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snap = await manager.snapshot(load: ComputeDependencies.neutralLoad)
            if predicate(snap) { return snap }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return nil
    }

    private func workspaceChildren() -> [String] {
        let dir = base.appendingPathComponent("workspaces", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    // MARK: Journal tracks live jobs

    func testJournalTracksPhasesAndTerminalJobsLeaveNoRows() async throws {
        let manager = makeManager(model: HangingModel())
        let quick = await manager.submit(fileRequest("quick-1"))
        XCTAssertTrue(quick.ok)
        // personalNode allows two concurrent workspaces: two running, one queued.
        for id in ["run-1", "run-2", "queued-3"] {
            let report = await manager.submit(modelRequest(id))
            XCTAssertTrue(report.ok, "\(id): \(report.detail)")
        }
        _ = await waitForSnapshot(manager) { snap in
            snap.jobs.first { $0.taskID == "queued-3" }?.status == .queued
        }

        let entries = try journalLoad().state.entries
        XCTAssertEqual(entries.filter { $0.phase == .running }.count, 2, "\(entries)")
        XCTAssertEqual(entries.filter { $0.phase == .queued }.count, 1, "\(entries)")
        XCTAssertEqual(entries.first { $0.taskID == "run-1" }?.worker, "local_model")
        XCTAssertFalse(
            entries.contains { $0.taskID == "quick-1" },
            "a terminal job must not leave a journal row"
        )

        await manager.shutdown()
        XCTAssertTrue(try journalLoad().state.entries.isEmpty, "a clean stop leaves no rows")
    }

    func testShutdownStopsAdmissionAndCancelsUnderPolicy() async throws {
        let manager = makeManager(model: HangingModel())
        for id in ["job-a", "job-b", "job-c"] {
            let accepted = await manager.submit(modelRequest(id))
            XCTAssertTrue(accepted.ok, "\(id): \(accepted.detail)")
        }

        await manager.shutdown()
        await manager.shutdown() // idempotent: nothing left to cancel

        let snapshot = await manager.snapshot(load: ComputeDependencies.neutralLoad)
        XCTAssertTrue(snapshot.shuttingDown)
        XCTAssertTrue(snapshot.jobs.allSatisfy { !$0.status.isActive }, "every job is terminal")
        XCTAssertEqual(snapshot.jobs.filter { $0.status == .cancelled }.count, 3)
        XCTAssertTrue(snapshot.activeWorkspaces == 0)

        let refused = await manager.submit(modelRequest("job-d"))
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.detail.contains("关闭"), refused.detail)
        XCTAssertNil(try journalLoad().state.entries.first { $0.taskID == "job-d" })
    }

    // MARK: Crash recovery

    func testCrashJournalIsClassifiedAtNextStartAndNeverReplayed() async throws {
        let first = makeManager(model: HangingModel())
        for id in ["run-1", "run-2", "queued-3"] {
            let accepted = await first.submit(modelRequest(id))
            XCTAssertTrue(accepted.ok, "\(id): \(accepted.detail)")
        }

        // Simulated crash: `first` is abandoned without shutdown; its rows stay.
        let before = try journalLoad().state.entries
        XCTAssertEqual(before.filter { $0.phase == .running }.count, 2)
        XCTAssertEqual(before.filter { $0.phase == .queued }.count, 1)
        XCTAssertFalse(workspaceChildren().isEmpty)

        let second = makeManager(model: HangingModel())
        let receipts = await second.start()
        let maybeReport = await second.lastRecovery()
        let report = try XCTUnwrap(maybeReport)
        XCTAssertEqual(report.entries.count, 3)
        XCTAssertEqual(report.resumableCount, 1)
        XCTAssertEqual(report.needsConfirmationCount, 2)
        XCTAssertEqual(report.replayForbiddenCount, 0)
        XCTAssertEqual(
            report.entries.first { $0.taskID == "queued-3" }?.classification,
            .resumable,
            "a job that never started has no side effects to replay"
        )
        XCTAssertEqual(
            report.entries.first { $0.taskID == "run-1" }?.classification,
            .needsConfirmation
        )
        XCTAssertEqual(report.policy, ComputeRecoveryReport.policyText)
        XCTAssertTrue(report.policy.contains("不自动重放") || report.policy.contains("nothing is replayed"))

        XCTAssertTrue(try journalLoad().state.entries.isEmpty, "the check consumes the journal")
        XCTAssertTrue(receipts.allSatisfy { $0.removed }, "leftover workspaces are erased, not kept")
        XCTAssertTrue(workspaceChildren().isEmpty)

        let snapshot = await second.snapshot(load: ComputeDependencies.neutralLoad)
        XCTAssertEqual(snapshot.recovery, report, "the compute card carries the report")

        // A clean third start has nothing to report.
        let third = makeManager()
        await third.start()
        let empty = await third.lastRecovery()
        XCTAssertNil(empty)

        await first.shutdown()
        await second.shutdown()
    }

    func testRunningAutomationJobIsForbiddenFromReplay() async throws {
        let automation = HangingAutomation()
        let first = makeManager(automation: automation, profile: .dedicatedWorker)
        let accepted = await first.submit(automationRequest("auto-1"))
        XCTAssertTrue(accepted.ok, accepted.detail)

        let second = makeManager(automation: automation, profile: .dedicatedWorker)
        await second.start()
        let maybeReport = await second.lastRecovery()
        let report = try XCTUnwrap(maybeReport)
        XCTAssertEqual(report.replayForbiddenCount, 1)
        XCTAssertEqual(report.entries.first?.classification, .replayForbidden)
        XCTAssertEqual(report.entries.first?.worker, "automation")

        await first.shutdown()
        await second.shutdown()
    }

    // MARK: Journal on-disk discipline

    func testCorruptJournalIsQuarantinedWithItsBytesIntact() async throws {
        try FileManager.default.createDirectory(
            at: journalURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let garbage = Data("not a journal".utf8)
        try garbage.write(to: journalURL)

        let manager = makeManager()
        let status = await manager.journalStatus()
        XCTAssertFalse(status.warning.isEmpty, "corruption is reported, not ignored")
        XCTAssertFalse(status.readOnly)

        let siblings = try FileManager.default.contentsOfDirectory(
            atPath: journalURL.deletingLastPathComponent().path
        )
        let quarantined = siblings.filter { $0.hasPrefix("inflight.json.corrupt-") }
        XCTAssertEqual(quarantined.count, 1, "\(siblings)")
        let preserved = try Data(contentsOf: journalURL.deletingLastPathComponent()
            .appendingPathComponent(quarantined[0]))
        XCTAssertEqual(preserved, garbage, "the original bytes are preserved")

        // The manager keeps working and can journal again.
        let accepted = await manager.submit(fileRequest("after-corrupt"))
        XCTAssertTrue(accepted.ok)
        _ = await waitForSnapshot(manager) { $0.jobs.first?.status == .completed }
        await manager.shutdown()
        XCTAssertTrue(try journalLoad().state.entries.isEmpty)
    }

    func testNewerJournalSchemaIsReadOnlyAndNeverOverwritten() async throws {
        try FileManager.default.createDirectory(
            at: journalURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let newer = Data(#"{"schema_version": 9}"#.utf8)
        try newer.write(to: journalURL)

        let manager = makeManager()
        let status = await manager.journalStatus()
        XCTAssertTrue(status.readOnly, "a newer schema must not be downgraded")
        XCTAssertFalse(status.warning.isEmpty)

        let accepted = await manager.submit(fileRequest("still-runs"))
        XCTAssertTrue(accepted.ok, "journal loss degrades evidence, not the scheduler")
        _ = await waitForSnapshot(manager) { $0.jobs.first?.status == .completed }

        let failures = await manager.journalStatus().failures
        XCTAssertGreaterThan(failures, 0, "refused journal writes are counted")

        let untouched = try Data(contentsOf: journalURL)
        XCTAssertEqual(untouched, newer, "the newer file is never overwritten")
        await manager.shutdown()
    }

    // MARK: Daemon stop contract

    func testGracefulProcessStopEscalatesOnlyWhenSigtermIsIgnored() async throws {
        let responsive = Process()
        responsive.executableURL = URL(fileURLWithPath: "/bin/sh")
        responsive.arguments = ["-c", "exec sleep 30"]
        try responsive.run()
        let startedAt = Date()
        let escalated = await GracefulProcessStop.terminate(responsive, graceSeconds: 2)
        XCTAssertFalse(escalated, "a cooperative process dies on SIGTERM")
        XCTAssertFalse(responsive.isRunning)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)

        // An ignored disposition survives exec, so this shell's sleep ignores TERM.
        let stubborn = Process()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; exec sleep 30"]
        try stubborn.run()
        // Let the shell install the trap before any signal can arrive; a stop of a
        // real daemon always comes long after it started.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(stubborn.isRunning)
        let startedAt2 = Date()
        let forced = await GracefulProcessStop.terminate(stubborn, graceSeconds: 0.5)
        XCTAssertTrue(forced, "SIGTERM ignored must escalate to SIGKILL")
        XCTAssertFalse(stubborn.isRunning)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt2), 5, "the stop stays bounded")
    }
}

// MARK: - Fakes

private struct HangingModel: ComputeModelGenerating {
    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return "late answer"
    }
}

private actor HangingAutomation: ComputeAutomationExecuting {
    func isReadOnly(server: String, tool: String) async -> Bool { true }

    func execute(server: String, tool: String, arguments: [String: JSONValue]) async throws -> String {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return "late tool result"
    }
}
