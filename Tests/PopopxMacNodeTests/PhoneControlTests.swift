import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-06 (Mac side): the paired phone's control namespace. These tests pin the
/// protocol surface — authentication fail-closed, an action whitelist that
/// excludes workflow authoring, field caps and the all-or-nothing identity
/// rule — and that every card repeats the node report instead of inventing
/// one. The services behind the closures are stubs here; the App wires the
/// same four services the console facade uses.
final class PhoneControlTests: XCTestCase {

    // MARK: - Harness

    private actor Recorder {
        var taskRequests: [AgentTaskCenterRequest] = []
        var approvalRequests: [AgentApprovalControlRequest] = []
        var workflowRequests: [WorkflowControlRequest] = []
        var historyLimits: [Int] = []

        func record(_ request: AgentTaskCenterRequest) { taskRequests.append(request) }
        func record(_ request: AgentApprovalControlRequest) { approvalRequests.append(request) }
        func record(_ request: WorkflowControlRequest) { workflowRequests.append(request) }
        func record(history limit: Int) { historyLimits.append(limit) }

        var totalCalls: Int {
            taskRequests.count + approvalRequests.count + workflowRequests.count + historyLimits.count
        }
    }

    private struct Stubs {
        var tasks: AgentTaskCenterReport
        var approvals: AgentApprovalControlReport
        var workflows: WorkflowControlReport
        var history: EngineHistoryReport
    }

    private func makeHandler(
        _ recorder: Recorder,
        stubs: Stubs = Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(
                ok: true, verb: "list", detail: "pending approvals", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        )
    ) -> PhoneControlHandler {
        let tasks = stubs.tasks
        let approvals = stubs.approvals
        let workflows = stubs.workflows
        let history = stubs.history
        return PhoneControlHandler(
            tasks: { request in await recorder.record(request); return tasks },
            approvals: { request in await recorder.record(request); return approvals },
            workflows: { request in await recorder.record(request); return workflows },
            history: { limit in await recorder.record(history: limit); return history }
        )
    }

    private func command(
        _ action: String,
        payload: String = "",
        authenticated: Bool = true
    ) -> NodeCommand {
        NodeCommand(
            serviceId: PhoneControlCommand.serviceID,
            action: action,
            payload: payload,
            senderPublicKey: "paired-device-key",
            authenticated: authenticated
        )
    }

    private func approvalRequest(id: String, tool: String = "engine.shadow_cos.briefing") -> AgentApprovalRequest {
        AgentApprovalRequest(
            id: id,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            toolID: tool,
            engine: "shadow_cos",
            parameterDigest: "digest",
            capabilityVersion: 1,
            risk: .sensitive,
            sideEffect: .none,
            requestedAt: Date(timeIntervalSince1970: 1_000),
            expiresAt: Date(timeIntervalSince1970: 2_000)
        )
    }

    // MARK: - Authentication / protocol refusals

