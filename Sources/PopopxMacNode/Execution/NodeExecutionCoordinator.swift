//
//  NodeExecutionCoordinator.swift
//  PopopxMacNode — the single production funnel for sensitive engine work.
//
//  Every engine execution admitted through this coordinator carries one
//  unified `ExecutionTaskRuntime` record and walks the same chain:
//
//    VerifiedExecutionPrincipal (live registry validation)
//      → capability check
//      → ZeroTrustDecisionPoint (one-time credential, authorize + redeem)
//      → injected engine executor (TenBusinessEngines in the app)
//      → SentinelEventCollector audit on every refusal/failure
//
//  `taskID` is the runtime record; `correlationID` travels with the call so a
//  phone command, a console click and a solo step can all be traced back to
//  the same request. Cancellation is reported in observable phases rather
//  than a boolean — see `ExecutionCancellationPhase`.
//
//  Honest boundary: engines receive cancellation through the runtime's task
//  cancellation and their own cooperative registry. A model-backed engine
//  (loopback Ollama) cannot be physically interrupted mid-inference; the
//  cancellation report says so instead of pretending the compute stopped.
//

import Foundation

public enum CoordinatorOrigin: String, Codable, Sendable, Equatable {
    case phoneCommand = "phone_command"
    case localConsole = "local_console"
    case soloPipeline = "solo_pipeline"
    case papTask = "pap_task"
    case agentPipeline = "agent_pipeline"
}

public struct CoordinatorEngineCall: Sendable {
    public var taskID: String
    public var correlationID: String
    public var engine: String
    public var action: String
    public var payload: [String: JSONValue]
    /// The raw payload string a phone command carried; the app executor
    /// re-dispatches `NodeCommand`s with it so the wire form is preserved.
    public var rawPayload: String?
    /// The original wire command for phone-origin calls. The app executor
    /// re-dispatches it through `engines.execute`, which keeps the reserved
    /// cancel grammar, the lockdown funnel and the per-sender execution
    /// registry exactly as they were.
    public var command: NodeCommand?
    public var deviceID: String
    public var origin: CoordinatorOrigin
    public var executionID: UUID

    public init(
        taskID: String,
        correlationID: String,
        engine: String,
        action: String,
        payload: [String: JSONValue],
        rawPayload: String? = nil,
        command: NodeCommand? = nil,
        deviceID: String,
        origin: CoordinatorOrigin,
        executionID: UUID
    ) {
        self.taskID = taskID
        self.correlationID = correlationID
        self.engine = engine
        self.action = action
        self.payload = payload
        self.rawPayload = rawPayload
        self.command = command
        self.deviceID = deviceID
        self.origin = origin
        self.executionID = executionID
    }
}

public typealias CoordinatorEngineExecutor = @Sendable (CoordinatorEngineCall) async -> CommandResult

public enum CoordinatorOutcome: String, Sendable, Equatable {
    case completed
    case refused
    case blocked
    case paused
    case failed
    case cancelled
}

public struct CoordinatorExecutionReport: Sendable, Equatable {
    public var taskID: String
    public var correlationID: String
    public var deviceID: String
    public var engine: String
    public var action: String
    public var outcome: CoordinatorOutcome
    public var detail: String
    /// The engine's own card when the engine ran; `nil` when refused before
    /// dispatch. Callers must not invent one.
    public var engineResult: CommandResult?

    public init(
        taskID: String,
        correlationID: String,
        deviceID: String,
        engine: String,
        action: String,
        outcome: CoordinatorOutcome,
        detail: String,
        engineResult: CommandResult? = nil
    ) {
        self.taskID = taskID
        self.correlationID = correlationID
        self.deviceID = deviceID
        self.engine = engine
        self.action = action
        self.outcome = outcome
        self.detail = detail
        self.engineResult = engineResult
    }
}

// MARK: - Cancellation phases

