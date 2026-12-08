//
//  PhoneControlHandler.swift
//  PopopxMacNode — P4-06: the paired phone's operational control surface.
//
//  The phone drives tasks, approvals, engines and workflows through the same
//  `::popopx_sys::NODE_CMD::control::{action}::{json}` channel it already
//  shares, and through the same services the console facade uses — a
//  capability is not reachable from one side and hidden from the other. The
//  paired-device whitelist admitted the sender before this file runs; the
//  handler re-checks `authenticated` anyway, because a control surface must
//  fail closed.
//
//  The phone can only *decide* approvals the node's own pipeline proposed;
//  it can never propose one on its own behalf. Receipts never travel on this
//  channel — the executor redeems them by request ID inside the process.
//  Workflow definition authoring (`save` / `delete`) stays on the console:
//  it carries full definitions reviewed against the live tool registry, not
//  something to push through a chat bubble.
//

import Foundation

public enum PhoneControlCommand {
    /// `serviceId` on the wire. The action selects the family: the verbs are
    /// dotted (`tasks.list`) so one namespace covers four control surfaces.
    public static let serviceID = "control"
    public static let cardLabel = "POPOPX 节点控制 / node control"
    public static let maximumIdentifierLength = 80
    public static let maximumFingerprintLength = 128
    public static let maximumLeaseTokenLength = 128
    public static let maximumEngineHistoryLimit = EngineExecutionDocument.maximumRecords

    public static var supportedActions: [String] {
        PhoneControlAction.allCases.map(\.rawValue)
    }
}

public enum PhoneControlAction: String, Sendable, CaseIterable {
    case tasksList = "tasks.list"
    case approvalsList = "approvals.list"
    case approvalsDecide = "approvals.decide"
    case engineHistory = "engine.history"
    case workflowList = "workflow.list"
    case workflowRun = "workflow.run"
    case workflowResume = "workflow.resume"
    case workflowCancel = "workflow.cancel"
}

/// The JSON body a `control` command may carry. Unknown keys are ignored by
/// `Codable`; every field is optional because each action uses its own subset.
public struct PhoneControlPayload: Codable, Sendable, Equatable {
    public var requestId: String?
    public var verb: String?
    public var workflowId: String?
    public var runId: String?
    public var agentId: String?
    public var deviceFingerprint: String?
    public var leaseToken: String?
    public var limit: Int?

    public init(
        requestId: String? = nil,
        verb: String? = nil,
        workflowId: String? = nil,
        runId: String? = nil,
        agentId: String? = nil,
        deviceFingerprint: String? = nil,
        leaseToken: String? = nil,
        limit: Int? = nil
    ) {
        self.requestId = requestId
        self.verb = verb
        self.workflowId = workflowId
        self.runId = runId
        self.agentId = agentId
        self.deviceFingerprint = deviceFingerprint
        self.leaseToken = leaseToken
        self.limit = limit
    }
}

public struct PhoneControlHandler: Sendable {
    public typealias TaskList = @Sendable (AgentTaskCenterRequest) async -> AgentTaskCenterReport
    public typealias ApprovalControl = @Sendable (AgentApprovalControlRequest) async -> AgentApprovalControlReport
    public typealias WorkflowControl = @Sendable (WorkflowControlRequest) async -> WorkflowControlReport
    public typealias EngineHistory = @Sendable (Int) async -> EngineHistoryReport

    private let tasks: TaskList
    private let approvals: ApprovalControl
    private let workflows: WorkflowControl
    private let history: EngineHistory

    public init(
        tasks: @escaping TaskList,
        approvals: @escaping ApprovalControl,
        workflows: @escaping WorkflowControl,
        history: @escaping EngineHistory
    ) {
        self.tasks = tasks
        self.approvals = approvals
        self.workflows = workflows
        self.history = history
    }

    public func handle(_ command: NodeCommand) async -> CommandResult {
        guard command.authenticated else {
            return refusal(
                command,
                "节点控制需要已认证的配对设备 / node control needs an authenticated paired device"
            )
        }
        let rawAction = command.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let action = PhoneControlAction(rawValue: rawAction) else {
            return refusal(
                command,
                "未知控制动作 / unknown control action: \(rawAction) · 支持 / supported: "
                    + PhoneControlCommand.supportedActions.joined(separator: ", ")
            )
        }
        let payload: PhoneControlPayload
        let trimmedPayload = command.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPayload.isEmpty {
            payload = PhoneControlPayload()
        } else if let decoded = NodeJSON.decode(
            PhoneControlPayload.self, from: Data(trimmedPayload.utf8)
        ) {
            payload = decoded
        } else {
            return refusal(command, "控制载荷不是 JSON 对象 / the control payload is not a JSON object")
        }

        switch action {
        case .tasksList:
            return await handleTasksList(command, payload: payload)
        case .approvalsList:
            return await handleApprovalsList(command)
        case .approvalsDecide:
            return await handleApprovalsDecide(command, payload: payload)
        case .engineHistory:
            return await handleEngineHistory(command, payload: payload)
        case .workflowList:
            return await handleWorkflowList(command, payload: payload)
        case .workflowRun:
            return await handleWorkflowRun(command, payload: payload)
        case .workflowResume:
            return await handleWorkflowResume(command, payload: payload)
        case .workflowCancel:
            return await handleWorkflowCancel(command, payload: payload)
        }
    }