    func testUnauthenticatedCommandIsRefusedBeforeAnyService() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command("tasks.list", authenticated: false))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.headline.contains("authenticated paired device"),
                      "the refusal must name the missing authentication")
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0, "no service may run for an unauthenticated command")
        XCTAssertEqual(result.cardLabel, PhoneControlCommand.cardLabel)
    }

    func testUnknownActionIsRefusedAndNamesTheSupportedSet() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command("workflow.save", payload: "{}"))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.headline.contains("unknown control action"))
        XCTAssertTrue(result.headline.contains("tasks.list"),
                      "the refusal must list the supported actions")
        XCTAssertFalse(PhoneControlCommand.supportedActions.contains("workflow.save"),
                       "workflow authoring stays on the console")
        XCTAssertFalse(PhoneControlCommand.supportedActions.contains("workflow.delete"))
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testMalformedPayloadIsRefused() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        for payload in ["not-json", "\"a bare string\"", "[1,2,3]"] {
            let result = await handler.handle(command("tasks.list", payload: payload))
            XCTAssertFalse(result.ok, "payload \(payload) must be refused")
            XCTAssertTrue(result.headline.contains("not a JSON object"))
        }
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testPayloadWithAWrongFieldTypeIsRefused() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command("tasks.list", payload: "{\"limit\":\"big\"}"))
        XCTAssertFalse(result.ok, "a string where an Int is expected must not decode")
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    // MARK: - Tasks

    func testTasksListForwardsClampedLimitAndTrimmedAgent() async {
        let recorder = Recorder()
        let entry = AgentTaskEntry(
            id: "task-1", requestID: "req-1", agentID: "agent.a",
            toolID: "engine.shadow_cos.briefing", engine: "shadow_cos",
            state: "succeeded", createdAt: Date(timeIntervalSince1970: 1_000),
            needsAttention: false)
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: [entry]),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command(
            "TASKS.LIST", payload: "{\"limit\":9999,\"agentId\":\" agent.a \"}"))
        XCTAssertTrue(result.ok)
        let forwarded = await recorder.taskRequests
        XCTAssertEqual(forwarded.count, 1)
        XCTAssertEqual(forwarded.first?.verb, "list")
        XCTAssertEqual(forwarded.first?.limit, AgentTaskStore.taskLimit,
                       "a phone request may not widen the task limit past the cap")
        XCTAssertEqual(forwarded.first?.agentId, "agent.a", "the filter must be trimmed")
        XCTAssertTrue(result.headline.contains("1"))
        XCTAssertTrue(result.body.contains("succeeded · engine.shadow_cos.briefing · agent.a"))
        XCTAssertEqual(result.metrics["tasks"], .int(1))
        XCTAssertEqual(result.metrics["source"], .string("phone"))
    }

    func testTasksListDefaultsItsLimitAndMarksStrandedTasks() async {
        let recorder = Recorder()
        let stranded = AgentTaskEntry(
            id: "task-2", requestID: "req-2", agentID: "agent.b",
            toolID: "engine.shadow_cos.briefing", engine: "shadow_cos",
            state: "running", createdAt: Date(timeIntervalSince1970: 1_000),
            needsAttention: true)
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: [stranded]),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command("tasks.list"))
        XCTAssertTrue(result.ok)
        let forwarded = await recorder.taskRequests
        XCTAssertEqual(forwarded.first?.limit, 50, "the list default mirrors the console")
        XCTAssertTrue(result.body.contains("needs-attention"),
                      "a stranded task must be visible, not silently listed as running")
    }

    func testTasksListUnavailableIsNotAnEmptySuccess() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(
                ok: false, verb: "list",
                detail: "Agent 管线未装配 / the agent pipeline is not assembled", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command("tasks.list"))
        XCTAssertFalse(result.ok, "an unwired pipeline must not look like an empty task list")
        XCTAssertTrue(result.body.contains("not assembled"))
    }

    // MARK: - Approvals

    func testApprovalListCountsPending() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(
                ok: true, verb: "list", detail: "pending approvals",
                pending: [approvalRequest(id: "req-1"), approvalRequest(id: "req-2", tool: "engine.solo_autopilot.plan")]),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command("approvals.list"))
        XCTAssertTrue(result.ok)
        XCTAssertTrue(result.headline.contains("2"))
        XCTAssertEqual(result.metrics["pending"], .int(2))
        XCTAssertTrue(result.body.contains("req-1 · agent.alpha · engine.shadow_cos.briefing · sensitive"))
        let forwarded = await recorder.approvalRequests
        XCTAssertEqual(forwarded.first?.verb, "list")
    }

    func testApprovalDecideRequiresRequestId() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command("approvals.decide", payload: "{}"))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.headline.contains("requestId"))
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testApprovalDecideFoldsTheVerbAndForwardsTrimmedId() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "approve", detail: "approved", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command(
            "approvals.decide", payload: "{\"requestId\":\" req-1 \",\"verb\":\"Approved\"}"))
        XCTAssertTrue(result.ok)
        let forwarded = await recorder.approvalRequests
        XCTAssertEqual(forwarded.count, 1)
        XCTAssertEqual(forwarded.first?.verb, "approve", "the decision verb must be folded")
        XCTAssertEqual(forwarded.first?.requestId, "req-1")
        XCTAssertTrue(result.headline.contains("granted"))
        XCTAssertEqual(result.metrics["decision"], .string("approved"))
        XCTAssertEqual(result.metrics["requestId"], .string("req-1"))
    }

    func testApprovalDecideRejectsUnknownVerb() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command(
            "approvals.decide", payload: "{\"requestId\":\"req-1\",\"verb\":\"maybe\"}"))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.headline.contains("approve 或 deny"))
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testApprovalDenialIsRenderedFromTheReport() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "deny", detail: "denied", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command(
            "approvals.decide", payload: "{\"requestId\":\"req-1\",\"verb\":\"deny\"}"))
        XCTAssertTrue(result.ok)
        XCTAssertTrue(result.headline.contains("denied"))
        XCTAssertEqual(result.metrics["decision"], .string("denied"))
    }

    func testApprovalGateRefusalRepeatsTheNodesSentence() async {
        let recorder = Recorder()
        let sentence = "未知审批请求 / unknown approval request: req-9"
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: false, verb: "approve", detail: sentence, pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command(
            "approvals.decide", payload: "{\"requestId\":\"req-9\",\"verb\":\"approve\"}"))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.body.contains(sentence),
                      "the gate's own sentence must ride back, not a generic failure")
        XCTAssertTrue(result.headline.contains("not applied"))
    }

    // MARK: - Engine history

    func testEngineHistoryClampsTheLimit() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command("engine.history", payload: "{\"limit\":9999}"))
        XCTAssertTrue(result.ok)
        let limits = await recorder.historyLimits
        XCTAssertEqual(limits, [PhoneControlCommand.maximumEngineHistoryLimit])
    }

    func testEngineHistoryRendersWarningReadOnlyAndRecords() async {
        let recorder = Recorder()
        let record = EngineExecutionRecord(
            executionID: "exec-1", engine: "shadow_cos", action: "briefing",
            source: "console", caller: nil, commandID: nil,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_001),
            durationMs: 1_000, ok: true, errorCategory: nil,
            artifacts: 1, deterministic: true)
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: EngineHistoryReport(
                ok: true, records: [record],
                warning: "引擎历史账本只读 / ledger opened read-only", readOnly: true)
        ))
        let result = await handler.handle(command("engine.history"))
        XCTAssertTrue(result.ok)
        XCTAssertTrue(result.body.contains("警告 / warning: 引擎历史账本只读"))
        XCTAssertTrue(result.body.contains("只读账本 / read-only ledger"))
        XCTAssertTrue(result.body.contains("shadow_cos · briefing · ok · 1000ms · console"))
        XCTAssertEqual(result.metrics["records"], .int(1))
        XCTAssertEqual(result.metrics["readOnly"], .bool(true))
    }

    func testEngineHistoryUnavailableIsNotAnEmptySuccess() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(ok: true, verb: "list", detail: "ok"),
            history: .unavailable
        ))
        let result = await handler.handle(command("engine.history"))
        XCTAssertFalse(result.ok, "an unwired engine layer must not look like a clean history")
        XCTAssertTrue(result.body.contains("not wired"))
    }

    // MARK: - Workflows

    func testWorkflowListForwardsClampedLimitAndCounts() async {
        let recorder = Recorder()
        let definition = WorkflowDefinition(
            id: "wf-1", name: "Morning",
            steps: [WorkflowStepDefinition(
                id: "step-1", toolID: "engine.shadow_cos.briefing", arguments: [:])])
        let run = WorkflowRunRecord(
            id: "run-1", workflowID: "wf-1", workflowName: "Morning",
            trigger: .manual, state: .succeeded,
            createdAt: Date(timeIntervalSince1970: 1_000), steps: [])
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(
                ok: true, verb: "list", detail: "ok", workflows: [definition], runs: [run]),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command("workflow.list", payload: "{\"limit\":9999}"))
        XCTAssertTrue(result.ok)
        let forwarded = await recorder.workflowRequests
        XCTAssertEqual(forwarded.first?.verb, "list")
        XCTAssertEqual(forwarded.first?.limit, WorkflowCoordinator.reportRunLimit)
        XCTAssertEqual(result.metrics["workflows"], .int(1))
        XCTAssertEqual(result.metrics["runs"], .int(1))
        XCTAssertTrue(result.body.contains("wf-1 · Morning"))
        XCTAssertTrue(result.body.contains("run-1 · Morning · succeeded"))
    }

    func testWorkflowRunRequiresWorkflowId() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let result = await handler.handle(command("workflow.run", payload: "{}"))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.headline.contains("workflowId"))
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testWorkflowResumeAndCancelRequireRunId() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        for action in ["workflow.resume", "workflow.cancel"] {
            let result = await handler.handle(command(action, payload: "{}"))
            XCTAssertFalse(result.ok, "\(action) without runId must be refused")
            XCTAssertTrue(result.headline.contains("runId"))
        }
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testWorkflowIdentityIsAllOrNothing() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let partial = await handler.handle(command(
            "workflow.run",
            payload: "{\"workflowId\":\"wf-1\",\"agentId\":\"agent.alpha\"}"))
        XCTAssertFalse(partial.ok, "a partial identity would silently run with no lease")
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)

        let full = await handler.handle(command(
            "workflow.run",
            payload: """
            {"workflowId":"wf-1","agentId":" agent.alpha ","deviceFingerprint":" device-aaa ","leaseToken":"lease-1"}
            """))
        XCTAssertTrue(full.ok)
        let forwarded = await recorder.workflowRequests
        XCTAssertEqual(forwarded.count, 1)
        XCTAssertEqual(forwarded.first?.agentId, "agent.alpha")
        XCTAssertEqual(forwarded.first?.deviceFingerprint, "device-aaa")
        XCTAssertEqual(forwarded.first?.leaseToken, "lease-1")
    }

    func testWorkflowIdentifierCapsPreventForwarding() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let longID = String(repeating: "x", count: PhoneControlCommand.maximumIdentifierLength + 1)
        let result = await handler.handle(command(
            "workflow.run", payload: "{\"workflowId\":\"\(longID)\"}"))
        XCTAssertFalse(result.ok)
        let calls = await recorder.totalCalls
        XCTAssertEqual(calls, 0)
    }

    func testWorkflowCancelRefusalIsNotACancel() async {
        let recorder = Recorder()
        let sentence = "无法取消（未知运行或已结算） / nothing to cancel (unknown or settled run)"
        let handler = makeHandler(recorder, stubs: Stubs(
            tasks: AgentTaskCenterReport(ok: true, verb: "list", detail: "ok", tasks: []),
            approvals: AgentApprovalControlReport(ok: true, verb: "list", detail: "p", pending: []),
            workflows: WorkflowControlReport(ok: false, verb: "cancel", detail: sentence),
            history: EngineHistoryReport(ok: true, records: [], warning: nil, readOnly: false)
        ))
        let result = await handler.handle(command(
            "workflow.cancel", payload: "{\"runId\":\"run-9\"}"))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.body.contains(sentence))
        XCTAssertEqual(result.metrics["cancelled"], .bool(false))
    }

    // MARK: - Dispatch completeness

    func testEverySupportedActionDispatchesToExactlyOneFamily() async {
        let recorder = Recorder()
        let handler = makeHandler(recorder)
        let minimalPayloads: [PhoneControlAction: String] = [
            .tasksList: "",
            .approvalsList: "",
            .approvalsDecide: "{\"requestId\":\"req-1\",\"verb\":\"approve\"}",
            .engineHistory: "",
            .workflowList: "",
            .workflowRun: "{\"workflowId\":\"wf-1\"}",
            .workflowResume: "{\"runId\":\"run-1\"}",
            .workflowCancel: "{\"runId\":\"run-1\"}"
        ]
        XCTAssertEqual(minimalPayloads.count, PhoneControlAction.allCases.count,
                       "every action needs a routing fixture")
        for action in PhoneControlAction.allCases {
            let result = await handler.handle(command(action.rawValue, payload: minimalPayloads[action] ?? ""))
            XCTAssertTrue(result.ok, "\(action.rawValue) must route to its stub and succeed")
            XCTAssertEqual(result.metrics["action"], .string(action.rawValue))
        }
        let tasks = await recorder.taskRequests.count
        let approvals = await recorder.approvalRequests.count
        let workflows = await recorder.workflowRequests.count
        let history = await recorder.historyLimits.count
        XCTAssertEqual(tasks, 1)
        XCTAssertEqual(approvals, 2, "list + decide")
        XCTAssertEqual(workflows, 4, "list + run + resume + cancel")
        XCTAssertEqual(history, 1)
    }
}
