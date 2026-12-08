//
//  AgentExecutionPipeline.swift
//  PopopxMacNode — P2-07: the end-to-end agent execution chain.
//
//  One `invoke` walks the whole chain, in this order, and every link can refuse:
//
//    1. tool lookup (the catalog says what may run and on which engine),
//    2. lease authorization (`AgentLeaseManager`, the caller's bearer token),
//    3. task identity (one task per request ID; no silent re-entry),
//    4. capability evaluation (default-deny, live grant/agent/lease state),
//    5. tool preparation (closed schema subset + payload budget),
//    6. approval (policy → propose/wait, or redeem a one-shot receipt),
//    7. idempotency (dedupe on key, conflicting payloads refused),
//    8. scheduling (bounded concurrency, cost, timeout, cancellation),
//    9. engine execution through the P1-02 `NodeEngine` handle,
//   10. result validation (engine domain result + declared output schema),
//   11. task termination (succeeded / failed / cancelled / timedOut),
//   12. execution receipt (keyed at-least-once semantics, never “exactly once”),
//   13. audit (capability registry record for allow and deny alike).
//
//  `leaseRevoked(taskID:)` is the emergency road: it cancels the scheduler
//  job, asks the engine registry to cancel the run, and marks the task
//  cancelled — a revoked lease never leaves a running job behind.
//

import Foundation

// MARK: - Request / outcome

public struct AgentInvocationRequest: Sendable, Equatable {
    public var requestID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseToken: String
    public var toolID: String
    public var arguments: [String: JSONValue]
    public var idempotencyKey: String?

    public init(
        requestID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseToken: String,
        toolID: String,
        arguments: [String: JSONValue] = [:],
        idempotencyKey: String? = nil
    ) {
        self.requestID = requestID
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseToken = leaseToken
        self.toolID = toolID
        self.arguments = arguments
        self.idempotencyKey = idempotencyKey
    }
}

public enum AgentPipelineStage: String, Codable, Sendable, CaseIterable {
    case leaseAuthorize
    case taskIdentity
    case capability
    case toolPreparation
    case approval
    case idempotency
    case scheduling
    case execution
    case resultValidation
    case receipt
}

public enum AgentInvocationOutcome: Sendable {
    /// The call ran to a terminal state and the engine reported success.
    /// `receiptID` is always present: unkeyed runs are stamped too, the key
    /// only decides whether a retry can replay it.
    case completed(taskID: String, executionID: String, result: CommandResult, receiptID: String?, guarantee: ExecutionGuarantee)
    /// The call is parked until the owner approves; the caller re-submits the
    /// same request ID after the decision.
    case waitingApproval(taskID: String, approvalRequestID: String)
    /// A keyed replay of a completed call; nothing ran and the original
    /// receipt is returned.
    case deduplicated(receipt: ExecutionReceipt)
}

public enum AgentPipelineError: Error, Equatable, Sendable, NodeStructuredError {
    case unknownTool(String)
    case leaseRefused(String)
    case taskRefused(String)
    case capabilityDenied(CapabilityDenial, detail: String)
    case toolRefused(String)
    case approvalRefused(String)
    case approvalExpired(String)
    case approvalReplay(String)
    case idempotencyConflict(String)
    case idempotencyRefused(String)
    case schedulingRefused(String)
    case engineUnavailable(String)
    case engineRefused(String)
    case resultInvalid(String)
    case executionTimedOut(String)
    case executionCancelled(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownTool, .taskRefused, .toolRefused, .resultInvalid, .idempotencyConflict:
            return .userInput
        case .leaseRefused, .capabilityDenied, .approvalRefused, .approvalExpired:
            return .permission
        case .approvalReplay:
            return .securityViolation
        case .idempotencyRefused:
            return .nonRetryable
        case .schedulingRefused:
            return .resourceExhausted
        case .engineUnavailable:
            return .externalDependency
        case .engineRefused, .executionTimedOut, .executionCancelled:
            return .nonRetryable
        case .ledgerReadOnly:
            return .permission
        }
    }
}

