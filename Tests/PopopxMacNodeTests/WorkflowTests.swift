import XCTest
@testable import PopopxMacNode

/// P4-02: local automation workflows. Everything below drives the real
/// `WorkflowStore` ledgers, the real `AgentExecutionPipeline` (capability
/// registry, tool registry, approval gate, dedup, task store, scheduler) with
/// `FakeAgentEngine` as the only double, and the real console route.
final class WorkflowTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkflowTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Harness

    struct Harness {
        let tools: ToolRegistry
        let tasks: AgentTaskStore
        let approvals: AgentApprovalGate
        let store: WorkflowStore
        let coordinator: WorkflowCoordinator
        let pipeline: AgentExecutionPipeline
        let engine: FakeAgentEngine
        let leaseToken: String
        let agentID: String
        let fingerprint: String

        var identity: WorkflowExecutionIdentity {
            WorkflowExecutionIdentity(
                agentID: agentID,
                deviceFingerprint: fingerprint,
                leaseToken: leaseToken
            )
        }

        let storeDefinitionsURL: URL
        let storeRunsURL: URL
    }

    private func makeHarness(
        risk: ToolRiskLevel = .readOnly,
        sleeper: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Harness {
        let capabilities = AgentCapabilityRegistry(ledgerURL: directory.appendingPathComponent("agents.json"))
        _ = try await capabilities.registerAgent(id: "agent.alpha", name: "Alpha")
        let leases = AgentLeaseManager(ledgerURL: directory.appendingPathComponent("leases.json"))
        let issued = try await leases.issue(
            label: "workflow-test",
            ttlSeconds: 3600,
            allowedEngines: [EngineKind.shadowCos.rawValue]
        )
        let tools = ToolRegistry(ledgerURL: directory.appendingPathComponent("tools.json"))
        for (id, action) in [
            ("engine.shadow_cos.briefing", "briefing"),
            ("engine.shadow_cos.negotiation_prompt", "negotiation_prompt")
        ] {
            _ = try await tools.register(ToolDescriptor(
                id: id,
                name: id,
                version: "1.0.0",
                summary: "workflow step",
                inputSchema: ToolParameterSchema(additionalProperties: true),
                engineScope: .shadowCos,
                engineAction: action,
                risk: risk,
                timeoutSeconds: 10
            ))
        }
        _ = try await capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: issued.lease.id,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing", "engine.shadow_cos.negotiation_prompt"],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(
                    maxRunsPerHour: 100,
                    maxRuntimeSeconds: 300,
                    maxPayloadBytes: 65_536
                )
            )
        )
        let approvals = AgentApprovalGate()
        let dedup = DeduplicationStore(ledgerURL: directory.appendingPathComponent("dedup.json"))
        let tasks = AgentTaskStore(ledgerURL: directory.appendingPathComponent("tasks.json"))
        let scheduler = EngineScheduler(
            maximumConcurrency: 2,
            maximumCost: 16,
            defaultTimeoutSeconds: 600
        )
        let engine = FakeAgentEngine()
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: approvals,
            dedup: dedup,
            tasks: tasks,
            leases: leases,
            scheduler: scheduler,
            engineProvider: { _ in engine },
            waitGraceSeconds: 1
        )
        let definitionsURL = directory.appendingPathComponent("workflows/definitions.json")
        let runsURL = directory.appendingPathComponent("workflows/runs.json")
        // Fixed ledger clock: scheduler tests feed fake `tick(now:)` instants,
        // and `evaluate` treats a definition whose `createdAt` is after today's
        // occurrence as not due. `save` stamps `createdAt` from this clock — with
        // the real clock, "created now" outruns the fixed instants the moment
        // the wall clock passes 2026-12-08T09:00Z and the tick tests go red
        // forever. The anchor matches the `definition()` default.
        let store = WorkflowStore(
            definitionsURL: definitionsURL,
            runsURL: runsURL,
            now: { Date(timeIntervalSince1970: 1_790_000_000) }
        )
        let coordinator: WorkflowCoordinator
        if let sleeper {
            coordinator = WorkflowCoordinator(
                store: store, pipeline: pipeline, tools: tools, sleeper: sleeper
            )
        } else {
            coordinator = WorkflowCoordinator(store: store, pipeline: pipeline, tools: tools)
        }
        await coordinator.boot()
        return Harness(
            tools: tools,
            tasks: tasks,
            approvals: approvals,
            store: store,
            coordinator: coordinator,
            pipeline: pipeline,
            engine: engine,
            leaseToken: issued.token,
            agentID: "agent.alpha",
            fingerprint: "device-aaa",
            storeDefinitionsURL: definitionsURL,
            storeRunsURL: runsURL
        )
    }

    private func definition(
        id: String = "wf-demo",
        name: String = "Demo workflow",
        timezone: String = "UTC",
        schedule: WorkflowSchedule? = nil,
        missedRunPolicy: WorkflowMissedRunPolicy = .skip,
        steps: [WorkflowStepDefinition]? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 1_790_000_000)
    ) -> WorkflowDefinition {
        WorkflowDefinition(
            id: id,
            name: name,
            timezone: timezone,
            schedule: schedule,
            missedRunPolicy: missedRunPolicy,
            steps: steps ?? [
                WorkflowStepDefinition(id: "brief", toolID: "engine.shadow_cos.briefing", arguments: ["topic": .string("morning")]),
                WorkflowStepDefinition(
                    id: "negotiate",
                    toolID: "engine.shadow_cos.negotiation_prompt",
                    arguments: ["topic": .string("morning")],
                    dependsOn: ["brief"]
                )
            ],
            createdAt: createdAt
        )
    }

    private func instant(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: text)!
    }

    private func registeredToolIDs(_ harness: Harness) async -> Set<String> {
        Set(await harness.tools.allTools().map(\.id))
    }

    private func control(_ harness: Harness, _ request: WorkflowControlRequest) async -> WorkflowControlReport {
        await harness.coordinator.control(request)
    }

    // MARK: - Definition validation (10)

    func testValidDefinitionProducesNoIssues() async throws {
        let harness = try await makeHarness()
        let issues = WorkflowValidation.validate(definition(), registeredTools: await registeredToolIDs(harness))
        XCTAssertEqual(issues, [])
    }

    func testUnknownToolIsRejected() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(id: "ghost", toolID: "engine.shadow_cos.ghost")
        ])
        let issues = WorkflowValidation.validate(def, registeredTools: await registeredToolIDs(harness))
        XCTAssertEqual(issues.count, 1)
        XCTAssertTrue(issues[0].contains("未注册工具"), issues[0])
    }

    func testDuplicateStepIdentifiersAreRejected() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(id: "same", toolID: "engine.shadow_cos.briefing"),
            WorkflowStepDefinition(id: "same", toolID: "engine.shadow_cos.negotiation_prompt")
        ])
        let issues = WorkflowValidation.validate(def, registeredTools: await registeredToolIDs(harness))
        XCTAssertTrue(issues.contains { $0.contains("重复") }, "\(issues)")
    }

    func testSelfDependencyIsRejected() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(id: "loop", toolID: "engine.shadow_cos.briefing", dependsOn: ["loop"])
        ])
        let issues = WorkflowValidation.validate(def, registeredTools: await registeredToolIDs(harness))
        XCTAssertTrue(issues.contains { $0.contains("依赖自身") }, "\(issues)")
    }

    func testDependencyCycleIsRejected() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(id: "a", toolID: "engine.shadow_cos.briefing", dependsOn: ["b"]),
            WorkflowStepDefinition(id: "b", toolID: "engine.shadow_cos.negotiation_prompt", dependsOn: ["a"])
        ])
        let issues = WorkflowValidation.validate(def, registeredTools: await registeredToolIDs(harness))
        XCTAssertTrue(issues.contains { $0.contains("成环") }, "\(issues)")
        XCTAssertNil(WorkflowValidation.topologicalOrder(of: def.steps))
    }

    func testUnknownDependencyIsRejected() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(id: "a", toolID: "engine.shadow_cos.briefing", dependsOn: ["missing"])
        ])
        let issues = WorkflowValidation.validate(def, registeredTools: await registeredToolIDs(harness))
        XCTAssertTrue(issues.contains { $0.contains("不存在的步骤") }, "\(issues)")
    }

    func testStepCapIsEnforced() async throws {
        let harness = try await makeHarness()
        let steps = (0...(WorkflowValidation.maximumSteps)).map {
            WorkflowStepDefinition(id: "s\($0)", toolID: "engine.shadow_cos.briefing")
        }
        let issues = WorkflowValidation.validate(definition(steps: steps), registeredTools: await registeredToolIDs(harness))
        XCTAssertTrue(issues.contains { $0.contains("步骤数") }, "\(issues)")
    }

    func testTimeoutRangeIsEnforced() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(id: "a", toolID: "engine.shadow_cos.briefing", timeoutSeconds: 0),
            WorkflowStepDefinition(id: "b", toolID: "engine.shadow_cos.briefing", timeoutSeconds: 4000)
        ])
        let issues = WorkflowValidation.validate(def, registeredTools: await registeredToolIDs(harness))
        XCTAssertEqual(issues.filter { $0.contains("超时") }.count, 2, "\(issues)")
    }

    func testTimezoneAndScheduleBounds() async throws {
        let harness = try await makeHarness()
        let tools = await registeredToolIDs(harness)
        var def = definition(timezone: "Not/AZone")
        XCTAssertTrue(WorkflowValidation.validate(def, registeredTools: tools).contains { $0.contains("时区") })

        def = definition(schedule: WorkflowSchedule(hour: 24, minute: 60, weekdays: [0, 2, 2]))
        let issues = WorkflowValidation.validate(def, registeredTools: tools)
        XCTAssertTrue(issues.contains { $0.contains("hour") }, "\(issues)")
        XCTAssertTrue(issues.contains { $0.contains("minute") }, "\(issues)")
        XCTAssertTrue(issues.contains { $0.contains("weekdays") }, "\(issues)")
    }

    func testIdentifierCharacterSetIsEnforced() async throws {
        let harness = try await makeHarness()
        let tools = await registeredToolIDs(harness)
        var def = definition(id: "bad id")
        XCTAssertTrue(WorkflowValidation.validate(def, registeredTools: tools).contains { $0.contains("workflow id") })

        def = definition(steps: [
            WorkflowStepDefinition(id: "", toolID: "engine.shadow_cos.briefing")
        ])
        XCTAssertTrue(WorkflowValidation.validate(def, registeredTools: tools).contains { $0.contains("步骤 id") })
    }

    // MARK: - Topology (2)

    func testTopologicalOrderIsStable() {
        let steps = [
            WorkflowStepDefinition(id: "c", toolID: "t", dependsOn: ["b"]),
            WorkflowStepDefinition(id: "a", toolID: "t"),
            WorkflowStepDefinition(id: "b", toolID: "t", dependsOn: ["a"]),
            WorkflowStepDefinition(id: "d", toolID: "t")
        ]
        let order = WorkflowValidation.topologicalOrder(of: steps)
        XCTAssertEqual(order, ["a", "d", "b", "c"], "ready-set order: a and d are independent")
    }

    func testTopologicalOrderIsNilOnCycle() {
        let steps = [
            WorkflowStepDefinition(id: "x", toolID: "t", dependsOn: ["y"]),
            WorkflowStepDefinition(id: "y", toolID: "t", dependsOn: ["x"])
        ]
        XCTAssertNil(WorkflowValidation.topologicalOrder(of: steps))
    }

    // MARK: - Schedule evaluation (10)

    func testNotDueBeforeTheOccurrence() {
        let def = definition(schedule: WorkflowSchedule(hour: 9, minute: 0))
        let due = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T08:59:00Z"))
        XCTAssertFalse(due.isDue)
    }

    func testDueAtTheOccurrence() {
        let def = definition(schedule: WorkflowSchedule(hour: 9, minute: 0))
        let due = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T09:01:00Z"))
        XCTAssertTrue(due.isDue)
        XCTAssertEqual(due.trigger, .schedule)
        XCTAssertEqual(due.fireDay, "2026-12-08")
        XCTAssertEqual(due.missedDays, 0)
    }

    func testBookmarkBlocksASecondFireOnTheSameDay() {
        var def = definition(schedule: WorkflowSchedule(hour: 9, minute: 0))
        def.lastFiredDay = "2026-12-08"
        let due = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T09:30:00Z"))
        XCTAssertFalse(due.isDue)
    }

    func testWeekdayFilterSkipsOtherDays() {
        // 2026-12-08 is a Tuesday (Calendar weekday 3).
        let def = definition(schedule: WorkflowSchedule(hour: 9, minute: 0, weekdays: [2]))
        let tuesday = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T09:01:00Z"))
        XCTAssertFalse(tuesday.isDue)
        // 2026-12-07 is a Monday (weekday 2).
        let monday = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-07T09:01:00Z"))
        XCTAssertTrue(monday.isDue)
    }

    func testDefinitionCreatedAfterTodaysOccurrenceWaitsForTomorrow() {
        let def = definition(
            schedule: WorkflowSchedule(hour: 9, minute: 0),
            createdAt: instant("2026-12-08T10:00:00Z")
        )
        let due = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T10:01:00Z"))
        XCTAssertFalse(due.isDue)
    }

    func testMissedRunOnceCreatesOneCatchUp() {
        var def = definition(
            schedule: WorkflowSchedule(hour: 9, minute: 0),
            missedRunPolicy: .runOnce
        )
        def.lastFiredDay = "2026-12-03"
        let due = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T08:00:00Z"))
        XCTAssertTrue(due.isDue)
        XCTAssertEqual(due.trigger, .missed)
        XCTAssertEqual(due.missedDays, 4, "12-04..12-07 are four missed days")
        XCTAssertNotNil(due.scheduledFor)
    }

    func testMissedSkipPolicyDoesNothing() {
        var def = definition(
            schedule: WorkflowSchedule(hour: 9, minute: 0),
            missedRunPolicy: .skip
        )
        def.lastFiredDay = "2026-12-03"
        let due = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-12-08T08:00:00Z"))
        XCTAssertFalse(due.isDue)
    }

    func testSpringForwardGapFiresOnceAtTheShiftedWallTime() throws {
        let schedule = WorkflowSchedule(hour: 2, minute: 30)
        let occurrence = WorkflowScheduleMath.occurrence(
            onDay: "2026-03-08",
            schedule: schedule,
            timeZone: TimeZone(identifier: "America/Los_Angeles")!
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let resolved = try XCTUnwrap(occurrence)
        let parts = calendar.dateComponents([.hour, .minute], from: resolved)
        XCTAssertEqual(parts.hour, 3, "the 02:30 gap resolves to 03:30 local")
        XCTAssertEqual(parts.minute, 30)

        var def = definition(
            timezone: "America/Los_Angeles",
            schedule: schedule,
            createdAt: instant("2026-01-01T00:00:00Z")
        )
        let first = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-03-08T10:31:00Z"))
        XCTAssertTrue(first.isDue, "10:31Z is 03:31 PDT, past the shifted occurrence")
        def.lastFiredDay = first.fireDay
        let second = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-03-08T10:45:00Z"))
        XCTAssertFalse(second.isDue)
    }

    func testFallBackRepeatedHourFiresOnce() {
        var def = definition(timezone: "America/Los_Angeles", schedule: WorkflowSchedule(hour: 1, minute: 30))
        // 08:45Z is 01:45 PDT (first pass of the repeated hour).
        let first = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-11-01T08:45:00Z"))
        XCTAssertTrue(first.isDue)
        XCTAssertEqual(first.fireDay, "2026-11-01")
        def.lastFiredDay = first.fireDay
        // 09:10Z is 01:10 PST — the second pass through 01:30 wall time.
        let second = WorkflowScheduleMath.evaluate(definition: def, now: instant("2026-11-01T09:10:00Z"))
        XCTAssertFalse(second.isDue)
    }

    func testUnscheduledDefinitionIsNeverDue() {
        let due = WorkflowScheduleMath.evaluate(
            definition: definition(),
            now: instant("2026-12-08T09:01:00Z")
        )
        XCTAssertFalse(due.isDue)
    }

    // MARK: - Store (5)

    func testStoreRoundTripsDefinitionsAcrossReload() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())
        let reloaded = WorkflowStore(
            definitionsURL: harness.storeDefinitionsURL,
            runsURL: harness.storeRunsURL
        )
        let definitions = await reloaded.allDefinitions()
        XCTAssertEqual(definitions.map(\.id), ["wf-demo"])
        XCTAssertEqual(definitions.first?.steps.count, 2)
    }

    func testSavePreservesBookkeepingAndCreatedAt() async throws {
        let harness = try await makeHarness()
        let saved = try await harness.store.save(definition())
        try await harness.store.markFired(id: "wf-demo", day: "2026-12-08", at: instant("2026-12-08T09:00:00Z"))

        var forged = definition(name: "Renamed")
        forged.createdAt = instant("2030-01-01T00:00:00Z")
        forged.lastFiredDay = "1999-01-01"
        forged.lastTriggeredAt = instant("1999-01-01T00:00:00Z")
        let updated = try await harness.store.save(forged)
        XCTAssertEqual(updated.name, "Renamed")
        XCTAssertEqual(updated.createdAt, saved.createdAt, "a client save cannot rewind createdAt")
        XCTAssertEqual(updated.lastFiredDay, "2026-12-08", "the scheduler bookmark is server-managed")
    }

    func testRunCheckpointSurvivesReload() async throws {
        let harness = try await makeHarness()
        var run = WorkflowRunRecord(
            id: "wfr-checkpoint",
            workflowID: "wf-demo",
            workflowName: "Demo workflow",
            trigger: .manual,
            state: .running,
            createdAt: Date(),
            steps: [WorkflowStepRecord(stepID: "brief"), WorkflowStepRecord(stepID: "negotiate")]
        )
        run.steps[0].state = .succeeded
        run.steps[0].receiptID = "rcpt-1"
        try await harness.store.upsert(run)

        let reloaded = WorkflowStore(
            definitionsURL: harness.storeDefinitionsURL,
            runsURL: harness.storeRunsURL
        )
        let stored = await reloaded.run("wfr-checkpoint")
        XCTAssertEqual(stored?.steps.first?.state, .succeeded)
        XCTAssertEqual(stored?.steps.first?.receiptID, "rcpt-1")
        XCTAssertEqual(stored?.steps.last?.state, .pending)
    }

    func testDefinitionCapIsEnforced() async throws {
        let harness = try await makeHarness()
        for index in 0..<WorkflowValidation.maximumWorkflows {
            _ = try await harness.store.save(definition(id: "wf-\(index)"))
        }
        do {
            _ = try await harness.store.save(definition(id: "wf-overflow"))
            XCTFail("the 25th definition must be refused")
        } catch let error as WorkflowStoreError {
            guard case .limitExceeded = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    func testRunHistoryTrimsSettledRunsWhenFull() async throws {
        let harness = try await makeHarness()
        for index in 0..<WorkflowCoordinator.runLimit {
            let run = WorkflowRunRecord(
                id: "wfr-\(index)",
                workflowID: "wf-demo",
                workflowName: "Demo",
                trigger: .manual,
                state: .succeeded,
                createdAt: Date(),
                steps: []
            )
            try await harness.store.upsert(run)
        }
        let overflow = WorkflowRunRecord(
            id: "wfr-overflow",
            workflowID: "wf-demo",
            workflowName: "Demo",
            trigger: .manual,
            state: .awaitingIdentity,
            createdAt: Date(),
            steps: []
        )
        try await harness.store.upsert(overflow)
        let runs = await harness.store.allRuns()
        XCTAssertEqual(runs.count, WorkflowCoordinator.runLimit)
        let overflowStored = await harness.store.run("wfr-overflow")
        let oldestStored = await harness.store.run("wfr-0")
        XCTAssertNotNil(overflowStored)
        XCTAssertNil(oldestStored, "the oldest settled run is trimmed")
    }

    // MARK: - Manual execution through the real pipeline (8)

    func testTwoStepWorkflowRunsThroughTheRealPipeline() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())

        let report = await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(report.ok, report.detail)
        let run = try XCTUnwrap(report.runs.first { $0.id.hasPrefix("wfr-") })
        XCTAssertEqual(run.state, .succeeded)
        XCTAssertEqual(run.steps.map(\.state), [.succeeded, .succeeded])
        XCTAssertNotNil(run.steps[0].receiptID)
        XCTAssertNotNil(run.steps[1].receiptID)
        XCTAssertNotNil(run.steps[0].taskID)
        let actions = await harness.engine.executedActions()
        XCTAssertEqual(actions, ["briefing", "negotiation_prompt"])
        let tasks = await harness.tasks.allTasks()
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(Set(tasks.map(\.state)), Set([AgentTaskState.succeeded]))
    }

    func testDependencyOrderFollowsTopologyNotDeclarationOrder() async throws {
        let harness = try await makeHarness()
        let def = definition(steps: [
            WorkflowStepDefinition(
                id: "negotiate",
                toolID: "engine.shadow_cos.negotiation_prompt",
                dependsOn: ["brief"]
            ),
            WorkflowStepDefinition(id: "brief", toolID: "engine.shadow_cos.briefing")
        ])
        _ = try await harness.store.save(def)
        let report = await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(report.ok, report.detail)
        let actions = await harness.engine.executedActions()
        XCTAssertEqual(actions, ["briefing", "negotiation_prompt"])
    }

    func testFailureStopsDependents() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())
        await harness.engine.setFailNext(true)

        let report = await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(report.ok)
        let run = try XCTUnwrap(report.runs.last)
        XCTAssertEqual(run.state, .failed)
        XCTAssertEqual(run.steps[0].state, .failed)
        XCTAssertEqual(run.steps[1].state, .skipped, "the dependent step never starts")
        let actions = await harness.engine.executedActions()
        XCTAssertEqual(actions, ["briefing"])
    }

    func testWaitingApprovalParksThenResumeCompletes() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        _ = try await harness.store.save(definition())

        let first = await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(first.ok, first.detail)
        let parked = try XCTUnwrap(first.runs.last)
        XCTAssertEqual(parked.state, .waitingApproval)
        XCTAssertEqual(parked.steps[0].state, .waitingApproval)
        let approvalID = try XCTUnwrap(parked.steps[0].approvalRequestID)
        let pending = await harness.approvals.pending()
        XCTAssertEqual(pending.map(\.id), [approvalID])

        _ = try await harness.approvals.decide(requestID: approvalID, verb: "approve")
        let resumed = await control(harness, WorkflowControlRequest(verb: "resume", runId: parked.id, agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(resumed.ok, resumed.detail)
        let finished = try XCTUnwrap(resumed.runs.first { $0.id == parked.id })
        XCTAssertEqual(finished.state, .waitingApproval, "the second step is sensitive too and parks")

        let secondApproval = try XCTUnwrap(finished.steps[1].approvalRequestID)
        _ = try await harness.approvals.decide(requestID: secondApproval, verb: "approve")
        let third = await control(harness, WorkflowControlRequest(verb: "resume", runId: parked.id, agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        let done = try XCTUnwrap(third.runs.first { $0.id == parked.id })
        XCTAssertEqual(done.state, .succeeded)
        XCTAssertEqual(done.steps.map(\.state), [.succeeded, .succeeded])
        XCTAssertNotEqual(done.steps[0].requestID, done.steps[1].requestID)

        let tasks = await harness.tasks.allTasks()
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(tasks[0].approvalRequestID, approvalID)
    }

    func testResumeBeforeApprovalStaysParked() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        _ = try await harness.store.save(definition())
        let first = await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        let parked = try XCTUnwrap(first.runs.last)
        let resumed = await control(harness, WorkflowControlRequest(verb: "resume", runId: parked.id, agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        let again = try XCTUnwrap(resumed.runs.first { $0.id == parked.id })
        XCTAssertEqual(again.state, .waitingApproval, "an undecided approval re-parks instead of executing")
        XCTAssertEqual(again.steps[0].attempt, 1, "the live resume reuses the same attempt")
    }

    func testRunWithoutCompleteIdentityParksAtAwaitingIdentity() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())
        let report = await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID))
        XCTAssertTrue(report.ok)
        let run = try XCTUnwrap(report.runs.last)
        XCTAssertEqual(run.state, .awaitingIdentity)
        let actions = await harness.engine.executedActions()
        XCTAssertEqual(actions, [])
    }

    func testCancelDuringRunCancelsStepAndRun() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())
        await harness.engine.setHangForever(true)

        let startTask = Task { await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken)) }
        try await waitUntil("the first step reaches the engine") {
            let actions = await harness.engine.executedActions()
            return actions.contains("briefing")
        }
        let running = await harness.store.allRuns().last
        let runID = try XCTUnwrap(running?.id)

        let cancelReport = await control(harness, WorkflowControlRequest(verb: "cancel", runId: runID))
        XCTAssertTrue(cancelReport.ok, cancelReport.detail)
        try await waitUntil("the engine gets the cancel") {
            let cancels = await harness.engine.cancelRequests()
            return !cancels.isEmpty
        }
        await harness.engine.releaseHang()
        let report = await startTask.value
        let run = try XCTUnwrap(report.runs.first { $0.id == runID })
        XCTAssertEqual(run.state, .cancelled)
        XCTAssertEqual(run.steps[0].state, .cancelled)
        XCTAssertEqual(run.steps[1].state, .cancelled)
        let cancels = await harness.engine.cancelRequests()
        XCTAssertFalse(cancels.isEmpty)
    }

    func testTimeoutSettlesStepAndRun() async throws {
        let harness = try await makeHarness(sleeper: { _ in
            try? await Task.sleep(nanoseconds: 100_000_000)
        })
        var def = definition()
        def.steps[0].timeoutSeconds = 1
        _ = try await harness.store.save(def)
        await harness.engine.setHangForever(true)

        let startTask = Task { await control(harness, WorkflowControlRequest(verb: "run", workflowId: "wf-demo", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken)) }
        try await waitUntil("the timeout cancels the live task") {
            let cancels = await harness.engine.cancelRequests()
            return !cancels.isEmpty
        }
        await harness.engine.releaseHang()
        let report = await startTask.value
        let run = try XCTUnwrap(report.runs.last)
        XCTAssertEqual(run.state, .failed)
        XCTAssertEqual(run.steps[0].state, .timedOut)
        XCTAssertEqual(run.steps[1].state, .skipped)
        XCTAssertTrue(run.failureReason?.contains("exceeded") ?? false, "\(run.failureReason ?? "nil")")
    }

    // MARK: - Recovery (3)

    func testBootMarksLiveRunsInterrupted() async throws {
        let harness = try await makeHarness()
        for (id, state) in [("wfr-live", WorkflowRunState.running), ("wfr-parked", .waitingApproval)] {
            let run = WorkflowRunRecord(
                id: id,
                workflowID: "wf-demo",
                workflowName: "Demo",
                trigger: .manual,
                state: state,
                createdAt: Date(),
                steps: [WorkflowStepRecord(stepID: "brief")]
            )
            try await harness.store.upsert(run)
        }
        let fresh = WorkflowCoordinator(
            store: harness.store,
            pipeline: harness.pipeline,
            tools: harness.tools
        )
        await fresh.boot()
        let runs = await harness.store.allRuns()
        XCTAssertEqual(runs.first { $0.id == "wfr-live" }?.state, .interrupted)
        XCTAssertEqual(runs.first { $0.id == "wfr-parked" }?.state, .interrupted)
        XCTAssertTrue(runs.first { $0.id == "wfr-live" }?.failureReason?.contains("resume") ?? false)
    }

    func testResumeInterruptedReexecutesOnlyIncompleteSteps() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())
        var run = WorkflowRunRecord(
            id: "wfr-interrupted",
            workflowID: "wf-demo",
            workflowName: "Demo workflow",
            trigger: .schedule,
            state: .interrupted,
            createdAt: Date(),
            steps: [WorkflowStepRecord(stepID: "brief"), WorkflowStepRecord(stepID: "negotiate")]
        )
        run.steps[0].state = .succeeded
        run.steps[0].attempt = 1
        run.steps[0].requestID = "wfr-interrupted.brief.a1"
        run.steps[0].receiptID = "rcpt-old"
        try await harness.store.upsert(run)

        let report = await control(harness, WorkflowControlRequest(verb: "resume", runId: "wfr-interrupted", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(report.ok, report.detail)
        let finished = try XCTUnwrap(report.runs.first { $0.id == "wfr-interrupted" })
        XCTAssertEqual(finished.state, .succeeded)
        XCTAssertEqual(finished.steps[0].receiptID, "rcpt-old", "the completed step keeps its original receipt")
        let actions = await harness.engine.executedActions()
        XCTAssertEqual(actions, ["negotiation_prompt"], "only the incomplete step re-runs")
        XCTAssertEqual(finished.steps[1].attempt, 1)
    }

    func testSettledRunsCannotBeResumed() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition())
        let run = WorkflowRunRecord(
            id: "wfr-done",
            workflowID: "wf-demo",
            workflowName: "Demo",
            trigger: .manual,
            state: .succeeded,
            createdAt: Date(),
            steps: [WorkflowStepRecord(stepID: "brief")]
        )
        try await harness.store.upsert(run)
        let report = await control(harness, WorkflowControlRequest(verb: "resume", runId: "wfr-done", agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("已结算"), report.detail)
    }

    // MARK: - Scheduling ticks (4)

    func testTickCreatesOneRunPerDueOccurrence() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition(schedule: WorkflowSchedule(hour: 9, minute: 0)))

        let first = await harness.coordinator.tick(now: instant("2026-12-08T09:01:00Z"))
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].state, .awaitingIdentity)
        XCTAssertEqual(first[0].trigger, .schedule)
        let second = await harness.coordinator.tick(now: instant("2026-12-08T09:30:00Z"))
        XCTAssertEqual(second.count, 0, "the bookmark blocks a second run the same day")
        let definitions = await harness.store.allDefinitions()
        XCTAssertEqual(definitions.first?.lastFiredDay, "2026-12-08")
    }

    func testTickHonorsMissedRunOncePolicy() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition(
            schedule: WorkflowSchedule(hour: 9, minute: 0),
            missedRunPolicy: .runOnce
        ))
        try await harness.store.markFired(id: "wf-demo", day: "2026-12-03", at: instant("2026-12-03T09:00:00Z"))

        let created = await harness.coordinator.tick(now: instant("2026-12-08T08:00:00Z"))
        XCTAssertEqual(created.count, 1)
        XCTAssertEqual(created[0].trigger, .missed)
        XCTAssertNotNil(created[0].scheduledFor)
    }

    func testTickHonorsMissedSkipPolicy() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition(schedule: WorkflowSchedule(hour: 9, minute: 0)))
        try await harness.store.markFired(id: "wf-demo", day: "2026-12-03", at: instant("2026-12-03T09:00:00Z"))
        let created = await harness.coordinator.tick(now: instant("2026-12-08T08:00:00Z"))
        XCTAssertTrue(created.isEmpty)
    }

    func testScheduledRunWaitsForIdentityThenResumeExecutes() async throws {
        let harness = try await makeHarness()
        _ = try await harness.store.save(definition(schedule: WorkflowSchedule(hour: 9, minute: 0)))
        let created = await harness.coordinator.tick(now: instant("2026-12-08T09:01:00Z"))
        let runID = try XCTUnwrap(created.first?.id)
        XCTAssertEqual(created.first?.state, .awaitingIdentity)

        let resumed = await control(harness, WorkflowControlRequest(verb: "resume", runId: runID, agentId: harness.agentID, deviceFingerprint: harness.fingerprint, leaseToken: harness.leaseToken))
        XCTAssertTrue(resumed.ok, resumed.detail)
        let finished = try XCTUnwrap(resumed.runs.first { $0.id == runID })
        XCTAssertEqual(finished.state, .succeeded)
        XCTAssertEqual(finished.trigger, .schedule)
    }

    // MARK: - Console routes (4)

    func testWorkflowRouteRequiresTheBearer() async throws {
        let harness = try await makeHarness()
        let server = LocalWebConsoleServer(
            facade: WorkflowConsoleFacade(coordinator: harness.coordinator),
            port: 19_086
        )
        try await server.start()
        defer { Task { await server.stop() } }
        let reply = try http(port: 19_086, method: "POST", path: ConsoleRoute.workflowControl, token: nil, body: "{\"verb\":\"list\"}")
        XCTAssertEqual(reply?.status, 401)
    }

    func testWorkflowRouteIsPostOnly() async throws {
        let harness = try await makeHarness()
        let server = LocalWebConsoleServer(
            facade: WorkflowConsoleFacade(coordinator: harness.coordinator),
            port: 19_087
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        let reply = try http(port: 19_087, method: "GET", path: ConsoleRoute.workflowControl, token: token)
        XCTAssertEqual(reply?.status, 405)
    }

    func testWorkflowRouteRejectsUnknownVerbsAndPartialIdentity() async throws {
        let harness = try await makeHarness()
        let server = LocalWebConsoleServer(
            facade: WorkflowConsoleFacade(coordinator: harness.coordinator),
            port: 19_088
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let unknown = try http(port: 19_088, method: "POST", path: ConsoleRoute.workflowControl, token: token, body: "{\"verb\":\"fly\"}")
        XCTAssertEqual(unknown?.status, 400, unknown?.body ?? "nil")

        let partial = try http(
            port: 19_088, method: "POST", path: ConsoleRoute.workflowControl, token: token,
            body: "{\"verb\":\"run\",\"workflowId\":\"wf-demo\",\"agentId\":\"agent.alpha\"}"
        )
        XCTAssertEqual(partial?.status, 400, partial?.body ?? "nil")
    }

    func testWorkflowRouteRoundTrip() async throws {
        let harness = try await makeHarness()
        let server = LocalWebConsoleServer(
            facade: WorkflowConsoleFacade(coordinator: harness.coordinator),
            port: 19_089
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let definitionJSON = try NodeJSON.encoder().encode(definition())
        let definitionText = try XCTUnwrap(String(data: definitionJSON, encoding: .utf8))
        let save = try http(
            port: 19_089, method: "POST", path: ConsoleRoute.workflowControl, token: token,
            body: "{\"verb\":\"save\",\"definition\":\(definitionText)}"
        )
        XCTAssertEqual(save?.status, 200, save?.body ?? "nil")
        let saveRoot = try XCTUnwrap(try jsonObject(save?.body))
        XCTAssertEqual(saveRoot["ok"] as? Bool, true, save?.body ?? "nil")
        XCTAssertEqual((saveRoot["workflows"] as? [[String: Any]])?.count, 1)

        let list = try http(
            port: 19_089, method: "POST", path: ConsoleRoute.workflowControl, token: token,
            body: "{\"verb\":\"list\"}"
        )
        let listRoot = try XCTUnwrap(try jsonObject(list?.body))
        XCTAssertEqual((listRoot["workflows"] as? [[String: Any]])?.count, 1)

        let run = try http(
            port: 19_089, method: "POST", path: ConsoleRoute.workflowControl, token: token,
            body: "{\"verb\":\"run\",\"workflowId\":\"wf-demo\"}"
        )
        let runRoot = try XCTUnwrap(try jsonObject(run?.body))
        XCTAssertEqual(runRoot["ok"] as? Bool, true, run?.body ?? "nil")
        let runs = try XCTUnwrap(runRoot["runs"] as? [[String: Any]])
        XCTAssertEqual(runs.last?["state"] as? String, "awaitingIdentity", "no identity was supplied over the wire")

        let missing = try http(
            port: 19_089, method: "POST", path: ConsoleRoute.workflowControl, token: token,
            body: "{\"verb\":\"resume\",\"runId\":\"wfr-ghost\"}"
        )
        let missingRoot = try XCTUnwrap(try jsonObject(missing?.body))
        XCTAssertEqual(missingRoot["ok"] as? Bool, false)
    }

    // MARK: - Helpers

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for: \(description)")
        throw WorkflowWireError.setup("timed out: \(description)")
    }

    private func jsonObject(_ body: String?) throws -> [String: Any]? {
        guard let body, let data = body.data(using: .utf8) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        body: String? = nil
    ) throws -> (status: Int, body: String)? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WorkflowWireError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw WorkflowWireError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw WorkflowWireError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if let body {
            request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        }
        request += "\r\n"
        if let body { request += body }
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw WorkflowWireError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: response, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n") else {
            throw WorkflowWireError.setup("malformed response")
        }
        let header = String(text[..<headerEnd.lowerBound])
        let statusLine = header.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw WorkflowWireError.setup("no status line")
        }
        let payload = String(text[headerEnd.upperBound...])
        return (status, payload)
    }
}

private enum WorkflowWireError: Error { case setup(String) }

/// Only the workflow route is forwarded; everything else keeps the protocol
/// defaults. `snapshot`/`events` are never read by these probes.
private final class WorkflowConsoleFacade: NodeConsoleFacade, @unchecked Sendable {
    private let coordinator: WorkflowCoordinator

    init(coordinator: WorkflowCoordinator) {
        self.coordinator = coordinator
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("the workflow routes do not read the snapshot") }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the workflow routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the workflow routes never invoke an engine directly")
    }
    func openInFinder(path: String) async {}

    func workflowControl(_ request: WorkflowControlRequest) async -> WorkflowControlReport {
        await coordinator.control(request)
    }
}
