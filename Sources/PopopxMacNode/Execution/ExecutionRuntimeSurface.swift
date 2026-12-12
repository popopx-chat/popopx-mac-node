//
//  ExecutionRuntimeSurface.swift
//  PopopxMacNode — the wire surface of the unified execution runtime.
//
//  The console reads these DTOs. They mirror `CoordinatorSnapshot`,
//  `CancellationReport` and `SoloPipelineReport` as Codable rows without
//  making the runtime's internal record shape part of the wire contract, and
//  every mapper only copies — it never invents a state the runtime did not
//  report.
//

import Foundation

public struct ExecutionRuntimeTaskRow: Codable, Sendable, Equatable {
    public var taskID: String
    public var correlationID: String
    public var engine: String
    public var action: String
    public var deviceID: String
    public var origin: String
    public var state: String
    public var detail: String
    public var startedAt: Date?
    public var finishedAt: Date?

    public init(
        taskID: String,
        correlationID: String,
        engine: String,
        action: String,
        deviceID: String,
        origin: String,
        state: String,
        detail: String,
        startedAt: Date?,
        finishedAt: Date?
    ) {
        self.taskID = taskID
        self.correlationID = correlationID
        self.engine = engine
        self.action = action
        self.deviceID = deviceID
        self.origin = origin
        self.state = state
        self.detail = detail
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    public init(_ summary: CoordinatorTaskSummary) {
        self.init(
            taskID: summary.taskID,
            correlationID: summary.correlationID,
            engine: summary.engine,
            action: summary.action,
            deviceID: summary.deviceID,
            origin: summary.origin.rawValue,
            state: summary.state,
            detail: summary.detail,
            startedAt: summary.startedAt,
            finishedAt: summary.finishedAt
        )
    }
}

public struct ExecutionRuntimeStatusReport: Codable, Sendable, Equatable {
    public var assembled: Bool
    public var note: String
    public var stateCounts: [String: Int]
    public var activeTasks: [ExecutionRuntimeTaskRow]
    public var recentTerminal: [ExecutionRuntimeTaskRow]
    public var runtimeWarning: String?
    public var principalCounters: [String: Int]
    public var decisionCounters: [String: Int]
    public var sentinelEventCount: Int

    public init(
        assembled: Bool,
        note: String,
        stateCounts: [String: Int],
        activeTasks: [ExecutionRuntimeTaskRow],
        recentTerminal: [ExecutionRuntimeTaskRow],
        runtimeWarning: String?,
        principalCounters: [String: Int],
        decisionCounters: [String: Int],
        sentinelEventCount: Int
    ) {
        self.assembled = assembled
        self.note = note
        self.stateCounts = stateCounts
        self.activeTasks = activeTasks
        self.recentTerminal = recentTerminal
        self.runtimeWarning = runtimeWarning
        self.principalCounters = principalCounters
        self.decisionCounters = decisionCounters
        self.sentinelEventCount = sentinelEventCount
    }

    public init(_ snapshot: CoordinatorSnapshot) {
        self.init(
            assembled: true,
            note: "统一执行运行时 / unified execution runtime",
            stateCounts: snapshot.stateCounts,
            activeTasks: snapshot.activeTasks.map(ExecutionRuntimeTaskRow.init),
            recentTerminal: snapshot.recentTerminal.map(ExecutionRuntimeTaskRow.init),
            runtimeWarning: snapshot.runtimeWarning,
            principalCounters: snapshot.principalCounters,
            decisionCounters: snapshot.decisionCounters,
            sentinelEventCount: snapshot.sentinelEventCount
        )
    }

    public static let absent = ExecutionRuntimeStatusReport(
        assembled: false,
        note: "本节点未装配统一执行运行时 / this node has no unified execution runtime assembled",
        stateCounts: [:],
        activeTasks: [],
        recentTerminal: [],
        runtimeWarning: nil,
        principalCounters: [:],
        decisionCounters: [:],
        sentinelEventCount: 0
    )
}

public struct ExecutionRuntimeCancelReport: Codable, Sendable, Equatable {
    public var taskID: String
    public var phase: String
    public var detail: String
    public var engineMayKeepRunning: Bool

    public init(taskID: String, phase: String, detail: String, engineMayKeepRunning: Bool) {
        self.taskID = taskID
        self.phase = phase
        self.detail = detail
        self.engineMayKeepRunning = engineMayKeepRunning
    }

    public init(_ report: CancellationReport) {
        self.init(
            taskID: report.taskID,
            phase: report.phase.rawValue,
            detail: report.detail,
            engineMayKeepRunning: report.engineMayKeepRunning
        )
    }

    public static func failed(taskID: String, detail: String) -> ExecutionRuntimeCancelReport {
        ExecutionRuntimeCancelReport(
            taskID: taskID,
            phase: ExecutionCancellationPhase.cancellationFailed.rawValue,
            detail: detail,
            engineMayKeepRunning: false
        )
    }
}

public struct ExecutionRuntimeSoloStep: Codable, Sendable, Equatable {
    public var index: Int
    public var capability: String
    public var resource: String
    public var state: String
    public var detail: String

    public init(
        index: Int,
        capability: String,
        resource: String,
        state: String,
        detail: String
    ) {
        self.index = index
        self.capability = capability
        self.resource = resource
        self.state = state
        self.detail = detail
    }

    public init(_ receipt: SoloStepReceipt) {
        self.init(
            index: receipt.index,
            capability: receipt.capability.rawValue,
            resource: receipt.resource,
            state: receipt.state,
            detail: receipt.detail
        )
    }
}

public struct ExecutionRuntimeSoloReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var taskID: String
    public var outcome: String
    public var detail: String
    public var steps: [ExecutionRuntimeSoloStep]

    public init(
        ok: Bool,
        taskID: String,
        outcome: String,
        detail: String,
        steps: [ExecutionRuntimeSoloStep]
    ) {
        self.ok = ok
        self.taskID = taskID
        self.outcome = outcome
        self.detail = detail
        self.steps = steps
    }

    public init(_ report: SoloPipelineReport) {
        self.init(
            ok: report.outcome == .completed,
            taskID: report.taskID,
            outcome: report.outcome.rawValue,
            detail: report.detail,
            steps: report.steps.map(ExecutionRuntimeSoloStep.init)
        )
    }

    public static func refused(_ detail: String) -> ExecutionRuntimeSoloReport {
        ExecutionRuntimeSoloReport(
            ok: false, taskID: "-", outcome: SoloPipelineOutcome.refused.rawValue,
            detail: detail, steps: []
        )
    }
}
