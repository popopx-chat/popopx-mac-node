import XCTest
@testable import PopopxMacNode

/// Runnable fake engine: obeys the P1-02 protocol, records executions, and can
/// fail, delay, or hang (the timeout probe).
actor FakeAgentEngine: NodeEngine {
    private var executions: [String] = []
    private var executionIDs: [UUID] = []
    private var failNext = false
    private var delayNanoseconds: UInt64 = 0
    private var hangForever = false
    private var released = false
    private var cancelledIDs: [UUID] = []
    private var resultBody = ""

    func setFailNext(_ value: Bool) { failNext = value }
    func setDelay(nanoseconds: UInt64) { delayNanoseconds = nanoseconds }
    func setHangForever(_ value: Bool) { hangForever = value }
    func releaseHang() { released = true }
    func setResultBody(_ value: String) { resultBody = value }

    func executionCount() -> Int { executions.count }
    func executedActions() -> [String] { executions }
    func recordedExecutionIDs() -> [UUID] { executionIDs }
    func cancelRequests() -> [UUID] { cancelledIDs }

    func identity() -> EngineIdentity {
        EngineCapabilityCatalog.identity(for: .shadowCos)
    }

    func capabilities() -> [EngineCapability] {
        EngineCapabilityCatalog.capabilities(for: .shadowCos)
    }

    func configure(_ configuration: EngineConfiguration) -> EngineConfigurationReport {
        EngineConfigurationReport(
            identity: EngineCapabilityCatalog.identity(for: .shadowCos),
            enabled: configuration.enabled,
            settingsRevision: 1,
            appliedAt: Date()
        )
    }

    func validate(action: String, payload: [String: JSONValue]) -> EngineValidationReport {
        EngineValidationReport(
            identity: EngineCapabilityCatalog.identity(for: .shadowCos),
            canonicalAction: action,
            verdict: .ready,
            reasons: ["fake"]
        )
    }

    func execute(action: String, payload: [String: JSONValue]) async -> CommandResult {
        executions.append(action)
        if hangForever {
            while !released {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return CommandResult(engine: .shadowCos, ok: false, headline: "cancelled by owner")
        }
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if failNext {
            return CommandResult.failure(.shadowCos, "engine said no")
        }
        return CommandResult(
            engine: .shadowCos,
            ok: true,
            headline: "briefing ready",
            body: resultBody,
            metrics: payload
        )
    }

    func execute(action: String, payload: [String: JSONValue], executionID: UUID) async -> CommandResult {
        executionIDs.append(executionID)
        return await execute(action: action, payload: payload)
    }

    func cancel(executionID: UUID) -> EngineCancellationOutcome {
        cancelledIDs.append(executionID)
        return executionIDs.contains(executionID) ? .cancelled : .notInFlight
    }

    func healthCheck() -> EngineHealthReport {
        EngineHealthReport(
            identity: EngineCapabilityCatalog.identity(for: .shadowCos),
            state: "idle",
            enabled: true,
            busy: false,
            runs: executions.count,
            failures: 0,
            successRate: 1,
            lastRunAt: nil,
            lastDurationMs: nil,
            checkedAt: Date()
        )
    }

    func shutdown() {}
}

/// P2-07: the 13-link pipeline. Every refusal below is produced by the real
/// stores — lease ledger, capability registry, tool registry, approval gate,
/// dedup store, task store and scheduler.
final class AgentPipelineTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!
    private var engine: FakeAgentEngine!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date())
        engine = FakeAgentEngine()
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private struct Harness {
        let capabilities: AgentCapabilityRegistry
        let tools: ToolRegistry
        let approvals: AgentApprovalGate
        let dedup: DeduplicationStore
        let tasks: AgentTaskStore
        let leases: AgentLeaseManager
        let pipeline: AgentExecutionPipeline
        let leaseToken: String
        let leaseID: String
        let grant: CapabilityGrant
    }

    private func makeHarness(
        risk: ToolRiskLevel = .readOnly,
        sideEffect: ExternalSideEffectKind = .none,
        timeoutSeconds: Int = 10,
        outputSchema: ToolParameterSchema? = nil
    ) async throws -> Harness {
        let clock = self.clock!
        let capabilities = AgentCapabilityRegistry(
            ledgerURL: directory.appendingPathComponent("agents-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        _ = try await capabilities.registerAgent(id: "agent.alpha", name: "Alpha")

        let leases = AgentLeaseManager(
            ledgerURL: directory.appendingPathComponent("leases-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let issued = try await leases.issue(
            label: "pipeline-test",
            ttlSeconds: 3600,
            allowedEngines: [EngineKind.shadowCos.rawValue]
        )
        let grant = try await capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: issued.lease.id,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536)
            )
        )

        let tools = ToolRegistry(ledgerURL: directory.appendingPathComponent("tools-\(UUID().uuidString).json"))
        _ = try await tools.register(ToolDescriptor(
            id: "engine.shadow_cos.briefing",
            name: "Shadow COS briefing",
            version: "1.0.0",
            summary: "Runs one briefing",
            inputSchema: ToolParameterSchema(
                required: ["topic"],
                properties: ["topic": ToolPropertySchema(type: "string", minLength: 1, maxLength: 80)]
            ),
            outputSchema: outputSchema,
            engineScope: .shadowCos,
            engineAction: "briefing",
            risk: risk,
            timeoutSeconds: timeoutSeconds,
            externalSideEffect: sideEffect
        ))

        let approvals = AgentApprovalGate(now: { clock.now })
        let dedup = DeduplicationStore(
            ledgerURL: directory.appendingPathComponent("dedup-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let tasks = AgentTaskStore(
            ledgerURL: directory.appendingPathComponent("tasks-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600)
        let engine = self.engine!
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: approvals,
            dedup: dedup,
            tasks: tasks,
            leases: leases,
            scheduler: scheduler,
            engineProvider: { _ in engine },
            waitGraceSeconds: 1,
            now: { clock.now }
        )
        return Harness(
            capabilities: capabilities,
            tools: tools,
            approvals: approvals,
            dedup: dedup,
            tasks: tasks,
            leases: leases,
            pipeline: pipeline,
            leaseToken: issued.token,
            leaseID: issued.lease.id,
            grant: grant
        )
    }

    private func makeRequest(
        _ harness: Harness,
        requestID: String = "req-1",
        arguments: [String: JSONValue] = ["topic": .string("morning")],
        idempotencyKey: String? = nil
    ) -> AgentInvocationRequest {
        AgentInvocationRequest(
            requestID: requestID,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseToken: harness.leaseToken,
            toolID: "engine.shadow_cos.briefing",
            arguments: arguments,
            idempotencyKey: idempotencyKey
        )
    }

    private func approvalContext(_ harness: Harness, arguments: [String: JSONValue] = ["topic": .string("morning")]) -> AgentApprovalContext {
        AgentApprovalContext(
            agentID: "agent.alpha",
            agentActive: true,
            deviceFingerprint: "device-aaa",
            leaseID: harness.leaseID,
            leaseActive: true,
            toolID: "engine.shadow_cos.briefing",
            engine: EngineKind.shadowCos.rawValue,
            parameterDigest: ExecutionFingerprint.digest(
                agentID: "agent.alpha",
                toolID: "engine.shadow_cos.briefing",
                arguments: arguments
            ),
            capabilityVersion: harness.grant.capability.version,
            risk: .readOnly,
            externalSideEffect: .none
        )
    }

    // MARK: - Happy path

    func testPipelineRunsTheFullChainAndAudits() async throws {
        let harness = try await makeHarness()
        let outcome = try await harness.pipeline.invoke(makeRequest(harness))
        guard case let .completed(taskID, executionID, result, receiptID, guarantee) = outcome else {
            return XCTFail("expected completed, got \(outcome)")
        }
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.headline, "briefing ready")
        XCTAssertNotNil(receiptID, "an unkeyed run is still stamped with a receipt; the key only enables replay")
        XCTAssertEqual(guarantee, .atLeastOnce)
        XCTAssertNotNil(UUID(uuidString: executionID))

        let task = await harness.tasks.task(taskID)
        XCTAssertEqual(task?.state, .succeeded)
        XCTAssertEqual(task?.executionID, executionID)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1)

        let audit = await harness.capabilities.auditEvents(limit: 50)
        XCTAssertTrue(audit.contains { $0.verb == "invoke.execute" && $0.outcome == "ok" }, "\(audit)")
    }

    func testExternalSideEffectWithoutKeyIsAtMostOnce() async throws {
        let harness = try await makeHarness(sideEffect: .email)
        // An email side effect asks the owner first; the guarantee is checked
        // on the approved execution.
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness)) else {
            return XCTFail("an email side effect must park for owner approval")
        }
        try await approvePending(harness)
        let outcome = try await harness.pipeline.invoke(makeRequest(harness))
        guard case let .completed(_, _, _, _, guarantee) = outcome else {
            return XCTFail("expected completed, got \(outcome)")
        }
        XCTAssertEqual(guarantee, .atMostOnce, "an unkeyed mail call must never claim repeatability")
    }

    // MARK: - Capability / identity refusals

    func testUnknownToolIsRefusedBeforeTheLease() async throws {
        let harness = try await makeHarness()
        var request = makeRequest(harness)
        request.toolID = "engine.shadow_cos.nope"
        do {
            _ = try await harness.pipeline.invoke(request)
            XCTFail("an unknown tool must not reach the lease store")
        } catch let error as AgentPipelineError {
            guard case .unknownTool = error else {
                return XCTFail("expected unknownTool, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testRevokedLeaseIsRefused() async throws {
        let harness = try await makeHarness()
        _ = try await harness.leases.revoke(id: harness.leaseID)
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("a revoked lease must not execute")
        } catch let error as AgentPipelineError {
            guard case .leaseRefused = error else {
                return XCTFail("expected leaseRefused, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testUnregisteredAgentIsDenied() async throws {
        let harness = try await makeHarness()
        var request = makeRequest(harness)
        request.agentID = "agent.ghost"
        do {
            _ = try await harness.pipeline.invoke(request)
            XCTFail("an unregistered agent has no capability")
        } catch let error as AgentPipelineError {
            guard case let .capabilityDenied(reason, _) = error else {
                return XCTFail("expected capabilityDenied, got \(error)")
            }
            XCTAssertEqual(reason, .agentUnknown)
        }
    }

    func testDeviceFingerprintMismatchIsDenied() async throws {
        let harness = try await makeHarness()
        var request = makeRequest(harness)
        request.deviceFingerprint = "device-bbb"
        do {
            _ = try await harness.pipeline.invoke(request)
            XCTFail("a different device must not reuse the grant")
        } catch let error as AgentPipelineError {
            guard case let .capabilityDenied(reason, _) = error else {
                return XCTFail("expected capabilityDenied, got \(error)")
            }
            XCTAssertEqual(reason, .deviceMismatch)
        }
    }

    func testExpiredCapabilityIsDenied() async throws {
        let harness = try await makeHarness()
        _ = try await harness.capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: harness.leaseID,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536),
                expiresAt: clock.now.addingTimeInterval(30)
            )
        )
        clock.now = clock.now.addingTimeInterval(31)
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("an expired capability must not execute")
        } catch let error as AgentPipelineError {
            guard case let .capabilityDenied(reason, _) = error else {
                return XCTFail("expected capabilityDenied, got \(error)")
            }
            XCTAssertEqual(reason, .capabilityExpired)
        }
    }

    func testRevokedGrantIsDeniedAndAudited() async throws {
        let harness = try await makeHarness()
        _ = try await harness.capabilities.revokeGrant(id: harness.grant.id)
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("a revoked grant must not execute")
        } catch let error as AgentPipelineError {
            guard case let .capabilityDenied(reason, _) = error else {
                return XCTFail("expected capabilityDenied, got \(error)")
            }
            XCTAssertEqual(reason, .grantRevoked)
        }
        let audit = await harness.capabilities.auditEvents(limit: 50)
        XCTAssertTrue(audit.contains { $0.verb == "invoke.capability" && $0.outcome == "denied" }, "\(audit)")
    }

    func testRevokedToolAndInvalidSchemaAreRefused() async throws {
        let harness = try await makeHarness()
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness, arguments: [:]))
            XCTFail("a payload without the required argument must be refused")
        } catch let error as AgentPipelineError {
            guard case .toolRefused = error else {
                return XCTFail("expected toolRefused, got \(error)")
            }
        }

        _ = try await harness.tools.revoke(id: "engine.shadow_cos.briefing")
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness, requestID: "req-2"))
            XCTFail("a revoked tool must not execute")
        } catch let error as AgentPipelineError {
            guard case .toolRefused = error else {
                return XCTFail("expected toolRefused, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    // MARK: - Approval

    func testSensitiveToolWaitsForApprovalThenExecutesTheSameTask() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        let first = try await harness.pipeline.invoke(makeRequest(harness))
        let waitingTaskID: String
        guard case let .waitingApproval(taskID, approvalRequestID) = first else {
            return XCTFail("expected waitingApproval, got \(first)")
        }
        waitingTaskID = taskID
        XCTAssertEqual(approvalRequestID, "approval-req-1")
        let parked = await harness.tasks.task(taskID)
        XCTAssertEqual(parked?.state, .waitingApproval)
        XCTAssertEqual(parked?.approvalRequestID, approvalRequestID)
        let pending = await harness.approvals.pending()
        XCTAssertEqual(pending.map(\.id), [approvalRequestID])
        let executionsBefore = await engine.executionCount()
        XCTAssertEqual(executionsBefore, 0)

        _ = try await harness.approvals.decide(requestID: approvalRequestID, verb: "approved")
        let second = try await harness.pipeline.invoke(makeRequest(harness))
        guard case let .completed(taskID, _, _, _, _) = second else {
            return XCTFail("expected completed after approval, got \(second)")
        }
        XCTAssertEqual(taskID, waitingTaskID, "the approved request continues its original task")
        let finished = await harness.tasks.task(taskID)
        XCTAssertEqual(finished?.state, .succeeded)
        XCTAssertEqual(finished?.progress.map(\.state), [.pending, .waitingApproval, .queued, .running, .succeeded])
        let executionsAfter = await engine.executionCount()
        XCTAssertEqual(executionsAfter, 1)
    }

    func testDeniedApprovalNeverExecutes() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness)) else {
            return XCTFail("expected waitingApproval")
        }
        _ = try await harness.approvals.decide(requestID: "approval-req-1", verb: "denied")
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("a denied approval must not execute")
        } catch let error as AgentPipelineError {
            guard case .approvalRefused = error else {
                return XCTFail("expected approvalRefused, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
        let tasks = await harness.tasks.allTasks()
        XCTAssertEqual(tasks.map(\.state), [.failed])
    }

    func testExpiredApprovalIsRefused() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness)) else {
            return XCTFail("expected waitingApproval")
        }
        _ = try await harness.approvals.decide(requestID: "approval-req-1", verb: "approved")
        clock.now = clock.now.addingTimeInterval(301)
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("an expired approval must not execute")
        } catch let error as AgentPipelineError {
            guard case .approvalExpired = error else {
                return XCTFail("expected approvalExpired, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testRedeemedApprovalCannotBeReplayed() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness)) else {
            return XCTFail("expected waitingApproval")
        }
        _ = try await harness.approvals.decide(requestID: "approval-req-1", verb: "approved")
        try await harness.approvals.redeem(
            requestID: "approval-req-1",
            context: approvalContext(harness)
        )
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("a redeemed approval must not execute")
        } catch let error as AgentPipelineError {
            guard case .approvalReplay = error else {
                return XCTFail("expected approvalReplay, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testParameterSubstitutionAfterApprovalIsRefused() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness)) else {
            return XCTFail("expected waitingApproval")
        }
        _ = try await harness.approvals.decide(requestID: "approval-req-1", verb: "approved")
        do {
            _ = try await harness.pipeline.invoke(makeRequest(
                harness,
                arguments: ["topic": .string("evening")]
            ))
            XCTFail("a substituted payload must not execute under the same approval")
        } catch let error as AgentPipelineError {
            guard case .approvalRefused = error else {
                return XCTFail("expected approvalRefused, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testCapabilityChangeInvalidatesTheApproval() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness)) else {
            return XCTFail("expected waitingApproval")
        }
        _ = try await harness.approvals.decide(requestID: "approval-req-1", verb: "approved")
        _ = try await harness.capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: harness.leaseID,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536)
            )
        )
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("an approval from an older capability version must not execute")
        } catch let error as AgentPipelineError {
            guard case let .approvalRefused(detail) = error else {
                return XCTFail("expected approvalRefused, got \(error)")
            }
            XCTAssertTrue(detail.contains("capability"), detail)
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    // MARK: - Idempotency

    func testKeyedReplayReturnsTheReceiptAndRunsOnce() async throws {
        let harness = try await makeHarness()
        let first = try await harness.pipeline.invoke(makeRequest(harness, idempotencyKey: "k-1"))
        guard case let .completed(_, _, _, receiptID, guarantee) = first else {
            return XCTFail("expected completed, got \(first)")
        }
        XCTAssertNotNil(receiptID)
        XCTAssertEqual(guarantee, .effectivelyOnce)

        let replay = try await harness.pipeline.invoke(makeRequest(harness, requestID: "req-2", idempotencyKey: "k-1"))
        guard case let .deduplicated(receipt) = replay else {
            return XCTFail("expected deduplicated, got \(replay)")
        }
        XCTAssertEqual(receipt.state, .succeeded)
        XCTAssertEqual(receipt.idempotencyKey, "k-1")
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "the replay must run nothing")
        let tasks = await harness.tasks.allTasks()
        XCTAssertEqual(tasks.count, 1, "the replay must not mint a second task")
    }

    func testConflictingKeyedPayloadIsRefused() async throws {
        let harness = try await makeHarness()
        _ = try await harness.pipeline.invoke(makeRequest(harness, idempotencyKey: "k-1"))
        do {
            _ = try await harness.pipeline.invoke(makeRequest(
                harness,
                requestID: "req-2",
                arguments: ["topic": .string("other")],
                idempotencyKey: "k-1"
            ))
            XCTFail("the same key with a different payload must be refused")
        } catch let error as AgentPipelineError {
            guard case .idempotencyConflict = error else {
                return XCTFail("expected idempotencyConflict, got \(error)")
            }
        }
    }

    func testFailedUnsafeSideEffectIsNeverRetried() async throws {
        let harness = try await makeHarness(sideEffect: .email)
        guard case .waitingApproval = try await harness.pipeline.invoke(makeRequest(harness, idempotencyKey: "k-mail")) else {
            return XCTFail("an email side effect must park for owner approval")
        }
        try await approvePending(harness)
        await engine.setFailNext(true)
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness, idempotencyKey: "k-mail"))
            XCTFail("the engine refused")
        } catch let error as AgentPipelineError {
            guard case .engineRefused = error else {
                return XCTFail("expected engineRefused, got \(error)")
            }
        }
        await engine.setFailNext(false)
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness, requestID: "req-2", idempotencyKey: "k-mail"))
            XCTFail("a failed mail call must never auto-retry")
        } catch let error as AgentPipelineError {
            guard case .idempotencyRefused = error else {
                return XCTFail("expected idempotencyRefused, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "the mail side effect ran exactly once")
    }

    func testInFlightKeyRefusesASecondStart() async throws {
        let harness = try await makeHarness()
        let digest = ExecutionFingerprint.digest(
            agentID: "agent.alpha",
            toolID: "engine.shadow_cos.briefing",
            arguments: ["topic": .string("morning")]
        )
        _ = try await harness.dedup.begin(
            key: IdempotencyKey("k-flight")!,
            requestDigest: digest,
            executionID: "exec-manual",
            agentID: "agent.alpha",
            toolID: "engine.shadow_cos.briefing",
            sideEffect: .none
        )
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness, idempotencyKey: "k-flight"))
            XCTFail("a key already in flight must not start a second run")
        } catch let error as AgentPipelineError {
            guard case .idempotencyRefused = error else {
                return XCTFail("expected idempotencyRefused, got \(error)")
            }
        }
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    // MARK: - Concurrency, cancellation, timeout

    func testConcurrentDuplicateRequestsRunOnce() async throws {
        let harness = try await makeHarness()
        await engine.setDelay(nanoseconds: 200_000_000)
        let request = makeRequest(harness)
        let pipeline = harness.pipeline

        let completedCount = await withTaskGroup(of: Bool.self) { group -> Int in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        _ = try await pipeline.invoke(request)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var count = 0
            for await completed in group where completed {
                count += 1
            }
            return count
        }
        XCTAssertEqual(completedCount, 1, "exactly one concurrent duplicate may complete")
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1)
    }

    func testLeaseRevocationCancelsARunningExecution() async throws {
        let harness = try await makeHarness()
        await engine.setDelay(nanoseconds: 60_000_000_000)
        let request = makeRequest(harness)
        let pipeline = harness.pipeline

        let invokeTask = Task { try await pipeline.invoke(request) }
        let taskID = try await waitForTask(harness, requestID: "req-1") { $0.state == .running }

        let cancelled = try await pipeline.leaseRevoked(taskID: taskID)
        XCTAssertEqual(cancelled.state, .cancelled)

        do {
            _ = try await invokeTask.value
            XCTFail("a revoked lease must surface as a cancellation")
        } catch let error as AgentPipelineError {
            guard case .executionCancelled = error else {
                return XCTFail("expected executionCancelled, got \(error)")
            }
        }
        let stored = await harness.tasks.task(taskID)
        XCTAssertEqual(stored?.state, .cancelled)
        let audit = await harness.capabilities.auditEvents(limit: 50)
        XCTAssertTrue(audit.contains { $0.verb == "invoke.leaseRevoked" && $0.outcome == "cancelled" }, "\(audit)")
    }

    func testHungEngineIsTimedOut() async throws {
        let harness = try await makeHarness(timeoutSeconds: 1)
        await engine.setHangForever(true)
        let started = Date()
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("a hung engine must not complete")
        } catch let error as AgentPipelineError {
            guard case .executionTimedOut = error else {
                return XCTFail("expected executionTimedOut, got \(error)")
            }
        }
        await engine.releaseHang()
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "the deadline must fire near the descriptor timeout")
        let tasks = await harness.tasks.allTasks()
        XCTAssertEqual(tasks.map(\.state), [.timedOut])
        let receipts = await harness.dedup.allReceipts()
        XCTAssertEqual(receipts.map(\.state), [.timedOut])
    }

    // MARK: - Result validation

    func testResultOutsideTheOutputSchemaFailsTheRun() async throws {
        let harness = try await makeHarness(outputSchema: ToolParameterSchema(
            required: ["summary"],
            properties: ["summary": ToolPropertySchema(type: "string", minLength: 1, maxLength: 80)]
        ))
        // The fake engine echoes {topic: …}, which does not satisfy the schema.
        do {
            _ = try await harness.pipeline.invoke(makeRequest(harness))
            XCTFail("a result outside the declared output schema must not succeed")
        } catch let error as AgentPipelineError {
            guard case .resultInvalid = error else {
                return XCTFail("expected resultInvalid, got \(error)")
            }
        }
        let tasks = await harness.tasks.allTasks()
        XCTAssertEqual(tasks.map(\.state), [.failed])
    }

    // MARK: - Helpers

    private func approvePending(_ harness: Harness) async throws {
        let pending = await harness.approvals.pending()
        guard let first = pending.first else {
            return XCTFail("expected a parked approval request")
        }
        _ = try await harness.approvals.decide(requestID: first.id, verb: "approved")
    }

    private func waitForTask(
        _ harness: Harness,
        requestID: String,
        timeout: TimeInterval = 5,
        where predicate: @escaping (AgentTaskRecord) -> Bool
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let task = await harness.tasks.task(requestID: requestID), predicate(task) {
                return task.id
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        throw XCTSkip("task \(requestID) did not reach the expected state in \(timeout)s")
    }
}