    // MARK: - Handlers

    private func handleTasksList(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let agentID = trimmed(payload.agentId)
        guard agentID.count <= PhoneControlCommand.maximumIdentifierLength else {
            return refusal(command, "agentId 过长 / agentId is too long")
        }
        let limit = min(max(payload.limit ?? 50, 1), AgentTaskStore.taskLimit)
        let report = await tasks(AgentTaskCenterRequest(
            verb: "list",
            limit: limit,
            agentId: agentID.isEmpty ? nil : agentID
        ))
        var lines = report.tasks.prefix(20).map { entry -> String in
            var line = "\(entry.state) · \(entry.toolID) · \(entry.agentID)"
            if entry.needsAttention { line += " · needs-attention" }
            return line
        }
        if report.tasks.isEmpty, report.ok { lines = ["无任务 / no tasks"] }
        if !report.ok { lines.insert(report.detail, at: 0) }
        return card(
            command,
            action: .tasksList,
            ok: report.ok,
            headline: "任务中心 · \(report.tasks.count) 个任务 / tasks",
            body: lines,
            metrics: ["tasks": .int(report.tasks.count)]
        )
    }

    private func handleApprovalsList(_ command: NodeCommand) async -> CommandResult {
        let report = await approvals(AgentApprovalControlRequest(verb: "list"))
        var lines = report.pending.prefix(20).map { request in
            "\(request.id) · \(request.agentID) · \(request.toolID) · \(request.risk.rawValue)"
        }
        if report.pending.isEmpty, report.ok { lines = ["无待决审批 / no pending approvals"] }
        if !report.ok { lines.insert(report.detail, at: 0) }
        return card(
            command,
            action: .approvalsList,
            ok: report.ok,
            headline: "Agent 审批 · \(report.pending.count) 项待决 / pending",
            body: lines,
            metrics: ["pending": .int(report.pending.count)]
        )
    }

    private func handleApprovalsDecide(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let requestID = trimmed(payload.requestId)
        guard !requestID.isEmpty else {
            return refusal(command, "requestId 必填 / requestId is required")
        }
        guard requestID.count <= PhoneControlCommand.maximumIdentifierLength else {
            return refusal(command, "requestId 过长 / requestId is too long")
        }
        let folded = trimmed(payload.verb).lowercased()
        let verb: String
        switch folded {
        case "approve", "approved": verb = "approve"
        case "deny", "denied": verb = "deny"
        default:
            return refusal(command, "审批动词须为 approve 或 deny / the decision verb must be approve or deny")
        }
        let report = await approvals(AgentApprovalControlRequest(verb: verb, requestId: requestID))
        var lines = [report.detail]
        if !report.pending.isEmpty {
            lines.append("剩余 / remaining: \(report.pending.count)")
        }
        return card(
            command,
            action: .approvalsDecide,
            ok: report.ok,
            headline: report.ok
                ? (report.detail == "approved"
                    ? "Agent 审批已批准 / agent approval granted"
                    : "Agent 审批已拒绝 / agent approval denied")
                : "审批未执行 / approval not applied",
            body: lines,
            metrics: [
                "requestId": .string(requestID),
                "decision": .string(report.detail)
            ]
        )
    }

    private func handleEngineHistory(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let limit = min(max(payload.limit ?? 20, 1), PhoneControlCommand.maximumEngineHistoryLimit)
        let report = await history(limit)
        var lines: [String] = []
        if let warning = report.warning, !warning.isEmpty {
            lines.append("警告 / warning: \(warning)")
        }
        if report.readOnly {
            lines.append("只读账本 / read-only ledger")
        }
        lines.append(contentsOf: report.records.prefix(20).map { record in
            "\(record.engine) · \(record.action) · \(record.ok ? "ok" : "failed")"
                + " · \(record.durationMs)ms · \(record.source)"
        })
        if report.records.isEmpty, report.ok { lines.append("无执行记录 / no executions") }
        return card(
            command,
            action: .engineHistory,
            ok: report.ok,
            headline: "引擎历史 · \(report.records.count) 条回执 / receipts",
            body: lines,
            metrics: [
                "records": .int(report.records.count),
                "readOnly": .bool(report.readOnly)
            ]
        )
    }

    private func handleWorkflowList(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let limit = min(max(payload.limit ?? 20, 1), WorkflowCoordinator.reportRunLimit)
        let report = await workflows(WorkflowControlRequest(verb: "list", limit: limit))
        var lines = report.workflows.prefix(20).map { "\($0.id) · \($0.name)" }
        lines.append(contentsOf: report.runs.prefix(20).map { run in
            "\(run.id) · \(run.workflowName) · \(run.state.rawValue)"
        })
        if report.workflows.isEmpty, report.runs.isEmpty, report.ok {
            lines = ["无工作流 / no workflows"]
        }
        if !report.ok { lines.insert(report.detail, at: 0) }
        return card(
            command,
            action: .workflowList,
            ok: report.ok,
            headline: "工作流 · \(report.workflows.count) 个定义 · \(report.runs.count) 次运行 / definitions · runs",
            body: lines,
            metrics: [
                "workflows": .int(report.workflows.count),
                "runs": .int(report.runs.count)
            ]
        )
    }