/// The pipeline side of a signed remote cancel (P3.1 / R-41). The target's
/// executor maps this to a signed `TaskStopped` / `CancellationUnknown`; only
/// `.cancelled` may become `TaskStopped`.
public enum AgentRemoteCancellationDisposition: Sendable, Equatable {
    /// A live task was moved to `cancelled` and its scheduler work stopped.
    case cancelled
    /// No task existed yet; a pre-start flag guarantees the queued invocation
    /// will refuse before the engine.
    case cancelledBeforeStart
    /// The task already reached a terminal state first.
    case alreadySettled(String)
    /// The store refused the cancellation and the state is still live.
    case refused(String)
}

public struct AgentPipelineAuditEvent: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case approvalConsumed
        case executionCompleted
        case executionFailed
    }

    public var kind: Kind
    public var requestID: String
    public var taskID: String
    public var detail: String

    public init(kind: Kind, requestID: String, taskID: String, detail: String) {
        self.kind = kind
        self.requestID = requestID
        self.taskID = taskID
        self.detail = detail
    }
}

// MARK: - Result handoff

/// One-slot box that carries the engine result from the scheduler operation
/// back to the awaiting pipeline call.
private final class ExecutionResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CommandResult?
    private var continuation: CheckedContinuation<CommandResult, Never>?

    func resolve(_ result: CommandResult) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: result)
            return
        }
        if value == nil { value = result }
        lock.unlock()
    }

    func wait() async -> CommandResult {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let value {
                lock.unlock()
                continuation.resume(returning: value)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }
}

/// First-finisher wins between the engine result and the deadline — the loser
/// resumes into a no-op instead of being cancelled.
private final class ResultRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CommandResult?, Never>?
    private var finished = false

    init(_ continuation: CheckedContinuation<CommandResult?, Never>) {
        self.continuation = continuation
    }

    func finish(_ result: CommandResult?) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: result)
    }
}

// MARK: - Pipeline

