import Darwin
import XCTest
@testable import PopopxMacNode

/// P1-02 任务取消: a cancel must reach something real. These tests pin the two
/// halves: `Shell` terminates a child process when its task is cancelled, and
/// the engine handle's execution registry turns a cancel into a typed outcome
/// while never letting a cancelled run report success.
final class EngineCancellationTests: XCTestCase {
    // MARK: - Harness

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-execution-cancel-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeEngines() async -> TenBusinessEngines {
        let directory = temporaryDirectory()
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        var document = NodeSettings()
        for kind in EngineKind.allCases {
            document.enginesEnabled[kind.rawValue] = true
        }
        _ = await settings.apply(document)
        return TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            gate: nil,
            pairedDeviceAllowlist: nil,
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
    }

    /// A one-shot async gate: the registered operation parks on it until the
    /// test opens it, which is what makes the in-flight window deterministic.
    private actor Gate {
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuations.append($0) }
        }

        func open() {
            opened = true
            let pending = continuations
            continuations.removeAll()
            for continuation in pending { continuation.resume() }
        }
    }

    private func waitUntil(
        _ condition: () async -> Bool,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
    }

    // MARK: - Shell cancellation

    func testCancellingTheAwaitingTaskTerminatesTheChild() async {
        let task = Task {
            await Shell.run("/bin/sleep", ["5"], timeout: 30)
        }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let cancelledAt = Date()
        let result = await task.value
        let settled = Date().timeIntervalSince(cancelledAt)

        XCTAssertTrue(result.cancelled, "a cancelled wait must be marked cancelled")
        XCTAssertFalse(result.succeeded, "a cancelled run never reads as succeeded")
        XCTAssertNotEqual(result.exitCode, 0, "the child was terminated, not left to exit cleanly")
        XCTAssertLessThan(settled, 3, "cancellation must terminate the child promptly (~0.3s), not wait out the 30s timeout")
        XCTAssertTrue(result.stderr.contains("cancelled"))
    }

    func testCancellationRacingTheLaunchStillSettles() async {
        let task = Task {
            await Shell.run("/bin/sleep", ["5"], timeout: 30)
        }
        task.cancel()
        let cancelledAt = Date()
        let result = await task.value
        let settled = Date().timeIntervalSince(cancelledAt)

        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(settled, 3, "a cancel that beats process.run() must not leave the child running")
    }

    func testCompletedRunIsNotMarkedCancelled() async {
        let result = await Shell.run("/bin/sleep", ["0.05"], timeout: 30)
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(result.cancelled)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 0)
    }

    // MARK: - Handle execution registry

    func testInFlightExecutionIsCancelledAndNeverReportsSuccess() async throws {
        let engines = await makeEngines()
        guard let handle = await engines.engineHandle(EngineKind.chronoArk.rawValue) else {
            return XCTFail("chrono_ark handle must resolve")
        }
        let gate = Gate()
        let executionID = UUID()
        let run = Task {
            await handle.runRegistered(executionID: executionID) {
                await gate.wait()
                return CommandResult(engine: .chronoArk, ok: true, headline: "finished anyway")
            }
        }
        try await waitUntil { await engines.inflightExecutionIDs.contains(executionID) }

        let outcome = await handle.cancel(executionID: executionID)
        XCTAssertEqual(outcome, .cancelled)
        await gate.open()

        let result = await run.value
        XCTAssertFalse(result.ok, "a cancelled execution must not surface the operation's success")
        XCTAssertEqual(result.metrics["executionCancelled"], JSONValue.bool(true))
        XCTAssertEqual(
            result.metrics["errorCategory"],
            JSONValue.string(EngineError.cancelled.category.rawValue),
            "cancellation carries the taxonomy's nonRetryable category"
        )
        let remaining = await engines.inflightExecutionIDs
        XCTAssertFalse(remaining.contains(executionID), "the registry must drop the id when the run settles")
    }

    func testCancelReachesAnExecutionStartedThroughAnotherHandle() async throws {
        // `engineHandle()` returns a fresh handle per call, and the console
        // mints the id in one request and cancels from another — so the
        // registry has to be node-wide, not handle-local.
        let engines = await makeEngines()
        guard let starter = await engines.engineHandle(EngineKind.chronoArk.rawValue),
              let canceller = await engines.engineHandle(EngineKind.chronoArk.rawValue) else {
            return XCTFail("chrono_ark handles must resolve")
        }
        let gate = Gate()
        let executionID = UUID()
        let run = Task {
            await starter.runRegistered(executionID: executionID) {
                await gate.wait()
                return CommandResult(engine: .chronoArk, ok: true, headline: "finished anyway")
            }
        }
        try await waitUntil { await engines.inflightExecutionIDs.contains(executionID) }

        let outcome = await canceller.cancel(executionID: executionID)
        XCTAssertEqual(outcome, .cancelled, "a cancel through another handle must reach the shared registry")
        await gate.open()

        let result = await run.value
        XCTAssertFalse(result.ok, "the shared registry must mask success the same way")
        XCTAssertEqual(result.metrics["executionCancelled"], JSONValue.bool(true))
    }

    func testCancelOfUnknownExecutionIsNotInFlight() async {
        let engines = await makeEngines()
        guard let handle = await engines.engineHandle(EngineKind.chronoArk.rawValue) else {
            return XCTFail("chrono_ark handle must resolve")
        }
        let outcome = await handle.cancel(executionID: UUID())
        XCTAssertEqual(outcome, .notInFlight)
    }

    func testCompletedExecutionCannotBeCancelledAndKeepsSuccess() async throws {
        let engines = await makeEngines()
        guard let handle = await engines.engineHandle(EngineKind.chronoArk.rawValue) else {
            return XCTFail("chrono_ark handle must resolve")
        }
        let executionID = UUID()
        let run = Task {
            await handle.runRegistered(executionID: executionID) {
                CommandResult(engine: .chronoArk, ok: true, headline: "done")
            }
        }
        let result = await run.value
        XCTAssertTrue(result.ok)
        let outcome = await handle.cancel(executionID: executionID)
        XCTAssertEqual(outcome, .notInFlight, "a settled execution has nothing left to cancel")
    }

    func testExecuteWithExplicitIDStillReturnsTheEngineResult() async {
        let engines = await makeEngines()
        guard let handle = await engines.engineHandle(EngineKind.chronoArk.rawValue) else {
            return XCTFail("chrono_ark handle must resolve")
        }
        let executionID = UUID()
        let result = await handle.execute(action: "list", payload: [:], executionID: executionID)
        XCTAssertTrue(result.ok)
        let remaining = await engines.inflightExecutionIDs
        XCTAssertFalse(remaining.contains(executionID))
        let outcome = await handle.cancel(executionID: executionID)
        XCTAssertEqual(outcome, .notInFlight)
    }

    // MARK: - Bridge-dispatched runs (P1-02 production path)

    func testBridgeCancelReachesOnlyTheSendersOwnRuns() async throws {
        let engines = await makeEngines()
        let gate = Gate()
        let executionID = UUID()
        let run = Task {
            await engines.runRegistered(executionID: executionID, engine: .chronoArk, ownerKey: "phone-a") {
                await gate.wait()
                return CommandResult(engine: .chronoArk, ok: true, headline: "finished anyway")
            }
        }
        try await waitUntil { await engines.inflightExecutionIDs.contains(executionID) }

        let stranger = await engines.cancelOwnedExecutions(ownerKey: "phone-b", engine: .chronoArk)
        XCTAssertEqual(stranger, .notInFlight, "another sender's key must not reach this run")
        let otherEngine = await engines.cancelOwnedExecutions(ownerKey: "phone-a", engine: .morningTv)
        XCTAssertEqual(otherEngine, .notInFlight, "a cancel is scoped to the service it names")
        let stillThere = await engines.inflightExecutionIDs
        XCTAssertTrue(stillThere.contains(executionID), "refused cancels must leave the run in flight")

        let owner = await engines.cancelOwnedExecutions(ownerKey: "phone-a", engine: .chronoArk)
        XCTAssertEqual(owner, .cancelled)
        await gate.open()

        let result = await run.value
        XCTAssertFalse(result.ok, "the owner's cancel must mask the operation's success")
        XCTAssertEqual(result.metrics["executionCancelled"], JSONValue.bool(true))
        XCTAssertEqual(
            result.metrics["errorCategory"],
            JSONValue.string(EngineError.cancelled.category.rawValue)
        )
    }

    func testBridgeCancelGrammarAnswersAndSettlesTheRun() async throws {
        let engines = await makeEngines()
        let gate = Gate()
        let executionID = UUID()
        let run = Task {
            await engines.runRegistered(executionID: executionID, engine: .chronoArk, ownerKey: "phone-a") {
                await gate.wait()
                return CommandResult(engine: .chronoArk, ok: true, headline: "finished anyway")
            }
        }
        try await waitUntil { await engines.inflightExecutionIDs.contains(executionID) }

        let cancel = NodeCommand(
            serviceId: "chrono_ark",
            action: NodeWire.cancelExecutionAction,
            payload: "{}",
            senderPublicKey: "phone-a",
            authenticated: true
        )
        let ack = await engines.execute(cancel)
        XCTAssertTrue(ack.ok, "the cancel acknowledgement is a successful answer")
        XCTAssertEqual(ack.metrics["cancelOutcome"], JSONValue.string("cancelled"))
        await gate.open()

        let cancelled = await run.value
        XCTAssertFalse(cancelled.ok, "the original run's reply must arrive cancelled")
        XCTAssertEqual(cancelled.commandID, executionID.uuidString)

        let again = await engines.execute(cancel)
        XCTAssertTrue(again.ok, "a cancel racing completion is a definitive answer, not an error")
        XCTAssertEqual(again.metrics["cancelOutcome"], JSONValue.string("notInFlight"))
    }

    func testUnauthenticatedCancelIsRefusedAndLeavesTheRunAlone() async throws {
        let engines = await makeEngines()
        let gate = Gate()
        let executionID = UUID()
        let run = Task {
            await engines.runRegistered(executionID: executionID, engine: .chronoArk, ownerKey: "phone-a") {
                await gate.wait()
                return CommandResult(engine: .chronoArk, ok: true, headline: "finished anyway")
            }
        }
        try await waitUntil { await engines.inflightExecutionIDs.contains(executionID) }

        let forged = NodeCommand(
            serviceId: "chrono_ark",
            action: NodeWire.cancelExecutionAction,
            payload: "{}",
            senderPublicKey: "phone-a",
            authenticated: false
        )
        let refused = await engines.execute(forged)
        XCTAssertFalse(refused.ok, "a cancel without the paired-sender gate must be refused")
        XCTAssertEqual(
            refused.metrics["errorCategory"],
            JSONValue.string(EngineError.senderNotWhitelisted.category.rawValue)
        )
        let stillThere = await engines.inflightExecutionIDs
        XCTAssertTrue(stillThere.contains(executionID), "the refused cancel must not touch the registry")

        let actual = await engines.cancelOwnedExecutions(ownerKey: "phone-a", engine: .chronoArk)
        XCTAssertEqual(actual, .cancelled)
        await gate.open()
        _ = await run.value
    }

    // MARK: - SIGTERM → grace → SIGKILL escalation
    //
    // `exec sleep` keeps the trapping disposition (an ignored signal stays
    // ignored across exec), so the spawned pid itself is the child that
    // ignores SIGTERM — nothing is orphaned behind the shell.

    private func spawnTrappingChild() throws -> (process: Process, exited: XCTestExpectation) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; exec sleep 30"]
        let exited = expectation(description: "child exits")
        process.terminationHandler = { _ in exited.fulfill() }
        try process.run()
        return (process, exited)
    }

    private func spawnCooperativeChild() throws -> (process: Process, exited: XCTestExpectation) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        let exited = expectation(description: "child exits")
        process.terminationHandler = { _ in exited.fulfill() }
        try process.run()
        return (process, exited)
    }

    func testChildThatIgnoresSigtermIsKilledAfterTheGraceWindow() async throws {
        let spawned = try spawnTrappingChild()
        try? await Task.sleep(for: .milliseconds(300))
        let started = Date()
        ProcessTerminator(graceSeconds: 0.5).terminate(spawned.process)
        await fulfillment(of: [spawned.exited], timeout: 5)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(spawned.process.isRunning, "the escalation must settle a child that ignores SIGTERM")
        XCTAssertEqual(spawned.process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(spawned.process.terminationStatus, SIGKILL, "the grace window ends in SIGKILL")
        XCTAssertGreaterThanOrEqual(elapsed, 0.4, "the kill must wait out the grace window")
        XCTAssertLessThan(elapsed, 4)
    }

    func testChildThatHonorsSigtermExitsBeforeTheEscalation() async throws {
        let spawned = try spawnCooperativeChild()
        let started = Date()
        ProcessTerminator(graceSeconds: 10).terminate(spawned.process)
        await fulfillment(of: [spawned.exited], timeout: 5)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(spawned.process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(
            spawned.process.terminationStatus, SIGTERM,
            "a cooperative child must exit on SIGTERM, not SIGKILL")
        XCTAssertLessThan(elapsed, 2, "no escalation is spent on a child that already exited")
    }

    func testRepeatedTerminationRequestsStillEscalate() async throws {
        let spawned = try spawnTrappingChild()
        try? await Task.sleep(for: .milliseconds(300))
        let terminator = ProcessTerminator(graceSeconds: 0.5)
        terminator.terminate(spawned.process)
        terminator.terminate(spawned.process)
        terminator.terminate(spawned.process)
        await fulfillment(of: [spawned.exited], timeout: 5)

        XCTAssertEqual(
            spawned.process.terminationStatus, SIGKILL,
            "a repeated request must not cancel the scheduled escalation")
        XCTAssertEqual(spawned.process.terminationReason, .uncaughtSignal)
    }

    func testCancellingASigtermTrappingRunSettlesViaSigkill() async {
        let task = Task {
            await Shell.run("/bin/sh", ["-c", "trap '' TERM; exec sleep 30"], timeout: 60)
        }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let cancelledAt = Date()
        let result = await task.value
        let settled = Date().timeIntervalSince(cancelledAt)

        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.exitCode, SIGKILL, "a child that ignores SIGTERM must be killed after the grace window")
        XCTAssertTrue(result.stderr.contains("SIGKILL"), result.stderr)
        XCTAssertTrue(result.stderr.contains("cancelled"), result.stderr)
        XCTAssertGreaterThanOrEqual(settled, 2.5, "the graceful signal is tried first")
        XCTAssertLessThan(settled, 10)
    }

    func testWatchdogEscalatesAHungChildToSigkill() async {
        let result = await Shell.run("/bin/sh", ["-c", "trap '' TERM; exec sleep 30"], timeout: 0.5)

        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, SIGKILL)
        XCTAssertTrue(result.stderr.contains("watchdog"), result.stderr)
        XCTAssertTrue(result.stderr.contains("SIGKILL"), result.stderr)
    }
}
