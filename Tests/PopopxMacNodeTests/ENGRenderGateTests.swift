import XCTest
@testable import PopopxMacNode

/// Admission control for encoder/model work. The regression this guards: a
/// reservation that could never fit an empty machine used to enqueue a waiter
/// and never poll it, hanging forever instead of refusing immediately.
final class ENGRenderGateTests: XCTestCase {
    private enum TimeoutError: Error {
        case elapsed
    }

    private final class MemoryProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var total: Int
        private var free: Int

        init(total: Int, free: Int) {
            self.total = total
            self.free = free
        }

        func totalGB() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return total
        }

        func freeGB() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return free
        }

        func setFree(_ value: Int) {
            lock.lock()
            free = value
            lock.unlock()
        }
    }

    private func withTimeout<T: Sendable>(
        _ seconds: Double,
        _ operation: @escaping @Sendable () async -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError.elapsed
            }
            guard let value = try await group.next() else { throw TimeoutError.elapsed }
            group.cancelAll()
            return value
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func makeGate(_ probe: MemoryProbe, maxLightConcurrent: Int = 2) -> ENGRenderGate {
        ENGRenderGate(
            maxLightConcurrent: maxLightConcurrent,
            totalMemoryGB: { probe.totalGB() },
            freeMemoryGB: { probe.freeGB() }
        )
    }

    /// 48 GB machine with 17 GB free: the default plan's heavy request (19 GB)
    /// cannot fit an empty machine and must return `nil` promptly, not hang.
    func testImpossibleRequestOnAnEmptyGateRefusesImmediately() async throws {
        let probe = MemoryProbe(total: 48, free: 17)
        let gate = makeGate(probe)
        let token = try await withTimeout(1) {
            await gate.reserve(weight: .heavy, memoryGB: 19)
        }
        XCTAssertNil(token, "an unsatisfiable request must be refused, not queued forever")
        let state = await gate.state()
        XCTAssertEqual(state["queued"]?.intValue, 0)
        XCTAssertEqual(state["heavyActive"]?.boolValue, false)
        XCTAssertGreaterThanOrEqual(state["refusedImpossible"]?.intValue ?? 0, 1)
        XCTAssertEqual(state["reservedGB"]?.intValue, 0)
        XCTAssertEqual(state["freeGB"]?.intValue, 17)
    }

    func testRequestLargerThanTheMachineRefusesBeforeQueueing() async throws {
        let probe = MemoryProbe(total: 48, free: 48)
        let gate = makeGate(probe)
        let token = try await withTimeout(1) {
            await gate.reserve(weight: .heavy, memoryGB: 64)
        }
        XCTAssertNil(token)
        let state = await gate.state()
        XCTAssertEqual(state["queued"]?.intValue, 0)
        XCTAssertEqual(state["refusedImpossible"]?.intValue, 1)
    }

    func testQueuedRequestWakesWithATokenWhenAFreeingReleaseFitsIt() async throws {
        let probe = MemoryProbe(total: 8, free: 8)
        let gate = makeGate(probe)
        let firstValue = try await withTimeout(1) {
            await gate.reserve(weight: .light, memoryGB: 6)
        }
        let first = try XCTUnwrap(firstValue)
        let waiting = Task { await gate.reserve(weight: .light, memoryGB: 4) }
        let queued = await waitUntil { await gate.state()["queued"]?.intValue == 1 }
        XCTAssertTrue(queued, "the second light request must wait for memory")

        await gate.release(first)
        let second = try await withTimeout(1) { await waiting.value }
        XCTAssertNotNil(second, "a release that frees enough memory must wake the head waiter")
        let state = await gate.state()
        XCTAssertEqual(state["queued"]?.intValue, 0)
        XCTAssertEqual(state["lightActive"]?.intValue, 1)
        if let second { await gate.release(second) }
    }

    /// A waiter queued behind a holder cannot know it is impossible until the
    /// holder releases; the release must then wake it with `false` instead of
    /// leaving an empty gate with a parked waiter.
    func testImpossibleWaiterBehindAHolderIsFailedWhenTheHoldersRelease() async throws {
        let probe = MemoryProbe(total: 48, free: 17)
        let gate = makeGate(probe)
        let holderValue = try await withTimeout(1) {
            await gate.reserve(weight: .light, memoryGB: 16)
        }
        let holder = try XCTUnwrap(holderValue)
        let waiting = Task { await gate.reserve(weight: .heavy, memoryGB: 19) }
        let queued = await waitUntil { await gate.state()["queued"]?.intValue == 1 }
        XCTAssertTrue(queued, "the heavy request must queue while the holder is resident")

        await gate.release(holder)
        let token = try await withTimeout(1) { await waiting.value }
        XCTAssertNil(token, "once the gate is empty the impossible request must be failed")
        let state = await gate.state()
        XCTAssertEqual(state["queued"]?.intValue, 0)
        XCTAssertEqual(state["reservedGB"]?.intValue, 0)
        XCTAssertGreaterThanOrEqual(state["refusedImpossible"]?.intValue ?? 0, 1)
    }
}
