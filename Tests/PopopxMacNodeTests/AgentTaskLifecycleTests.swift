import XCTest
@testable import PopopxMacNode

/// P2-04: the task lifecycle rejects illegal transitions and survives restarts.
final class AgentTaskLifecycleTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentTaskTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private var ledgerURL: URL { directory.appendingPathComponent("tasks.json") }

    private func createTask(_ store: AgentTaskStore, requestID: String = "req-1") async throws -> AgentTaskRecord {
        try await store.create(
            requestID: requestID,
            agentID: "agent.alpha",
            toolID: "engine.shadow_cos.briefing",
            engine: EngineKind.shadowCos.rawValue,
            leaseID: "lease-1",
            timeoutSeconds: 60
        )
    }

    func testHappyPathAdvancesThroughTheDeclaredGraph() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let task = try await createTask(store)
        XCTAssertEqual(task.state, .created)
        XCTAssertTrue(task.id.hasPrefix("task-"))

        _ = try await store.transition(id: task.id, to: .pending)
        _ = try await store.transition(id: task.id, to: .queued)
        let running = try await store.transition(id: task.id, to: .running)
        XCTAssertNotNil(running.startedAt)
        let done = try await store.transition(id: task.id, to: .succeeded, note: "ok")
        XCTAssertEqual(done.state, .succeeded)
        XCTAssertNotNil(done.finishedAt)
        XCTAssertEqual(done.progress.map(\.state), [.created, .pending, .queued, .running, .succeeded])
    }

    func testIllegalTransitionsAreRejected() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let task = try await createTask(store)
        do {
            _ = try await store.transition(id: task.id, to: .running)
            XCTFail("created → running skips the queue")
        } catch let error as AgentTaskTransitionError {
            XCTAssertEqual(error, .illegalTransition(taskID: task.id, from: .created, to: .running))
        }

        _ = try await store.transition(id: task.id, to: .pending)
        _ = try await store.transition(id: task.id, to: .queued)
        _ = try await store.transition(id: task.id, to: .running)
        _ = try await store.transition(id: task.id, to: .succeeded)
        do {
            _ = try await store.transition(id: task.id, to: .running)
            XCTFail("a terminal task cannot restart")
        } catch let error as AgentTaskTransitionError {
            XCTAssertEqual(error, .illegalTransition(taskID: task.id, from: .succeeded, to: .running))
        }

        do {
            _ = try await store.transition(id: "task-missing", to: .pending)
            XCTFail("unknown task must be refused")
        } catch let error as AgentTaskTransitionError {
            XCTAssertEqual(error, .unknownTask("task-missing"))
        }
    }

    func testApprovalAndPausePathsArePartOfTheGraph() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let task = try await createTask(store)
        _ = try await store.transition(id: task.id, to: .pending)
        let waiting = try await store.transition(id: task.id, to: .waitingApproval)
        XCTAssertEqual(waiting.state, .waitingApproval)
        _ = try await store.transition(id: task.id, to: .queued)
        _ = try await store.transition(id: task.id, to: .running)
        _ = try await store.transition(id: task.id, to: .paused, note: "owner paused")
        let resumed = try await store.transition(id: task.id, to: .running, note: "resumed")
        XCTAssertEqual(resumed.state, .running)
        _ = try await store.transition(id: task.id, to: .succeeded)

        let allowed = AgentTaskState.allowedNext(after: .paused)
        XCTAssertEqual(Set(allowed), [.running, .cancelled, .failed])
        XCTAssertTrue(AgentTaskState.succeeded.isTerminal)
        XCTAssertFalse(AgentTaskState.paused.isTerminal)
    }

    func testCancelAndTimeoutReachTerminalStates() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let cancelled = try await createTask(store, requestID: "req-cancel")
        _ = try await store.transition(id: cancelled.id, to: .queued)
        let afterCancel = try await store.cancel(id: cancelled.id, reason: "client cancelled")
        XCTAssertEqual(afterCancel.state, .cancelled)
        let secondCancel = try await store.cancel(id: cancelled.id)
        XCTAssertEqual(secondCancel.state, .cancelled, "a late cancel answers with the terminal record")

        let timedOut = try await createTask(store, requestID: "req-timeout")
        _ = try await store.transition(id: timedOut.id, to: .queued)
        let afterTimeout = try await store.timeOut(id: timedOut.id, reason: "deadline")
        XCTAssertEqual(afterTimeout.state, .timedOut)
        XCTAssertEqual(afterTimeout.failureReason, "deadline")

        let early = try await createTask(store, requestID: "req-early")
        do {
            _ = try await store.timeOut(id: early.id)
            XCTFail("created has no timeout edge")
        } catch let error as AgentTaskTransitionError {
            guard case .illegalTransition = error else {
                return XCTFail("expected illegalTransition, got \(error)")
            }
        }
    }

    func testTaskIdentitiesAreUniqueAndExecutionIsAttachable() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let first = try await createTask(store, requestID: "req-a")
        let second = try await createTask(store, requestID: "req-b")
        XCTAssertNotEqual(first.id, second.id)

        let executionID = UUID().uuidString
        let updated = try await store.attachExecution(id: first.id, executionID: executionID)
        XCTAssertEqual(updated.executionID, executionID)
        let approval = try await store.attachApprovalRequest(id: first.id, approvalRequestID: "req-approval")
        XCTAssertEqual(approval.approvalRequestID, "req-approval")
    }

    func testStateSurvivesARestart() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let task = try await createTask(store)
        _ = try await store.transition(id: task.id, to: .pending)
        _ = try await store.transition(id: task.id, to: .queued)

        let reopened = AgentTaskStore(ledgerURL: ledgerURL)
        let restored = await reopened.task(task.id)
        XCTAssertEqual(restored?.state, .queued)
        XCTAssertEqual(restored?.requestID, "req-1")
        let active = await reopened.activeTasks()
        XCTAssertEqual(active.map(\.id), [task.id])
    }

    func testFailureCarriesAReason() async throws {
        let store = AgentTaskStore(ledgerURL: ledgerURL)
        let task = try await createTask(store)
        _ = try await store.transition(id: task.id, to: .pending)
        let failed = try await store.transition(
            id: task.id,
            to: .failed,
            note: "engine refused",
            reason: "engine switched off"
        )
        XCTAssertEqual(failed.failureReason, "engine switched off")
        XCTAssertTrue(failed.state.isTerminal)
    }
}