public enum ExecutionCancellationPhase: String, Codable, Sendable, Equatable {
    /// The request was accepted; the task is still running.
    case cancellationRequested = "cancellation_requested"
    /// The runtime is cancelling and the engine has been asked to stop.
    case executionStopping = "execution_stopping"
    /// The task reached a terminal cancelled state.
    case executionTerminated = "execution_terminated"
    /// The cancellation could not be applied (unknown task, not the owner,
    /// already terminal, or the ledger refused the transition).
    case cancellationFailed = "cancellation_failed"
}

public struct CancellationReport: Sendable, Equatable {
    public var taskID: String
    public var phase: ExecutionCancellationPhase
    public var detail: String
    /// True for engines whose compute cannot be physically interrupted
    /// (loopback model inference): the transport/cooperation is cancelled, the
    /// model may finish its current generation server-side.
    public var engineMayKeepRunning: Bool
}

public enum CoordinatorRefusal: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case unknownEngine(String)
    case principalRefused(String)
    case policyRefused(String)
    case notOwner(String)
    case alreadyTerminal(String)
    case cancelFailed(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownEngine, .alreadyTerminal: return .userInput
        case .principalRefused, .policyRefused, .notOwner: return .permission
        case .cancelFailed: return .nonRetryable
        }
    }

    public var description: String {
        switch self {
        case let .unknownEngine(engine): return "coordinator: unknown engine \(engine)"
        case let .principalRefused(detail): return "coordinator: principal refused (\(detail))"
        case let .policyRefused(detail): return "coordinator: policy refused (\(detail))"
        case let .notOwner(task): return "coordinator: session does not own task \(task)"
        case let .alreadyTerminal(state): return "coordinator: task already reached \(state)"
        case let .cancelFailed(detail): return "coordinator: cancellation failed (\(detail))"
        }
    }
}

// MARK: - Status snapshot

public struct CoordinatorTaskSummary: Sendable, Equatable {
    public var taskID: String
    public var correlationID: String
    public var engine: String
    public var action: String
    public var deviceID: String
    public var origin: CoordinatorOrigin
    public var state: String
    public var detail: String
    public var startedAt: Date?
    public var finishedAt: Date?
}

public struct CoordinatorSnapshot: Sendable, Equatable {
    public var stateCounts: [String: Int]
    public var activeTasks: [CoordinatorTaskSummary]
    public var recentTerminal: [CoordinatorTaskSummary]
    public var runtimeWarning: String?
    public var principalCounters: [String: Int]
    public var decisionCounters: [String: Int]
    public var sentinelEventCount: Int
}

// MARK: - Coordinator

/// Carries the engine's own `CommandResult` out of the runtime operation so
/// the report can hand the caller the engine card instead of a fabrication.
private actor EngineResultCapture {
    private var result: CommandResult?
    func store(_ result: CommandResult) { self.result = result }
    func take() -> CommandResult? { result }
}

