import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-11: performance budgets and finite-cap gates. These are pathology
/// guards, not benchmarks: each timing ceiling is ~10× the measured local
/// cost, so a passing suite means "no accidental O(n²) or unbounded ring",
/// not "this machine is fast". Every capped surface is asserted to stay
/// finite — "no cap" is not an accepted way to buy speed.
final class PerformanceBudgetTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func seconds(since start: Date) -> TimeInterval {
        Date().timeIntervalSince(start)
    }

    // MARK: Caps

    func testEveryGrowingSurfaceHasAFiniteCap() {
        XCTAssertEqual(LocalWebConsoleServer.maxBodyBytes, 8 * 1_024 * 1_024)
        XCTAssertEqual(ToolRegistry.toolLimit, 256)
        XCTAssertEqual(ToolRegistry.auditLimit, 256)
        XCTAssertEqual(AgentTaskStore.taskLimit, 256)
        XCTAssertEqual(AgentTaskStore.progressLimit, 64)
        XCTAssertEqual(NodeNotificationLimits.maximumRecords, 200)
        XCTAssertEqual(NodeNotificationLimits.minimumRetentionDays, 1)
        XCTAssertEqual(NodeNotificationLimits.maximumRetentionDays, 30)
        XCTAssertEqual(NodeMetricsLimits.maximumSamples, 64)
        XCTAssertEqual(NodeBackupLimits.maximumSnapshots, 20)
        XCTAssertEqual(NodeBackupLimits.maximumItemBytes, 32 * 1_048_576)
        XCTAssertEqual(NodeBackupLimits.maximumTotalBytes, 128 * 1_048_576)
        XCTAssertEqual(EngineExecutionDocument.maximumRecords, 512)
    }

    // MARK: CPU

    func testToolSchemaValidationBudget() {
        let schema = ToolParameterSchema(
            required: ["query"],
            properties: [
                "query": ToolPropertySchema(type: "string", minLength: 1, maxLength: 200),
                "limit": ToolPropertySchema(type: "integer", minimum: 1, maximum: 50),
                "kind": ToolPropertySchema(type: "string", enumValues: ["a", "b"]),
            ])
        let arguments: [String: JSONValue] = [
            "query": .string("hello"), "limit": .int(10), "kind": .string("a"),
        ]
        let start = Date()
        for _ in 0..<20_000 {
            XCTAssertTrue(ToolSchemaValidator.validate(arguments: arguments, schema: schema).isEmpty)
        }
        let elapsed = seconds(since: start)
        XCTAssertLessThan(elapsed, 2.0, "20k schema validations took \(elapsed)s")
    }

    func testRegistrationDryRunBudget() {
        let descriptor = ToolDescriptor(
            id: "engine.shadow_cos.briefing", name: "Daily briefing", version: "1.0.0",
            summary: "perf", inputSchema: ToolParameterSchema(additionalProperties: true),
            engineScope: .shadowCos, engineAction: "briefing", risk: .sensitive)
        let start = Date()
        for _ in 0..<5_000 {
            XCTAssertTrue(ToolRegistry.registrationIssues(for: descriptor).isEmpty)
        }
        let elapsed = seconds(since: start)
        XCTAssertLessThan(elapsed, 2.0, "5k dry runs took \(elapsed)s")
    }

    // MARK: Persisted seams

    func testMetricsSeamBudget() {
        let center = NodeMetricsCenter(url: root.appendingPathComponent("metrics.json"))
        let start = Date()
        for _ in 0..<500 { center.recordTaskCreated() }
        for index in 0..<NodeMetricsLimits.maximumSamples {
            center.sample(approvalPending: index % 4, schedulerQueueDepth: index % 3)
        }
        let elapsed = seconds(since: start)
        XCTAssertEqual(center.countersSnapshot().taskTotal, 500)
        XCTAssertEqual(center.samplesSnapshot(limit: 999).count, NodeMetricsLimits.maximumSamples)
        XCTAssertLessThan(elapsed, 10.0, "500 increments + 64 samples took \(elapsed)s")
    }

    func testNotificationPublishBudget() async {
        let center = NodeNotificationCenter(url: root.appendingPathComponent("notifications.json"))
        let start = Date()
        for index in 0..<120 {
            await center.publish(
                category: .system, level: .info,
                title: "perf \(index)", message: "bounded publish")
        }
        let elapsed = seconds(since: start)
        let count = await center.recordCount()
        XCTAssertEqual(count, 120, "the 200-record ring must not prune below the load")
        XCTAssertLessThan(elapsed, 15.0, "120 publishes (two persists each) took \(elapsed)s")
    }

    func testTaskStoreTransitionBudget() async throws {
        let store = AgentTaskStore(
            ledgerURL: root.appendingPathComponent("tasks.json"), metrics: nil)
        var ids: [String] = []
        let start = Date()
        for index in 0..<50 {
            let record = try await store.create(
                requestID: "req-\(index)", agentID: "agent-perf",
                toolID: "engine.shadow_cos.briefing", engine: "shadow_cos",
                leaseID: "lease-1")
            ids.append(record.id)
        }
        for id in ids {
            _ = try await store.transition(id: id, to: .queued)
            _ = try await store.transition(id: id, to: .running)
        }
        let elapsed = seconds(since: start)
        let all = await store.allTasks()
        XCTAssertEqual(all.count, 50)
        XCTAssertLessThan(elapsed, 10.0, "50 creates + 100 transitions took \(elapsed)s")
    }

    func testBackupCreateBudget() async throws {
        let directory = root.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = String(repeating: "x", count: 128 * 1_024)
        var catalog: [BackupCatalogItem] = []
        for index in 0..<8 {
            let item = BackupCatalogItem(
                identifier: "ledger/perf-\(index).json", kind: "ledger",
                url: root.appendingPathComponent("targets").appendingPathComponent("perf-\(index).json"))
            try FileManager.default.createDirectory(
                at: item.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{\"payload\":\"\(payload)\"}".utf8).write(to: item.url)
            catalog.append(item)
        }
        let service = NodeBackupService(directory: directory, catalog: catalog)
        let start = Date()
        let report = await service.create()
        let elapsed = seconds(since: start)
        XCTAssertTrue(report.ok, report.detail)
        XCTAssertEqual(report.snapshot?.itemCount, 8)
        XCTAssertLessThan(elapsed, 5.0, "8 × 128 KiB snapshot took \(elapsed)s")
    }
}
