//
//  MeshTargetExecutor.swift
//  PopopxMacNode — P3-12: the execution boundary on the receiving node.
//
//  A remote request crosses five independent gates on the target, in order:
//
//    1. Mode 3 (`controlledRemoteExecution`) is active — checked live.
//    2. The source node is operator-trusted in *this* node's registry.
//    3. The request validates: version, pair, replay window, deadline, payload
//       digest, and the signature against the source's paired key.
//    4. The remote lease authorizes this pair, engine and tool locally.
//    5. The full P2 pipeline re-runs: its own lease check, capability
//       evaluation, tool preparation, approval policy, idempotency, task store,
//       scheduler and receipt.
//
//  There is no `authorized = true` shortcut anywhere in this file: every gate
//  is a state check against a store, and refusing returns a signed,
//  structured response — even rejections are attributable to the target.
//

import Foundation

public enum MeshTargetError: Error, Equatable, Sendable, NodeStructuredError {
    case responseUnsigned(String)
    case identityUnavailable

    public var category: NodeErrorCategory {
        switch self {
        case .responseUnsigned: return .nonRetryable
        case .identityUnavailable: return .permission
        }
    }
}

public actor MeshTargetExecutor {
    private let nodeID: String
    private let modeGate: MeshModeGate
    private let registry: NodeRegistry
    private let leases: AgentLeaseManager
    private let pipeline: AgentExecutionPipeline
    private let identity: NodeIdentityManager
    private let clock: @Sendable () -> Date

    private struct InFlightExecution {
        var taskID: String
        var executionID: String
        var sourceNodeID: String
        var startedAt: Date
        var cancelRequested: Bool
    }

    /// The execution boundary as this target sees it: which wired request IDs
    /// are inside the pipeline right now. A signed cancel is bound against
    /// this table — never against prose in the notice.
    private var inFlight: [String: InFlightExecution] = [:]

    public init(
        nodeID: String,
        modeGate: MeshModeGate,
        registry: NodeRegistry,
        leases: AgentLeaseManager,
        pipeline: AgentExecutionPipeline,
        identity: NodeIdentityManager,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.nodeID = nodeID
        self.modeGate = modeGate
        self.registry = registry
        self.leases = leases
        self.pipeline = pipeline
        self.identity = identity
        self.clock = now
    }

    /// Runs the gate chain and answers with a signed response. Throws only when
    /// the refusal itself cannot be signed (the identity is gone/revoked) —
    /// the dispatcher treats that as an indeterminate transport outcome.
    public func execute(_ request: RemoteTaskRequest) async throws -> RemoteTaskResponse {
        let now = clock()

        // Gate 1: Mode 3, re-checked per request (a downgrade takes effect on
        // the very next call).
        let mode = await modeGate.current()
        guard mode >= .controlledRemoteExecution else {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                code: .modeDenied,
                detail: "target mode is \(mode.rawValue); remote execution requires controlledRemoteExecution",
                issuedAt: now
            ))
        }

        // Gate 2: operator trust in this node's registry, not the request.
        guard let record = await registry.record(nodeID: request.sourceNodeID) else {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                code: .nodeNotTrusted,
                detail: "source node is not registered on this target",
                issuedAt: now
            ))
        }
        guard record.isTrusted else {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                code: .nodeNotTrusted,
                detail: "source node is \(record.trustStatus.rawValue), not trusted",
                issuedAt: now
            ))
        }

        // Gate 3: protocol validation against the paired key record.
        do {
            try RemoteTaskValidator.validate(
                request: request,
                expectedTargetNodeID: nodeID,
                sourcePublicKey: record.publicKey,
                sourceKeyVersion: record.keyVersion,
                now: now
            )
        } catch {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                code: .protocolRejected,
                detail: String(describing: error),
                issuedAt: now
            ))
        }

        // Gate 4: the remote lease, re-verified locally on this target.
        do {
            _ = try await leases.authorizeRemote(
                token: request.leaseToken,
                sourceNodeID: request.sourceNodeID,
                targetNodeID: nodeID,
                toolID: request.toolID,
                engine: request.engineID
            )
        } catch {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                code: .leaseRefused,
                detail: String(describing: error),
                issuedAt: now
            ))
        }

        // The payload stays opaque text until the tool layer parses it.
        let arguments: [String: JSONValue]
        do {
            arguments = try RemoteTaskValidator.payloadObject(request.payload)
        } catch {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                code: .payloadRejected,
                detail: "the payload is not a JSON object",
                issuedAt: now
            ))
        }

        // Gate 5: the real P2 pipeline (lease, capability, tool, approval,
        // idempotency, task store, scheduler, engine, receipt).
        let invocation = AgentInvocationRequest(
            requestID: request.requestID,
            agentID: request.agentID,
            deviceFingerprint: request.deviceFingerprint,
            leaseToken: request.leaseToken,
            toolID: request.toolID,
            arguments: arguments,
            idempotencyKey: request.idempotencyKey
        )
        // From here until the answer is assembled, a signed cancel can find
        // this request in the in-flight table and is answered from the
        // pipeline's actual state.
        inFlight[request.requestID] = InFlightExecution(
            taskID: request.taskID,
            executionID: request.executionID,
            sourceNodeID: request.sourceNodeID,
            startedAt: now,
            cancelRequested: false
        )
        defer { inFlight.removeValue(forKey: request.requestID) }
        do {
            let outcome = try await pipeline.invoke(invocation)
            switch outcome {
            case let .completed(_, executionID, result, receiptID, _):
                let started = now
                let finished = clock()
                let receipt = RemoteExecutionReceipt(
                    id: receiptID ?? "receipt-\(executionID)",
                    throughputEngine: request.engineID.rawValue,
                    startedAt: started,
                    finishedAt: finished,
                    outputBytes: result.body.utf8.count,
                    deduplicated: false
                )
                // The pipeline only yields `.completed` for a successful run;
                // a failed engine surfaces as `engineRefused` below.
                return try await signed(RemoteTaskResponse(
                    requestID: request.requestID,
                    taskID: request.taskID,
                    executionID: request.executionID,
                    targetNodeID: nodeID,
                    status: .succeeded,
                    inputDigest: request.inputDigest,
                    resultPayload: result.body,
                    resultDigest: MeshCrypto.sha256Hex(result.body),
                    receipt: receipt,
                    issuedAt: finished,
                    signature: MeshSignature(keyVersion: 0, signature: "")
                ))
            case let .deduplicated(receipt):
                let finished = clock()
                let remoteReceipt = RemoteExecutionReceipt(
                    id: receipt.id,
                    throughputEngine: request.engineID.rawValue,
                    startedAt: receipt.at,
                    finishedAt: finished,
                    outputBytes: 0,
                    deduplicated: true
                )
                return try await signed(RemoteTaskResponse(
                    requestID: request.requestID,
                    taskID: request.taskID,
                    executionID: request.executionID,
                    targetNodeID: nodeID,
                    status: .succeeded,
                    inputDigest: request.inputDigest,
                    resultPayload: nil,
                    resultDigest: receipt.resultDigest,
                    receipt: remoteReceipt,
                    issuedAt: finished,
                    signature: MeshSignature(keyVersion: 0, signature: "")
                ))
            case let .waitingApproval(_, approvalRequestID):
                return try await signed(RemoteTaskResponse.rejection(
                    of: request,
                    targetNodeID: nodeID,
                    code: .approvalRequired,
                    detail: "the target is waiting for an owner approval (\(approvalRequestID))",
                    issuedAt: clock()
                ))
            }
        } catch let error as AgentPipelineError {
            let mapped = Self.mapping(for: error)
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                status: mapped.status,
                code: mapped.code,
                detail: "pipeline refused: \(error)",
                issuedAt: clock()
            ))
        } catch {
            return try await signed(RemoteTaskResponse.rejection(
                of: request,
                targetNodeID: nodeID,
                status: .failed,
                code: .executionFailed,
                detail: String(describing: error),
                issuedAt: clock()
            ))
        }
    }

    /// Authorization-shape refusals answer `.rejected` (nothing ran);
    /// execution-shape failures answer `.failed` (a run happened and did not
    /// succeed) so the source can tell the two apart without parsing prose.
    private static func mapping(for error: AgentPipelineError) -> (status: RemoteTaskStatus, code: RemoteTaskErrorCode) {
        switch error {
        case .capabilityDenied:
            return (.rejected, .capabilityDenied)
        case .approvalRefused, .approvalExpired, .approvalReplay:
            return (.rejected, .approvalRequired)
        case .unknownTool, .toolRefused:
            return (.rejected, .toolRefused)
        case .leaseRefused:
            return (.rejected, .leaseRefused)
        case .engineRefused, .resultInvalid:
            return (.failed, .executionFailed)
        case .executionTimedOut:
            return (.failed, .executionTimedOut)
        case .executionCancelled:
            return (.cancelled, .cancelled)
        case .taskRefused, .idempotencyConflict, .idempotencyRefused,
             .schedulingRefused, .engineUnavailable, .ledgerReadOnly:
            return (.rejected, .executionFailed)
        }
    }

    // MARK: Remote cancellation (R-41)

    public func inFlightRequestIDs() -> [String] {
        inFlight.keys.sorted()
    }

    /// Applies a signed cancel. Every rejection is signed; `TaskStopped` is
    /// only produced when the pipeline confirms the local task was cancelled
    /// (or is guaranteed never to start behind a pre-start flag).
    public func handleCancel(_ request: MeshCancelRequest) async throws -> MeshCancelAnswer {
        let now = clock()
        guard let record = await registry.record(nodeID: request.sourceNodeID) else {
            return try await cancelRejection(
                for: request,
                reason: .unknownSourceNode,
                detail: "source node is not registered on this target"
            )
        }
        do {
            try MeshCancelValidator.validate(
                request: request,
                expectedTargetNodeID: nodeID,
                sourcePublicKey: record.publicKey,
                sourceKeyVersion: record.keyVersion,
                now: now
            )
        } catch {
            let reason: MeshCancellationRejectionReason
            switch error as? MeshCancelValidationError {
            case .targetMismatch?:
                reason = .wrongTarget
            case .badSignature?, .keyVersionMismatch?:
                reason = .badSignature
            default:
                reason = .protocolRejected
            }
            return try await cancelRejection(
                for: request,
                reason: reason,
                detail: String(describing: error)
            )
        }
        guard let entry = inFlight[request.requestID] else {
            return try await cancelUnknownAnswer(
                for: request,
                detail: "the task is not in flight on this target; it may have completed, never started, or already been cleaned up"
            )
        }
        guard entry.taskID == request.taskID, entry.sourceNodeID == request.sourceNodeID else {
            return try await cancelRejection(
                for: request,
                reason: .ownershipMismatch,
                detail: "the cancel does not name this in-flight task"
            )
        }
        if let namedExecution = request.executionID, namedExecution != entry.executionID {
            return try await cancelRejection(
                for: request,
                reason: .ownershipMismatch,
                detail: "the cancel names another execution"
            )
        }
        inFlight[request.requestID]?.cancelRequested = true
        let disposition = await pipeline.requestRemoteCancellation(
            requestID: request.requestID,
            reason: "remote cancel: \(request.reason)"
        )
        switch disposition {
        case .cancelled:
            return try await cancelStoppedAnswer(
                for: request,
                executionID: entry.executionID,
                detail: "the local execution was cancelled"
            )
        case .cancelledBeforeStart:
            return try await cancelStoppedAnswer(
                for: request,
                executionID: entry.executionID,
                detail: "cancelled before the engine started; it will not run"
            )
        case let .alreadySettled(state):
            return try await cancelUnknownAnswer(
                for: request,
                detail: "the task already settled as \(state) before the cancel could stop it"
            )
        case let .refused(detail):
            return try await cancelUnknownAnswer(
                for: request,
                detail: "the target could not cancel locally: \(detail)"
            )
        }
    }

    /// R-52: cancels every in-flight execution of a revoked node and reports
    /// which request IDs were actually stopped.
    public func cancelInFlight(fromSourceNode sourceNodeID: String, reason: String) async -> [String] {
        let requestIDs = inFlight
            .filter { $0.value.sourceNodeID == sourceNodeID }
            .map(\.key)
            .sorted()
        var cancelled: [String] = []
        for requestID in requestIDs {
            inFlight[requestID]?.cancelRequested = true
            let disposition = await pipeline.requestRemoteCancellation(requestID: requestID, reason: reason)
            switch disposition {
            case .cancelled, .cancelledBeforeStart:
                cancelled.append(requestID)
            case .alreadySettled, .refused:
                break
            }
        }
        return cancelled
    }

    // MARK: Cancel answers

    private func cancelAcknowledgement(for request: MeshCancelRequest) async throws -> MeshCancelAcknowledgement {
        var acknowledgement = MeshCancelAcknowledgement(
            cancelID: request.cancelID,
            requestID: request.requestID,
            taskID: request.taskID,
            sourceNodeID: request.sourceNodeID,
            targetNodeID: nodeID,
            receivedAt: clock()
        )
        acknowledgement.signature = try await signCancelBody(acknowledgement.signingBody)
        return acknowledgement
    }

    private func cancelRejection(
        for request: MeshCancelRequest,
        reason: MeshCancellationRejectionReason,
        detail: String
    ) async throws -> MeshCancelAnswer {
        let acknowledgement = try await cancelAcknowledgement(for: request)
        var rejected = MeshCancellationRejected(
            cancelID: request.cancelID,
            requestID: request.requestID,
            taskID: request.taskID,
            sourceNodeID: request.sourceNodeID,
            targetNodeID: nodeID,
            reason: reason,
            detail: detail,
            issuedAt: clock()
        )
        rejected.signature = try await signCancelBody(rejected.signingBody)
        return MeshCancelAnswer(acknowledgement: acknowledgement, result: .rejected(rejected))
    }

    private func cancelStoppedAnswer(
        for request: MeshCancelRequest,
        executionID: String?,
        detail: String
    ) async throws -> MeshCancelAnswer {
        let acknowledgement = try await cancelAcknowledgement(for: request)
        var stopped = MeshTaskStopped(
            cancelID: request.cancelID,
            requestID: request.requestID,
            taskID: request.taskID,
            executionID: executionID,
            sourceNodeID: request.sourceNodeID,
            targetNodeID: nodeID,
            stoppedAt: clock(),
            detail: detail
        )
        stopped.signature = try await signCancelBody(stopped.signingBody)
        return MeshCancelAnswer(acknowledgement: acknowledgement, result: .stopped(stopped))
    }

    private func cancelUnknownAnswer(
        for request: MeshCancelRequest,
        detail: String
    ) async throws -> MeshCancelAnswer {
        let acknowledgement = try await cancelAcknowledgement(for: request)
        var unknown = MeshCancellationUnknown(
            cancelID: request.cancelID,
            requestID: request.requestID,
            taskID: request.taskID,
            sourceNodeID: request.sourceNodeID,
            targetNodeID: nodeID,
            detail: detail,
            issuedAt: clock()
        )
        unknown.signature = try await signCancelBody(unknown.signingBody)
        return MeshCancelAnswer(acknowledgement: acknowledgement, result: .unknown(unknown))
    }

    private func signCancelBody(_ body: String) async throws -> MeshSignature {
        do {
            return try await identity.signPayload(body)
        } catch {
            throw MeshTargetError.responseUnsigned("cannot sign the cancel answer: \(error)")
        }
    }

    private func signed(_ response: RemoteTaskResponse) async throws -> RemoteTaskResponse {
        var signed = response
        let signature: MeshSignature
        do {
            signature = try await identity.signPayload(signed.signingBody)
        } catch {
            throw MeshTargetError.responseUnsigned("cannot sign the response: \(error)")
        }
        signed.signature = signature
        return signed
    }
}
