//
//  WorkflowCoordinator.swift
//  PopopxMacNode — P4-02: the workflow execution coordinator.
//
//  The coordinator never executes a tool itself. Each step invokes the *real*
//  `AgentExecutionPipeline` — one `AgentTask` per step — so lease, capability,
//  approval, idempotency and receipts are the same gates a manual invoke
//  passes. What it adds is ordering (topological), checkpointing (every step
//  terminal state is persisted), run-level outcomes, and scheduling.
//
//  Execution identity (agent, device fingerprint, lease token) arrives with
//  the start/resume call and lives only in that call's memory. A run created
//  by a trigger parks at `awaitingIdentity` until the owner supplies one —
//  persisting a lease token to let a timer execute unattended would put a
//  standing credential on disk, which the security boundaries forbid.
//
//  Recovery: a run persisted as `running`/`waitingApproval` belongs to a
//  process that is gone. `boot()` marks it `interrupted`; `resume` re-executes
//  from the first non-succeeded step under *fresh* request IDs, so capability
//  and approval are evaluated again (R-42). Completed steps keep their
//  receipts and are not re-run.
//

import Foundation

public struct WorkflowExecutionIdentity: Sendable, Equatable {
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseToken: String

    public init(agentID: String, deviceFingerprint: String, leaseToken: String) {
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseToken = leaseToken
    }

    var isComplete: Bool {
        !agentID.isEmpty && !deviceFingerprint.isEmpty && !leaseToken.isEmpty
    }
}

