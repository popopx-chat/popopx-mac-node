//
//  NodeMetricsCenter.swift
//  PopopxMacNode — P4-09: local counters and gauge samples.
//
//  Numbers only. The document holds five cumulative counters and at most 64
//  gauge samples; there is no message text, no identifier, no path. The three
//  production seams (`AgentTaskStore`, `WorkflowCoordinator.execute`, the
//  engine receipt append) call the sync `record…` methods; the lock-backed
//  class keeps those seams synchronous, so an engine call never has to await
//  an observability actor.
//
//  Persistence mirrors the ledger discipline but stays *diagnostic*: a failed
//  save keeps the in-memory counter moving and surfaces a warning in the next
//  report — losing a metric must never fail a task.
//

import Foundation

public enum NodeMetricsLimits {
    public static let maximumSamples = 64
    public static let defaultReportSamples = 20
}

public enum NodeMetricsCounter: String, Codable, Sendable, CaseIterable {
    case taskTotal
    case taskFailed
    case taskCancelled
    case workflowExecutions
    case engineInvocations
}

public struct NodeMetricsCounters: Codable, Sendable, Equatable {
    public var taskTotal: Int
    public var taskFailed: Int
    public var taskCancelled: Int
    public var workflowExecutions: Int
    public var engineInvocations: Int

    public init(
        taskTotal: Int = 0,
        taskFailed: Int = 0,
        taskCancelled: Int = 0,
        workflowExecutions: Int = 0,
        engineInvocations: Int = 0
    ) {
        self.taskTotal = taskTotal
        self.taskFailed = taskFailed
        self.taskCancelled = taskCancelled
        self.workflowExecutions = workflowExecutions
        self.engineInvocations = engineInvocations
    }

    public subscript(counter: NodeMetricsCounter) -> Int {
        get {
            switch counter {
            case .taskTotal: return taskTotal
            case .taskFailed: return taskFailed
            case .taskCancelled: return taskCancelled
            case .workflowExecutions: return workflowExecutions
            case .engineInvocations: return engineInvocations
            }
        }
        set {
            switch counter {
            case .taskTotal: taskTotal = newValue
            case .taskFailed: taskFailed = newValue
            case .taskCancelled: taskCancelled = newValue
            case .workflowExecutions: workflowExecutions = newValue
            case .engineInvocations: engineInvocations = newValue
            }
        }
    }
}

public struct NodeMetricsSample: Codable, Sendable, Equatable {
    public var at: Date
    public var approvalPending: Int
    public var schedulerQueueDepth: Int

    public init(at: Date, approvalPending: Int, schedulerQueueDepth: Int) {
        self.at = at
        self.approvalPending = approvalPending
        self.schedulerQueueDepth = schedulerQueueDepth
    }
}

/// The narrow surface the three production seams need. Kept separate from the
/// center so a test can inject a recorder without a ledger.
public protocol NodeMetricsTapping: Sendable {
    func recordTaskCreated()
    func recordTaskFailed()
    func recordTaskCancelled()
    func recordWorkflowExecution()
    func recordEngineInvocation()
}

public struct MetricsControlRequest: Codable, Sendable {
    public var verb: String

    public init(verb: String) {
        self.verb = verb
    }
}

public struct MetricsControlReport: Codable, Sendable {
    public var ok: Bool
    public var verb: String
    public var detail: String
    public var counters: NodeMetricsCounters
    public var samples: [NodeMetricsSample]
    /// A plain-text rendering of the same numbers, ready to copy into a bug
    /// report. Assembled on the node so the page never invents text.
    public var text: String
    public var warning: String?
    public var readOnly: Bool

    public init(
        ok: Bool,
        verb: String,
        detail: String,
        counters: NodeMetricsCounters = NodeMetricsCounters(),
        samples: [NodeMetricsSample] = [],
        text: String = "",
        warning: String? = nil,
        readOnly: Bool = false
    ) {
        self.ok = ok
        self.verb = verb
        self.detail = detail
        self.counters = counters
        self.samples = samples
        self.text = text
        self.warning = warning
        self.readOnly = readOnly
    }

    public static func unavailable(verb: String) -> MetricsControlReport {
        MetricsControlReport(
            ok: false, verb: verb,
            detail: "本节点未装配指标中心 / the metrics center is not assembled")
    }
}

public final class NodeMetricsCenter: NodeMetricsTapping, @unchecked Sendable {
    struct MetricsDocument: Codable {
        var counters: NodeMetricsCounters
        var samples: [NodeMetricsSample]
    }

    private let lock = NSLock()
    private let ledger: AgentJSONLedger<MetricsDocument>
    private let clock: @Sendable () -> Date
    private var counters: NodeMetricsCounters
    private var samples: [NodeMetricsSample]
    private let writesBlocked: Bool
    private let ledgerWarning: String?
    private var persistenceWarning: String?