public actor NodeExecutionCoordinator {
    /// Engines whose work rides loopback model inference and therefore cannot
    /// be physically interrupted by a cancellation.
    public static let modelBackedEngines: Set<String> = [
        EngineKind.shadowCos.rawValue,
        EngineKind.morningTv.rawValue
    ]

    /// The operation vocabulary the registry admits and the zero-trust policy
    /// seeds. Operations are per engine (`engine.<rawValue>`) plus the solo
    /// pipeline's own capability spelling; per-action granularity stays in the
    /// task subject and the sentinel evidence.
    public static let soloOperations: Set<String> = Set(
        ["solo.plan"] + SoloCapability.allCases.map { "solo.\($0.rawValue)" }
    )
    public static let engineCapabilities: Set<String> = Set(
        EngineKind.allCases.map { "engine.\($0.rawValue)" }
    )
    public static let grantedOperations: Set<String> = engineCapabilities
        .union(soloOperations)
        .union(["runtime.cancel"])

    private struct Ownership {
        var deviceID: String
        var engine: String
        var action: String
        var correlationID: String
        var origin: CoordinatorOrigin
    }

    private let runtime: ExecutionTaskRuntime
    private let decisionPoint: ZeroTrustDecisionPoint
    private let sentinel: SentinelEventCollector
    private let registry: VerifiedPrincipalRegistry
    private let engineExecutor: CoordinatorEngineExecutor
    private let clock: @Sendable () -> Date
    private var ownership: [String: Ownership] = [:]

    public init(
        runtime: ExecutionTaskRuntime,
        decisionPoint: ZeroTrustDecisionPoint,
        sentinel: SentinelEventCollector,
        registry: VerifiedPrincipalRegistry,
        clock: @escaping @Sendable () -> Date = { Date() },
        engineExecutor: @escaping CoordinatorEngineExecutor
    ) {
        self.runtime = runtime
        self.decisionPoint = decisionPoint
        self.sentinel = sentinel
        self.registry = registry
        self.clock = clock
        self.engineExecutor = engineExecutor
    }

    public func registryHandle() -> VerifiedPrincipalRegistry { registry }

    /// Engines whose accepted operations are irreversible enough that the
    /// audit write is a precondition, not a courtesy: the record is the only
    /// evidence the owner will ever have of what a lockdown actually did.
    /// Everything else keeps the existing best-effort post-hoc audit.
    public static let auditGatedEngines: Set<String> = [EngineKind.phantomSentinel.rawValue]

    // MARK: Execute

    /// The one sensitive path. Returns only after the engine finished, was
    /// refused, or the task settled as cancelled/expired.
    public func execute(
        session: VerifiedPrincipalSession,
        engine: String,
        action: String,
        payload: [String: JSONValue],
        rawPayload: String? = nil,
        command: NodeCommand? = nil,
        origin: CoordinatorOrigin,
        correlationID: String? = nil,
        executionID: UUID = UUID(),
        timeoutSeconds: TimeInterval = ExecutionTaskRuntime.defaultTimeoutSeconds
    ) async -> CoordinatorExecutionReport {
        let callID = correlationID ?? "corr-\(UUID().uuidString)"
        guard EngineKind(rawValue: engine) != nil else {
            return CoordinatorExecutionReport(
                taskID: "-", correlationID: callID,
                deviceID: session.principal.deviceID,
                engine: engine, action: action,
                outcome: .refused,
                detail: CoordinatorRefusal.unknownEngine(engine).description
            )
        }

        let capability = "engine.\(engine)"
        let principal: VerifiedExecutionPrincipal
        do {
            principal = try await session.validate(capability: capability)
        } catch {
            await record(kind: "auth_failure", severity: .warning,
                         subject: session.principal.deviceID, detail: "\(error)")
            return CoordinatorExecutionReport(
                taskID: "-", correlationID: callID,
                deviceID: session.principal.deviceID,
                engine: engine, action: action,
                outcome: .refused,
                detail: "identity refused: \(error)"
            )
        }

        let task: ExecutionTaskRecord
        do {
            task = try await runtime.submit(
                subject: "engine:\(engine).\(action)",
                gates: [.identity, .authorization],
                timeoutSeconds: timeoutSeconds
            )
        } catch {
            return CoordinatorExecutionReport(
                taskID: "-", correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .failed,
                detail: "could not create the execution task: \(error)"
            )
        }
        ownership[task.id] = Ownership(
            deviceID: principal.deviceID,
            engine: engine,
            action: action,
            correlationID: callID,
            origin: origin
        )
        evictOwnership()

        do {
            try await runtime.satisfy(.identity, id: task.id)
            // Operation granularity is per engine (`engine.<id>`), matching the
            // capability the principal carries and the seeded policy rule; the
            // action is bound into the task subject and every audit event.
            let credential = try await decisionPoint.authorize(
                taskID: task.id,
                deviceID: principal.deviceID,
                operation: capability,
                resource: "engine:\(engine)"
            )
            _ = try await decisionPoint.redeem(
                credential,
                taskID: task.id,
                deviceID: principal.deviceID,
                operation: capability,
                resource: "engine:\(engine)"
            )
            try await runtime.satisfy(.authorization, id: task.id)
        } catch {
            await record(kind: "policy_denial", severity: .warning,
                         subject: principal.deviceID, detail: "\(error)",
                         evidence: ["operation": capability, "resource": "engine:\(engine)", "action": action])
            _ = try? await runtime.fail(id: task.id, reason: "authorization refused: \(error)")
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .refused,
                detail: "authorization refused: \(error)"
            )
        }

        // A high-risk operation must be auditable *before* it runs. If the
        // ledger cannot take the admission row, the operation is refused —
        // an unrecorded lockdown is exactly what the audit exists to prevent.
        if Self.auditGatedEngines.contains(engine) {
            do {
                _ = try await sentinel.record(SentinelEvent(
                    at: clock(),
                    kind: "operation_admitted",
                    severity: .info,
                    subject: principal.deviceID,
                    detail: TextKit.truncate("\(engine).\(action) admitted for a verified principal", to: 200),
                    evidence: ["engine": engine, "action": action, "taskID": task.id]
                ))
            } catch {
                _ = try? await runtime.fail(
                    id: task.id,
                    reason: "audit trail unavailable: high-risk operation refused")
                return CoordinatorExecutionReport(
                    taskID: task.id, correlationID: callID,
                    deviceID: principal.deviceID,
                    engine: engine, action: action,
                    outcome: .blocked,
                    detail: "audit trail unavailable — high-risk operation refused (\(error))"
                )
            }
        }

        let call = CoordinatorEngineCall(
            taskID: task.id,
            correlationID: callID,
            engine: engine,
            action: action,
            payload: payload,
            rawPayload: rawPayload,
            command: command,
            deviceID: principal.deviceID,
            origin: origin,
            executionID: executionID
        )
        let capture = EngineResultCapture()
        let started: ExecutionTaskRecord
        do {
            started = try await runtime.start(id: task.id) {
                // Cooperative cancellation passes through this task; engines
                // that ignore it still settle as cancelled below.
                let result = await self.engineExecutor(call)
                await capture.store(result)
                if result.ok {
                    return .completed(note: TextKit.truncate(result.headline, to: 120))
                }
                return .failed(reason: TextKit.truncate(result.headline, to: 200))
            }
        } catch {
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .failed,
                detail: "runtime refused to start: \(error)"
            )
        }
        let engineResult = await capture.take()

        switch started.state {
        case .completed:
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .completed,
                detail: started.failureReason ?? "completed",
                engineResult: engineResult
            )
        case .cancelled:
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .cancelled,
                detail: started.cancelReason ?? "cancelled",
                engineResult: engineResult
            )
        case .expired:
            await record(kind: "task_timeout", severity: .warning,
                         subject: principal.deviceID, detail: "deadline exceeded",
                         evidence: ["engine": engine, "action": action])
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .failed,
                detail: "expired before the engine finished",
                engineResult: engineResult
            )
        case .failed:
            let reason = started.failureReason ?? "engine failed"
            let decision = await record(kind: "step_failed", severity: .warning,
                                        subject: principal.deviceID, detail: reason,
                                        evidence: ["engine": engine, "action": action])
            let outcome: CoordinatorOutcome
            switch decision?.action {
            case .blockOperation?: outcome = .blocked
            case .pauseTask?: outcome = .paused
            default: outcome = .failed
            }
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: outcome,
                detail: reason,
                engineResult: engineResult
            )
        default:
            return CoordinatorExecutionReport(
                taskID: task.id, correlationID: callID,
                deviceID: principal.deviceID,
                engine: engine, action: action,
                outcome: .failed,
                detail: started.state.rawValue,
                engineResult: engineResult
            )
        }
    }

    // MARK: Cancel

    /// Observable cancellation: the phase says what really happened. A task
    /// this session does not own is refused without disclosing its state.
    public func cancel(
        taskID: String,
        session: VerifiedPrincipalSession,
        reason: String
    ) async -> CancellationReport {
        let principal: VerifiedExecutionPrincipal
        do {
            principal = try await session.validate()
        } catch {
            return CancellationReport(
                taskID: taskID, phase: .cancellationFailed,
                detail: "session refused: \(error)", engineMayKeepRunning: false
            )
        }
        let owner = ownership[taskID]
        let isOperator = principal.assurance == .operatorLoopback
        guard isOperator || owner?.deviceID == principal.deviceID else {
            return CancellationReport(
                taskID: taskID, phase: .cancellationFailed,
                detail: CoordinatorRefusal.notOwner(taskID).description,
                engineMayKeepRunning: false
            )
        }
        let mayKeepRunning = owner.map { Self.modelBackedEngines.contains($0.engine) } ?? false
        do {
            let record = try await runtime.cancel(id: taskID, reason: reason)
            switch record.state {
            case .cancelled:
                return CancellationReport(
                    taskID: taskID, phase: .executionTerminated,
                    detail: mayKeepRunning
                        ? "task cancelled; the loopback model may still finish its current generation"
                        : (record.cancelReason ?? "cancelled"),
                    engineMayKeepRunning: mayKeepRunning
                )
            case .cancelling:
                return CancellationReport(
                    taskID: taskID, phase: .executionStopping,
                    detail: mayKeepRunning
                        ? "cancellation requested; the loopback model may finish its current generation"
                        : "cancellation requested; the runtime is terminating the step",
                    engineMayKeepRunning: mayKeepRunning
                )
            default:
                return CancellationReport(
                    taskID: taskID, phase: .cancellationFailed,
                    detail: CoordinatorRefusal.alreadyTerminal(record.state.rawValue).description,
                    engineMayKeepRunning: false
                )
            }
        } catch {
            return CancellationReport(
                taskID: taskID, phase: .cancellationFailed,
                detail: "\(error)", engineMayKeepRunning: mayKeepRunning
            )
        }
    }

    // MARK: Tick and status

    /// Deadline sweep; the composition root calls this from its clock tick.
    @discardableResult
    public func tick(now: Date? = nil) async -> ExecutionTaskTickReport {
        await runtime.tick(now: now)
    }

    public func snapshot(limit: Int = 20) async -> CoordinatorSnapshot {
        let records = await runtime.allRecords()
        var counts: [String: Int] = [:]
        for record in records { counts[record.state.rawValue, default: 0] += 1 }
        func summarize(_ record: ExecutionTaskRecord) -> CoordinatorTaskSummary {
            let owned = ownership[record.id]
            return CoordinatorTaskSummary(
                taskID: record.id,
                correlationID: owned?.correlationID ?? "-",
                engine: owned?.engine ?? "-",
                action: owned?.action ?? "-",
                deviceID: owned?.deviceID ?? "-",
                origin: owned?.origin ?? .localConsole,
                state: record.state.rawValue,
                detail: record.cancelReason ?? record.failureReason ?? record.subject,
                startedAt: record.startedAt,
                finishedAt: record.finishedAt
            )
        }
        let active = records
            .filter { !$0.state.isTerminal }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(limit)
            .map(summarize)
        let terminal = records
            .filter { $0.state.isTerminal }
            .sorted { ($0.finishedAt ?? $0.updatedAt) > ($1.finishedAt ?? $1.updatedAt) }
            .prefix(limit)
            .map(summarize)
        return CoordinatorSnapshot(
            stateCounts: counts,
            activeTasks: Array(active),
            recentTerminal: Array(terminal),
            runtimeWarning: await runtime.warning(),
            principalCounters: await registry.counters(),
            decisionCounters: await decisionPoint.counters(),
            sentinelEventCount: await sentinel.eventCount()
        )
    }

    // MARK: Internals

    @discardableResult
    private func record(
        kind: String,
        severity: SentinelSeverity,
        subject: String,
        detail: String,
        evidence: [String: String] = [:]
    ) async -> SentinelDecision? {
        try? await sentinel.record(SentinelEvent(
            at: clock(), kind: kind, severity: severity,
            subject: subject, detail: TextKit.truncate(detail, to: 200),
            evidence: evidence
        ))
    }

    private func evictOwnership() {
        guard ownership.count > ExecutionTaskRuntime.taskLimit else { return }
        let overflow = ownership.count - ExecutionTaskRuntime.taskLimit
        let victims = Array(ownership.keys.prefix(overflow))
        for key in victims {
            ownership.removeValue(forKey: key)
        }
    }
}
