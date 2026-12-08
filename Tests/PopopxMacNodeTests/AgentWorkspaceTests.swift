import XCTest
@testable import PopopxMacNode

/// P4-01: the agent workspace — the template catalog, the runs-per-hour
/// producer that finally feeds the capability budget (P4-F03), the four
/// console routes over real stores, and the reset semantics of each gate.
///
/// Everything below runs against the real `AgentCapabilityRegistry`,
/// `ToolRegistry`, `AgentTaskStore`, `AgentApprovalGate`,
/// `DeduplicationStore` and `AgentExecutionPipeline`. The only double is
/// `FakeAgentEngine` (shared with `AgentPipelineTests`) standing in for the
/// business engines.
final class AgentWorkspaceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Harness

    struct Harness {
        let capabilities: AgentCapabilityRegistry
        let tools: ToolRegistry
        let tasks: AgentTaskStore
        let approvals: AgentApprovalGate
        let pipeline: AgentExecutionPipeline
        let workspace: AgentWorkspaceService
        let leaseID: String
        let leaseToken: String
    }

    private func makeHarness(
        maxRunsPerHour: Int = 100,
        risk: ToolRiskLevel = .readOnly,
        registerAllTemplateTools: Bool = false
    ) async throws -> Harness {
        let capabilities = AgentCapabilityRegistry(ledgerURL: directory.appendingPathComponent("agents.json"))
        _ = try await capabilities.registerAgent(id: "agent.alpha", name: "Alpha")
        let leases = AgentLeaseManager(ledgerURL: directory.appendingPathComponent("leases.json"))
        let issued = try await leases.issue(
            label: "workspace-test",
            ttlSeconds: 3600,
            allowedEngines: [EngineKind.shadowCos.rawValue]
        )
        let tools = ToolRegistry(ledgerURL: directory.appendingPathComponent("tools.json"))
        if registerAllTemplateTools {
            for template in AgentTaskCatalog.templates {
                let kind = try XCTUnwrap(EngineKind(rawValue: template.engine), template.id)
                let action = try XCTUnwrap(template.toolID.split(separator: ".").last.map(String.init), template.id)
                _ = try await tools.register(ToolDescriptor(
                    id: template.toolID,
                    name: template.titleEn,
                    version: "1.0.0",
                    summary: template.summaryEn,
                    inputSchema: ToolParameterSchema(additionalProperties: true),
                    engineScope: kind,
                    engineAction: action,
                    risk: template.risk == "readOnly" ? .readOnly : .sensitive,
                    timeoutSeconds: 10
                ))
            }
        } else {
            _ = try await tools.register(ToolDescriptor(
                id: "engine.shadow_cos.briefing",
                name: "Shadow COS briefing",
                version: "1.0.0",
                summary: "Runs one briefing",
                inputSchema: ToolParameterSchema(additionalProperties: true),
                engineScope: .shadowCos,
                engineAction: "briefing",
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
                tools: ["engine.shadow_cos.briefing"],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(
                    maxRunsPerHour: maxRunsPerHour,
                    maxRuntimeSeconds: 120,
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
        let workspace = AgentWorkspaceService(
            capabilities: capabilities,
            tools: tools,
            tasks: tasks,
            bootAt: Date()
        )
        return Harness(
            capabilities: capabilities,
            tools: tools,
            tasks: tasks,
            approvals: approvals,
            pipeline: pipeline,
            workspace: workspace,
            leaseID: issued.lease.id,
            leaseToken: issued.token
        )
    }

    private func invocation(_ requestID: String, _ harness: Harness) -> AgentInvocationRequest {
        AgentInvocationRequest(
            requestID: requestID,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseToken: harness.leaseToken,
            toolID: "engine.shadow_cos.briefing",
            arguments: ["topic": .string("morning")]
        )
    }

    // MARK: - Template catalog (8)

    func testTemplateCatalogHasExactlyTenEntries() {
        XCTAssertEqual(AgentTaskCatalog.templates.count, 10)
    }

    func testTemplateIdentifiersAndToolsAreUnique() {
        let templates = AgentTaskCatalog.templates
        XCTAssertEqual(Set(templates.map(\.id)).count, templates.count)
        XCTAssertEqual(Set(templates.map(\.toolID)).count, templates.count)
    }

    func testEveryTemplateBindsARegisteredCatalogTool() throws {
        var catalog: [String: EngineCapability] = [:]
        for kind in EngineKind.allCases {
            for capability in EngineCapabilityCatalog.capabilities(for: kind) {
                catalog["engine.\(kind.rawValue).\(capability.action)"] = capability
            }
        }
        XCTAssertEqual(catalog.count, 35, "the catalog census drifted; re-derive the template table")
        for template in AgentTaskCatalog.templates {
            XCTAssertNotNil(catalog[template.toolID], "\(template.id) binds an unregistered tool")
            XCTAssertNotNil(EngineKind(rawValue: template.engine), template.id)
            XCTAssertTrue(template.toolID.hasPrefix("engine.\(template.engine)."), template.id)
        }
    }

    func testTemplatesNeverBindDestructiveOrLockdownTools() throws {
        for template in AgentTaskCatalog.templates {
            let kind = try XCTUnwrap(EngineKind(rawValue: template.engine), template.id)
            let action = try XCTUnwrap(template.toolID.split(separator: ".").last.map(String.init), template.id)
            let capability = try XCTUnwrap(
                EngineCapabilityCatalog.capability(for: kind, action: action),
                template.id
            )
            XCTAssertFalse(capability.destructive, "\(template.id) binds a destructive action")
            XCTAssertFalse(capability.requiresOwnerApproval, template.id)
            XCTAssertNotEqual(action, "lockdown", "lockdown must never have a template")
        }
    }

    func testTemplateRiskMatchesTheBootstrapClassification() throws {
        let readOnlyActions: Set<String> = ["status", "registry", "poll", "list", "health"]
        for template in AgentTaskCatalog.templates {
            let action = try XCTUnwrap(template.toolID.split(separator: ".").last.map(String.init), template.id)
            XCTAssertEqual(
                template.risk,
                readOnlyActions.contains(action) ? "readOnly" : "sensitive",
                template.id
            )
        }
    }

    func testWorkspaceTemplateListFiltersToRegisteredTools() async throws {
        let partial = try await makeHarness()
        let onlyShadow = await partial.workspace.templateList()
        XCTAssertEqual(onlyShadow.map(\.id), ["shadow_cos.briefing"], "unregistered tools must not be offered")

        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let full = try await makeHarness(registerAllTemplateTools: true)
        let all = await full.workspace.templateList()
        XCTAssertEqual(all.count, 10)
    }

    func testTemplateRequiredArgumentsAreNonEmptyStrings() {
        for template in AgentTaskCatalog.templates {
            XCTAssertFalse(template.requiredArguments.contains(""), template.id)
            for required in template.requiredArguments {
                XCTAssertFalse(template.defaultArguments[required] != nil, template.id)
            }
        }
    }

    func testTemplateTitlesAndSummariesAreBilingual() {
        for template in AgentTaskCatalog.templates {
            XCTAssertFalse(template.titleZh.isEmpty, template.id)
            XCTAssertFalse(template.titleEn.isEmpty, template.id)
            XCTAssertFalse(template.summaryZh.isEmpty, template.id)
            XCTAssertFalse(template.summaryEn.isEmpty, template.id)
            XCTAssertNotEqual(template.titleZh, template.titleEn, template.id)
        }
    }

    // MARK: - Agent management through the workspace service (8)

    func testRegistryRegisterThroughWorkspace() async throws {
        let harness = try await makeHarness()
        let report = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "register", agentId: "agent.beta", name: "Beta"
        ))
        XCTAssertTrue(report.ok, report.detail)
        XCTAssertEqual(report.agents.map(\.id).sorted(), ["agent.alpha", "agent.beta"])
        let beta = try XCTUnwrap(report.agents.first { $0.id == "agent.beta" })
        XCTAssertEqual(beta.status, "active")
        XCTAssertEqual(beta.grantCount, 0)
    }

    func testRegistryDuplicateRegisterIsRefused() async throws {
        let harness = try await makeHarness()
        let report = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "register", agentId: "agent.alpha", name: "Alpha again"
        ))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("duplicateAgent"), report.detail)
        XCTAssertEqual(report.agents.count, 1)
    }

    func testRegistrySuspendAndActivateTransitions() async throws {
        let harness = try await makeHarness()
        let suspended = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "suspend", agentId: "agent.alpha", reason: "drill"
        ))
        XCTAssertTrue(suspended.ok, suspended.detail)
        XCTAssertEqual(suspended.agents.first?.status, "suspended")
        XCTAssertEqual(suspended.agents.first?.suspendedReason, "drill")

        let activated = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "activate", agentId: "agent.alpha"
        ))
        XCTAssertTrue(activated.ok, activated.detail)
        XCTAssertEqual(activated.agents.first?.status, "active")
        XCTAssertNil(activated.agents.first?.suspendedReason)
    }

    func testRegistryRevokeIsTerminal() async throws {
        let harness = try await makeHarness()
        let revoked = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "revoke", agentId: "agent.alpha"
        ))
        XCTAssertTrue(revoked.ok, revoked.detail)
        XCTAssertEqual(revoked.agents.first?.status, "revoked")
        XCTAssertNotNil(revoked.agents.first?.revokedAt)

        let revived = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "activate", agentId: "agent.alpha"
        ))
        XCTAssertFalse(revived.ok, "revocation is terminal")
    }

    func testGrantIssueValidatesEngines() async throws {
        let harness = try await makeHarness()
        let report = await harness.workspace.grantControl(AgentGrantRequest(
            verb: "issue", agentId: "agent.alpha",
            deviceFingerprint: "device-aaa", leaseId: harness.leaseID,
            engines: ["not_an_engine"], tools: []
        ))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("unknown engine"), report.detail)
    }

    func testGrantIssueValidatesRegisteredTools() async throws {
        let harness = try await makeHarness()
        let report = await harness.workspace.grantControl(AgentGrantRequest(
            verb: "issue", agentId: "agent.alpha",
            deviceFingerprint: "device-aaa", leaseId: harness.leaseID,
            engines: ["shadow_cos"], tools: ["engine.shadow_cos.nope"]
        ))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("not registered"), report.detail)
    }

    func testGrantIssueRequiresEngineDeclarationForTool() async throws {
        let harness = try await makeHarness(registerAllTemplateTools: true)
        let report = await harness.workspace.grantControl(AgentGrantRequest(
            verb: "issue", agentId: "agent.alpha",
            deviceFingerprint: "device-aaa", leaseId: harness.leaseID,
            engines: ["shadow_cos"], tools: ["engine.chrono_ark.list"]
        ))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("needs engine chrono_ark"), report.detail)
    }

    func testGrantIssueForSuspendedAgentIsRefused() async throws {
        let harness = try await makeHarness()
        _ = await harness.workspace.registryControl(AgentRegistryRequest(
            verb: "suspend", agentId: "agent.alpha"
        ))
        let report = await harness.workspace.grantControl(AgentGrantRequest(
            verb: "issue", agentId: "agent.alpha",
            deviceFingerprint: "device-aaa", leaseId: harness.leaseID,
            engines: ["shadow_cos"], tools: ["engine.shadow_cos.briefing"]
        ))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("suspended"), report.detail)
    }

    // MARK: - Task Center (6)

    func testTaskCenterListsTasksNewestLast() async throws {
        let harness = try await makeHarness()
        _ = try await harness.tasks.create(
            requestID: "older", agentID: "agent.alpha", toolID: "engine.shadow_cos.briefing",
            engine: "shadow_cos", leaseID: harness.leaseID
        )
        _ = try await harness.tasks.create(
            requestID: "newer", agentID: "agent.alpha", toolID: "engine.shadow_cos.briefing",
            engine: "shadow_cos", leaseID: harness.leaseID
        )
        let report = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "list"))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.tasks.map(\.requestID), ["older", "newer"])
        XCTAssertEqual(report.tasks.map(\.state), ["created", "created"])
    }

    func testTaskCenterFiltersByAgent() async throws {
        let harness = try await makeHarness()
        _ = try await harness.tasks.create(
            requestID: "alpha-task", agentID: "agent.alpha", toolID: "t",
            engine: nil, leaseID: harness.leaseID
        )
        _ = try await harness.tasks.create(
            requestID: "beta-task", agentID: "agent.beta", toolID: "t",
            engine: nil, leaseID: harness.leaseID
        )
        let alpha = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "list", agentId: "agent.alpha"))
        XCTAssertEqual(alpha.tasks.map(\.requestID), ["alpha-task"])
        let none = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "list", agentId: "agent.gamma"))
        XCTAssertTrue(none.tasks.isEmpty)
    }

    func testTaskCenterLimitIsClamped() async throws {
        let harness = try await makeHarness()
        for index in 0..<3 {
            _ = try await harness.tasks.create(
                requestID: "req-\(index)", agentID: "agent.alpha", toolID: "t",
                engine: nil, leaseID: harness.leaseID
            )
        }
        let limited = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "list", limit: 2))
        XCTAssertEqual(limited.tasks.map(\.requestID), ["req-1", "req-2"])
        let zero = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "list", limit: 0))
        XCTAssertEqual(zero.tasks.count, 1, "an out-of-range limit clamps to 1, never unbounded")
    }

    func testTaskCenterRejectsMutationVerbs() async throws {
        let harness = try await makeHarness()
        let report = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "cancel"))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("read-only"), report.detail)
        XCTAssertTrue(report.tasks.isEmpty)
    }

    func testNeedsAttentionFlagsOnlyNonTerminalPreBootTasks() {
        let boot = Date()
        func record(state: AgentTaskState, createdAt: Date) -> AgentTaskRecord {
            AgentTaskRecord(
                id: "task-\(UUID().uuidString)",
                requestID: "req",
                agentID: "agent.alpha",
                toolID: "engine.shadow_cos.briefing",
                engine: "shadow_cos",
                leaseID: "lease",
                state: state,
                createdAt: createdAt,
                updatedAt: createdAt,
                startedAt: nil,
                finishedAt: nil,
                failureReason: nil,
                progress: [],
                approvalRequestID: nil,
                idempotencyKey: nil,
                executionID: nil,
                timeoutSeconds: 60
            )
        }
        XCTAssertTrue(AgentTaskEntry(record: record(state: .running, createdAt: boot.addingTimeInterval(-60)), bootAt: boot).needsAttention)
        XCTAssertFalse(AgentTaskEntry(record: record(state: .running, createdAt: boot.addingTimeInterval(60)), bootAt: boot).needsAttention)
        XCTAssertFalse(AgentTaskEntry(record: record(state: .succeeded, createdAt: boot.addingTimeInterval(-60)), bootAt: boot).needsAttention)
        XCTAssertTrue(AgentTaskEntry(record: record(state: .waitingApproval, createdAt: boot.addingTimeInterval(-60)), bootAt: boot).needsAttention)
    }

    func testCompletedTaskCarriesItsApprovalAndExecutionIdentity() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        _ = try await harness.pipeline.invoke(invocation("workspace-task-1", harness))
        let pending = await harness.approvals.pending()
        let approvalID = try XCTUnwrap(pending.first?.id)
        _ = try await harness.approvals.decide(requestID: approvalID, verb: "approve")
        _ = try await harness.pipeline.invoke(invocation("workspace-task-1", harness))

        let report = await harness.workspace.taskCenter(AgentTaskCenterRequest(verb: "list"))
        let task = try XCTUnwrap(report.tasks.first)
        XCTAssertEqual(task.state, "succeeded")
        XCTAssertEqual(task.approvalRequestID, approvalID)
        XCTAssertNotNil(task.executionID)
        XCTAssertNotNil(task.finishedAt)
        XCTAssertFalse(task.needsAttention)
    }

    // MARK: - runsInLastHour producer and budget (8)

    func testRunsInLastHourCountsTheRollingWindow() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = AgentTaskStore(ledgerURL: directory.appendingPathComponent("tasks.json"), now: { clock.now })
        _ = try await store.create(requestID: "old", agentID: "agent.alpha", toolID: "t", engine: nil, leaseID: "l")
        clock.now = clock.now.addingTimeInterval(3_700)
        _ = try await store.create(requestID: "fresh-1", agentID: "agent.alpha", toolID: "t", engine: nil, leaseID: "l")
        _ = try await store.create(requestID: "fresh-2", agentID: "agent.alpha", toolID: "t", engine: nil, leaseID: "l")
        _ = try await store.create(requestID: "beta", agentID: "agent.beta", toolID: "t", engine: nil, leaseID: "l")

        let alpha = await store.runsInLastHour(agentID: "agent.alpha")
        XCTAssertEqual(alpha, 2, "the task older than one hour must not count")
        let beta = await store.runsInLastHour(agentID: "agent.beta")
        XCTAssertEqual(beta, 1)
    }

    func testRunsInLastHourExcludesTheCallerRequest() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = AgentTaskStore(ledgerURL: directory.appendingPathComponent("tasks.json"), now: { clock.now })
        _ = try await store.create(requestID: "caller", agentID: "agent.alpha", toolID: "t", engine: nil, leaseID: "l")
        _ = try await store.create(requestID: "other", agentID: "agent.alpha", toolID: "t", engine: nil, leaseID: "l")
        let count = await store.runsInLastHour(agentID: "agent.alpha", excludingRequestID: "caller")
        XCTAssertEqual(count, 1, "an approval retry resumes one run and must not double-count it")
    }

    func testRunsInLastHourSurvivesReload() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let url = directory.appendingPathComponent("tasks.json")
        let store = AgentTaskStore(ledgerURL: url, now: { clock.now })
        _ = try await store.create(requestID: "persisted", agentID: "agent.alpha", toolID: "t", engine: nil, leaseID: "l")
        let reloaded = AgentTaskStore(ledgerURL: url, now: { clock.now })
        let count = await reloaded.runsInLastHour(agentID: "agent.alpha")
        XCTAssertEqual(count, 1, "the budget input must come from the ledger, not memory")
    }

    func testPipelineBudgetDeniesAfterMaxRunsPerHour() async throws {
        let harness = try await makeHarness(maxRunsPerHour: 1)
        let first = try await harness.pipeline.invoke(invocation("budget-1", harness))
        guard case .completed = first else { return XCTFail("the first run must complete: \(first)") }

        do {
            _ = try await harness.pipeline.invoke(invocation("budget-2", harness))
            XCTFail("the second run inside the hour must be denied")
        } catch let error as AgentPipelineError {
            guard case let .capabilityDenied(reason, detail) = error else {
                return XCTFail("expected budgetExhausted, got \(error)")
            }
            XCTAssertEqual(reason, .budgetExhausted)
            XCTAssertTrue(detail.contains("≥"), detail)
        }
    }

    func testApprovalRetryDoesNotConsumeBudgetTwice() async throws {
        let harness = try await makeHarness(maxRunsPerHour: 1, risk: .sensitive)
        guard case let .waitingApproval(_, approvalID) = try await harness.pipeline.invoke(invocation("budget-approval", harness)) else {
            return XCTFail("the sensitive tool must wait for the owner")
        }
        _ = try await harness.approvals.decide(requestID: approvalID, verb: "approve")
        let redeemed = try await harness.pipeline.invoke(invocation("budget-approval", harness))
        guard case .completed = redeemed else {
            return XCTFail("the approved retry is one run and must not hit the budget: \(redeemed)")
        }
    }

    func testIssuedGrantMarksSensitiveToolsForOwnerApproval() async throws {
        let harness = try await makeHarness(risk: .sensitive)
        let report = await harness.workspace.grantControl(AgentGrantRequest(
            verb: "issue", agentId: "agent.alpha",
            deviceFingerprint: "device-aaa", leaseId: harness.leaseID,
            engines: ["shadow_cos"], tools: ["engine.shadow_cos.briefing"],
            maxRunsPerHour: 5
        ))
        XCTAssertTrue(report.ok, report.detail)
        let issued = try XCTUnwrap(report.grants.last)
        XCTAssertEqual(issued.capabilityVersion, 2, "issuance bumps the agent's capability version")
        XCTAssertTrue(issued.requiresOwnerApprovalFor.contains("engine.shadow_cos.briefing"))
        XCTAssertEqual(issued.maxRunsPerHour, 5)
    }

    func testReadOnlyGrantCarriesNoForcedApproval() async throws {
        let harness = try await makeHarness(risk: .readOnly)
        let report = await harness.workspace.grantControl(AgentGrantRequest(
            verb: "issue", agentId: "agent.alpha",
            deviceFingerprint: "device-aaa", leaseId: harness.leaseID,
            engines: ["shadow_cos"], tools: ["engine.shadow_cos.briefing"]
        ))
        XCTAssertTrue(report.ok, report.detail)
        XCTAssertTrue(try XCTUnwrap(report.grants.last).requiresOwnerApprovalFor.isEmpty)
    }

    func testRevokedGrantStopsExecution() async throws {
        let harness = try await makeHarness()
        guard case .completed = try await harness.pipeline.invoke(invocation("before-revoke", harness)) else {
            return XCTFail("the seeded grant must allow the first run")
        }
        let listed = await harness.workspace.grantControl(AgentGrantRequest(verb: "list"))
        let grantID = try XCTUnwrap(listed.grants.first?.id)
        let revoked = await harness.workspace.grantControl(AgentGrantRequest(verb: "revoke", grantId: grantID))
        XCTAssertTrue(revoked.ok, revoked.detail)
        XCTAssertNotNil(revoked.grants.first { $0.id == grantID }?.revokedAt)

        do {
            _ = try await harness.pipeline.invoke(invocation("after-revoke", harness))
            XCTFail("a revoked grant must refuse the next run")
        } catch let error as AgentPipelineError {
            guard case let .capabilityDenied(reason, _) = error else {
                return XCTFail("expected a capability denial, got \(error)")
            }
            XCTAssertEqual(reason, .grantRevoked)
        }
    }

    // MARK: - Console routes over real stores (4)

    func testWorkspaceRoutesRequireTheConsoleBearer() async throws {
        let harness = try await makeHarness()
        let port: UInt16 = 19_081
        let server = LocalWebConsoleServer(facade: WorkspaceConsoleFacade(pipeline: harness.pipeline, approvals: harness.approvals, workspace: harness.workspace), port: port)
        try await server.start()
        defer { Task { await server.stop() } }

        let probes: [(String, String)] = [
            (ConsoleRoute.agentRegistry, "{\"verb\":\"list\"}"),
            (ConsoleRoute.agentGrant, "{\"verb\":\"list\"}"),
            (ConsoleRoute.agentTasks, "{\"verb\":\"list\"}"),
            (ConsoleRoute.agentTemplates, "{}")
        ]
        for (path, body) in probes {
            let reply = try http(port: port, method: "POST", path: path, token: nil, body: body)
            XCTAssertEqual(reply?.status, 401, "\(path) must require the bearer")
        }
    }

    func testWorkspaceRoutesArePostOnly() async throws {
        let harness = try await makeHarness()
        let port: UInt16 = 19_082
        let server = LocalWebConsoleServer(facade: WorkspaceConsoleFacade(pipeline: harness.pipeline, approvals: harness.approvals, workspace: harness.workspace), port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        for path in [ConsoleRoute.agentRegistry, ConsoleRoute.agentGrant, ConsoleRoute.agentTasks, ConsoleRoute.agentTemplates] {
            let reply = try http(port: port, method: "GET", path: path, token: token)
            XCTAssertEqual(reply?.status, 405, "\(path) must not answer a navigation")
        }
    }

    func testWorkspaceRoutesRejectUnknownVerbs() async throws {
        let harness = try await makeHarness()
        let port: UInt16 = 19_083
        let server = LocalWebConsoleServer(facade: WorkspaceConsoleFacade(pipeline: harness.pipeline, approvals: harness.approvals, workspace: harness.workspace), port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let probes: [(String, String)] = [
            (ConsoleRoute.agentRegistry, "{\"verb\":\"fly\"}"),
            (ConsoleRoute.agentGrant, "{\"verb\":\"fly\"}"),
            (ConsoleRoute.agentTasks, "{\"verb\":\"cancel\"}")
        ]
        for (path, body) in probes {
            let reply = try http(port: port, method: "POST", path: path, token: token, body: body)
            XCTAssertEqual(reply?.status, 400, "\(path) must refuse an invented verb: \(reply?.body ?? "nil")")
        }
    }

    func testWorkspaceRoutesRoundTripRealStores() async throws {
        let harness = try await makeHarness(risk: .sensitive, registerAllTemplateTools: true)
        let port: UInt16 = 19_084
        let server = LocalWebConsoleServer(facade: WorkspaceConsoleFacade(pipeline: harness.pipeline, approvals: harness.approvals, workspace: harness.workspace), port: port)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        // Templates: ten entries, all bound to registered tools.
        let templatesReply = try http(port: port, method: "POST", path: ConsoleRoute.agentTemplates, token: token, body: "{}")
        XCTAssertEqual(templatesReply?.status, 200)
        let templates = try XCTUnwrap(try jsonArray(templatesReply?.body))
        XCTAssertEqual(templates.count, 10)
        XCTAssertEqual(Set(templates.compactMap { $0["toolID"] as? String }).count, 10)

        // Registry: register a second agent.
        let register = try http(
            port: port, method: "POST", path: ConsoleRoute.agentRegistry, token: token,
            body: "{\"verb\":\"register\",\"agentId\":\"agent.beta\",\"name\":\"Beta\"}"
        )
        let registerRoot = try XCTUnwrap(try jsonObject(register?.body))
        XCTAssertEqual(registerRoot["ok"] as? Bool, true, register?.body ?? "nil")
        XCTAssertEqual((registerRoot["agents"] as? [[String: Any]])?.count, 2)

        // Grants: issue for beta over the real registry, then list both.
        let issue = try http(
            port: port, method: "POST", path: ConsoleRoute.agentGrant, token: token,
            body: "{\"verb\":\"issue\",\"agentId\":\"agent.beta\",\"deviceFingerprint\":\"device-bbb\","
                + "\"leaseId\":\"\(harness.leaseID)\",\"engines\":[\"shadow_cos\"],"
                + "\"tools\":[\"engine.shadow_cos.briefing\"],\"maxRunsPerHour\":7}"
        )
        let issueRoot = try XCTUnwrap(try jsonObject(issue?.body))
        XCTAssertEqual(issueRoot["ok"] as? Bool, true, issue?.body ?? "nil")
        let grants = try XCTUnwrap(issueRoot["grants"] as? [[String: Any]])
        XCTAssertEqual(grants.count, 2)
        let betaGrant = try XCTUnwrap(grants.first { $0["agentID"] as? String == "agent.beta" })
        XCTAssertEqual(betaGrant["maxRunsPerHour"] as? Int, 7)
        XCTAssertEqual(betaGrant["requiresOwnerApprovalFor"] as? [String], ["engine.shadow_cos.briefing"])

        // Invoke: the sensitive tool waits for the owner, then redeems.
        let firstInvoke = try http(
            port: port, method: "POST", path: ConsoleRoute.agentInvoke, token: token,
            body: invokeBody(requestID: "route-workspace-1", lease: harness.leaseToken)
        )
        let firstRoot = try XCTUnwrap(try jsonObject(firstInvoke?.body))
        XCTAssertEqual(firstRoot["outcome"] as? String, "waitingApproval", firstInvoke?.body ?? "nil")
        let approvalID = try XCTUnwrap(firstRoot["approvalRequestId"] as? String)
        let approve = try http(
            port: port, method: "POST", path: ConsoleRoute.agentApproval, token: token,
            body: "{\"verb\":\"approve\",\"requestId\":\"\(approvalID)\"}"
        )
        XCTAssertEqual(try XCTUnwrap(try jsonObject(approve?.body))["ok"] as? Bool, true)
        let replay = try http(
            port: port, method: "POST", path: ConsoleRoute.agentInvoke, token: token,
            body: invokeBody(requestID: "route-workspace-1", lease: harness.leaseToken)
        )
        let replayRoot = try XCTUnwrap(try jsonObject(replay?.body))
        XCTAssertEqual(replayRoot["outcome"] as? String, "completed", replay?.body ?? "nil")

        // Task Center: the completed run is visible with its approval binding.
        let tasksReply = try http(
            port: port, method: "POST", path: ConsoleRoute.agentTasks, token: token,
            body: "{\"verb\":\"list\"}"
        )
        let tasksRoot = try XCTUnwrap(try jsonObject(tasksReply?.body))
        XCTAssertEqual(tasksRoot["ok"] as? Bool, true)
        let tasks = try XCTUnwrap(tasksRoot["tasks"] as? [[String: Any]])
        XCTAssertEqual(tasks.count, 1)
        let task = try XCTUnwrap(tasks.first)
        XCTAssertEqual(task["state"] as? String, "succeeded")
        XCTAssertEqual(task["agentID"] as? String, "agent.alpha")
        XCTAssertEqual(task["approvalRequestID"] as? String, approvalID)
        XCTAssertEqual(task["needsAttention"] as? Bool, false)

        let filtered = try http(
            port: port, method: "POST", path: ConsoleRoute.agentTasks, token: token,
            body: "{\"verb\":\"list\",\"agentId\":\"agent.beta\"}"
        )
        XCTAssertEqual((try XCTUnwrap(try jsonObject(filtered?.body))["tasks"] as? [[String: Any]])?.isEmpty, true)
    }

    // MARK: - Helpers

    private func invokeBody(requestID: String, lease: String) -> String {
        "{\"requestId\":\"\(requestID)\",\"agentId\":\"agent.alpha\",\"deviceFingerprint\":\"device-aaa\","
            + "\"lease\":\"\(lease)\",\"toolId\":\"engine.shadow_cos.briefing\",\"arguments\":{\"topic\":\"morning\"}}"
    }

    private func jsonObject(_ body: String?) throws -> [String: Any]? {
        guard let body, let data = body.data(using: .utf8) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func jsonArray(_ body: String?) throws -> [[String: Any]]? {
        guard let body, let data = body.data(using: .utf8) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    }

    /// Raw loopback HTTP/1.1, one request per socket, `Connection: close`.
    private func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        body: String? = nil
    ) throws -> (status: Int, body: String)? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WorkspaceWireError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw WorkspaceWireError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw WorkspaceWireError.setup("connect to port \(port) errno=\(errno)")
        }
        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
        if let token { request += "\(NodeWire.consoleTokenHeader): \(token)\r\n" }
        request += "Connection: close\r\n"
        if let body {
            request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        }
        request += "\r\n"
        if let body { request += body }

        var pending = Data(request.utf8)
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            guard written > 0 else { throw WorkspaceWireError.setup("write errno=\(errno)") }
            pending.removeFirst(written)
        }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 8 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count <= 0 { break }
            data.append(contentsOf: chunk[0..<count])
        }
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            throw WorkspaceWireError.setup("no response head")
        }
        let head = String(decoding: data[..<headEnd.lowerBound], as: UTF8.self)
        let statusLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw WorkspaceWireError.setup("malformed status line: \(statusLine)")
        }
        let bodyData = data[headEnd.upperBound...]
        return (status, String(decoding: bodyData, as: UTF8.self))
    }
}

