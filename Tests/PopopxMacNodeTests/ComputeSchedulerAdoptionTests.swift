import XCTest
@testable import PopopxMacNode

/// P1-03 production adoption: `ComputeManager` hands its queued→running
/// transition to `EngineScheduler` when one is injected. These tests pin the
/// behavior-equivalence contract — same admission, same ceiling, same cancel
/// and cleanup road — plus the two things the scheduler adds: its records must
/// not lie about failed jobs, and the ceiling follows a profile switch.
final class ComputeSchedulerAdoptionTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-compute-sched-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: Harness

    private func makeScheduler(maximumConcurrency: Int = 2) -> EngineScheduler {
        EngineScheduler(
            maximumConcurrency: maximumConcurrency,
            maximumCost: 16,
            defaultTimeoutSeconds: 600,
            maximumRecords: 64
        )
    }

    private func manager(
        scheduler: EngineScheduler?,
        profile: ComputeProfile = .personalNode,
        model: (any ComputeModelGenerating)? = nil
    ) -> ComputeManager {
        ComputeManager(
            dependencies: ComputeDependencies(
                workspacesDirectory: base.appendingPathComponent("workspaces", isDirectory: true),
                ledgerURL: base.appendingPathComponent("ledger/compute.json"),
                signer: ComputeReceiptSigner(key: Data("test-key-0123456789".utf8)),
                model: model
            ),
            config: ComputeConfig(
                enabled: true,
                profile: profile,
                defaultRetention: .zeroRetention,
                allowLocalModel: true
            ),
            scheduler: scheduler
        )
    }

    private func request(taskID: String, worker: ComputeWorkerKind = .fileTask) -> ComputeJobRequest {
        ComputeJobRequest(
            taskID: taskID,
            worker: worker,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(
                prompt: "p",
                files: [ComputeSeedFile(name: "in.txt", text: "hello")]
            )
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

    private func schedulerRecord(for taskID: String, in scheduler: EngineScheduler) async -> SchedulerRecord? {
        await scheduler.records(limit: 100).last { $0.id.hasPrefix("\(taskID)#") }
    }

    private func workspaceChildren() -> [String] {
        let dir = base.appendingPathComponent("workspaces", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    // MARK: Execution road

    func testSchedulerBackedJobRunsTheWholeCleanupRoad() async throws {
        let scheduler = makeScheduler()
        let manager = manager(scheduler: scheduler)
        let report = await manager.submit(request(taskID: "job-1"))
        XCTAssertTrue(report.ok)

        let snap = await waitForSnapshot(manager) { snapshot in
            snapshot.jobs.contains { $0.taskID == "job-1" && $0.status == .completed }
        }
        XCTAssertNotNil(snap)
        XCTAssertEqual(snap?.erasures.first { $0.taskID == "job-1" }?.removed, true)
        XCTAssertTrue(workspaceChildren().isEmpty, "the cleanup road still erases the workspace")

        let slot = await schedulerRecord(for: "job-1", in: scheduler)
        XCTAssertEqual(slot?.state, .succeeded, "the scheduler slot settles when the cleanup road is done")
        XCTAssertEqual(slot?.attempts, 1)
    }

    func testTheSchedulerCeilingQueuesTheThirdJobAndCancelReachesIt() async throws {
        let scheduler = makeScheduler(maximumConcurrency: 2)
        let manager = manager(scheduler: scheduler, model: SlowModel(delay: 1.5))
        for id in ["busy-1", "busy-2", "queued-3"] {
            let report = await manager.submit(request(taskID: id, worker: .localModel))
            XCTAssertTrue(report.ok)
        }
        let busy = await waitForSnapshot(manager, timeout: 3) {
            $0.activeWorkspaces == 2 && $0.queuedJobs == 1
        }
        XCTAssertNotNil(busy, "two jobs must occupy the ceiling and the third must queue in the scheduler")
        let schedulerSnap = await scheduler.snapshot()
        XCTAssertEqual(schedulerSnap.runningCount, 2)
        XCTAssertEqual(schedulerSnap.queueDepth, 1)
        XCTAssertEqual(workspaceChildren().count, 3, "a queued job owns its workspace from admission on")

        let terminated = await manager.terminate(taskID: "queued-3")
        XCTAssertEqual(terminated.outcome, ComputeJobStatus.cancelled.rawValue)
        let slot = await schedulerRecord(for: "queued-3", in: scheduler)
        XCTAssertEqual(slot?.state, .cancelled, "a queued cancel must terminalize the scheduler slot too")

        let drained = await waitForSnapshot(manager, timeout: 10) {
            $0.activeWorkspaces == 0 && $0.queuedJobs == 0
        }
        XCTAssertNotNil(drained)
        XCTAssertTrue(workspaceChildren().isEmpty, "every terminal workspace is erased")
    }

    func testProfileRaiseLiftsTheSchedulerCeiling() async throws {
        let scheduler = makeScheduler(maximumConcurrency: 2)
        let manager = manager(scheduler: scheduler, model: SlowModel(delay: 1.5))
        await manager.apply(config: ComputeConfig(
            enabled: true,
            profile: .dedicatedWorker,
            defaultRetention: .zeroRetention,
            allowLocalModel: true
        ))
        for id in ["a-1", "a-2", "a-3"] {
            let report = await manager.submit(request(taskID: id, worker: .localModel))
            XCTAssertTrue(report.ok)
        }
        let active = await waitForSnapshot(manager, timeout: 3) {
            $0.activeWorkspaces == 3 && $0.queuedJobs == 0
        }
        XCTAssertNotNil(active, "the raised profile ceiling must admit all three jobs")
        let runningNow = await scheduler.snapshot().runningCount
        XCTAssertEqual(runningNow, 3)

        let drained = await waitForSnapshot(manager, timeout: 10) { $0.activeWorkspaces == 0 }
        XCTAssertNotNil(drained)
    }

    func testFailedJobIsFailedInTheSchedulerRecordNotSucceeded() async throws {
        let scheduler = makeScheduler(maximumConcurrency: 1)
        let manager = manager(scheduler: scheduler, model: FailingModel())
        let report = await manager.submit(request(taskID: "boom-1", worker: .localModel))
        XCTAssertTrue(report.ok)

        let snap = await waitForSnapshot(manager) { snapshot in
            snapshot.jobs.contains { $0.taskID == "boom-1" && $0.status == .failed }
        }
        XCTAssertNotNil(snap)
        let slot = await schedulerRecord(for: "boom-1", in: scheduler)
        XCTAssertEqual(slot?.state, .failed, "a failed compute job must not surface as a scheduler success")
        XCTAssertNotNil(slot?.lastError)
        XCTAssertTrue(workspaceChildren().isEmpty)
    }

    func testShutdownCancelsSchedulerSlots() async throws {
        let scheduler = makeScheduler(maximumConcurrency: 2)
        let manager = manager(scheduler: scheduler, model: SlowModel(delay: 3))
        for id in ["run-1", "run-2"] {
            _ = await manager.submit(request(taskID: id, worker: .localModel))
        }
        let active = await waitForSnapshot(manager, timeout: 3) { $0.activeWorkspaces == 2 }
        XCTAssertNotNil(active)

        await manager.shutdown()
        let stopped = await waitForSnapshot(manager) {
            $0.shuttingDown && $0.activeWorkspaces == 0 && $0.queuedJobs == 0
        }
        XCTAssertNotNil(stopped)
        for id in ["run-1", "run-2"] {
            let slot = await schedulerRecord(for: id, in: scheduler)
            XCTAssertEqual(slot?.state, .cancelled, "shutdown must terminalize the slot, not leave it running")
        }
        XCTAssertTrue(workspaceChildren().isEmpty)
    }

    // MARK: Scheduler limit adjustment

    func testUpdateLimitsAdmitsWaitingJobsImmediately() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 16)
        for id in ["limit-1", "limit-2"] {
            let submission = await scheduler.submit(SchedulerJob(id: id) {
                try await Task.sleep(nanoseconds: 400_000_000)
            })
            XCTAssertEqual(submission, .accepted(id: id))
        }
        var snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 1)
        XCTAssertEqual(snapshot.queueDepth, 1)

        await scheduler.updateLimits(maximumConcurrency: 2)
        snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 2, "raising the ceiling pumps the waiting job")
        XCTAssertEqual(snapshot.queueDepth, 0)
    }
}

// MARK: - Fakes

private struct SlowModel: ComputeModelGenerating {
    let delay: TimeInterval

    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        return "slow answer"
    }
}

private struct FailingModel: ComputeModelGenerating {
    struct ModelFailure: Error {}

    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        throw ModelFailure()
    }
}
