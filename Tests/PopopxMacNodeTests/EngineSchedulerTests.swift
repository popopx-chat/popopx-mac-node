import XCTest
@testable import PopopxMacNode

/// P1-03: the scheduler is the可控 gate for every future agent task. These
/// tests exercise the state machine (pending/queued/running/waitingApproval and
/// the four terminal states), concurrency and cost budgets, priority order,
/// timeout, cooperative cancellation, retry backoff, approval, idempotency and
/// both shutdown modes — the list upprompt1207.md calls "必须支持".
final class EngineSchedulerTests: XCTestCase {
    private struct ProbeError: Error, CustomStringConvertible {
        let description: String
    }

    private enum WaitFailure: Error {
        case timeout
    }

    /// A latch the test opens when it wants blocked operations to finish.
    private actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            open = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private actor ExecutionLog {
        private var labels: [String] = []

        func record(_ label: String) {
            labels.append(label)
        }

        func entries() -> [String] { labels }
    }

    private actor AttemptCounter {
        private var count = 0

        func next() -> Int {
            count += 1
            return count
        }

        func value() -> Int { count }
    }

    private func waitFor(
        _ scheduler: EngineScheduler,
        id: String,
        state: SchedulerTaskState,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> SchedulerRecord {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let record = await scheduler.record(id), record.state == state {
                return record
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let current = await scheduler.record(id)?.state.rawValue ?? "missing"
        XCTFail("job \(id) did not reach \(state.rawValue); it is \(current)", file: file, line: line)
        throw WaitFailure.timeout
    }

    // MARK: Success, timing and records

    func testJobWithoutRetrySucceedsWithTiming() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 4)
        let submission = await scheduler.submit(SchedulerJob(id: "job-1") {})
        XCTAssertEqual(submission, .accepted(id: "job-1"))

        let record = try await waitFor(scheduler, id: "job-1", state: .succeeded)
        XCTAssertEqual(record.attempts, 1)
        XCTAssertNotNil(record.startedAt)
        XCTAssertNotNil(record.finishedAt)

        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.counts[.succeeded], 1)
        XCTAssertEqual(snapshot.runningCount, 0)
        XCTAssertEqual(snapshot.runningCost, 0)
        XCTAssertEqual(snapshot.queueDepth, 0)
    }

    func testEmptyIDIsRejected() async {
        let scheduler = EngineScheduler()
        let submission = await scheduler.submit(SchedulerJob(id: "   ") {})
        XCTAssertEqual(submission, .rejected(.emptyJobID))
        guard case let .rejected(error) = submission else {
            return XCTFail("expected a rejection, got \(submission)")
        }
        XCTAssertEqual(error.category, .userInput, "callers must branch on the taxonomy, not a string")
    }

    // MARK: Concurrency and priority

    func testConcurrencyLimitQueuesExtraJobs() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        let gate = Gate()
        let log = ExecutionLog()

        _ = await scheduler.submit(SchedulerJob(id: "a") {
            await log.record("a")
            await gate.hold()
        })
        _ = try await waitFor(scheduler, id: "a", state: .running)

        _ = await scheduler.submit(SchedulerJob(id: "b") {
            await log.record("b")
        })
        _ = try await waitFor(scheduler, id: "b", state: .queued)
        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 1)
        XCTAssertEqual(snapshot.queueDepth, 1)

        await gate.release()
        _ = try await waitFor(scheduler, id: "b", state: .succeeded)
        let entries = await log.entries()
        XCTAssertEqual(entries, ["a", "b"])
    }

    func testPriorityRunsHighBeforeLow() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 8)
        let gate = Gate()
        let log = ExecutionLog()

        _ = await scheduler.submit(SchedulerJob(id: "blocker") {
            await log.record("blocker")
            await gate.hold()
        })
        _ = try await waitFor(scheduler, id: "blocker", state: .running)

        _ = await scheduler.submit(SchedulerJob(id: "low", priority: .low) {
            await log.record("low")
        })
        _ = await scheduler.submit(SchedulerJob(id: "normal", priority: .normal) {
            await log.record("normal")
        })
        _ = await scheduler.submit(SchedulerJob(id: "high", priority: .high) {
            await log.record("high")
        })
        _ = try await waitFor(scheduler, id: "low", state: .queued)

        await gate.release()
        _ = try await waitFor(scheduler, id: "high", state: .succeeded)
        _ = try await waitFor(scheduler, id: "normal", state: .succeeded)
        _ = try await waitFor(scheduler, id: "low", state: .succeeded)

        let entries = await log.entries()
        XCTAssertEqual(entries, ["blocker", "high", "normal", "low"])
    }

    // MARK: Timeout and cancellation

    func testTimeoutMarksTimedOutAndFreesBudget() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        _ = await scheduler.submit(SchedulerJob(id: "slow", timeoutSeconds: 0.05) {
            try await Task.sleep(for: .seconds(5))
        })

        let record = try await waitFor(scheduler, id: "slow", state: .timedOut, timeout: 3)
        XCTAssertTrue(record.lastError?.contains("timed out") ?? false)
        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 0)
        XCTAssertEqual(snapshot.runningCost, 0)
    }

    func testCancelStopsRunningOperation() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        _ = await scheduler.submit(SchedulerJob(id: "long") {
            try await Task.sleep(for: .seconds(5))
        })
        _ = try await waitFor(scheduler, id: "long", state: .running)

        let cancelled = await scheduler.cancel("long")
        XCTAssertTrue(cancelled)
        _ = try await waitFor(scheduler, id: "long", state: .cancelled, timeout: 3)

        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 0)
        XCTAssertEqual(snapshot.runningCost, 0)
        let again = await scheduler.cancel("long")
        XCTAssertFalse(again, "terminal jobs cannot be cancelled twice")
    }

    // MARK: Retry

    func testRetryWithBackoffSucceedsOnThirdAttempt() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        let counter = AttemptCounter()
        let policy = SchedulerRetryPolicy(maximumAttempts: 3, baseDelaySeconds: 0.02, maximumDelaySeconds: 0.05)

        _ = await scheduler.submit(SchedulerJob(id: "flaky", retry: policy) {
            let attempt = await counter.next()
            if attempt < 3 { throw ProbeError(description: "transient \(attempt)") }
        })

        let record = try await waitFor(scheduler, id: "flaky", state: .succeeded, timeout: 5)
        XCTAssertEqual(record.attempts, 3)
        let executions = await counter.value()
        XCTAssertEqual(executions, 3)
        let elapsed = record.finishedAt!.timeIntervalSince(record.submittedAt)
        XCTAssertGreaterThanOrEqual(elapsed, 0.03, "two backoffs (20 ms + 40 ms) must have elapsed")
    }

    func testRetryExhaustionEndsFailed() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        let counter = AttemptCounter()
        let policy = SchedulerRetryPolicy(maximumAttempts: 2, baseDelaySeconds: 0.005, maximumDelaySeconds: 0.01)

        _ = await scheduler.submit(SchedulerJob(id: "doomed", retry: policy) {
            _ = await counter.next()
            throw ProbeError(description: "always")
        })

        let record = try await waitFor(scheduler, id: "doomed", state: .failed)
        XCTAssertEqual(record.attempts, 2)
        XCTAssertNotNil(record.lastError)
        let executions = await counter.value()
        XCTAssertEqual(executions, 2)
    }

    // MARK: Approval

    func testApprovalGateHoldsUntilApproved() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 4)
        let log = ExecutionLog()

        _ = await scheduler.submit(SchedulerJob(id: "gated", requiresApproval: true) {
            await log.record("ran")
        })
        _ = try await waitFor(scheduler, id: "gated", state: .waitingApproval)
        var entries = await log.entries()
        XCTAssertEqual(entries, [], "an unapproved job must not run")

        let approved = await scheduler.approve("gated")
        XCTAssertTrue(approved)
        _ = try await waitFor(scheduler, id: "gated", state: .succeeded)
        entries = await log.entries()
        XCTAssertEqual(entries, ["ran"])
    }

    func testRejectionCancelsWithoutRunning() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 4)
        let log = ExecutionLog()

        _ = await scheduler.submit(SchedulerJob(id: "gated", requiresApproval: true) {
            await log.record("ran")
        })
        _ = try await waitFor(scheduler, id: "gated", state: .waitingApproval)

        let rejected = await scheduler.reject("gated", reason: "not now")
        XCTAssertTrue(rejected)
        let record = try await waitFor(scheduler, id: "gated", state: .cancelled)
        XCTAssertEqual(record.lastError, "rejected: not now")
        let entries = await log.entries()
        XCTAssertEqual(entries, [])
        let approvedAfterwards = await scheduler.approve("gated")
        XCTAssertFalse(approvedAfterwards)
    }

    // MARK: Idempotency

    func testIdempotencyKeyDeduplicatesAndDuplicateIDIsRejected() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 8)
        let gate = Gate()
        let log = ExecutionLog()

        let first = await scheduler.submit(SchedulerJob(id: "one", idempotencyKey: "key-1") {
            await log.record("one")
            await gate.hold()
        })
        XCTAssertEqual(first, .accepted(id: "one"))

        let second = await scheduler.submit(SchedulerJob(id: "two", idempotencyKey: "key-1") {
            await log.record("two")
        })
        XCTAssertEqual(second, .deduplicated(id: "one"), "a live idempotency key must not run twice")

        let duplicateID = await scheduler.submit(SchedulerJob(id: "one") {})
        XCTAssertEqual(duplicateID, .duplicate(id: "one"))

        await gate.release()
        _ = try await waitFor(scheduler, id: "one", state: .succeeded)

        let afterSuccess = await scheduler.submit(SchedulerJob(id: "three", idempotencyKey: "key-1") {
            await log.record("three")
        })
        XCTAssertEqual(afterSuccess, .deduplicated(id: "one"), "a succeeded key is still a duplicate")

        let entries = await log.entries()
        XCTAssertEqual(entries, ["one"])
    }

    func testFailedIdempotencyKeyMayBeSubmittedAgain() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 8)
        _ = await scheduler.submit(SchedulerJob(id: "first", idempotencyKey: "retry-key") {
            throw ProbeError(description: "first attempt failed")
        })
        _ = try await waitFor(scheduler, id: "first", state: .failed)

        let retry = await scheduler.submit(SchedulerJob(id: "second", idempotencyKey: "retry-key") {})
        XCTAssertEqual(retry, .accepted(id: "second"))
        _ = try await waitFor(scheduler, id: "second", state: .succeeded)
    }

    // MARK: Cost budget

    func testCostBudgetHoldsSecondJobPending() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 4, maximumCost: 2)
        let gate = Gate()

        _ = await scheduler.submit(SchedulerJob(id: "big-1", cost: 2) {
            await gate.hold()
        })
        _ = try await waitFor(scheduler, id: "big-1", state: .running)

        _ = await scheduler.submit(SchedulerJob(id: "big-2", cost: 2) {})
        try await Task.sleep(for: .milliseconds(100))
        let heldState = await scheduler.record("big-2")?.state
        XCTAssertEqual(heldState, .pending, "no budget means pending, not queued")
        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.queueDepth, 1)
        XCTAssertEqual(snapshot.runningCost, 2)

        await gate.release()
        _ = try await waitFor(scheduler, id: "big-2", state: .succeeded)
    }

    // MARK: Shutdown

    func testShutdownCancelQueuedLetsRunningFinish() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        let gate = Gate()
        let log = ExecutionLog()

        _ = await scheduler.submit(SchedulerJob(id: "running") {
            await log.record("running")
            await gate.hold()
        })
        _ = try await waitFor(scheduler, id: "running", state: .running)

        _ = await scheduler.submit(SchedulerJob(id: "queued") {
            await log.record("queued")
        })
        _ = try await waitFor(scheduler, id: "queued", state: .queued)

        await scheduler.shutdown(.cancelQueued)
        _ = try await waitFor(scheduler, id: "queued", state: .cancelled)
        let snapshot = await scheduler.snapshot()
        XCTAssertFalse(snapshot.acceptingJobs)
        XCTAssertEqual(snapshot.runningCount, 1)

        let refused = await scheduler.submit(SchedulerJob(id: "late") {})
        XCTAssertEqual(refused, .rejected(.shuttingDown))

        await gate.release()
        _ = try await waitFor(scheduler, id: "running", state: .succeeded)
        let entries = await log.entries()
        XCTAssertEqual(entries, ["running"])
    }

    func testShutdownDrainWaitsForCompletionAndRefusesNewJobs() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        _ = await scheduler.submit(SchedulerJob(id: "work") {
            try await Task.sleep(for: .milliseconds(50))
        })
        await scheduler.shutdown(.drain)

        let record = await scheduler.record("work")
        XCTAssertEqual(record?.state, .succeeded, "drain must return only after the job finished")
        let snapshot = await scheduler.snapshot()
        XCTAssertFalse(snapshot.acceptingJobs)

        let refused = await scheduler.submit(SchedulerJob(id: "late") {})
        XCTAssertEqual(refused, .rejected(.shuttingDown))
    }

    func testShutdownCancelAllCancelsRunningJob() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 1, maximumCost: 4)
        _ = await scheduler.submit(SchedulerJob(id: "running") {
            try await Task.sleep(for: .seconds(5))
        })
        _ = try await waitFor(scheduler, id: "running", state: .running)

        await scheduler.shutdown(.cancelAll)
        let record = try await waitFor(scheduler, id: "running", state: .cancelled)
        XCTAssertEqual(record.lastError, "cancelled by shutdown")
        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 0)
        XCTAssertEqual(snapshot.runningCost, 0)
    }

    // MARK: Snapshot and record ring

    func testSnapshotAndRecordsReflectOutcomes() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 8)
        _ = await scheduler.submit(SchedulerJob(id: "s1") {})
        _ = await scheduler.submit(SchedulerJob(id: "f1") {
            throw ProbeError(description: "boom")
        })
        _ = await scheduler.submit(SchedulerJob(id: "s2") {})
        _ = try await waitFor(scheduler, id: "s1", state: .succeeded)
        _ = try await waitFor(scheduler, id: "f1", state: .failed)
        _ = try await waitFor(scheduler, id: "s2", state: .succeeded)

        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.counts[.succeeded], 2)
        XCTAssertEqual(snapshot.counts[.failed], 1)
        XCTAssertEqual(snapshot.queueDepth, 0)

        let records = await scheduler.records(limit: 10)
        XCTAssertEqual(records.map(\.id), ["s1", "f1", "s2"], "records are oldest first")
        let missing = await scheduler.record("nope")
        XCTAssertNil(missing)
    }
}
