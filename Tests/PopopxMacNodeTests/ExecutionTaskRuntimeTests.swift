import XCTest
@testable import PopopxMacNode

/// Sprint 2 (P1): the unified execution task state machine — legal
/// transitions only, gate progression, cancellation propagation, deadlines,
/// admission refusal, and restart reconciliation.
final class ExecutionTaskRuntimeTests: XCTestCase {
    // MARK: Harness

    private final class ManualClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date = Date(timeIntervalSince1970: 1_000_000)) { self.now = now }
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-exec-runtime-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    // MARK: Graph

    func testTransitionGraphHasNoTerminalExitsAndNoDeadEnds() {
        for state in ExecutionTaskState.allCases {
            if state.isTerminal {
                XCTAssertEqual(ExecutionTaskState.allowedNext(after: state), [])
            } else {
                XCTAssertFalse(
                    ExecutionTaskState.allowedNext(after: state).isEmpty,
                    "\(state.rawValue) has no legal exit"
                )
            }
        }
        XCTAssertTrue(ExecutionTaskState.cancelling.mayTransition(to: .cancelled))
        XCTAssertFalse(ExecutionTaskState.completed.mayTransition(to: .running))
        XCTAssertFalse(ExecutionTaskState.expired.mayTransition(to: .ready))
    }

    // MARK: Gates and run

    func testGatesProgressInCanonicalOrderToReadyAndCompletion() async throws {
        let runtime = ExecutionTaskRuntime()
        let task = try await runtime.submit(
            subject: "unit",
            gates: [.approval, .identity],
            timeoutSeconds: 300
        )
        XCTAssertEqual(task.state, .awaitingIdentity)
        XCTAssertEqual(task.gates, [.identity, .approval], "gates are canonical, not caller-ordered")

        let afterIdentity = try await runtime.satisfy(.identity, id: task.id)
        XCTAssertEqual(afterIdentity.state, .awaitingApproval)
        XCTAssertEqual(afterIdentity.satisfied, [.identity])

        let ready = try await runtime.satisfy(.approval, id: task.id)
        XCTAssertEqual(ready.state, .ready)

        let final = try await runtime.start(id: task.id) { .completed(note: "done") }
        XCTAssertEqual(final.state, .completed)
        XCTAssertNotNil(final.startedAt)
        XCTAssertNotNil(final.finishedAt)
        let visited = final.progress.map(\.state)
        XCTAssertTrue(visited.contains(.queued))
        XCTAssertTrue(visited.contains(.running))
        XCTAssertEqual(visited.last, .completed)
    }

    func testSatisfyingTheWrongGateIsTyped() async throws {
        let runtime = ExecutionTaskRuntime()
        let task = try await runtime.submit(subject: "unit", gates: [.identity, .authorization])
        do {
            _ = try await runtime.satisfy(.authorization, id: task.id)
            XCTFail("authorization cannot be satisfied before identity")
        } catch let error as ExecutionTaskError {
            guard case let .gateNotExpected(gate, state) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(gate, "authorization")
            XCTAssertEqual(state, "awaitingIdentity")
        }
    }

    func testStartBeforeReadyIsTyped() async throws {
        let runtime = ExecutionTaskRuntime()
        let task = try await runtime.submit(subject: "unit", gates: [.identity])
        do {
            _ = try await runtime.start(id: task.id) { .completed(note: "never") }
            XCTFail("a gated task must not start")
        } catch let error as ExecutionTaskError {
            guard case let .notReady(_, state) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(state, .awaitingIdentity)
        }
    }

    // MARK: Cancellation propagation

    func testCancelReachesTheRunningOperationAndSettlesCancelled() async throws {
        let runtime = ExecutionTaskRuntime()
        let task = try await runtime.submit(subject: "run", timeoutSeconds: 300)
        let counter = RuntimeCounter()

        async let running = runtime.start(id: task.id) {
            while !Task.isCancelled {
                await counter.noteTick()
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return .completed(note: "finished despite cancellation")
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        let cancelled = try await runtime.cancel(id: task.id, reason: "owner pressed stop")
        XCTAssertEqual(cancelled.state, .cancelling)
        let final = try await running
        XCTAssertEqual(final.state, .cancelled, "a cancelled run never reads completed")
        XCTAssertEqual(final.cancelReason, "owner pressed stop")
        let ticks = await counter.ticks
        XCTAssertGreaterThan(ticks, 0, "the operation actually ran and observed cancellation")
    }

    func testCancelBeforeRunningSettlesImmediately() async throws {
        let runtime = ExecutionTaskRuntime()
        let task = try await runtime.submit(subject: "wait", gates: [.identity])
        let final = try await runtime.cancel(id: task.id, reason: "not needed")
        XCTAssertEqual(final.state, .cancelled)
        XCTAssertNil(final.startedAt)
        let again = try await runtime.cancel(id: task.id)
        XCTAssertEqual(again.state, .cancelled, "cancelling a terminal task is a no-op")
    }

    // MARK: Deadlines

    func testWaitingTaskExpiresAtItsDeadline() async throws {
        let clock = ManualClock()
        let runtime = ExecutionTaskRuntime(
            clock: { clock.now },
            deadlineWatchdogs: false
        )
        let task = try await runtime.submit(subject: "wait", gates: [.identity], timeoutSeconds: 60)
        let before = await runtime.tick(now: clock.now.addingTimeInterval(59))
        XCTAssertEqual(before.expired, 0)
        let stateBefore = await runtime.record(task.id)?.state
        XCTAssertEqual(stateBefore, .awaitingIdentity)
        let after = await runtime.tick(now: clock.now.addingTimeInterval(61))
        XCTAssertEqual(after.expired, 1)
        let stateAfter = await runtime.record(task.id)?.state
        XCTAssertEqual(stateAfter, .expired)
    }

    func testRunningTaskPastDeadlineIsCancelledNotCompleted() async throws {
        let clock = ManualClock()
        let runtime = ExecutionTaskRuntime(
            clock: { clock.now },
            deadlineWatchdogs: false
        )
        let task = try await runtime.submit(subject: "slow", timeoutSeconds: 60)
        async let running = runtime.start(id: task.id) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return .completed(note: "should never count")
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        let report = await runtime.tick(now: clock.now.addingTimeInterval(61))
        XCTAssertEqual(report.cancellationInitiated, 1)
        let final = try await running
        XCTAssertEqual(final.state, .cancelled)
        XCTAssertEqual(final.cancelReason, "deadline exceeded")
    }

    func testForcedHardCancelSettlesAfterGrace() async throws {
        let clock = ManualClock()
        let runtime = ExecutionTaskRuntime(
            clock: { clock.now },
            cancelGraceSeconds: 30,
            deadlineWatchdogs: false
        )
        let task = try await runtime.submit(subject: "stubborn", timeoutSeconds: 60)
        // The operation ignores cancellation entirely.
        async let running = runtime.start(id: task.id) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            return .completed(note: "late")
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        _ = try await runtime.cancel(id: task.id, reason: "deadline exceeded")
        let swept = await runtime.tick(now: clock.now.addingTimeInterval(31))
        XCTAssertEqual(swept.forcedCancelled, 1)
        let forced = await runtime.record(task.id)
        XCTAssertEqual(forced?.state, .cancelled)
        let late = try await running
        XCTAssertEqual(late.state, .cancelled, "a late completion cannot rewrite a settled record")
    }

    // MARK: Admission

    func testGateRefusalFailsTheTaskBeforeRunning() async throws {
        let gate = ENGRenderGate(maxLightConcurrent: 1)
        let runtime = ExecutionTaskRuntime(gate: gate)
        let task = try await runtime.submit(subject: "heavy", timeoutSeconds: 300)
        do {
            _ = try await runtime.start(id: task.id, weight: .heavy, memoryGB: 1_000_000) {
                .completed(note: "never")
            }
            XCTFail("the gate cannot admit a request larger than the machine")
        } catch let error as ExecutionTaskError {
            guard case .gateRefused = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        let stateAfterRefusal = await runtime.record(task.id)?.state
        XCTAssertEqual(stateAfterRefusal, .failed)
        let reason = await runtime.record(task.id)?.failureReason
        XCTAssertTrue(reason?.contains("render gate refused") ?? false)    }

    // MARK: Persistence

    func testRestartReconcilesAnUnsettledTaskAsFailed() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("execution-tasks.json")
        let first = ExecutionTaskRuntime(ledgerURL: url)
        let task = try await first.submit(subject: "orphan", timeoutSeconds: 300)
        XCTAssertEqual(task.state, .ready)

        let second = ExecutionTaskRuntime(ledgerURL: url)
        let reconciled = await second.record(task.id)
        XCTAssertEqual(reconciled?.state, .failed)
        XCTAssertTrue(reconciled?.failureReason?.contains("process restarted") ?? false)
        let reconciledCount = await second.reconciledOnBootCount()
        XCTAssertEqual(reconciledCount, 1)
    }

    func testLedgerSurvivesAndTerminalRecordsPersist() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("execution-tasks.json")
        let first = ExecutionTaskRuntime(ledgerURL: url)
        let task = try await first.submit(subject: "kept", timeoutSeconds: 300)
        _ = try await first.start(id: task.id) { .completed(note: "done") }

        let second = ExecutionTaskRuntime(ledgerURL: url)
        let reloaded = await second.record(task.id)
        XCTAssertEqual(reloaded?.state, .completed)
        let reconciledCount = await second.reconciledOnBootCount()
        XCTAssertEqual(reconciledCount, 0)
    }
}

private actor RuntimeCounter {
    private(set) var ticks = 0

    func noteTick() { ticks += 1 }
}