public actor AgentExecutionPipeline {
    private let capabilities: AgentCapabilityRegistry
    private let tools: ToolRegistry
    private let approvals: AgentApprovalGate
    private let dedup: DeduplicationStore
    private let tasks: AgentTaskStore
    private let leases: AgentLeaseManager
    private let scheduler: EngineScheduler
    private let engineProvider: @Sendable (EngineKind) -> (any NodeEngine)?
    private let policy: AgentApprovalPolicyResolver
    private let clock: @Sendable () -> Date
    /// Extra seconds the pipeline waits past the descriptor timeout before it
    /// declares the execution dead and cancels it.
    private let waitGraceSeconds: Int
    /// Request IDs currently being processed by this pipeline. Actor
    /// re-entrancy allows concurrent `invoke` calls to interleave at every
    /// await, so the set is what keeps one request ID from running twice.
    private var inFlightRequests: Set<String> = []
    /// Request IDs a signed remote cancel asked to stop before any task
    /// existed. Consumed at the invoke entry and before scheduling; stale
    /// entries are pruned oldest-first and are harmless because request IDs
    /// are never reused.
    private var cancelledRequests: [String] = []
    private var auditObserver: (@Sendable (AgentPipelineAuditEvent) async -> Void)?

    public init(
        capabilities: AgentCapabilityRegistry,
        tools: ToolRegistry,
        approvals: AgentApprovalGate,
        dedup: DeduplicationStore,
        tasks: AgentTaskStore,
        leases: AgentLeaseManager,
        scheduler: EngineScheduler,
        engineProvider: @escaping @Sendable (EngineKind) -> (any NodeEngine)?,
        denyListedTools: Set<String> = [],
        waitGraceSeconds: Int = 5,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.capabilities = capabilities
        self.tools = tools
        self.approvals = approvals
        self.dedup = dedup
        self.tasks = tasks
        self.leases = leases
        self.scheduler = scheduler
        self.engineProvider = engineProvider
        self.policy = AgentApprovalPolicyResolver(denyListedTools: denyListedTools)
        self.waitGraceSeconds = max(1, waitGraceSeconds)
        self.clock = now
    }

    // MARK: Invoke

    /// Installs the security-audit sink used by the mesh runtime (R-53); a
    /// failed observer never rewrites the invocation it describes.
    public func setAuditObserver(_ observer: @escaping @Sendable (AgentPipelineAuditEvent) async -> Void) {
        auditObserver = observer
    }

    public func invoke(_ request: AgentInvocationRequest) async throws -> AgentInvocationOutcome {
        do {
            let outcome = try await invokeInner(request)
            if case let .completed(taskID, _, _, _, _) = outcome {
                await emitAudit(
                    .executionCompleted,
                    requestID: request.requestID,
                    taskID: taskID,
                    detail: "tool=\(request.toolID)"
                )
            }
            return outcome
        } catch {
            await emitAudit(
                .executionFailed,
                requestID: request.requestID,
                taskID: "",
                detail: "\(error)"
            )
            throw error
        }
    }

    private func invokeInner(_ request: AgentInvocationRequest) async throws -> AgentInvocationOutcome {
        guard !request.requestID.isEmpty, request.requestID.count <= 80 else {
            throw AgentPipelineError.taskRefused("request id must be 1–80 characters")
        }
        guard inFlightRequests.insert(request.requestID).inserted else {
            throw AgentPipelineError.taskRefused("request \(request.requestID) is already in flight")
        }
        defer { inFlightRequests.remove(request.requestID) }

        // A signed remote cancel that arrived before this invocation started
        // must stop it before any tool, lease or engine work happens.
        if consumeCancellationFlag(for: request.requestID) {
            throw AgentPipelineError.executionCancelled(
                "request \(request.requestID) was cancelled before execution started"
            )
        }

        // 1. Tool lookup — an unknown tool never touches the lease store.
        guard let descriptor = await tools.descriptor(id: request.toolID) else {
            throw AgentPipelineError.unknownTool(request.toolID)
        }
        let engineKind = descriptor.engineScope

        // 2. Lease authorization against the live lease ledger.
        let leaseRow: AgentLeaseRow
        do {
            leaseRow = try await leases.authorize(token: request.leaseToken, engine: engineKind)
        } catch {
            await capabilities.recordAudit(
                verb: "invoke.lease",
                agentID: request.agentID,
                outcome: "refused",
                detail: "tool=\(request.toolID) \(error)"
            )
            throw AgentPipelineError.leaseRefused("\(error)")
        }

        // 3. Task identity — one task per request ID.
        var task = await tasks.task(requestID: request.requestID)
        if let existing = task {
            if existing.agentID != request.agentID || existing.toolID != request.toolID {
                throw AgentPipelineError.taskRefused(
                    "request id \(request.requestID) is already bound to \(existing.agentID)/\(existing.toolID)"
                )
            }
            if !existing.state.isTerminal && existing.state != .waitingApproval && existing.state != .paused {
                throw AgentPipelineError.taskRefused(
                    "request id \(request.requestID) is already \(existing.state.rawValue)"
                )
            }
        }

        // 4. Capability evaluation on live state.
        let payloadBytes = Self.payloadBytes(request.arguments)
        let decision = await capabilities.evaluate(CapabilityRequest(
            agentID: request.agentID,
            deviceFingerprint: request.deviceFingerprint,
            leaseID: leaseRow.id,
            leaseActive: leaseRow.state == "active",
            operation: "engine.invoke",
            engine: engineKind,
            toolID: request.toolID,
            payloadBytes: payloadBytes,
            runsInLastHour: await tasks.runsInLastHour(
                agentID: request.agentID,
                excludingRequestID: request.requestID
            ),
            requiresApproval: descriptor.risk.requiresOwnerApproval
        ))
        let capabilityApprovalRequired: Bool
        switch decision {
        case let .denied(reason, detail):
            await capabilities.recordAudit(
                verb: "invoke.capability",
                agentID: request.agentID,
                outcome: "denied",
                detail: "\(reason.rawValue): \(detail)"
            )
            await failExistingTask(requestID: request.requestID, reason: reason.rawValue)
            throw AgentPipelineError.capabilityDenied(reason, detail: detail)
        case let .allowed(approvalRequired):
            capabilityApprovalRequired = approvalRequired
        }

        // 5. Tool preparation — schema + payload budget, no owner decision yet.
        do {
            _ = try await tools.prepare(id: request.toolID, arguments: request.arguments)
        } catch {
            await capabilities.recordAudit(
                verb: "invoke.tool",
                agentID: request.agentID,
                outcome: "refused",
                detail: "tool=\(request.toolID) \(error)"
            )
            await failExistingTask(requestID: request.requestID, reason: "tool refused")
            throw AgentPipelineError.toolRefused("\(error)")
        }
        let parameterDigest = ExecutionFingerprint.digest(
            agentID: request.agentID,
            toolID: request.toolID,
            arguments: request.arguments
        )
        let key: IdempotencyKey?
        if let rawKey = request.idempotencyKey {
            guard let parsed = IdempotencyKey(rawKey) else {
                throw AgentPipelineError.idempotencyConflict("the idempotency key is malformed")
            }
            key = parsed
        } else {
            key = nil
        }
        let guarantee = ExternalSideEffectKind.forTool(
            sideEffect: descriptor.externalSideEffect,
            hasIdempotencyKey: key != nil
        )

        // A keyed replay answers from the ledger before approval is touched —
        // an owner must not be asked twice for work that already ran.
        if let key {
            let prior: ExecutionReceipt?
            do {
                prior = try await dedup.priorOutcome(forKey: key.value, requestDigest: parameterDigest)
            } catch let error as IdempotencyError {
                throw Self.mapIdempotency(error)
            }
            if let prior {
                if prior.state == .succeeded {
                    return .deduplicated(receipt: prior)
                }
                if descriptor.externalSideEffect.isUnsafeToRepeat {
                    throw AgentPipelineError.idempotencyRefused(
                        "the earlier attempt with this key \(prior.state.rawValue); an unsafe side effect is never retried"
                    )
                }
            }
        }

        // Terminal task without a keyed receipt: refuse a blind repeat.
        if let existing = task, existing.state.isTerminal {
            guard key != nil, !descriptor.externalSideEffect.isUnsafeToRepeat else {
                throw AgentPipelineError.taskRefused(
                    "request id \(request.requestID) already reached \(existing.state.rawValue); a keyed call answers from its receipt"
                )
            }
            task = nil
        }

        // 6. Approval — propose and wait, or redeem the owner's receipt.
        let grant = await capabilities.bestGrant(for: request.agentID)
        let context = AgentApprovalContext(
            agentID: request.agentID,
            agentActive: true,
            deviceFingerprint: request.deviceFingerprint,
            leaseID: leaseRow.id,
            leaseActive: leaseRow.state == "active",
            toolID: request.toolID,
            engine: engineKind.rawValue,
            parameterDigest: parameterDigest,
            capabilityVersion: grant?.capability.version ?? 0,
            risk: descriptor.risk,
            externalSideEffect: descriptor.externalSideEffect
        )
        let policyDecision = policy.resolve(context)
        let needsApproval = policyDecision == .userApproval || capabilityApprovalRequired
        let approvalRequestID = TextKit.truncate("approval-\(request.requestID)", to: 80)

        if task == nil {
            task = try await tasks.create(
                requestID: request.requestID,
                agentID: request.agentID,
                toolID: request.toolID,
                engine: engineKind.rawValue,
                leaseID: leaseRow.id,
                idempotencyKey: request.idempotencyKey,
                timeoutSeconds: descriptor.timeoutSeconds,
                initialState: .pending,
                note: "admitted"
            )
        }
        guard let taskID = task?.id else {
            throw AgentPipelineError.taskRefused("the task record disappeared")
        }

        // Second cancel checkpoint: a cancel that arrived while the earlier
        // awaits ran stops here, before approval, idempotency or the engine.
        if consumeCancellationFlag(for: request.requestID) {
            _ = try? await tasks.cancel(id: taskID, reason: "remote cancellation arrived before execution started")
            throw AgentPipelineError.executionCancelled(
                "request \(request.requestID) was cancelled before execution started"
            )
        }

        if policyDecision == .explicitDeny {
            await failTask(taskID: taskID, reason: "approval policy denies this tool")
            throw AgentPipelineError.approvalRefused("the approval policy explicitly denies this tool")
        }

        if needsApproval {
            do {
                _ = try await approvals.redeem(requestID: approvalRequestID, context: context)
                await emitAudit(
                    .approvalConsumed,
                    requestID: request.requestID,
                    taskID: taskID,
                    detail: "approval=\(approvalRequestID)"
                )
            } catch let error as AgentApprovalError {
                switch error {
                case .unknownRequest:
                    try await proposeApproval(
                        id: approvalRequestID,
                        taskID: taskID,
                        request: request,
                        context: context,
                        risk: descriptor.risk,
                        sideEffect: descriptor.externalSideEffect
                    )
                    _ = try await tasks.transition(id: taskID, to: .waitingApproval, note: "owner approval requested")
                    _ = try await tasks.attachApprovalRequest(id: taskID, approvalRequestID: approvalRequestID)
                    return .waitingApproval(taskID: taskID, approvalRequestID: approvalRequestID)
                case .receiptMissing:
                    return .waitingApproval(taskID: taskID, approvalRequestID: approvalRequestID)
                default:
                    let mapped = Self.mapApproval(error)
                    if case .approvalRefused = mapped {
                        await failTask(taskID: taskID, reason: "approval refused: \(error)")
                    }
                    throw mapped
                }
            }
        }

        // 7. Idempotency — start (or refuse) the keyed execution.
        let executionID = UUID().uuidString
        let executionUUID = UUID(uuidString: executionID) ?? UUID()
        var attempt = 1
        do {
            switch try await dedup.begin(
                key: key,
                requestDigest: parameterDigest,
                executionID: executionID,
                agentID: request.agentID,
                toolID: request.toolID,
                sideEffect: descriptor.externalSideEffect
            ) {
            case .unkeyed:
                break
            case let .fresh(startedAttempt):
                attempt = startedAttempt
            case let .duplicateCompleted(receipt):
                return .deduplicated(receipt: receipt)
            case .duplicateInFlight:
                throw AgentPipelineError.idempotencyRefused("an execution with this key is already in flight")
            case let .duplicateFailedRefused(receipt):
                throw AgentPipelineError.idempotencyRefused(
                    "the earlier attempt with this key failed (\(receipt.state.rawValue)); an unsafe side effect is never retried"
                )
            }
        } catch let error as IdempotencyError {
            await failTask(taskID: taskID, reason: "idempotency refused")
            throw Self.mapIdempotency(error)
        }

        // 8. Scheduling — hand the run to the bounded engine scheduler.
        let currentState = await tasks.task(taskID)?.state
        if currentState == .waitingApproval {
            _ = try await tasks.transition(id: taskID, to: .queued, note: "approval redeemed")
        } else if currentState == .pending {
            _ = try await tasks.transition(id: taskID, to: .queued, note: "admitted to the scheduler")
        }
        _ = try await tasks.attachExecution(id: taskID, executionID: executionID)

        guard let engine = engineProvider(engineKind) else {
            await failTask(taskID: taskID, reason: "engine handle unavailable")
            throw AgentPipelineError.engineUnavailable(engineKind.rawValue)
        }

        let box = ExecutionResultBox()
        let job = SchedulerJob(
            id: executionID,
            timeoutSeconds: TimeInterval(descriptor.timeoutSeconds),
            retry: .none,
            requiresApproval: false,
            operation: { [tasks, engineKind, engineAction = descriptor.engineAction, arguments = request.arguments] in
                let started = (try? await tasks.transition(id: taskID, to: .running, note: "execution \(executionID)")) != nil
                guard started else {
                    box.resolve(CommandResult.failure(
                        engineKind,
                        "execution cancelled before start",
                        commandID: executionID
                    ))
                    return
                }
                let result = await engine.execute(
                    action: engineAction,
                    payload: arguments,
                    executionID: executionUUID
                )
                box.resolve(result)
            }
        )
        switch await scheduler.submit(job) {
        case .accepted:
            break
        case let .rejected(error):
            await failTask(taskID: taskID, reason: "scheduler refused: \(error)")
            try? await dedup.finish(key: key, receipt: Self.receipt(
                request: request,
                executionID: executionID,
                engine: engineKind.rawValue,
                state: .failed,
                guarantee: guarantee,
                attempt: attempt,
                detail: "scheduler refused: \(error)",
                at: clock()
            ))
            throw AgentPipelineError.schedulingRefused("\(error)")
        case let .duplicate(id), let .deduplicated(id):
            await failTask(taskID: taskID, reason: "scheduler refused duplicate \(id)")
            throw AgentPipelineError.schedulingRefused("the scheduler already knows job \(id)")
        }

        // 9. Execution — wait for the engine result under the descriptor timeout.
        let waited = await Self.awaitResult(box, seconds: descriptor.timeoutSeconds + waitGraceSeconds)
        guard let result = waited else {
            _ = await scheduler.cancel(executionID)
            _ = await engine.cancel(executionID: executionUUID)
            _ = try? await tasks.timeOut(id: taskID, reason: "deadline exceeded")
            try? await dedup.finish(key: key, receipt: Self.receipt(
                request: request,
                executionID: executionID,
                engine: engineKind.rawValue,
                state: .timedOut,
                guarantee: guarantee,
                attempt: attempt,
                detail: "deadline exceeded",
                at: clock()
            ))
            await capabilities.recordAudit(
                verb: "invoke.execute",
                agentID: request.agentID,
                outcome: "timedOut",
                detail: "task=\(taskID) execution=\(executionID)"
            )
            throw AgentPipelineError.executionTimedOut("execution \(executionID) exceeded \(descriptor.timeoutSeconds)s")
        }

        // A cancelled task answers as cancelled even if the engine produced a
        // result of its own; the cancel always wins.
        if await tasks.task(taskID)?.state == .cancelled {
            try? await dedup.finish(key: key, receipt: Self.receipt(
                request: request,
                executionID: executionID,
                engine: engineKind.rawValue,
                state: .cancelled,
                guarantee: guarantee,
                attempt: attempt,
                detail: "cancelled while running",
                at: clock()
            ))
            throw AgentPipelineError.executionCancelled("execution \(executionID) was cancelled")
        }

        // 10. Result validation — the engine's domain result, then the schema.
        guard result.ok else {
            await failTask(taskID: taskID, reason: result.headline)
            try? await dedup.finish(key: key, receipt: Self.receipt(
                request: request,
                executionID: executionID,
                engine: engineKind.rawValue,
                state: .failed,
                guarantee: guarantee,
                attempt: attempt,
                detail: result.headline,
                at: clock()
            ))
            await capabilities.recordAudit(
                verb: "invoke.execute",
                agentID: request.agentID,
                outcome: "failed",
                detail: "task=\(taskID) \(result.headline.prefix(120))"
            )
            throw AgentPipelineError.engineRefused(result.headline)
        }
        if let outputSchema = descriptor.outputSchema, !outputSchema.properties.isEmpty {
            let outputIssues = ToolSchemaValidator.validate(arguments: result.metrics, schema: outputSchema)
            if !outputIssues.isEmpty {
                await failTask(taskID: taskID, reason: "result outside the declared output schema")
                try? await dedup.finish(key: key, receipt: Self.receipt(
                    request: request,
                    executionID: executionID,
                    engine: engineKind.rawValue,
                    state: .failed,
                    guarantee: guarantee,
                    attempt: attempt,
                    detail: "output schema violation",
                    at: clock()
                ))
                throw AgentPipelineError.resultInvalid(outputIssues.joined(separator: "; "))
            }
        }

        // 11. Task termination.
        _ = try await tasks.transition(id: taskID, to: .succeeded, note: "execution \(executionID) succeeded")

        // 12. Execution receipt.
        let receipt = Self.receipt(
            request: request,
            executionID: executionID,
            engine: engineKind.rawValue,
            state: .succeeded,
            guarantee: guarantee,
            attempt: attempt,
            detail: result.headline,
            at: clock()
        )
        try await dedup.finish(key: key, receipt: receipt)

        // 13. Audit.
        await capabilities.recordAudit(
            verb: "invoke.execute",
            agentID: request.agentID,
            outcome: "ok",
            detail: "task=\(taskID) execution=\(executionID) guarantee=\(guarantee.rawValue)"
        )
        return .completed(
            taskID: taskID,
            executionID: executionID,
            result: result,
            receiptID: receipt.id,
            guarantee: guarantee
        )
    }

    // MARK: Lease revocation

    /// Revokes a running (or queued) task and everything behind it. Called when
    /// the owner's lease dies mid-execution; the scheduler job is cancelled,
    /// the engine registry is asked to cancel the run, and the task ends
    /// `cancelled` — never `succeeded`, whatever the engine says afterwards.
    @discardableResult
    public func leaseRevoked(taskID: String, reason: String = "lease revoked") async throws -> AgentTaskRecord {
        guard let task = await tasks.task(taskID) else {
            throw AgentPipelineError.taskRefused("unknown task \(taskID)")
        }
        if task.state.isTerminal {
            return task
        }
        // Mark the task cancelled first: once the engine is cancelled below it
        // may answer immediately, and the invocation path must see `cancelled`
        // before it can validate a result.
        let cancelled = try await tasks.cancel(id: taskID, reason: reason)
        if let executionID = task.executionID {
            _ = await scheduler.cancel(executionID)
            if let engineKind = task.engine.flatMap(EngineKind.init(rawValue:)),
               let uuid = UUID(uuidString: executionID),
               let engine = engineProvider(engineKind) {
                _ = await engine.cancel(executionID: uuid)
            }
        }
        await capabilities.recordAudit(
            verb: "invoke.leaseRevoked",
            agentID: task.agentID,
            outcome: "cancelled",
            detail: "task=\(taskID) \(reason)"
        )
        return cancelled
    }

    // MARK: Remote cancellation

    /// Stops the local work behind a signed remote cancel. A live task goes
    /// through the same `leaseRevoked` road (scheduler job stopped, engine
    /// asked to cancel, task marked cancelled); a request that has not created
    /// its task yet gets a pre-start flag the invocation consumes before it
    /// can reach the engine.
    public func requestRemoteCancellation(
        requestID: String,
        reason: String
    ) async -> AgentRemoteCancellationDisposition {
        if let task = await tasks.task(requestID: requestID) {
            if task.state.isTerminal {
                return task.state == .cancelled ? .cancelled : .alreadySettled(task.state.rawValue)
            }
            do {
                _ = try await leaseRevoked(taskID: task.id, reason: reason)
                return .cancelled
            } catch {
                if let after = await tasks.task(task.id), after.state.isTerminal {
                    return after.state == .cancelled ? .cancelled : .alreadySettled(after.state.rawValue)
                }
                return .refused(String(describing: error))
            }
        }
        markCancellationRequested(requestID)
        return .cancelledBeforeStart
    }

    private func markCancellationRequested(_ requestID: String) {
        guard !cancelledRequests.contains(requestID) else { return }
        cancelledRequests.append(requestID)
        if cancelledRequests.count > 256 {
            cancelledRequests.removeFirst(cancelledRequests.count - 256)
        }
    }

    private func consumeCancellationFlag(for requestID: String) -> Bool {
        guard let index = cancelledRequests.firstIndex(of: requestID) else { return false }
        cancelledRequests.remove(at: index)
        return true
    }

    private func emitAudit(
        _ kind: AgentPipelineAuditEvent.Kind,
        requestID: String,
        taskID: String,
        detail: String
    ) async {
        guard let observer = auditObserver else { return }
        await observer(AgentPipelineAuditEvent(kind: kind, requestID: requestID, taskID: taskID, detail: detail))
    }

    // MARK: Helpers

    private func proposeApproval(
        id: String,
        taskID: String,
        request: AgentInvocationRequest,
        context: AgentApprovalContext,
        risk: ToolRiskLevel,
        sideEffect: ExternalSideEffectKind
    ) async throws {
        let now = clock()
        let approval = AgentApprovalRequest(
            id: id,
            taskID: taskID,
            agentID: request.agentID,
            deviceFingerprint: request.deviceFingerprint,
            leaseID: context.leaseID,
            toolID: request.toolID,
            engine: context.engine,
            parameterDigest: context.parameterDigest,
            capabilityVersion: context.capabilityVersion,
            risk: risk,
            sideEffect: sideEffect,
            requestedAt: now,
            expiresAt: now.addingTimeInterval(AgentApprovalGate.defaultLifetimeSeconds),
            reason: "agent tool \(request.toolID) asks for an owner decision"
        )
        do {
            try await approvals.propose(approval)
        } catch let error as AgentApprovalError {
            switch error {
            case .duplicateRequest:
                // Already parked; the caller still receives the waiting answer.
                break
            default:
                throw Self.mapApproval(error)
            }
        }
    }

    private func failTask(taskID: String, reason: String) async {
        _ = try? await tasks.transition(id: taskID, to: .failed, note: reason, reason: reason)
    }

    private func failExistingTask(requestID: String, reason: String) async {
        guard let existing = await tasks.task(requestID: requestID), !existing.state.isTerminal else { return }
        await failTask(taskID: existing.id, reason: reason)
    }

    private static func payloadBytes(_ arguments: [String: JSONValue]) -> Int {
        guard let data = NodeJSON.encodeLine(JSONValue.object(arguments)) else {
            return Int.max
        }
        return data.count
    }

    private static func receipt(
        request: AgentInvocationRequest,
        executionID: String,
        engine: String?,
        state: ExecutionReceiptState,
        guarantee: ExecutionGuarantee,
        attempt: Int,
        detail: String,
        at: Date
    ) -> ExecutionReceipt {
        ExecutionReceipt(
            id: "receipt-\(ExecutionFingerprint.digest("\(executionID)|\(state.rawValue)").prefix(16))",
            requestID: request.requestID,
            executionID: executionID,
            idempotencyKey: request.idempotencyKey,
            agentID: request.agentID,
            toolID: request.toolID,
            engine: engine,
            state: state,
            guarantee: guarantee,
            resultDigest: ExecutionFingerprint.digest("\(state.rawValue)|\(detail.prefix(200))"),
            attempts: attempt,
            at: at,
            detail: TextKit.truncate(detail, to: 240)
        )
    }

    private static func mapIdempotency(_ error: IdempotencyError) -> AgentPipelineError {
        switch error {
        case let .invalidKey(detail): return .idempotencyConflict(detail)
        case let .conflictingPayload(key): return .idempotencyConflict("key \(key) was used with a different payload")
        case let .duplicateInFlight(key): return .idempotencyRefused("key \(key) is in flight")
        case let .unsafeRetryRefused(key, sideEffect):
            return .idempotencyRefused("key \(key) may not retry a \(sideEffect.rawValue) side effect")
        case let .unknownKey(key): return .idempotencyRefused("unknown key \(key)")
        case let .ledgerReadOnly(detail): return .ledgerReadOnly(detail)
        }
    }

    private static func mapApproval(_ error: Error) -> AgentPipelineError {
        guard let approval = error as? AgentApprovalError else {
            return .approvalRefused("\(error)")
        }
        switch approval {
        case let .denied(id): return .approvalRefused("approval \(id) was denied by the owner")
        case let .expired(id): return .approvalExpired("approval \(id) expired")
        case let .alreadyUsed(id): return .approvalReplay("receipt \(id) was already redeemed")
        case .parameterSubstitution: return .approvalRefused("the parameters changed after approval")
        case let .capabilityChanged(bound, current):
            return .approvalRefused("the capability moved from v\(bound) to v\(current)")
        case let .bindingMismatch(detail): return .approvalRefused("the approval binding does not match: \(detail)")
        case let .receiptInvalid(detail): return .approvalRefused("the receipt is invalid: \(detail)")
        case let .revokedAgent(id): return .approvalRefused("agent \(id) is no longer active")
        case let .leaseInactive(id): return .approvalRefused("lease \(id) is no longer active")
        case .queueFull: return .approvalRefused("the approval queue is full")
        case let .unknownRequest(id): return .approvalRefused("unknown approval \(id)")
        case let .duplicateRequest(id): return .approvalRefused("approval \(id) was already proposed")
        case let .alreadyDecided(id): return .approvalRefused("approval \(id) was already decided")
        case let .receiptMissing(id): return .approvalRefused("approval \(id) has no receipt yet")
        case let .invalidRequest(detail): return .approvalRefused(detail)
        case let .ledgerReadOnly(detail): return .ledgerReadOnly(detail)
        }
    }

    /// Waits for the engine result, bounded by the descriptor timeout (+grace).
    /// The losing wait task is not cancelled (a checked continuation is not
    /// cancellation-aware); it stays parked until the box resolves, which the
    /// cancel path below arranges. This is the honest limit of in-process
    /// scheduling, the same limit `EngineScheduler` documents.
    private static func awaitResult(_ box: ExecutionResultBox, seconds: Int) async -> CommandResult? {
        await withCheckedContinuation { (outer: CheckedContinuation<CommandResult?, Never>) in
            let race = ResultRace(outer)
            Task {
                let result = await box.wait()
                race.finish(result)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(1, seconds)) * 1_000_000_000)
                race.finish(nil)
            }
        }
    }
}