public actor WorkflowCoordinator {
    public static let runLimit = 128
    public static let reportRunLimit = 64

    private let store: WorkflowStore
    private let pipeline: AgentExecutionPipeline
    private let tools: ToolRegistry
    private let clock: @Sendable () -> Date
    /// Injected so tests can fire step deadlines without waiting real seconds.
    private let sleeper: @Sendable (Int) async -> Void
    /// P4-09 counter tap; counts execution starts (a resume is a new start).
    private let metrics: NodeMetricsTapping?

    private struct ActiveRun {
        var currentRequestID: String?
        var cancelRequested: Bool = false
    }

    private var active: [String: ActiveRun] = [:]
    private var booted = false

    public init(
        store: WorkflowStore,
        pipeline: AgentExecutionPipeline,
        tools: ToolRegistry,
        metrics: NodeMetricsTapping? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleeper: @escaping @Sendable (Int) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds)) * 1_000_000_000)
        }
    ) {
        self.store = store
        self.pipeline = pipeline
        self.tools = tools
        self.metrics = metrics
        self.clock = now
        self.sleeper = sleeper
    }

    // MARK: Boot / recovery

    /// One-shot startup classification: runs that a previous process left
    /// live are marked `interrupted`. Nothing is auto-resumed — a resume
    /// carries the owner's execution identity and re-passes every gate.
    public func boot() async {
        guard !booted else { return }
        booted = true
        let now = clock()
        for var run in await store.allRuns() {
            guard run.state == .running || run.state == .waitingApproval else { continue }
            run.state = .interrupted
            run.failureReason = "进程重启，运行已中断；resume 会从第一个未完成步骤重新授权执行 / the process restarted; resume re-authorizes from the first incomplete step"
            run.updatedAt = now
            _ = try? await store.upsert(run)
        }
    }

    // MARK: Console control

    public func control(_ request: WorkflowControlRequest) async -> WorkflowControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            switch verb {
            case "list":
                return await report(ok: true, verb: verb, detail: "ok", request: request)

            case "save":
                guard let definition = request.definition else {
                    return await report(ok: false, verb: verb, detail: "缺少工作流定义 / definition is required", request: request)
                }
                let registered = Set(await tools.allTools().map(\.id))
                let issues = WorkflowValidation.validate(definition, registeredTools: registered)
                guard issues.isEmpty else {
                    var failure = await report(ok: false, verb: verb, detail: issues[0], request: request)
                    failure.validation = issues
                    return failure
                }
                _ = try await store.save(definition)
                return await report(ok: true, verb: verb, detail: "ok", request: request)

            case "delete":
                let workflowID = trimmed(request.workflowId)
                guard !workflowID.isEmpty else {
                    return await report(ok: false, verb: verb, detail: "workflowId 必填 / workflowId is required", request: request)
                }
                try await store.delete(id: workflowID)
                return await report(ok: true, verb: verb, detail: "ok", request: request)

            case "run":
                let workflowID = trimmed(request.workflowId)
                guard let definition = await store.definition(workflowID) else {
                    return await report(ok: false, verb: verb, detail: "未知工作流 / unknown workflow: \(workflowID)", request: request)
                }
                let identity = identity(from: request)
                var run = makeRun(
                    definition: definition,
                    trigger: .manual,
                    scheduledFor: nil,
                    identity: identity,
                    now: clock()
                )
                if let identity {
                    run.agentID = identity.agentID
                    run.deviceFingerprint = identity.deviceFingerprint
                }
                try await store.upsert(run)
                run = await execute(run: run, definition: definition, identity: identity)
                return await report(ok: true, verb: verb, detail: run.state.rawValue, request: request)

            case "resume":
                let runID = trimmed(request.runId)
                guard let run = await store.run(runID) else {
                    return await report(ok: false, verb: verb, detail: "未知运行 / unknown run: \(runID)", request: request)
                }
                guard let definition = await store.definition(run.workflowID) else {
                    return await report(ok: false, verb: verb, detail: "运行对应的工作流已删除 / its workflow was deleted", request: request)
                }
                switch run.state {
                case .awaitingIdentity, .interrupted, .waitingApproval:
                    break
                default:
                    return await report(ok: false, verb: verb, detail: "运行已结算 / the run is already settled: \(run.state.rawValue)", request: request)
                }
                var resumed = run
                let identity = identity(from: request)
                if let identity {
                    resumed.agentID = identity.agentID
                    resumed.deviceFingerprint = identity.deviceFingerprint
                }
                resumed = await execute(run: resumed, definition: definition, identity: identity)
                return await report(ok: true, verb: verb, detail: resumed.state.rawValue, request: request)

            case "cancel":
                let runID = trimmed(request.runId)
                let cancelled = await cancel(runID: runID)
                return await report(
                    ok: cancelled, verb: verb,
                    detail: cancelled ? "cancelled" : "无法取消（未知运行或已结算） / nothing to cancel (unknown or settled run)",
                    request: request
                )

            default:
                return await report(ok: false, verb: verb, detail: "未知工作流指令 / unknown workflow verb: \(verb)", request: request)
            }
        } catch {
            return await report(ok: false, verb: verb, detail: "\(error)", request: request)
        }
    }

    private func report(
        ok: Bool,
        verb: String,
        detail: String,
        request: WorkflowControlRequest
    ) async -> WorkflowControlReport {
        let limit = min(max(request.limit ?? 20, 1), Self.reportRunLimit)
        return WorkflowControlReport(
            ok: ok,
            verb: verb,
            detail: detail,
            workflows: await store.allDefinitions(),
            runs: await store.recentRuns(limit: limit)
        )
    }

    private func trimmed(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func identity(from request: WorkflowControlRequest) -> WorkflowExecutionIdentity? {
        let identity = WorkflowExecutionIdentity(
            agentID: trimmed(request.agentId),
            deviceFingerprint: trimmed(request.deviceFingerprint),
            leaseToken: trimmed(request.leaseToken)
        )
        return identity.isComplete ? identity : nil
    }

    // MARK: Scheduling

    /// One scheduler tick: evaluates every scheduled definition and creates a
    /// run for each due occurrence. Runs park at `awaitingIdentity` — a
    /// trigger never conjures a lease token. Returns the created runs.
    public func tick(now: Date? = nil) async -> [WorkflowRunRecord] {
        let instant = now ?? clock()
        var created: [WorkflowRunRecord] = []
        for definition in await store.allDefinitions() where definition.schedule != nil {
            let due = WorkflowScheduleMath.evaluate(definition: definition, now: instant)
            guard due.isDue else { continue }
            var run = makeRun(
                definition: definition,
                trigger: due.trigger,
                scheduledFor: due.scheduledFor,
                identity: nil,
                now: instant
            )
            run.createdAt = instant
            do {
                try await store.upsert(run)
                try await store.markFired(id: definition.id, day: due.fireDay, at: instant)
                created.append(run)
            } catch {
                continue
            }
        }
        return created
    }

    private func makeRun(
        definition: WorkflowDefinition,
        trigger: WorkflowTriggerKind,
        scheduledFor: Date?,
        identity: WorkflowExecutionIdentity?,
        now: Date
    ) -> WorkflowRunRecord {
        WorkflowRunRecord(
            id: "wfr-" + TextKit.randomToken(bytes: 6),
            workflowID: definition.id,
            workflowName: definition.name,
            trigger: trigger,
            scheduledFor: scheduledFor,
            state: .awaitingIdentity,
            agentID: identity?.agentID ?? "",
            deviceFingerprint: identity?.deviceFingerprint ?? "",
            createdAt: now,
            steps: definition.steps.map { WorkflowStepRecord(stepID: $0.id) }
        )
    }

    // MARK: Cancellation

    /// Owner cancel. A live run gets its current step cancelled through the
    /// pipeline (scheduler job stopped, engine asked to cancel); a parked
    /// approval run settles its waiting task the same way; a run that never
    /// started is simply marked cancelled.
    public func cancel(runID: String) async -> Bool {
        guard var run = await store.run(runID) else { return false }
        if active[runID] != nil {
            active[runID]?.cancelRequested = true
            if let requestID = active[runID]?.currentRequestID {
                _ = await pipeline.requestRemoteCancellation(
                    requestID: requestID,
                    reason: "workflow run \(runID) cancelled by owner"
                )
            }
            return true
        }
        guard !run.state.isSettled else { return false }
        if run.state == .waitingApproval {
            for record in run.steps where record.state == .waitingApproval {
                if let requestID = record.requestID {
                    _ = await pipeline.requestRemoteCancellation(
                        requestID: requestID,
                        reason: "workflow run \(runID) cancelled by owner"
                    )
                }
            }
        }
        let now = clock()
        for index in run.steps.indices where run.steps[index].state == .pending {
            run.steps[index].state = .cancelled
            run.steps[index].finishedAt = now
        }
        run.state = .cancelled
        run.failureReason = "cancelled by owner"
        run.finishedAt = now
        _ = try? await store.upsert(run)
        return true
    }

    // MARK: Execution

    private enum RaceOutcome: Sendable {
        case finished(Result<AgentInvocationOutcome, AgentPipelineError>)
        case fired
        case sleeperCancelled
    }

    /// Runs (or resumes) one run to its next resting state. Called with the
    /// run already persisted. `identity == nil` leaves the run parked at
    /// `awaitingIdentity`.
    private func execute(
        run initial: WorkflowRunRecord,
        definition: WorkflowDefinition,
        identity: WorkflowExecutionIdentity?
    ) async -> WorkflowRunRecord {
        var run = initial
        guard let identity, identity.isComplete else { return run }

        let now = clock()
        run.state = .running
        metrics?.recordWorkflowExecution()
        run.startedAt = run.startedAt ?? now
        run.failureReason = nil
        run.updatedAt = now
        active[run.id] = ActiveRun(currentRequestID: nil, cancelRequested: false)
        defer { active[run.id] = nil }

        do {
            try await store.upsert(run)
        } catch {
            run.state = .failed
            run.failureReason = "checkpoint 写入失败 / checkpoint write failed: \(error)"
            run.finishedAt = clock()
            return run
        }

        let order = WorkflowValidation.topologicalOrder(of: definition.steps)
            ?? definition.steps.map(\.id)
        let stepsByID = Dictionary(uniqueKeysWithValues: definition.steps.map { ($0.id, $0) })

        for stepID in order {
            guard let step = stepsByID[stepID] else { continue }
            guard let recordIndex = run.steps.firstIndex(where: { $0.stepID == stepID }) else { continue }
            if run.steps[recordIndex].state == .succeeded { continue }

            if active[run.id]?.cancelRequested == true {
                return await settleCancelled(run: run, from: stepID)
            }

            // A *live* waitingApproval run resumes the parked step under the
            // same request ID — the approval receipt is bound to it. Any
            // other restart gets a fresh ID so capability and approval are
            // evaluated again rather than replayed from a dead process.
            let record = run.steps[recordIndex]
            let reuseRequest = record.state == .waitingApproval && initial.state == .waitingApproval && record.requestID != nil
            let attempt = reuseRequest ? record.attempt : record.attempt + 1
            let requestID = reuseRequest
                ? record.requestID!
                : "\(run.id).\(stepID).a\(attempt)"
            run.steps[recordIndex].state = .running
            run.steps[recordIndex].attempt = attempt
            run.steps[recordIndex].requestID = requestID
            run.steps[recordIndex].startedAt = clock()
            run.steps[recordIndex].approvalRequestID = nil
            run.steps[recordIndex].finishedAt = nil
            run.steps[recordIndex].failureReason = nil
            run.updatedAt = clock()
            active[run.id]?.currentRequestID = requestID
            do {
                try await store.upsert(run)
            } catch {
                return await settleFailed(run: run, stepIndex: recordIndex, reason: "checkpoint 写入失败 / checkpoint write failed: \(error)", state: .failed)
            }

            let outcome = await invokeStep(
                step: step,
                requestID: requestID,
                identity: identity
            )
            active[run.id]?.currentRequestID = nil

            if active[run.id]?.cancelRequested == true {
                return await settleCancelled(run: run, from: stepID)
            }

            switch outcome {
            case let .success(.completed(taskID, executionID, _, receiptID, _)):
                run.steps[recordIndex].state = .succeeded
                run.steps[recordIndex].taskID = taskID
                run.steps[recordIndex].receiptID = receiptID ?? executionID
                run.steps[recordIndex].finishedAt = clock()
                run.updatedAt = clock()
                _ = try? await store.upsert(run)

            case let .success(.deduplicated(receipt)):
                run.steps[recordIndex].state = .succeeded
                run.steps[recordIndex].receiptID = receipt.id
                run.steps[recordIndex].finishedAt = clock()
                run.updatedAt = clock()
                _ = try? await store.upsert(run)

            case let .success(.waitingApproval(taskID, approvalRequestID)):
                run.steps[recordIndex].state = .waitingApproval
                run.steps[recordIndex].taskID = taskID
                run.steps[recordIndex].approvalRequestID = approvalRequestID
                run.state = .waitingApproval
                run.updatedAt = clock()
                _ = try? await store.upsert(run)
                return run

            case let .failure(error):
                let stepState: WorkflowStepState
                switch error {
                case .executionTimedOut: stepState = .timedOut
                case .executionCancelled: stepState = .cancelled
                default: stepState = .failed
                }
                return await settleFailed(run: run, stepIndex: recordIndex, reason: "\(error)", state: stepState)
            }
        }

        run.state = .succeeded
        run.finishedAt = clock()
        run.updatedAt = clock()
        _ = try? await store.upsert(run)
        return run
    }

    /// Wraps one pipeline invoke with the step's deadline. On timeout the
    /// pipeline is asked to cancel the live task (scheduler job + engine),
    /// and the step reports `timedOut` whatever the drained invoke answers.
    private func invokeStep(
        step: WorkflowStepDefinition,
        requestID: String,
        identity: WorkflowExecutionIdentity
    ) async -> Result<AgentInvocationOutcome, AgentPipelineError> {
        let pipeline = self.pipeline
        let sleeper = self.sleeper
        let request = AgentInvocationRequest(
            requestID: requestID,
            agentID: identity.agentID,
            deviceFingerprint: identity.deviceFingerprint,
            leaseToken: identity.leaseToken,
            toolID: step.toolID,
            arguments: step.arguments
        )
        let timeoutSeconds = step.timeoutSeconds

        let result = await withTaskGroup(of: RaceOutcome.self) { group -> Result<AgentInvocationOutcome, AgentPipelineError> in
            group.addTask {
                do {
                    return .finished(.success(try await pipeline.invoke(request)))
                } catch let error as AgentPipelineError {
                    return .finished(.failure(error))
                } catch {
                    return .finished(.failure(.engineRefused(String(describing: error))))
                }
            }
            group.addTask {
                await sleeper(timeoutSeconds)
                return Task.isCancelled ? .sleeperCancelled : .fired
            }

            var invocation: Result<AgentInvocationOutcome, AgentPipelineError>?
            var fired = false
            while let next = await group.next() {
                switch next {
                case let .finished(finished):
                    invocation = finished
                    group.cancelAll()
                case .fired:
                    guard invocation == nil, !fired else { continue }
                    fired = true
                    _ = await pipeline.requestRemoteCancellation(
                        requestID: requestID,
                        reason: "workflow step \(step.id) exceeded \(timeoutSeconds)s"
                    )
                case .sleeperCancelled:
                    continue
                }
                if fired && invocation != nil { break }
            }
            guard !fired else {
                return .failure(.executionTimedOut("workflow step \(step.id) exceeded \(timeoutSeconds)s"))
            }
            return invocation ?? .failure(.engineUnavailable("workflow step \(step.id) produced no outcome"))
        }
        return result
    }

    private func settleCancelled(run: WorkflowRunRecord, from stepID: String) async -> WorkflowRunRecord {
        var settled = run
        let now = clock()
        for index in settled.steps.indices where settled.steps[index].state != .succeeded {
            settled.steps[index].state = .cancelled
            settled.steps[index].finishedAt = settled.steps[index].finishedAt ?? now
        }
        settled.state = .cancelled
        settled.failureReason = "cancelled by owner (at step \(stepID))"
        settled.finishedAt = now
        settled.updatedAt = now
        _ = try? await store.upsert(settled)
        return settled
    }

    private func settleFailed(
        run: WorkflowRunRecord,
        stepIndex: Int,
        reason: String,
        state: WorkflowStepState
    ) async -> WorkflowRunRecord {
        var settled = run
        let now = clock()
        settled.steps[stepIndex].state = state
        settled.steps[stepIndex].failureReason = reason
        settled.steps[stepIndex].finishedAt = now
        for index in settled.steps.indices where index != stepIndex {
            if settled.steps[index].state == .pending {
                settled.steps[index].state = .skipped
            }
        }
        settled.state = .failed
        settled.failureReason = "step \(settled.steps[stepIndex].stepID): \(reason)"
        settled.finishedAt = now
        settled.updatedAt = now
        _ = try? await store.upsert(settled)
        return settled
    }
}
