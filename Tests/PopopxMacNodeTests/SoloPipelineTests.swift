import XCTest
@testable import PopopxMacNode

/// Sprint 3 ④: the closed Solo → Zero Trust → Sentinel chain — plan parsing
/// refuses self-elevation and path escapes, every executed step carries a
/// one-time credential, sentinel decisions can stop the run, and the audit
/// trail survives a restart.
final class SoloPipelineTests: XCTestCase {
    private let device = "device-1"

    private actor StepExecutor {
        private(set) var calls: [SoloPlanStep] = []
        var failureAt: Int?

        func setFailure(at index: Int?) { failureAt = index }

        func execute(_ step: SoloPlanStep) throws -> String {
            if let failureAt, step.index == failureAt {
                throw ExecutorFailure.refused
            }
            calls.append(step)
            return "ok:\(step.capability.rawValue)"
        }
    }

    private enum ExecutorFailure: Error { case refused }

    private func makeDirectory(_ name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makePolicy(deviceID: String? = nil) -> ZeroTrustPolicy {
        var operations = ["solo.plan"]
        operations.append(contentsOf: SoloCapability.allCases.map { "solo.\($0.rawValue)" })
        return ZeroTrustPolicy(rules: [
            ZeroTrustRule(deviceID: deviceID ?? device, operations: operations, resourcePrefixes: ["clip/", "workspace"])
        ])
    }

    private struct Harness {
        let pipeline: SoloExecutionPipeline
        let runtime: ExecutionTaskRuntime
        let point: ZeroTrustDecisionPoint
        let sentinel: SentinelEventCollector
        let workspace: URL
    }

    private func makeHarness(
        sentinelRules: [SentinelRule] = SentinelRule.standard
    ) -> Harness {
        let state = makeDirectory("solo-state")
        let workspace = makeDirectory("solo-workspace")
        let runtime = ExecutionTaskRuntime(ledgerURL: state.appendingPathComponent("execution-tasks.json"))
        let point = ZeroTrustDecisionPoint(
            ledgerURL: state.appendingPathComponent("zero-trust.json"),
            signer: ZeroTrustSigner(key: Data(repeating: 0x42, count: 32)),
            policy: makePolicy()
        )
        let sentinel = SentinelEventCollector(
            ledgerURL: state.appendingPathComponent("sentinel-audit.json"),
            rules: sentinelRules
        )
        let pipeline = SoloExecutionPipeline(
            runtime: runtime,
            decisionPoint: point,
            sentinel: sentinel
        )
        return Harness(pipeline: pipeline, runtime: runtime, point: point, sentinel: sentinel, workspace: workspace)
    }

    private func planJSON(_ steps: [(String, String)]) -> String {
        let body = steps.map { "{\"capability\":\"\($0.0)\",\"resource\":\"\($0.1)\"}" }
            .joined(separator: ",")
        return "{\"goal\":\"ship a clip\",\"steps\":[\(body)]}"
    }

    // MARK: Happy path

    func testFullChainCompletesAndRecordsTheTask() async throws {
        let harness = makeHarness()
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "clip/intro.mp4"), ("normalize_audio", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(report.steps.count, 2)
        XCTAssertTrue(report.steps.allSatisfy { $0.state == "completed" })
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 2)
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .completed)
        XCTAssertEqual(record?.satisfied, [.identity, .authorization])
        let auditCount = await harness.sentinel.eventCount()
        XCTAssertEqual(auditCount, 0, "a clean run raises no sentinel events")
    }

    // MARK: Plan refusals

    func testCapabilitySelfElevationIsRefusedBeforeExecution() async throws {
        let harness = makeHarness()
        let executor = StepExecutor()
        let plan = planJSON([("shell_exec", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("capability not allowed"))
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0, "a refused plan executes nothing")
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .failed)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.filter { $0.event.kind == "plan_refused" }.count, 1)
    }

    func testPathTraversalResourceIsRefused() async throws {
        let harness = makeHarness()
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "../escape.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("escapes the workspace"), report.detail)
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
    }

    func testSymlinkEscapingTheWorkspaceIsRefused() async throws {
        let harness = makeHarness()
        let outside = makeDirectory("solo-outside").appendingPathComponent("secret.mp4")
        try Data("outside".utf8).write(to: outside)
        let link = harness.workspace.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "link.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("escapes the workspace"), report.detail)
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
    }

    func testOversizedPlanIsRefused() async throws {
        let harness = makeHarness()
        let executor = StepExecutor()
        let steps = Array(repeating: ("render_video", "clip/a.mp4"), count: SoloAutopilotPlanner.maximumSteps + 1)
        let report = await harness.pipeline.run(
            planText: planJSON(steps), deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }
        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("exceeds the limit"))
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
    }

    // MARK: Zero trust

    func testRevokedDeviceStopsTheRunBeforeAnyStep() async throws {
        let harness = makeHarness()
        try await harness.point.revoke(deviceID: device)
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("revoked"), report.detail)
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.filter { $0.event.kind == "policy_denial" }.count, 1)
    }

    // MARK: Sentinel decisions

    func testBlockOperationDecisionStopsRemainingSteps() async throws {
        let rules = [SentinelRule(kind: "step_failed", action: .blockOperation, reason: "block on step failure")]
        let harness = makeHarness(sentinelRules: rules)
        let executor = StepExecutor()
        await executor.setFailure(at: 0)
        let plan = planJSON([("render_video", "clip/intro.mp4"), ("normalize_audio", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .blocked)
        XCTAssertEqual(report.steps.count, 1)
        XCTAssertEqual(report.steps.first?.state, "failed")
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0, "the failing step throws before recording a call")
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.last?.decision.action, .blockOperation)
    }

    func testPauseTaskDecisionReportsPaused() async throws {
        let rules = [SentinelRule(kind: "step_failed", action: .pauseTask, reason: "pause on step failure")]
        let harness = makeHarness(sentinelRules: rules)
        let executor = StepExecutor()
        await executor.setFailure(at: 0)
        let plan = planJSON([("render_video", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, deviceID: device, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .paused)
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .failed)
    }

    // MARK: Sentinel collector

    func testDefaultRulesMapIntegrityViolationsToBlock() async {
        let collector = SentinelEventCollector()
        let event = SentinelEvent(
            at: Date(), kind: "integrity_violation", severity: .critical,
            subject: "exec-1", detail: "hash mismatch"
        )
        let decision = try? await collector.record(event)
        XCTAssertEqual(decision?.action, .blockOperation)
    }

    func testUnknownCriticalEventFallsBackToBlock() async {
        let collector = SentinelEventCollector(rules: [])
        let critical = SentinelEvent(at: Date(), kind: "unheard_of", severity: .critical, subject: "n", detail: "d")
        let info = SentinelEvent(at: Date(), kind: "unheard_of_too", severity: .info, subject: "n", detail: "d")
        let criticalDecision = try? await collector.record(critical)
        let infoDecision = try? await collector.record(info)
        XCTAssertEqual(criticalDecision?.action, .blockOperation)
        XCTAssertEqual(infoDecision?.action, .logOnly)
    }

    func testAuditTrailSurvivesARestart() async {
        let directory = makeDirectory("solo-audit")
        let url = directory.appendingPathComponent("sentinel-audit.json")
        let first = SentinelEventCollector(ledgerURL: url)
        let event = SentinelEvent(at: Date(), kind: "policy_denial", severity: .warning, subject: device, detail: "denied")
        _ = try? await first.record(event)

        let second = SentinelEventCollector(ledgerURL: url)
        let count = await second.eventCount()
        XCTAssertEqual(count, 1)
        let trail = await second.auditTrail()
        XCTAssertEqual(trail.first?.event.kind, "policy_denial")
    }

    func testReadOnlyAuditLedgerRefusesToRecord() async throws {
        let directory = makeDirectory("solo-audit-ro")
        let url = directory.appendingPathComponent("sentinel-audit.json")
        let future = """
        {"schema_version": 99, "saved_at": \(Int(Date().timeIntervalSince1970)), "payload": {"entries": []}}
        """
        try Data(future.utf8).write(to: url)
        let collector = SentinelEventCollector(ledgerURL: url)
        do {
            _ = try await collector.record(SentinelEvent(
                at: Date(), kind: "policy_denial", severity: .warning, subject: device, detail: "denied"))
            XCTFail("an unrecordable decision must throw")
        } catch {
            guard case .ledgerUnavailable = error as? SentinelError else {
                return XCTFail("unexpected \(error)")
            }
        }
    }
}
