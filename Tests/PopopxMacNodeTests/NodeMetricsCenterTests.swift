import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-09: the metrics center's own gates — cumulative counters across a
/// restart, gauge samples under the cap, the status/reset verbs, the
/// future-schema refusal, corrupt-ledger quarantine, and the `AgentTaskStore`
/// seam delivering real counts through `NodeMetricsTapping`.
final class NodeMetricsCenterTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-metrics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var ledgerURL: URL { root.appendingPathComponent("metrics.json") }

    private func makeCenter(now: @escaping @Sendable () -> Date = { Date() }) -> NodeMetricsCenter {
        NodeMetricsCenter(url: ledgerURL, now: now)
    }

    func testCountersSurviveARestart() throws {
        let first = makeCenter()
        first.recordTaskCreated()
        first.recordTaskCreated()
        first.recordTaskFailed()
        first.recordTaskCancelled()
        first.recordWorkflowExecution()
        first.recordEngineInvocation()

        let second = makeCenter()
        let counters = second.countersSnapshot()
        XCTAssertEqual(counters.taskTotal, 2)
        XCTAssertEqual(counters.taskFailed, 1)
        XCTAssertEqual(counters.taskCancelled, 1)
        XCTAssertEqual(counters.workflowExecutions, 1)
        XCTAssertEqual(counters.engineInvocations, 1)
    }

    func testSamplesAreBoundedAndVisibleNewestLast() {
        let center = makeCenter()
        for index in 0..<(NodeMetricsLimits.maximumSamples + 6) {
            center.sample(approvalPending: index, schedulerQueueDepth: index * 2)
        }
        let samples = center.samplesSnapshot(limit: 1_000)
        XCTAssertEqual(samples.count, NodeMetricsLimits.maximumSamples)
        XCTAssertEqual(samples.last?.approvalPending, NodeMetricsLimits.maximumSamples + 5,
                       "the newest sample must survive the ring")
        XCTAssertEqual(samples.first?.approvalPending, 6,
                       "the oldest overflow must be dropped")
    }

    func testNegativeGaugesAreClampedToZero() {
        let center = makeCenter()
        center.sample(approvalPending: -3, schedulerQueueDepth: -9)
        let sample = center.samplesSnapshot(limit: 1).last
        XCTAssertEqual(sample?.approvalPending, 0)
        XCTAssertEqual(sample?.schedulerQueueDepth, 0)
    }

    func testStatusRendersCopyableTextWithEveryCounter() {
        let center = makeCenter()
        center.recordTaskCreated()
        center.recordEngineInvocation()
        center.sample(approvalPending: 2, schedulerQueueDepth: 1)
        let report = center.control(MetricsControlRequest(verb: "status"))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.counters.taskTotal, 1)
        XCTAssertTrue(report.text.contains("tasks: total=1"))
        XCTAssertTrue(report.text.contains("engines: invocations=1"))
        XCTAssertTrue(report.text.contains("approvalPending=2"))
    }

    func testResetZeroesCountersAndSamples() {
        let center = makeCenter()
        center.recordTaskCreated()
        center.sample(approvalPending: 1, schedulerQueueDepth: 1)
        let reset = center.control(MetricsControlRequest(verb: "reset"))
        XCTAssertTrue(reset.ok)
        XCTAssertEqual(reset.counters, NodeMetricsCounters())
        XCTAssertTrue(reset.samples.isEmpty)
        let reloaded = makeCenter().countersSnapshot()
        XCTAssertEqual(reloaded, NodeMetricsCounters(), "the reset must reach the disk")
    }

    func testUnknownVerbIsRefused() {
        let report = makeCenter().control(MetricsControlRequest(verb: "export-to-cloud"))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("export-to-cloud"))
    }

    func testFutureSchemaIsReadOnlyAndWritesAreNoOps() throws {
        let envelope = """
        {"schema_version": 2, "saved_at": "2030-01-01T00:00:00Z", "payload": {"counters": {}, "samples": []}}
        """
        try Data(envelope.utf8).write(to: ledgerURL)
        let center = makeCenter()
        XCTAssertTrue(center.isReadOnly())
        center.recordTaskCreated()
        XCTAssertEqual(center.countersSnapshot().taskTotal, 0,
                       "a read-only ledger must never take an in-memory increment")
        let reset = center.control(MetricsControlRequest(verb: "reset"))
        XCTAssertFalse(reset.ok)
        XCTAssertTrue(reset.readOnly)
        let untouched = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertTrue(untouched.contains("\"schema_version\": 2")
                        || untouched.contains("\"schema_version\":2"))
    }

    func testCorruptLedgerIsQuarantinedAndCountersContinue() throws {
        try Data("{ broken".utf8).write(to: ledgerURL)
        let center = makeCenter()
        XCTAssertNotNil(center.warning())
        XCTAssertFalse(center.isReadOnly())
        center.recordTaskCreated()
        XCTAssertEqual(center.countersSnapshot().taskTotal, 1)
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("metrics.json.corrupt-") }
        XCTAssertEqual(quarantined.count, 1)
    }

    // MARK: - Production seam

    func testAgentTaskStoreFeedsTheCountersThroughTheRealSeam() async throws {
        let center = makeCenter()
        let store = AgentTaskStore(
            ledgerURL: root.appendingPathComponent("agent-tasks.json"),
            metrics: center)
        let created = try await store.create(
            requestID: "req-1", agentID: "agent", toolID: "tool",
            engine: nil, leaseID: "lease")
        var counters = center.countersSnapshot()
        XCTAssertEqual(counters.taskTotal, 1, "create must land on the counter")
        XCTAssertEqual(counters.taskFailed, 0)

        _ = try await store.transition(id: created.id, to: .failed, note: "boom")
        counters = center.countersSnapshot()
        XCTAssertEqual(counters.taskFailed, 1)

        let second = try await store.create(
            requestID: "req-2", agentID: "agent", toolID: "tool",
            engine: nil, leaseID: "lease")
        _ = try await store.transition(id: second.id, to: .cancelled, note: "owner")
        counters = center.countersSnapshot()
        XCTAssertEqual(counters.taskCancelled, 1)
        XCTAssertEqual(counters.taskTotal, 2)
    }

    func testSeamTapIsOptional() async throws {
        let store = AgentTaskStore(ledgerURL: root.appendingPathComponent("agent-tasks.json"))
        _ = try await store.create(
            requestID: "req-1", agentID: "agent", toolID: "tool",
            engine: nil, leaseID: "lease")
        let count = await store.allTasks().count
        XCTAssertEqual(count, 1, "a store without a tap behaves identically")
    }
}
