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
    /// Set when a human approval gate is involved: the pending ticket id (on a
    /// pause) or the consumed id (after an approved run).
    public var approvalID: String?
    public var approvalDigest: String?
    public var approvalKind: String?
    public var approvalTarget: String?

    public init(
        taskID: String,
        correlationID: String,
        deviceID: String,
        engine: String,
        action: String,
        outcome: CoordinatorOutcome,
        detail: String,
        engineResult: CommandResult? = nil,
        approvalID: String? = nil,
        approvalDigest: String? = nil,
        approvalKind: String? = nil,
        approvalTarget: String? = nil
    ) {
        self.taskID = taskID
        self.correlationID = correlationID
        self.deviceID = deviceID
        self.engine = engine
        self.action = action
        self.outcome = outcome
        self.detail = detail
        self.engineResult = engineResult
        self.approvalID = approvalID
        self.approvalDigest = approvalDigest
        self.approvalKind = approvalKind
        self.approvalTarget = approvalTarget
    }
}

/// The kind/target/digest a one-shot human approval is bound to. Recomputed on
/// consumption from the call so an edited payload or action fails the binding.
public struct CoordinatorApprovalBinding: Sendable, Equatable {
    public var kind: String
    public var target: String
    public var digest: String

    public init(kind: String, target: String, digest: String) {
        self.kind = kind
        self.target = target
        self.digest = digest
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

    private struct PendingApproval {
        let taskID: String
        let ticketID: String
        let call: CoordinatorEngineCall
        let binding: CoordinatorApprovalBinding
    }

    private let runtime: ExecutionTaskRuntime
    private let decisionPoint: ZeroTrustDecisionPoint
    private let sentinel: SentinelEventCollector
    private let registry: VerifiedPrincipalRegistry
    private var approvalGate: OneShotApprovalGate?
    private let engineExecutor: CoordinatorEngineExecutor
    private let clock: @Sendable () -> Date
    private var ownership: [String: Ownership] = [:]
    private var pendingApprovals: [String: PendingApproval] = [:]
    private var pendingApprovalTaskByTicket: [String: String] = [:]

    public init(
        runtime: ExecutionTaskRuntime,
        decisionPoint: ZeroTrustDecisionPoint,
        sentinel: SentinelEventCollector,
        registry: VerifiedPrincipalRegistry,
        approvalGate: OneShotApprovalGate? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        engineExecutor: @escaping CoordinatorEngineExecutor
    ) {
        self.runtime = runtime
        self.decisionPoint = decisionPoint
        self.sentinel = sentinel
        self.registry = registry
        self.approvalGate = approvalGate
        self.clock = clock
        self.engineExecutor = engineExecutor
    }

    /// Wires the human approval gate after construction when the composition
    /// root assembles governance before the execution funnel.
    public func attachApprovalGate(_ gate: OneShotApprovalGate) {
        approvalGate = gate
    }

    public func registryHandle() -> VerifiedPrincipalRegistry { registry }

    /// Engines whose accepted operations are irreversible enough that the
    /// audit write is a precondition, not a courtesy: the record is the only
    /// evidence the owner will ever have of what a lockdown actually did.
    /// Everything else keeps the existing best-effort post-hoc audit.
    public static let auditGatedEngines: Set<String> = [
        EngineKind.phantomSentinel.rawValue,
        EngineKind.zeroTrustWarroom.rawValue
    ]

    /// Video watermark embedding and leak tracing are human-approved actions.
    public static let approvalGatedEngineActions: [String: Set<String>] = [
        EngineKind.zeroTrustWarroom.rawValue: [
            "embed", "mark", "distribute",
            "trace", "extract", "identify", "decode"
        ]
    ]

    public static func requiresApproval(
        engine: String,
        action: String,
        payload: [String: JSONValue] = [:]
    ) -> Bool {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if approvalGatedEngineActions[engine]?.contains(normalized) == true { return true }
        return payload["requiresApproval"]?.boolValue == true
    }

    /// The exact binding a `OneShotApprovalGate` ticket must carry for this
    /// call. Credential transport fields are excluded so resubmitting the same
    /// command with its id/receipt does not change the content digest.
    public static func approvalBinding(
        engine: String,
        action: String,
        payload: [String: JSONValue]
    ) -> CoordinatorApprovalBinding {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var content = payload
        for key in ["approvalId", "approvalReceipt", "approval_id", "approval_receipt"] {
            content.removeValue(forKey: key)
        }
        let digest = MeshCrypto.canonicalDigest([
            "version": .int(1),
            "engine": .string(engine),
            "action": .string(normalized),
            "payload": .object(content)
        ])
        return CoordinatorApprovalBinding(
            kind: "execution.\(engine)",
            target: "\(engine).\(normalized)",
            digest: digest
        )
    }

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
        timeoutSeconds: TimeInterval = ExecutionTaskRuntime.defaultTimeoutSeconds,
        requiresApproval: Bool = false,
        approvalID: String? = nil,
        approvalReceipt: String? = nil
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
        let approvalRequired = requiresApproval
            || Self.requiresApproval(engine: engine, action: action, payload: payload)
        let binding = approvalRequired
            ? Self.approvalBinding(engine: engine, action: action, payload: payload)
            : nil
        do {
            task = try await runtime.submit(
                subject: "engine:\(engine).\(action)",
                gates: approvalRequired
                    ? [.identity, .authorization, .approval]
                    : [.identity, .authorization],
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

        // High-risk operations carry a third gate: a human-approved, one-shot
        // credential bound to this engine/action/payload. Without a valid
        // receipt the task stays in awaitingApproval and nothing is dispatched.
        var approvedTicketID: String?
        if let binding {
            let payloadID = payload["approvalId"]?.stringValue
                ?? payload["approval_id"]?.stringValue
            let payloadReceipt = payload["approvalReceipt"]?.stringValue
                ?? payload["approval_receipt"]?.stringValue
            let suppliedID = (approvalID ?? payloadID)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suppliedReceipt = (approvalReceipt ?? payloadReceipt)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasAnyCredential = !suppliedID.isEmpty || !suppliedReceipt.isEmpty

            if hasAnyCredential {
                guard !suppliedID.isEmpty, !suppliedReceipt.isEmpty else {
                    let detail = "approval refused: incomplete approval credential"
                    await record(kind: "policy_denial", severity: .warning,
                                 subject: principal.deviceID, detail: detail,
                                 evidence: ["engine": engine, "action": action, "taskID": task.id])
                    return report(
                        for: call, outcome: .refused, detail: detail,
                        approvalTicketID: suppliedID.isEmpty ? nil : suppliedID,
                        approvalBinding: binding)
                }
                guard let gate = approvalGate else {
                    let detail = "approval refused: approval gate unavailable"
                    await record(kind: "policy_denial", severity: .warning,
                                 subject: principal.deviceID, detail: detail,
                                 evidence: ["engine": engine, "action": action, "taskID": task.id,
                                            "approvalID": suppliedID])
                    return report(
                        for: call, outcome: .refused, detail: detail,
                        approvalTicketID: suppliedID, approvalBinding: binding)
                }
                do {
                    _ = try await gate.authorize(
                        id: suppliedID,
                        receipt: suppliedReceipt,
                        kind: binding.kind,
                        target: binding.target,
                        digest: binding.digest
                    )
                    approvedTicketID = suppliedID
                } catch let error as OneShotApprovalError {
                    let detail = Self.approvalErrorDetail(error)
                    await record(kind: "policy_denial", severity: .warning,
                                 subject: principal.deviceID, detail: detail,
                                 evidence: ["engine": engine, "action": action, "taskID": task.id,
                                            "approvalID": suppliedID, "approvalError": detail])
                    let outcome: CoordinatorOutcome = error == .notApproved ? .paused : .refused
                    return report(
                        for: call, outcome: outcome, detail: detail,
                        approvalTicketID: suppliedID, approvalBinding: binding)
                } catch {
                    let detail = "approval refused: \(error)"
                    await record(kind: "policy_denial", severity: .warning,
                                 subject: principal.deviceID, detail: detail,
                                 evidence: ["engine": engine, "action": action, "taskID": task.id,
                                            "approvalID": suppliedID])
                    return report(
                        for: call, outcome: .refused, detail: detail,
                        approvalTicketID: suppliedID, approvalBinding: binding)
                }
                do {
                    _ = try await runtime.satisfy(.approval, id: task.id)
                } catch {
                    let detail = "approval could not advance the task: \(error)"
                    await record(kind: "step_failed", severity: .warning,
                                 subject: principal.deviceID, detail: detail,
                                 evidence: ["engine": engine, "action": action, "taskID": task.id,
                                            "approvalID": suppliedID])
                    _ = try? await runtime.fail(id: task.id, reason: detail)
                    return report(
                        for: call, outcome: .failed, detail: detail,
                        approvalTicketID: suppliedID, approvalBinding: binding)
                }
            } else {
                if let gate = approvalGate {
                    do {
                        let ticket = try await gate.request(
                            kind: binding.kind,
                            target: binding.target,
                            digest: binding.digest,
                            title: "批准高风险操作 / Approve high-risk operation: \(engine).\(action)",
                            detail: "task \(task.id) · engine \(engine) · action \(action) · digest \(binding.digest)"
                        )
                        pendingApprovals[task.id] = PendingApproval(
                            taskID: task.id,
                            ticketID: ticket.id,
                            call: call,
                            binding: binding
                        )
                        pendingApprovalTaskByTicket[ticket.id] = task.id
                        return report(
                            for: call, outcome: .paused,
                            detail: "awaitingApproval — human approval required for \(engine).\(action)",
                            approvalTicketID: ticket.id, approvalBinding: binding)
                    } catch {
                        let detail = "approval request failed: \(error)"
                        await record(kind: "policy_denial", severity: .warning,
                                     subject: principal.deviceID, detail: detail,
                                     evidence: ["engine": engine, "action": action, "taskID": task.id])
                        _ = try? await runtime.fail(id: task.id, reason: detail)
                        return report(
                            for: call, outcome: .blocked, detail: detail,
                            approvalBinding: binding)
                    }
                }
                return report(
                    for: call, outcome: .paused,
                    detail: "awaitingApproval — human approval required for \(engine).\(action) (no approval gate attached)",
                    approvalBinding: binding)
            }
        }

        return await runAdmitted(
            call: call,
            principalDeviceID: principal.deviceID,
            auditRequired: Self.auditGatedEngines.contains(engine) || approvalRequired,
            approvalTicketID: approvedTicketID,
            approvalBinding: binding
        )
    }

    /// Runs a task that already cleared identity, authorization and (when
    /// required) the human approval gate. The admission row is written before
    /// dispatch for audited operations; a successful run closes the audit with
    /// a `completed` row carrying the artifact checksum.
    private func runAdmitted(
        call: CoordinatorEngineCall,
        principalDeviceID: String,
        auditRequired: Bool,
        approvalTicketID: String?,
        approvalBinding: CoordinatorApprovalBinding?
    ) async -> CoordinatorExecutionReport {
        if auditRequired {
            var evidence = [
                "engine": call.engine,
                "action": call.action,
                "taskID": call.taskID,
                "correlationID": call.correlationID
            ]
            if let approvalTicketID { evidence["approvalID"] = approvalTicketID }
            if let approvalBinding {
                evidence["approvalKind"] = approvalBinding.kind
                evidence["approvalTarget"] = approvalBinding.target
                evidence["approvalDigest"] = approvalBinding.digest
            }
            do {
                _ = try await sentinel.record(SentinelEvent(
                    at: clock(),
                    kind: "operation_admitted",
                    severity: .info,
                    subject: principalDeviceID,
                    detail: TextKit.truncate(
                        "\(call.engine).\(call.action) admitted for a verified principal",
                        to: 200),
                    evidence: evidence
                ))
            } catch {
                _ = try? await runtime.fail(
                    id: call.taskID,
                    reason: "audit trail unavailable: high-risk operation refused")
                return report(
                    for: call, outcome: .blocked,
                    detail: "audit trail unavailable — high-risk operation refused (\(error))",
                    approvalTicketID: approvalTicketID,
                    approvalBinding: approvalBinding)
            }
        }

        let capture = EngineResultCapture()
        let started: ExecutionTaskRecord
        do {
            started = try await runtime.start(id: call.taskID) {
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
            return report(
                for: call, outcome: .failed,
                detail: "runtime refused to start: \(error)",
                approvalTicketID: approvalTicketID,
                approvalBinding: approvalBinding)
        }
        let engineResult = await capture.take()

        switch started.state {
        case .completed:
            if auditRequired {
                var evidence = [
                    "engine": call.engine,
                    "action": call.action,
                    "taskID": call.taskID,
                    "correlationID": call.correlationID,
                    "checksum": Self.artifactChecksum(for: engineResult),
                    "artifactCount": String(engineResult?.artifacts.count ?? 0)
                ]
                if let approvalTicketID { evidence["approvalID"] = approvalTicketID }
                if let approvalBinding {
                    evidence["approvalKind"] = approvalBinding.kind
                    evidence["approvalTarget"] = approvalBinding.target
                    evidence["approvalDigest"] = approvalBinding.digest
                }
                if let artifact = engineResult?.artifacts.first, !artifact.isEmpty {
                    evidence["artifact"] = artifact
                }
                await record(
                    kind: "completed", severity: .info,
                    subject: principalDeviceID,
                    detail: "\(call.engine).\(call.action) completed for a verified principal",
                    evidence: evidence
                )
            }
            return report(
                for: call, outcome: .completed,
                detail: started.failureReason ?? "completed",
                engineResult: engineResult,
                approvalTicketID: approvalTicketID,
                approvalBinding: approvalBinding)
        case .cancelled:
            if auditRequired {
                var evidence = [
                    "engine": call.engine,
                    "action": call.action,
                    "taskID": call.taskID,
                    "correlationID": call.correlationID
                ]
                if let approvalTicketID { evidence["approvalID"] = approvalTicketID }
                if let approvalBinding {
                    evidence["approvalKind"] = approvalBinding.kind
                    evidence["approvalTarget"] = approvalBinding.target
                    evidence["approvalDigest"] = approvalBinding.digest
                }
                await record(
                    kind: "cancelled", severity: .info,
                    subject: principalDeviceID,
                    detail: started.cancelReason ?? "cancelled",
                    evidence: evidence
                )
            }
            return report(
                for: call, outcome: .cancelled,
                detail: started.cancelReason ?? "cancelled",
                engineResult: engineResult,
                approvalTicketID: approvalTicketID,
                approvalBinding: approvalBinding)
        case .expired:
            await record(kind: "task_timeout", severity: .warning,
                         subject: principalDeviceID, detail: "deadline exceeded",
                         evidence: ["engine": call.engine, "action": call.action, "taskID": call.taskID])
            return report(
                for: call, outcome: .failed,
                detail: "expired before the engine finished",
                engineResult: engineResult,
                approvalTicketID: approvalTicketID,
                approvalBinding: approvalBinding)
        case .failed:
            let reason = started.failureReason ?? "engine failed"
            let decision = await record(kind: "step_failed", severity: .warning,
                                        subject: principalDeviceID, detail: reason,
                                        evidence: ["engine": call.engine, "action": call.action,
                                                   "taskID": call.taskID])
            let outcome: CoordinatorOutcome
            switch decision?.action {
            case .blockOperation?: outcome = .blocked
            case .pauseTask?: outcome = .paused
            default: outcome = .failed
            }
            return report(
                for: call, outcome: outcome,
                detail: reason,
                engineResult: engineResult,
                approvalTicketID: approvalTicketID,
                approvalBinding: approvalBinding)
        default:
            return report(
                for: call, outcome: .failed,
                detail: started.state.rawValue,
                engineResult: engineResult,
                approvalTicketID: approvalTicketID,
                approvalBinding: approvalBinding)
        }
    }

    /// Continues a waiting task after the owner approved its card. The gate
    /// consumes the one-shot credential before the runtime is advanced, and a
    /// changed engine/action/payload recomputes a different digest and fails
    /// with `bindingMismatch`.
    public func resolveApproval(
        taskID: String,
        session: VerifiedPrincipalSession,
        approvalID: String,
        approvalReceipt: String
    ) async -> CoordinatorExecutionReport {
        guard let pending = pendingApprovals[taskID] else {
            return CoordinatorExecutionReport(
                taskID: taskID, correlationID: "-",
                deviceID: session.principal.deviceID,
                engine: "-", action: "-",
                outcome: .refused,
                detail: CoordinatorRefusal.policyRefused("no pending approval for task \(taskID)").description
            )
        }
        let cleanID = approvalID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReceipt = approvalReceipt.trimmingCharacters(in: .whitespacesAndNewlines)
        let principal: VerifiedExecutionPrincipal
        do {
            principal = try await session.validate(capability: "engine.\(pending.call.engine)")
        } catch {
            await record(kind: "auth_failure", severity: .warning,
                         subject: session.principal.deviceID, detail: "\(error)")
            return report(
                for: pending.call, outcome: .refused,
                detail: "identity refused: \(error)",
                approvalTicketID: cleanID.isEmpty ? nil : cleanID,
                approvalBinding: pending.binding)
        }
        let isOperator = principal.assurance == .operatorLoopback
        guard isOperator || principal.deviceID == pending.call.deviceID else {
            return report(
                for: pending.call, outcome: .refused,
                detail: CoordinatorRefusal.notOwner(taskID).description,
                approvalTicketID: cleanID.isEmpty ? nil : cleanID,
                approvalBinding: pending.binding)
        }
        guard !cleanID.isEmpty, !cleanReceipt.isEmpty else {
            let detail = "approval refused: incomplete approval credential"
            await record(kind: "policy_denial", severity: .warning,
                         subject: principal.deviceID, detail: detail,
                         evidence: ["engine": pending.call.engine, "action": pending.call.action,
                                    "taskID": taskID, "approvalID": cleanID])
            return report(
                for: pending.call, outcome: .refused, detail: detail,
                approvalBinding: pending.binding)
        }
        guard let gate = approvalGate else {
            let detail = "approval refused: approval gate unavailable"
            await record(kind: "policy_denial", severity: .warning,
                         subject: principal.deviceID, detail: detail,
                         evidence: ["engine": pending.call.engine, "action": pending.call.action,
                                    "taskID": taskID, "approvalID": cleanID])
            return report(
                for: pending.call, outcome: .refused, detail: detail,
                approvalTicketID: cleanID, approvalBinding: pending.binding)
        }
        do {
            _ = try await gate.authorize(
                id: cleanID,
                receipt: cleanReceipt,
                kind: pending.binding.kind,
                target: pending.binding.target,
                digest: pending.binding.digest
            )
        } catch let error as OneShotApprovalError {
            let detail = Self.approvalErrorDetail(error)
            await record(kind: "policy_denial", severity: .warning,
                         subject: principal.deviceID, detail: detail,
                         evidence: ["engine": pending.call.engine, "action": pending.call.action,
                                    "taskID": taskID, "approvalID": cleanID, "approvalError": detail])
            let outcome: CoordinatorOutcome = error == .notApproved ? .paused : .refused
            return report(
                for: pending.call, outcome: outcome, detail: detail,
                approvalTicketID: cleanID, approvalBinding: pending.binding)
        } catch {
            let detail = "approval refused: \(error)"
            await record(kind: "policy_denial", severity: .warning,
                         subject: principal.deviceID, detail: detail,
                         evidence: ["engine": pending.call.engine, "action": pending.call.action,
                                    "taskID": taskID, "approvalID": cleanID])
            return report(
                for: pending.call, outcome: .refused, detail: detail,
                approvalTicketID: cleanID, approvalBinding: pending.binding)
        }
        pendingApprovals.removeValue(forKey: taskID)
        pendingApprovalTaskByTicket.removeValue(forKey: pending.ticketID)
        do {
            _ = try await runtime.satisfy(.approval, id: taskID)
        } catch {
            let detail = "approval could not advance the task: \(error)"
            await record(kind: "step_failed", severity: .warning,
                         subject: principal.deviceID, detail: detail,
                         evidence: ["engine": pending.call.engine, "action": pending.call.action,
                                    "taskID": taskID, "approvalID": cleanID])
            _ = try? await runtime.fail(id: taskID, reason: detail)
            return report(
                for: pending.call, outcome: .failed, detail: detail,
                approvalTicketID: cleanID, approvalBinding: pending.binding)
        }
        return await runAdmitted(
            call: pending.call,
            principalDeviceID: principal.deviceID,
            auditRequired: true,
            approvalTicketID: cleanID,
            approvalBinding: pending.binding
        )
    }

    /// Maps a pending approval card back to the task waiting on it.
    public func taskID(forApprovalID approvalID: String) -> String? {
        pendingApprovalTaskByTicket[approvalID]
    }

    /// Revokes a pending approval's task (owner rejected the card or the card
    /// expired). Removes the pending context and settles the waiting record.
    @discardableResult
    public func cancelPendingApproval(approvalID: String, reason: String) async -> Bool {
        guard let taskID = pendingApprovalTaskByTicket[approvalID] else { return false }
        await clearPendingApproval(taskID: taskID)
        guard let record = try? await runtime.cancel(id: taskID, reason: reason) else { return false }
        return record.state == .cancelled || record.state == .cancelling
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
                await clearPendingApproval(taskID: taskID)
                return CancellationReport(
                    taskID: taskID, phase: .executionTerminated,
                    detail: mayKeepRunning
                        ? "task cancelled; the loopback model may still finish its current generation"
                        : (record.cancelReason ?? "cancelled"),
                    engineMayKeepRunning: mayKeepRunning
                )
            case .cancelling:
                await clearPendingApproval(taskID: taskID)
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
        let report = await runtime.tick(now: now)
        for taskID in Array(pendingApprovals.keys) {
            if let record = await runtime.record(taskID), record.state != .awaitingApproval {
                await clearPendingApproval(taskID: taskID)
            }
        }
        return report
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

    private func report(
        for call: CoordinatorEngineCall,
        outcome: CoordinatorOutcome,
        detail: String,
        engineResult: CommandResult? = nil,
        approvalTicketID: String? = nil,
        approvalBinding: CoordinatorApprovalBinding? = nil
    ) -> CoordinatorExecutionReport {
        CoordinatorExecutionReport(
            taskID: call.taskID,
            correlationID: call.correlationID,
            deviceID: call.deviceID,
            engine: call.engine,
            action: call.action,
            outcome: outcome,
            detail: detail,
            engineResult: engineResult,
            approvalID: approvalTicketID,
            approvalDigest: approvalBinding?.digest,
            approvalKind: approvalBinding?.kind,
            approvalTarget: approvalBinding?.target
        )
    }

    /// Carries the literal `bindingMismatch` token so a changed payload can be
    /// told apart from an unapproved or expired ticket in logs and tests.
    static func approvalErrorDetail(_ error: OneShotApprovalError) -> String {
        if case let .bindingMismatch(field) = error {
            return "approval refused: bindingMismatch(\(field)) — \(error.description)"
        }
        return "approval refused: \(error.description)"
    }

    /// SHA-256 of the primary readable artifact, falling back to an engine
    /// supplied checksum metric and finally a deterministic card digest. The
    /// audit row always carries a 64-hex checksum.
    static func artifactChecksum(for result: CommandResult?) -> String {
        guard let result else {
            return Digest.sha256Hex("no-engine-result")
        }
        for artifact in result.artifacts {
            if let url = AppPaths.resolve(userPath: artifact),
               let digest = UpdateDigest.sha256Hex(ofFile: url) {
                return digest
            }
        }
        for key in ["checksum", "sha256", "outputSHA256", "artifactSHA256"] {
            if let value = result.metrics[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return Digest.sha256Hex("\(result.engine)|\(result.headline)|\(result.body)")
    }

    private func clearPendingApproval(taskID: String) async {
        guard let pending = pendingApprovals.removeValue(forKey: taskID) else { return }
        if pendingApprovalTaskByTicket[pending.ticketID] == taskID {
            pendingApprovalTaskByTicket.removeValue(forKey: pending.ticketID)
        }
        if let gate = approvalGate {
            _ = await gate.cancel(id: pending.ticketID)
        }
    }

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
        let victims = ownership.keys
            .filter { pendingApprovals[$0] == nil }
            .prefix(overflow)
        for key in victims {
            ownership.removeValue(forKey: key)
        }
    }
}
