//
//  WorkflowModels.swift
//  PopopxMacNode — P4-02: local automation workflows.
//
//  A workflow is data, not code: a DAG of steps, each step naming one
//  registered tool and its arguments. Execution is the *existing* agent
//  pipeline — a step becomes one `AgentTask` — so capability evaluation, the
//  approval gate, dedup, receipts and cancellation are the same gates a manual
//  invoke passes. There is no second task state machine.
//
//  What this file owns is the document shape and the run checkpoint model.
//  The lease *token* an execution needs never appears here: a run records the
//  agent and fingerprint it was started with, and the token lives only in the
//  control call that starts or resumes it.
//

import Foundation

// MARK: - Definition

public enum WorkflowMissedRunPolicy: String, Codable, Sendable, CaseIterable {
    /// A scheduled occurrence missed while the node was down is not made up.
    case skip
    /// The first evaluation after downtime creates one catch-up run.
    case runOnce = "run_once"
}

/// A local-time daily trigger: `hour:minute` in the workflow's IANA timezone,
/// optionally restricted to weekdays (`Calendar` convention, 1 = Sunday).
/// "Once per local day" is the contract — a DST fall-back hour that repeats
/// must not fire twice, and a spring-forward gap resolves to the shifted
/// wall time a single time.
public struct WorkflowSchedule: Codable, Sendable, Equatable {
    public var hour: Int
    public var minute: Int
    /// Empty means every day.
    public var weekdays: [Int]

    public init(hour: Int, minute: Int, weekdays: [Int] = []) {
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
    }
}

public struct WorkflowStepDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var toolID: String
    public var arguments: [String: JSONValue]
    /// IDs of steps that must have succeeded before this one runs.
    public var dependsOn: [String]
    public var timeoutSeconds: Int

    public init(
        id: String,
        toolID: String,
        arguments: [String: JSONValue] = [:],
        dependsOn: [String] = [],
        timeoutSeconds: Int = 120
    ) {
        self.id = id
        self.toolID = toolID
        self.arguments = arguments
        self.dependsOn = dependsOn
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct WorkflowDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// IANA identifier (`TimeZone(identifier:)`); scheduling rejects anything
    /// the platform cannot resolve.
    public var timezone: String
    public var schedule: WorkflowSchedule?
    public var missedRunPolicy: WorkflowMissedRunPolicy
    public var steps: [WorkflowStepDefinition]
    public var createdAt: Date
    public var updatedAt: Date
    /// Server-managed scheduler bookmark: the last local day a trigger fired
    /// ("yyyy-MM-dd" in `timezone`). A client-save cannot set it.
    public var lastFiredDay: String?
    public var lastTriggeredAt: Date?

    public init(
        id: String,
        name: String,
        timezone: String = "UTC",
        schedule: WorkflowSchedule? = nil,
        missedRunPolicy: WorkflowMissedRunPolicy = .skip,
        steps: [WorkflowStepDefinition],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastFiredDay: String? = nil,
        lastTriggeredAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.timezone = timezone
        self.schedule = schedule
        self.missedRunPolicy = missedRunPolicy
        self.steps = steps
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastFiredDay = lastFiredDay
        self.lastTriggeredAt = lastTriggeredAt
    }
}

// MARK: - Runs

public enum WorkflowTriggerKind: String, Codable, Sendable, CaseIterable {
    case manual
    case schedule
    case missed
}

public enum WorkflowRunState: String, Codable, Sendable, CaseIterable {
    /// A due (or manual) run waiting for the owner to supply execution
    /// identity. Nothing executes without a live lease token.
    case awaitingIdentity
    case running
    /// A step parked in the approval inbox; `resume` re-asks the same
    /// request ID once the owner decides.
    case waitingApproval
    case interrupted
    case succeeded
    case failed
    case cancelled

    /// Terminal here means "no executor will move it again without an owner
    /// `resume`". `interrupted` is terminal *for this process* but resumable.
    public var isSettled: Bool {
        switch self {
        case .succeeded, .failed, .cancelled: return true
        default: return false
        }
    }
}

public enum WorkflowStepState: String, Codable, Sendable, CaseIterable {
    case pending
    case running
    case waitingApproval
    case succeeded
    case failed
    case cancelled
    case timedOut
    case skipped
}

public struct WorkflowStepRecord: Codable, Sendable, Equatable {
    public var stepID: String
    public var state: WorkflowStepState
    public var attempt: Int
    public var requestID: String?
    public var taskID: String?
    public var approvalRequestID: String?
    public var receiptID: String?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var failureReason: String?

    public init(stepID: String) {
        self.stepID = stepID
        self.state = .pending
        self.attempt = 0
    }
}

public struct WorkflowRunRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var workflowID: String
    public var workflowName: String
    public var trigger: WorkflowTriggerKind
    public var scheduledFor: Date?
    public var state: WorkflowRunState
    public var agentID: String
    public var deviceFingerprint: String
    public var createdAt: Date
    public var updatedAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var failureReason: String?
    public var steps: [WorkflowStepRecord]

    public init(
        id: String,
        workflowID: String,
        workflowName: String,
        trigger: WorkflowTriggerKind,
        scheduledFor: Date? = nil,
        state: WorkflowRunState,
        agentID: String = "",
        deviceFingerprint: String = "",
        createdAt: Date,
        steps: [WorkflowStepRecord]
    ) {
        self.id = id
        self.workflowID = workflowID
        self.workflowName = workflowName
        self.trigger = trigger
        self.scheduledFor = scheduledFor
        self.state = state
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.steps = steps
    }
}

// MARK: - Console control surface

/// The one workflow route's request body. Identity fields are all-or-nothing:
/// `run`/`resume` with none of them parks the run at `awaitingIdentity`, and a
/// partial set is rejected at the route. The lease token is never persisted.
public struct WorkflowControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var workflowId: String?
    public var runId: String?
    public var definition: WorkflowDefinition?
    public var agentId: String?
    public var deviceFingerprint: String?
    public var leaseToken: String?
    public var limit: Int?

    public init(
        verb: String,
        workflowId: String? = nil,
        runId: String? = nil,
        definition: WorkflowDefinition? = nil,
        agentId: String? = nil,
        deviceFingerprint: String? = nil,
        leaseToken: String? = nil,
        limit: Int? = nil
    ) {
        self.verb = verb
        self.workflowId = workflowId
        self.runId = runId
        self.definition = definition
        self.agentId = agentId
        self.deviceFingerprint = deviceFingerprint
        self.leaseToken = leaseToken
        self.limit = limit
    }
}

public struct WorkflowControlReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var workflows: [WorkflowDefinition]
    public var runs: [WorkflowRunRecord]
    /// Validation findings for a `save`; empty on success or non-save verbs.
    public var validation: [String]

    public init(
        ok: Bool,
        verb: String,
        detail: String,
        workflows: [WorkflowDefinition] = [],
        runs: [WorkflowRunRecord] = [],
        validation: [String] = []
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.workflows = workflows
        self.runs = runs
        self.validation = validation
    }
}
