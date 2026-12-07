import XCTest
@testable import PopopxMacNode

/// P1-03 gateway adoption: the App's serial command router now queues through
/// `CommandGateway`, an `EngineScheduler` narrowed to a concurrency of one.
/// These tests pin the behavior-equivalence contract the router relied on:
/// commands run one at a time in submission order, a wedged route cannot block
/// the queue forever, and every refusal is reported instead of dropped.
final class CommandGatewayTests: XCTestCase {
    private func makeGateway(
        jobTimeoutSeconds: TimeInterval = CommandGateway.defaultCommandTimeout
    ) -> CommandGateway {
        CommandGateway(
            scheduler: EngineScheduler(
                maximumConcurrency: 1,
                maximumCost: 16,
                defaultTimeoutSeconds: jobTimeoutSeconds,
                maximumRecords: 64
            ),
            jobTimeoutSeconds: jobTimeoutSeconds
        )
    }

    private func waitUntil(timeout: TimeInterval = 5, _ predicate: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await predicate()
    }

    func testCommandsRunOneAtATimeInSubmissionOrder() async throws {
        let gateway = makeGateway()
        let gate = GatewayLatch()
        let log = GatewayLog()

        let first = await gateway.submit(id: "cmd-1") {
            await log.append("start-1")
            await gate.wait()
            await log.append("end-1")
        }
        XCTAssertEqual(first, .accepted(id: "cmd-1"))
        let second = await gateway.submit(id: "cmd-2") {
            await log.append("start-2")
        }
        XCTAssertEqual(second, .accepted(id: "cmd-2"))

        let started = await waitUntil { await log.contains("start-1") }
        XCTAssertTrue(started)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let beforeGate = await log.entries()
        XCTAssertEqual(beforeGate, ["start-1"], "the second command must not start while the first runs")
        let snapshot = await gateway.snapshot()
        XCTAssertEqual(snapshot.runningCount, 1)
        XCTAssertEqual(snapshot.queueDepth, 1)

        await gate.open()
        let pumped = await waitUntil { await log.contains("start-2") }
        XCTAssertTrue(pumped)
        let order = await log.entries()
        XCTAssertEqual(order, ["start-1", "end-1", "start-2"], "submission order survives the queue")
    }

    func testDuplicateCommandIDIsReportedAndNeverRunsTwice() async throws {
        let gateway = makeGateway()
        let counter = GatewayCounter()

        let first = await gateway.submit(id: "dup-1") { await counter.increment() }
        XCTAssertEqual(first, .accepted(id: "dup-1"))
        let settled = await waitUntil { await counter.value == 1 }
        XCTAssertTrue(settled)

        let again = await gateway.submit(id: "dup-1") { await counter.increment() }
        XCTAssertEqual(again, .duplicate(id: "dup-1"), "a repeated command id must be reported, not rerun")
        try? await Task.sleep(nanoseconds: 100_000_000)
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }

    func testRejectedAfterShutdownIsReportedNotDropped() async throws {
        let gateway = makeGateway()
        let counter = GatewayCounter()
        await gateway.shutdown(.cancelQueued)

        let submission = await gateway.submit(id: "after-stop") { await counter.increment() }
        XCTAssertEqual(submission, .rejected(.shuttingDown))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let count = await counter.value
        XCTAssertEqual(count, 0)
    }

    func testShutdownCancelQueuedLetsTheRunningCommandFinishAndDropsTheRest() async throws {
        let gateway = makeGateway()
        let gate = GatewayLatch()
        let log = GatewayLog()

        let first = await gateway.submit(id: "run-1") {
            await log.append("start-1")
            await gate.wait()
            await log.append("end-1")
        }
        XCTAssertEqual(first, .accepted(id: "run-1"))
        let second = await gateway.submit(id: "queued-2") {
            await log.append("start-2")
        }
        XCTAssertEqual(second, .accepted(id: "queued-2"))
        let started = await waitUntil { await log.contains("start-1") }
        XCTAssertTrue(started)

        await gateway.shutdown(.cancelQueued)
        let queuedCancelled = await waitUntil {
            await gateway.records(limit: 10).first { $0.id == "queued-2" }?.state == .cancelled
        }
        XCTAssertTrue(queuedCancelled, "a queued command is terminal after shutdown")
        let runningRecord = await gateway.records(limit: 10).first { $0.id == "run-1" }
        XCTAssertEqual(runningRecord?.state, .running, "shutdown(.cancelQueued) must not abandon the in-flight command")

        await gate.open()
        let finished = await waitUntil { await log.contains("end-1") }
        XCTAssertTrue(finished)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let after = await log.entries()
        XCTAssertFalse(after.contains("start-2"), "a dropped queued command must never start")
        let remaining = await gateway.runningCount()
        XCTAssertEqual(remaining, 0)
    }

    func testWedgedCommandIsTimedOutAndTheQueueMovesOn() async throws {
        let gateway = makeGateway(jobTimeoutSeconds: 0.2)
        let log = GatewayLog()

        let wedged = await gateway.submit(id: "wedged") {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await log.append("wedged-returned")
        }
        XCTAssertEqual(wedged, .accepted(id: "wedged"))
        let second = await gateway.submit(id: "next") {
            await log.append("next-ran")
        }
        XCTAssertEqual(second, .accepted(id: "next"))

        let timedOut = await waitUntil {
            await gateway.records(limit: 10).first { $0.id == "wedged" }?.state == .timedOut
        }
        XCTAssertTrue(timedOut, "a wedged route must be terminalized by the backstop, not left running")
        let movedOn = await waitUntil { await log.contains("next-ran") }
        XCTAssertTrue(movedOn, "the queue must move on after the backstop fires")
        // The log append happens inside the operation; the scheduler settles
        // the slot on a later actor hop, so an immediate snapshot can still
        // count "next" as running. Wait for the drain instead of racing it.
        let drained = await waitUntil {
            let snapshot = await gateway.snapshot()
            return snapshot.runningCount == 0 && snapshot.queueDepth == 0
        }
        XCTAssertTrue(drained, "the gateway must drain to idle after the backstop moved the queue on")
    }
}

// MARK: - Fakes

private actor GatewayLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private actor GatewayLog {
    private var items: [String] = []

    func append(_ item: String) { items.append(item) }
    func contains(_ item: String) -> Bool { items.contains(item) }
    func entries() -> [String] { items }
}

private actor GatewayCounter {
    private(set) var value = 0

    func increment() { value += 1 }
}