private enum WorkspaceWireError: Error { case setup(String) }

/// The four P4-01 routes forwarded into the real workspace service; the
/// pipeline routes reused from `PipelineRouteFacade`'s pattern.
private final class WorkspaceConsoleFacade: NodeConsoleFacade, @unchecked Sendable {
    private let approvals: AgentApprovalGate
    private let pipeline: AgentExecutionPipeline
    private let workspace: AgentWorkspaceService

    init(pipeline: AgentExecutionPipeline, approvals: AgentApprovalGate, workspace: AgentWorkspaceService) {
        self.pipeline = pipeline
        self.approvals = approvals
        self.workspace = workspace
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("the workspace routes do not read the snapshot") }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the workspace routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the invoke route goes through the pipeline")
    }
    func openInFinder(path: String) async {}

    func agentInvoke(_ request: AgentPipelineInvokeRequest) async -> Result<AgentPipelineInvokeReport, AgentPipelineError> {
        let invocation = AgentInvocationRequest(
            requestID: request.requestId,
            agentID: request.agentId,
            deviceFingerprint: request.deviceFingerprint,
            leaseToken: request.lease,
            toolID: request.toolId,
            arguments: request.arguments,
            idempotencyKey: request.idempotencyKey
        )
        do {
            switch try await pipeline.invoke(invocation) {
            case let .completed(taskID, executionID, result, receiptID, guarantee):
                return .success(AgentPipelineInvokeReport(
                    outcome: "completed",
                    taskId: taskID,
                    executionId: executionID,
                    receiptId: receiptID,
                    guarantee: guarantee.rawValue,
                    result: result
                ))
            case let .waitingApproval(taskID, approvalRequestID):
                return .success(AgentPipelineInvokeReport(
                    outcome: "waitingApproval",
                    taskId: taskID,
                    approvalRequestId: approvalRequestID
                ))
            case let .deduplicated(receipt):
                return .success(AgentPipelineInvokeReport(
                    outcome: "deduplicated",
                    executionId: receipt.executionID,
                    receiptId: receipt.id,
                    guarantee: receipt.guarantee.rawValue
                ))
            }
        } catch let error as AgentPipelineError {
            return .failure(error)
        } catch {
            return .failure(.engineRefused(String(describing: error)))
        }
    }

    func agentApprovalControl(_ request: AgentApprovalControlRequest) async -> AgentApprovalControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch verb {
        case "list":
            return AgentApprovalControlReport(ok: true, verb: verb, detail: "pending", pending: await approvals.pending())
        case "approve", "approved", "deny", "denied":
            let requestID = (request.requestId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestID.isEmpty else {
                return AgentApprovalControlReport(ok: false, verb: verb, detail: "requestId is required", pending: await approvals.pending())
            }
            do {
                let receipt = try await approvals.decide(requestID: requestID, verb: verb)
                return AgentApprovalControlReport(
                    ok: true, verb: verb,
                    detail: receipt == nil ? "denied" : "approved",
                    pending: await approvals.pending()
                )
            } catch {
                return AgentApprovalControlReport(ok: false, verb: verb, detail: "\(error)", pending: await approvals.pending())
            }
        default:
            return AgentApprovalControlReport(ok: false, verb: verb, detail: "unknown verb", pending: await approvals.pending())
        }
    }

    func agentRegistryControl(_ request: AgentRegistryRequest) async -> AgentRegistryReport {
        await workspace.registryControl(request)
    }

    func agentGrantControl(_ request: AgentGrantRequest) async -> AgentGrantReport {
        await workspace.grantControl(request)
    }

    func agentTaskCenter(_ request: AgentTaskCenterRequest) async -> AgentTaskCenterReport {
        await workspace.taskCenter(request)
    }

    func agentTemplateList() async -> [AgentTaskTemplate] {
        await workspace.templateList()
    }
}