    private func handleWorkflowRun(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let workflowID = trimmed(payload.workflowId)
        guard !workflowID.isEmpty else {
            return refusal(command, "workflowId 必填 / workflowId is required")
        }
        guard let request = workflowRequest(
            command, verb: "run", workflowID: workflowID, runID: "", payload: payload
        ) else { return identityRefusal(command) }
        let report = await workflows(request)
        return card(
            command,
            action: .workflowRun,
            ok: report.ok,
            headline: "工作流已运行 / workflow run · \(report.detail)",
            body: [report.detail],
            metrics: ["workflowId": .string(workflowID), "state": .string(report.detail)]
        )
    }

    private func handleWorkflowResume(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let runID = trimmed(payload.runId)
        guard !runID.isEmpty else {
            return refusal(command, "runId 必填 / runId is required")
        }
        guard let request = workflowRequest(
            command, verb: "resume", workflowID: "", runID: runID, payload: payload
        ) else { return identityRefusal(command) }
        let report = await workflows(request)
        return card(
            command,
            action: .workflowResume,
            ok: report.ok,
            headline: "工作流已续跑 / workflow resume · \(report.detail)",
            body: [report.detail],
            metrics: ["runId": .string(runID), "state": .string(report.detail)]
        )
    }

    private func handleWorkflowCancel(_ command: NodeCommand, payload: PhoneControlPayload) async -> CommandResult {
        let runID = trimmed(payload.runId)
        guard !runID.isEmpty else {
            return refusal(command, "runId 必填 / runId is required")
        }
        guard runID.count <= PhoneControlCommand.maximumIdentifierLength else {
            return refusal(command, "runId 过长 / runId is too long")
        }
        let report = await workflows(WorkflowControlRequest(verb: "cancel", runId: runID))
        return card(
            command,
            action: .workflowCancel,
            ok: report.ok,
            headline: report.ok
                ? "工作流已取消 / workflow cancelled"
                : "无法取消 / nothing to cancel",
            body: [report.detail],
            metrics: ["runId": .string(runID), "cancelled": .bool(report.ok)]
        )
    }

    // MARK: - Shared helpers

    /// Builds the request for `run` / `resume`; the execution identity is
    /// all-or-nothing exactly like the console route — a partial identity
    /// would silently run with no lease, which is the failure direction this
    /// refuses.
    private func workflowRequest(
        _ command: NodeCommand,
        verb: String,
        workflowID: String,
        runID: String,
        payload: PhoneControlPayload
    ) -> WorkflowControlRequest? {
        let identifier = verb == "run" ? workflowID : runID
        guard identifier.count <= PhoneControlCommand.maximumIdentifierLength else { return nil }
        let agentID = trimmed(payload.agentId)
        let fingerprint = trimmed(payload.deviceFingerprint)
        let lease = trimmed(payload.leaseToken)
        guard agentID.count <= PhoneControlCommand.maximumIdentifierLength,
              fingerprint.count <= PhoneControlCommand.maximumFingerprintLength,
              lease.count <= PhoneControlCommand.maximumLeaseTokenLength else { return nil }
        let supplied = [agentID, fingerprint, lease].filter { !$0.isEmpty }.count
        guard supplied == 0 || supplied == 3 else { return nil }
        return WorkflowControlRequest(
            verb: verb,
            workflowId: workflowID.isEmpty ? nil : workflowID,
            runId: runID.isEmpty ? nil : runID,
            agentId: agentID.isEmpty ? nil : agentID,
            deviceFingerprint: fingerprint.isEmpty ? nil : fingerprint,
            leaseToken: lease.isEmpty ? nil : lease
        )
    }

    private func identityRefusal(_ command: NodeCommand) -> CommandResult {
        refusal(
            command,
            "执行身份需全部提供或全部留空，标识不得超过上限 / the execution identity is all-or-nothing and identifiers must stay within their caps"
        )
    }

    private func trimmed(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refusal(_ command: NodeCommand, _ message: String) -> CommandResult {
        CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: false,
            headline: message,
            metrics: ["source": .string("phone")],
            cardLabel: PhoneControlCommand.cardLabel
        )
    }

    private func card(
        _ command: NodeCommand,
        action: PhoneControlAction,
        ok: Bool,
        headline: String,
        body: [String],
        metrics: [String: JSONValue]
    ) -> CommandResult {
        var merged = metrics
        merged["source"] = .string("phone")
        merged["action"] = .string(action.rawValue)
        return CommandResult(
            commandID: command.id,
            engine: .shadowCos,
            ok: ok,
            headline: headline,
            body: body.joined(separator: "\n"),
            metrics: merged,
            cardLabel: PhoneControlCommand.cardLabel
        )
    }
}
