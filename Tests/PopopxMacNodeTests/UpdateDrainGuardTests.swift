import XCTest
@testable import PopopxMacNode

/// The drain guard is the part of signed auto-update that protects running
/// work: any non-terminal execution task defers the install, and releasing the
/// install is audited before it proceeds. These tests drive a real actor over
/// injected probe/audit closures — no Sparkle, no runtime, no ledger.
final class UpdateDrainGuardTests: XCTestCase {
    private final class SnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UpdateDrainSnapshot
        private(set) var probes = 0

        init(_ value: UpdateDrainSnapshot = .empty) { self.value = value }

        var snapshot: UpdateDrainSnapshot {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }

        func probe() -> UpdateDrainSnapshot {
            lock.lock()
            probes += 1
            let current = value
            lock.unlock()
            return current
        }
    }

    private final class AuditRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [SparkleUpdateAuditEvent] = []
        private var accepts = true

        var recorded: [SparkleUpdateAuditEvent] {
            lock.lock(); defer { lock.unlock() }
            return events
        }

        func setAccepts(_ value: Bool) {
            lock.lock(); accepts = value; lock.unlock()
        }

        func record(_ event: SparkleUpdateAuditEvent) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard accepts else { return false }
            events.append(event)
            return true
        }
    }

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
    private var box: SnapshotBox!
    private var recorder: AuditRecorder!
    private var guardrail: UpdateDrainGuard!

    override func setUp() {
        super.setUp()
        box = SnapshotBox()
        recorder = AuditRecorder()
        let box = self.box!
        let recorder = self.recorder!
        let now = fixedNow
        guardrail = UpdateDrainGuard(
            probe: { box.probe() },
            audit: { recorder.record($0) },
            clock: { now }
        )
    }

    func testAnEmptyQueueProceedsWithoutWritingAnEvent() async {
        let decision = await guardrail.evaluate()
        XCTAssertEqual(decision, .proceed)
        XCTAssertTrue(recorder.recorded.isEmpty,
                      "a clean proceed is not an audit-worthy transition")
        let state = await guardrail.state()
        XCTAssertFalse(state.deferred)
        XCTAssertNil(state.deferredSince)
    }

    func testEveryActiveTaskShapeDefersTheInstall() async {
        let now = fixedNow
        for (name, snapshot) in [
            ("running", UpdateDrainSnapshot(running: 1)),
            ("awaitingApproval", UpdateDrainSnapshot(awaitingApproval: 1)),
            ("otherActive", UpdateDrainSnapshot(otherActive: 1)),
        ] {
            let box = SnapshotBox(snapshot)
            let recorder = AuditRecorder()
            let guardrail = UpdateDrainGuard(
                probe: { box.probe() }, audit: { recorder.record($0) },
                clock: { now }
            )
            let decision = await guardrail.evaluate(pendingVersion: "1.4.0")
            guard case let .deferred(blockingCount, reason) = decision else {
                return XCTFail("\(name) must defer, got \(decision)")
            }
            XCTAssertEqual(blockingCount, 1, "\(name)")
            XCTAssertEqual(reason, UpdateDrainGuard.reasonActiveTasks, "\(name)")
            let state = await guardrail.state()
            XCTAssertEqual(state.deferred, true, "\(name)")
            XCTAssertEqual(state.deferredSince, PrivacyStamp.iso(now), "\(name)")
            let event = recorder.recorded.first
            XCTAssertEqual(recorder.recorded.count, 1)
            XCTAssertEqual(event?.kind, .installDeferred)
            XCTAssertEqual(event?.evidence["pending_version"], "1.4.0")
            XCTAssertEqual(event?.evidence["blocking"], "1")
        }
    }

    func testTheDeferralIsAuditedOncePerTransitionNotPerEvaluation() async {
        box.snapshot = UpdateDrainSnapshot(running: 1, taskIDs: ["task_a"])
        _ = await guardrail.evaluate()
        XCTAssertEqual(recorder.recorded.count, 1)

        box.snapshot = UpdateDrainSnapshot(running: 2, awaitingApproval: 1, taskIDs: ["task_b"])
        let second = await guardrail.evaluate()
        guard case let .deferred(blockingCount, reason) = second else {
            return XCTFail("still blocked, got \(second)")
        }
        XCTAssertEqual(blockingCount, 3)
        XCTAssertEqual(reason, UpdateDrainGuard.reasonActiveTasks)
        XCTAssertEqual(recorder.recorded.count, 1,
                       "a second blocked evaluation is the same deferral, not a new event")
    }

    func testDrainingReleasesOnlyAfterTheReleaseAuditIsWritten() async {
        box.snapshot = UpdateDrainSnapshot(awaitingApproval: 1, taskIDs: ["task_a"])
        _ = await guardrail.evaluate()

        // The dangerous direction fails closed: queued is empty, the ledger is not.
        recorder.setAccepts(false)
        box.snapshot = .empty
        let refused = await guardrail.evaluate()
        XCTAssertEqual(refused, .deferred(blockingCount: 0, reason: UpdateDrainGuard.reasonAuditUnavailable))
        let refusedState = await guardrail.state()
        XCTAssertTrue(refusedState.deferred, "the install must stay deferred")
        XCTAssertEqual(recorder.recorded.count, 1, "the refused release event was not recorded")

        recorder.setAccepts(true)
        let released = await guardrail.evaluate()
        XCTAssertEqual(released, .proceed)
        let kinds = recorder.recorded.map(\.kind)
        XCTAssertEqual(kinds, [.installDeferred, .installReleased])
        XCTAssertEqual(recorder.recorded.last?.evidence["deferred_since"], PrivacyStamp.iso(fixedNow))
        let releasedState = await guardrail.state()
        XCTAssertFalse(releasedState.deferred)
        XCTAssertNil(releasedState.deferredSince)
    }

    func testForceIsRefusedWhenItsOwnAuditCannotBeWritten() async {
        box.snapshot = UpdateDrainSnapshot(running: 1)
        _ = await guardrail.evaluate()

        recorder.setAccepts(false)
        let armed = await guardrail.force(pendingVersion: "1.4.0")
        XCTAssertFalse(armed, "an unrecorded force must not be granted")
        let refusedState = await guardrail.state()
        XCTAssertFalse(refusedState.forcedArmed)
        let decision = await guardrail.evaluate()
        guard case .deferred = decision else {
            return XCTFail("an unarmed force leaves the install deferred, got \(decision)")
        }
    }

    func testAForcedInstallProceedsOnceAndThenDefersAgain() async {
        box.snapshot = UpdateDrainSnapshot(running: 2, awaitingApproval: 1, taskIDs: ["task_a", "task_b"])
        _ = await guardrail.evaluate()

        let armed = await guardrail.force(pendingVersion: "1.4.0")
        XCTAssertTrue(armed)
        let armedState = await guardrail.state()
        XCTAssertTrue(armedState.forcedArmed)

        let forced = await guardrail.evaluate(pendingVersion: "1.4.0")
        XCTAssertEqual(forced, .proceedForced)
        let forcedState = await guardrail.state()
        XCTAssertFalse(forcedState.forcedArmed, "the override is one-shot")
        XCTAssertFalse(forcedState.deferred, "the force releases the deferral")
        let forcedEvent = recorder.recorded.first { $0.kind == .installForced }
        XCTAssertEqual(forcedEvent?.evidence["blocking"], "3")
        XCTAssertEqual(forcedEvent?.evidence["task_ids"], "task_a,task_b")
        XCTAssertEqual(forcedEvent?.evidence["pending_version"], "1.4.0")
        XCTAssertEqual(forcedEvent?.severity, .notice)

        // The queue is still busy: the next evaluation is a fresh deferral.
        let deferredAgain = await guardrail.evaluate(pendingVersion: "1.4.0")
        guard case .deferred = deferredAgain else {
            return XCTFail("the one-shot force must not disarm the guard, got \(deferredAgain)")
        }
        let kinds = recorder.recorded.map(\.kind)
        XCTAssertEqual(kinds, [.installDeferred, .installForced, .installDeferred])
    }

    func testRefreshReobservesTheProbeOnEveryCall() async {
        box.snapshot = UpdateDrainSnapshot(running: 1, taskIDs: ["task_a"])
        let first = await guardrail.refresh()
        XCTAssertEqual(first, UpdateDrainSnapshot(running: 1, taskIDs: ["task_a"]))

        box.snapshot = UpdateDrainSnapshot(awaitingApproval: 3, taskIDs: ["task_c"])
        let second = await guardrail.refresh()
        XCTAssertEqual(second.blockingCount, 3)
        XCTAssertEqual(box.probes, 2, "each refresh must ask the runtime again")

        let state = await guardrail.state()
        XCTAssertEqual(state.snapshot, second, "state reads the last observation")
        XCTAssertFalse(state.deferred, "refresh alone never decides")
    }
}
