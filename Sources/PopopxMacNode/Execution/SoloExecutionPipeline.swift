//
//  SoloExecutionPipeline.swift
//  PopopxMacNode — the closed Solo → Zero Trust → Sentinel loop.
//
//  One run, in order:
//
//    1. the run is executed as a `VerifiedPrincipalSession`; the identity gate
//       is the registry's live validation (a revoked device stops the run here,
//       not at expiry), never a non-empty string;
//    2. parse the LLM-proposed plan through `SoloAutopilotPlanner` (capability
//       allowlist + workspace containment; a refusal becomes a sentinel event
//       and the run stops before anything executes);
//    3. create a unified execution task and satisfy its identity and
//       authorization gates through `ZeroTrustDecisionPoint`;
//    4. inside the task, each step re-validates the session for its capability
//       and gets its own one-time credential (authorize → redeem → execute).
//       A denial, replay or executor failure is recorded in
//       `SentinelEventCollector`, and a BLOCK_OPERATION / PAUSE_TASK decision
//       stops the run;
//    5. the task settles through `ExecutionTaskRuntime`, so cancellation,
//       deadlines and admission apply to the whole chain.
//
//  The step executor is injected. Tests drive it with a counting fake; the
//  production wiring is a separate, explicit decision — this type performs no
//  engine dispatch on its own and claims none.
//

import Foundation

public struct SoloStepReceipt: Sendable, Equatable {
    public var index: Int
    public var capability: SoloCapability
    public var resource: String
    public var state: String
    public var detail: String

    public init(index: Int, capability: SoloCapability, resource: String, state: String, detail: String) {
        self.index = index
        self.capability = capability
        self.resource = resource
        self.state = state
        self.detail = detail
    }
}

public enum SoloPipelineOutcome: String, Sendable, Equatable {
    case completed
    case refused
    case blocked
    case paused
    case failed
}

public struct SoloPipelineReport: Sendable, Equatable {
    public var taskID: String
    public var outcome: SoloPipelineOutcome
    public var detail: String
    public var steps: [SoloStepReceipt]

    public init(taskID: String, outcome: SoloPipelineOutcome, detail: String, steps: [SoloStepReceipt]) {
        self.taskID = taskID
        self.outcome = outcome
        self.detail = detail
        self.steps = steps
    }
}

/// What the injected executor returns for one step. A thrown error fails the
/// run; the message is truncated into the receipt.
public typealias SoloStepExecutor = @Sendable (SoloPlanStep) async throws -> String