    public init(url: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<MetricsDocument>(
            url: url,
            schemaVersion: 1,
            makeEmpty: { MetricsDocument(counters: NodeMetricsCounters(), samples: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        self.counters = loaded.state.counters
        self.samples = loaded.state.samples
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? {
        lock.lock(); defer { lock.unlock() }
        return ledgerWarning ?? persistenceWarning
    }

    public func isReadOnly() -> Bool { writesBlocked }

    public func countersSnapshot() -> NodeMetricsCounters {
        lock.lock(); defer { lock.unlock() }
        return counters
    }

    public func samplesSnapshot(limit: Int = NodeMetricsLimits.defaultReportSamples) -> [NodeMetricsSample] {
        lock.lock(); defer { lock.unlock() }
        let bounded = min(max(limit, 1), NodeMetricsLimits.maximumSamples)
        return Array(samples.suffix(bounded))
    }

    // MARK: - Seam writers (synchronous on purpose)

    public func recordTaskCreated() { increment(.taskTotal) }
    public func recordTaskFailed() { increment(.taskFailed) }
    public func recordTaskCancelled() { increment(.taskCancelled) }
    public func recordWorkflowExecution() { increment(.workflowExecutions) }
    public func recordEngineInvocation() { increment(.engineInvocations) }

    public func increment(_ counter: NodeMetricsCounter, by amount: Int = 1) {
        lock.lock(); defer { lock.unlock() }
        guard !writesBlocked else { return }
        counters[counter] += max(0, amount)
        saveLocked()
    }

    /// Called by the App tick next to the watchdog pulse; capped at 64, so an
    /// hour of one-per-minute samples fits.
    public func sample(approvalPending: Int, schedulerQueueDepth: Int) {
        lock.lock(); defer { lock.unlock() }
        guard !writesBlocked else { return }
        samples.append(NodeMetricsSample(
            at: clock(),
            approvalPending: max(0, approvalPending),
            schedulerQueueDepth: max(0, schedulerQueueDepth)))
        if samples.count > NodeMetricsLimits.maximumSamples {
            samples.removeFirst(samples.count - NodeMetricsLimits.maximumSamples)
        }
        saveLocked()
    }

    // MARK: - Control surface

    public func control(_ request: MetricsControlRequest) -> MetricsControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock(); defer { lock.unlock() }
        switch verb {
        case "status":
            return reportLocked(verb: verb, detail: "指标已刷新 / metrics refreshed", ok: true)
        case "reset":
            guard !writesBlocked else {
                var report = reportLocked(
                    verb: verb,
                    detail: "指标账本为只读 / the metrics ledger is read-only: \(ledgerWarning ?? "unknown reason")",
                    ok: false)
                report.readOnly = true
                return report
            }
            counters = NodeMetricsCounters()
            samples = []
            saveLocked()
            return reportLocked(verb: verb, detail: "指标已清零 / metrics reset", ok: true)
        default:
            return reportLocked(verb: verb, detail: "未知指标指令 / unknown metrics verb: \(verb)", ok: false)
        }
    }

    // MARK: - Internals

    private func saveLocked() {
        do {
            try ledger.save(MetricsDocument(counters: counters, samples: samples))
        } catch {
            persistenceWarning = "写入指标失败 / could not persist metrics: \(error)"
        }
    }

    private func reportLocked(verb: String, detail: String, ok: Bool) -> MetricsControlReport {
        let recent = Array(samples.suffix(NodeMetricsLimits.defaultReportSamples))
        return MetricsControlReport(
            ok: ok,
            verb: verb,
            detail: detail,
            counters: counters,
            samples: recent,
            text: renderText(samples: recent),
            warning: ledgerWarning ?? persistenceWarning,
            readOnly: writesBlocked)
    }

    private func renderText(samples recent: [NodeMetricsSample]) -> String {
        let stamp = ISO8601DateFormatter()
        var lines = [
            "POPOPX Mac Node metrics",
            "tasks: total=\(counters.taskTotal) failed=\(counters.taskFailed) cancelled=\(counters.taskCancelled)",
            "workflows: executions=\(counters.workflowExecutions)",
            "engines: invocations=\(counters.engineInvocations)",
            "samples: \(recent.count)/\(NodeMetricsLimits.maximumSamples)",
        ]
        for sample in recent.suffix(5) {
            lines.append(
                "  \(stamp.string(from: sample.at)) approvalPending=\(sample.approvalPending) schedulerQueueDepth=\(sample.schedulerQueueDepth)")
        }
        return lines.joined(separator: "\n")
    }
}
