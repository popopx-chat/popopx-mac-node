import XCTest
import CryptoKit
@testable import PopopxMacNode

/// Sprint 3 ④ / Phase 1(b): the closed Solo → Zero Trust → Sentinel chain — the
/// run executes as a registry-minted principal (never a bare deviceID string),
/// plan parsing refuses self-elevation and path escapes, every executed step
/// carries a one-time credential, sentinel decisions can stop the run, and a
/// live revocation stops the chain at the next hop.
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

    /// The composition-root stand-in: the pairing directory the registry
    /// re-asks on every validation.
    private actor DeviceDirectory {
        let deviceID: String
        let publicKey: String
        let capabilities: Set<String>
        private var revoked = false

        init(deviceID: String, publicKey: String, capabilities: Set<String>) {
            self.deviceID = deviceID
            self.publicKey = publicKey
            self.capabilities = capabilities
        }

        func setRevoked(_ value: Bool) { revoked = value }

        func device(_ key: String) -> VerifiedDevice? {
            guard key == publicKey else { return nil }
            return VerifiedDevice(
                deviceID: deviceID,
                publicKeyBase64URL: publicKey,
                admittedCapabilities: capabilities,
                revoked: revoked
            )
        }
    }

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
        let registry: VerifiedPrincipalRegistry
        let directory: DeviceDirectory
        let session: VerifiedPrincipalSession
        let workspace: URL
    }

    private func makeHarness(
        sentinelRules: [SentinelRule] = SentinelRule.standard
    ) async throws -> Harness {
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

        var capabilities: Set<String> = ["solo.plan"]
        capabilities.formUnion(SoloCapability.allCases.map { "solo.\($0.rawValue)" })
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        let directory = DeviceDirectory(deviceID: device, publicKey: publicKey, capabilities: capabilities)
        let registry = VerifiedPrincipalRegistry(deviceProvider: { key in
            await directory.device(key)
        })
        let challenge = try await registry.beginChallenge(publicKeyBase64URL: publicKey)
        let signature = try key.signature(for: Data(challenge.signingBody.utf8))
        let session = try await registry.mint(
            publicKeyBase64URL: publicKey,
            challenge: challenge,
            signatureBase64URL: MeshCrypto.base64URL(signature),
            capabilities: capabilities
        )
        return Harness(
            pipeline: pipeline, runtime: runtime, point: point, sentinel: sentinel,
            registry: registry, directory: directory, session: session, workspace: workspace
        )
    }

    private func planJSON(_ steps: [(String, String)]) -> String {
        let body = steps.map { "{\"capability\":\"\($0.0)\",\"resource\":\"\($0.1)\"}" }
            .joined(separator: ",")
        return "{\"goal\":\"ship a clip\",\"steps\":[\(body)]}"
    }

    // MARK: Happy path

    func testFullChainCompletesAndRecordsTheTask() async throws {
        let harness = try await makeHarness()
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "clip/intro.mp4"), ("normalize_audio", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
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

    // MARK: Principal

    func testRevokedPrincipalStopsTheRunAtTheIdentityGate() async throws {
        let harness = try await makeHarness()
        await harness.directory.setRevoked(true)
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("revoked"), report.detail)
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .failed)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.filter { $0.event.kind == "auth_failure" }.count, 1)
    }

    func testRevocationMidRunStopsBeforeTheNextStep() async throws {
        let harness = try await makeHarness()
        let plan = planJSON([("render_video", "clip/intro.mp4"), ("normalize_audio", "clip/intro.mp4")])
        let directory = harness.directory

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
        ) { step in
            await directory.setRevoked(true)
            return "executed:\(step.index)"
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertEqual(report.steps.count, 1, "the second step is never executed after revocation")
        XCTAssertEqual(report.steps.first?.state, "completed")
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.filter { $0.event.kind == "policy_denial" }.count, 1)
    }

    // MARK: Plan refusals

    func testCapabilitySelfElevationIsRefusedBeforeExecution() async throws {
        let harness = try await makeHarness()
        let executor = StepExecutor()
        let plan = planJSON([("shell_exec", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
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
        let harness = try await makeHarness()
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "../escape.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("escapes the workspace"), report.detail)
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
    }

    func testSymlinkEscapingTheWorkspaceIsRefused() async throws {
        let harness = try await makeHarness()
        let outside = makeDirectory("solo-outside").appendingPathComponent("secret.mp4")
        try Data("outside".utf8).write(to: outside)
        let link = harness.workspace.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "link.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
        ) { step in
            try await executor.execute(step)
        }

        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("escapes the workspace"), report.detail)
        let calls = await executor.calls
        XCTAssertEqual(calls.count, 0)
    }

    func testOversizedPlanIsRefused() async throws {
        let harness = try await makeHarness()
        let executor = StepExecutor()
        let steps = Array(repeating: ("render_video", "clip/a.mp4"), count: SoloAutopilotPlanner.maximumSteps + 1)
        let report = await harness.pipeline.run(
            planText: planJSON(steps), session: harness.session, workspaceRoot: harness.workspace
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
        let harness = try await makeHarness()
        try await harness.point.revoke(deviceID: device)
        let executor = StepExecutor()
        let plan = planJSON([("render_video", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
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
        let harness = try await makeHarness(sentinelRules: rules)
        let executor = StepExecutor()
        await executor.setFailure(at: 0)
        let plan = planJSON([("render_video", "clip/intro.mp4"), ("normalize_audio", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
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
        let harness = try await makeHarness(sentinelRules: rules)
        let executor = StepExecutor()
        await executor.setFailure(at: 0)
        let plan = planJSON([("render_video", "clip/intro.mp4")])

        let report = await harness.pipeline.run(
            planText: plan, session: harness.session, workspaceRoot: harness.workspace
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