public actor SoloExecutionPipeline {
    private let runtime: ExecutionTaskRuntime
    private let decisionPoint: ZeroTrustDecisionPoint
    private let sentinel: SentinelEventCollector
    private let planner: SoloAutopilotPlanner
    private let clock: @Sendable () -> Date

    public init(
        runtime: ExecutionTaskRuntime,
        decisionPoint: ZeroTrustDecisionPoint,
        sentinel: SentinelEventCollector,
        planner: SoloAutopilotPlanner = SoloAutopilotPlanner(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runtime = runtime
        self.decisionPoint = decisionPoint
        self.sentinel = sentinel
        self.planner = planner
        self.clock = clock
    }

    private actor RunState {
        var receipts: [SoloStepReceipt] = []
        var outcome: SoloPipelineOutcome?
        var detail: String = ""

        func append(_ receipt: SoloStepReceipt) { receipts.append(receipt) }

        func finish(outcome: SoloPipelineOutcome, detail: String) {
            if self.outcome == nil {
                self.outcome = outcome
                self.detail = detail
            }
        }

        func snapshot() -> (receipts: [SoloStepReceipt], outcome: SoloPipelineOutcome?, detail: String) {
            (receipts, outcome, detail)
        }
    }

    public func run(
        planText: String,
        session: VerifiedPrincipalSession,
        workspaceRoot: URL,
        timeoutSeconds: TimeInterval = ExecutionTaskRuntime.defaultTimeoutSeconds,
        stepExecutor: @escaping SoloStepExecutor
    ) async -> SoloPipelineReport {
        let subject = "solo:" + TextKit.truncate(
            workspaceRoot.lastPathComponent.isEmpty ? "workspace" : workspaceRoot.lastPathComponent,
            to: 80
        )
        let task: ExecutionTaskRecord
        do {
            task = try await runtime.submit(
                subject: subject,
                gates: [.identity, .authorization],
                timeoutSeconds: timeoutSeconds
            )
        } catch {
            return SoloPipelineReport(
                taskID: "-",
                outcome: .failed,
                detail: "could not create the execution task: \(error)",
                steps: []
            )
        }
        let taskID = task.id
        let runState = RunState()

        // 1. Identity: the registry's live validation. It re-asks the device
        //    provider, so a persisted revocation refuses the run right here.
        let deviceID: String
        do {
            deviceID = try await session.validate(capability: "solo.plan").deviceID
            try await runtime.satisfy(.identity, id: taskID)
        } catch {
            let decision = try? await sentinel.record(SentinelEvent(
                at: clock(), kind: "auth_failure", severity: .warning,
                subject: session.principal.deviceID,
                detail: TextKit.truncate("\(error)", to: 200)
            ))
            _ = try? await runtime.fail(id: taskID, reason: "identity gate: \(error)")
            return SoloPipelineReport(
                taskID: taskID,
                outcome: decision?.action == .blockOperation ? .blocked : .refused,
                detail: "identity refused: \(error)",
                steps: []
            )
        }

        // 2. Plan parsing. A refusal is an event, not an execution.
        let plan: SoloPlan
        do {
            plan = try planner.parse(planText, workspaceRoot: workspaceRoot)
        } catch {
            let decision = try? await sentinel.record(SentinelEvent(
                at: clock(), kind: "plan_refused", severity: .warning,
                subject: deviceID,
                detail: TextKit.truncate("\(error)", to: 200),
                evidence: ["reason": "\(error)"]
            ))
            _ = try? await runtime.fail(id: taskID, reason: "plan refused: \(error)")
            return SoloPipelineReport(
                taskID: taskID,
                outcome: decision?.action == .blockOperation ? .blocked : .refused,
                detail: "plan refused: \(error)",
                steps: []
            )
        }

        // 3. Plan-wide authorization, consumed immediately so the gate
        //    satisfaction is backed by a redeemed credential, not a promise.
        do {
            let credential = try await decisionPoint.authorize(
                taskID: taskID,
                deviceID: deviceID,
                operation: "solo.plan",
                resource: "workspace"
            )
            _ = try await decisionPoint.redeem(
                credential,
                taskID: taskID,
                deviceID: deviceID,
                operation: "solo.plan",
                resource: "workspace"
            )
            try await runtime.satisfy(.authorization, id: taskID)
        } catch {
            let decision = try? await sentinel.record(SentinelEvent(
                at: clock(), kind: "policy_denial", severity: .warning,
                subject: deviceID,
                detail: TextKit.truncate("\(error)", to: 200),
                evidence: ["operation": "solo.plan", "resource": "workspace"]
            ))
            _ = try? await runtime.fail(id: taskID, reason: "authorization refused: \(error)")
            return SoloPipelineReport(
                taskID: taskID,
                outcome: decision?.action == .blockOperation ? .blocked : .refused,
                detail: "authorization refused: \(error)",
                steps: []
            )
        }

        // 4. Execute each step under its own one-time credential.
        let started: ExecutionTaskRecord
        do {
            started = try await runtime.start(id: taskID) {
                for step in plan.steps {
                    let operation = "solo.\(step.capability.rawValue)"
                    do {
                        // The registry is re-asked per step: a revocation
                        // mid-run stops the chain before the next credential.
                        try await session.validate(capability: operation)
                        let credential = try await self.decisionPoint.authorize(
                            taskID: taskID,
                            deviceID: deviceID,
                            operation: operation,
                            resource: step.resource
                        )
                        _ = try await self.decisionPoint.redeem(
                            credential,
                            taskID: taskID,
                            deviceID: deviceID,
                            operation: operation,
                            resource: step.resource
                        )
                    } catch {
                        let decision = try? await self.sentinel.record(SentinelEvent(
                            at: self.clock(), kind: "policy_denial", severity: .warning,
                            subject: deviceID,
                            detail: TextKit.truncate("\(error)", to: 200),
                            evidence: ["operation": operation, "resource": step.resource]
                        ))
                        await runState.finish(
                            outcome: decision?.action == .blockOperation ? .blocked : .refused,
                            detail: "step \(step.index) not authorized: \(error)"
                        )
                        return .failed(reason: "step \(step.index) not authorized: \(error)")
                    }
                    do {
                        let note = try await stepExecutor(step)
                        await runState.append(SoloStepReceipt(
                            index: step.index,
                            capability: step.capability,
                            resource: step.resource,
                            state: "completed",
                            detail: TextKit.truncate(note, to: 120)
                        ))
                    } catch {
                        let decision = try? await self.sentinel.record(SentinelEvent(
                            at: self.clock(), kind: "step_failed", severity: .warning,
                            subject: deviceID,
                            detail: TextKit.truncate("\(error)", to: 200),
                            evidence: ["operation": operation, "resource": step.resource]
                        ))
                        await runState.append(SoloStepReceipt(
                            index: step.index,
                            capability: step.capability,
                            resource: step.resource,
                            state: "failed",
                            detail: TextKit.truncate("\(error)", to: 120)
                        ))
                        let action = decision?.action
                        let outcome: SoloPipelineOutcome
                        switch action {
                        case .blockOperation?: outcome = .blocked
                        case .pauseTask?: outcome = .paused
                        default: outcome = .failed
                        }
                        await runState.finish(outcome: outcome, detail: "step \(step.index) failed: \(error)")
                        return .failed(reason: "step \(step.index) failed: \(error)")
                    }
                }
                await runState.finish(outcome: .completed, detail: "\(plan.steps.count) steps completed")
                return .completed(note: "solo plan completed (\(plan.steps.count) steps)")
            }
        } catch {
            return SoloPipelineReport(
                taskID: taskID,
                outcome: .failed,
                detail: "runtime refused to start: \(error)",
                steps: await runState.snapshot().receipts
            )
        }

        let state = await runState.snapshot()
        switch started.state {
        case .completed:
            return SoloPipelineReport(
                taskID: taskID,
                outcome: .completed,
                detail: state.detail,
                steps: state.receipts
            )
        case .cancelled:
            return SoloPipelineReport(
                taskID: taskID,
                outcome: .failed,
                detail: "cancelled: \(started.cancelReason ?? "cancelled")",
                steps: state.receipts
            )
        case .expired:
            return SoloPipelineReport(
                taskID: taskID,
                outcome: .failed,
                detail: "expired before execution",
                steps: state.receipts
            )
        default:
            return SoloPipelineReport(
                taskID: taskID,
                outcome: state.outcome ?? .failed,
                detail: state.detail.isEmpty ? (started.failureReason ?? started.state.rawValue) : state.detail,
                steps: state.receipts
            )
        }
    }
}
