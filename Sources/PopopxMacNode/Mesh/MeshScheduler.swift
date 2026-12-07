//
//  MeshScheduler.swift
//  PopopxMacNode — P3-05: choosing a target and driving one dispatch.
//
//  The scheduler is the source-side counterpart of MeshTargetExecutor. It
//  refuses to start anything unless Mode 3 is active, only ever chooses a
//  node that this source has explicitly trusted *and* that advertises the
//  required engine and tool, and records every attempt in MeshTaskLedger
//  before the transport call. A dispatch that gets no trustworthy answer is
//  `indeterminate` — the scheduler never converts uncertainty into failure,
//  and it only re-sends an indeterminate task when the caller supplied an
//  idempotency key and the exact same payload.
//
//  Transport is a protocol so the SMP relay and the in-process loopback share
//  one scheduler. `DirectMeshTransport` is the honest non-network wiring used
//  by tests and same-host deployments; a live SMP transport is P3's open
//  remainder (see docs/P3_FINAL_ENGINEERING_REPORT.md).
//

import Foundation

public protocol MeshTransport: Sendable {
    func send(_ request: RemoteTaskRequest) async throws -> RemoteTaskResponse
    /// Whether the transport currently has a usable channel. A dispatch is
    /// refused before the ledger when this is false, so "unreachable" is a
    /// visible precondition rather than a timeout.
    func isConnected() async -> Bool
    /// The signed remote-cancellation round-trip. Transports that cannot
    /// carry it must throw `MeshTransportError.unsupported` — never pretend.
    func sendCancel(_ request: MeshCancelRequest) async throws -> MeshCancelAnswer
    /// The signed revocation notice round-trip; same honesty rule.
    func sendRevocation(_ notice: MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement
}

extension MeshTransport {
    /// Transports that cannot observe their channel report optimistically: the
    /// scheduler still attempts the send, and a failure on the wire is recorded
    /// as indeterminate — never as success. The transports that know their
    /// state (`DirectMeshTransport`, `UnavailableMeshTransport`) report it.
    public func isConnected() async -> Bool { true }

    public func sendCancel(_ request: MeshCancelRequest) async throws -> MeshCancelAnswer {
        _ = request
        throw MeshTransportError.unsupported("cancel")
    }

    public func sendRevocation(_ notice: MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement {
        _ = notice
        throw MeshTransportError.unsupported("revocation")
    }
}

public enum MeshTransportError: Error, Equatable, Sendable, NodeStructuredError {
    /// The transport does not implement this message kind at all.
    case unsupported(String)
    case notConnected(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unsupported: return .nonRetryable
        case .notConnected: return .externalDependency
        }
    }
}

public struct DirectMeshTransport: MeshTransport {
    private let handler: @Sendable (RemoteTaskRequest) async throws -> RemoteTaskResponse
    private let cancelHandler: (@Sendable (MeshCancelRequest) async throws -> MeshCancelAnswer)?
    private let revocationHandler: (@Sendable (MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement)?
    private let connected: Bool

    public init(
        connected: Bool = true,
        _ handler: @escaping @Sendable (RemoteTaskRequest) async throws -> RemoteTaskResponse,
        cancel: (@Sendable (MeshCancelRequest) async throws -> MeshCancelAnswer)? = nil,
        revocation: (@Sendable (MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement)? = nil
    ) {
        self.connected = connected
        self.handler = handler
        self.cancelHandler = cancel
        self.revocationHandler = revocation
    }

    public func isConnected() async -> Bool { connected }

    public func send(_ request: RemoteTaskRequest) async throws -> RemoteTaskResponse {
        try await handler(request)
    }

    public func sendCancel(_ request: MeshCancelRequest) async throws -> MeshCancelAnswer {
        guard let cancelHandler else {
            throw MeshTransportError.unsupported("cancel")
        }
        return try await cancelHandler(request)
    }

    public func sendRevocation(_ notice: MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement {
        guard let revocationHandler else {
            throw MeshTransportError.unsupported("revocation")
        }
        return try await revocationHandler(notice)
    }
}

/// The honest "no network transport exists" wiring used by the App runtime.
/// Every call fails explicitly with the reason; nothing is simulated.
public struct UnavailableMeshTransport: MeshTransport {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public func isConnected() async -> Bool { false }

    public func send(_ request: RemoteTaskRequest) async throws -> RemoteTaskResponse {
        _ = request
        throw MeshTransportError.notConnected(reason)
    }

    public func sendCancel(_ request: MeshCancelRequest) async throws -> MeshCancelAnswer {
        _ = request
        throw MeshTransportError.notConnected(reason)
    }

    public func sendRevocation(_ notice: MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement {
        _ = notice
        throw MeshTransportError.notConnected(reason)
    }
}

public struct MeshDispatchPlan: Sendable {
    public var taskID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var leaseToken: String
    public var capabilityVersion: Int
    public var toolID: String
    public var engineID: EngineKind
    public var payload: [String: JSONValue]
    public var resourceBudget: RemoteTaskResourceBudget
    public var deadlineAt: Date?
    public var idempotencyKey: String?
    /// When nil the scheduler selects a node; when set it must name a trusted,
    /// capable node or the dispatch is refused.
    public var targetNodeID: String?
    /// P3-09: the caller declares how far this data may travel. The default
    /// records that a dispatch is, itself, an explicit request to execute
    /// remotely; `localOnly` is always refused, and `approvedNodesOnly`
    /// demands an explicitly named target.
    public var dataTier: MeshDataTier

    public init(
        taskID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        leaseToken: String,
        capabilityVersion: Int,
        toolID: String,
        engineID: EngineKind,
        payload: [String: JSONValue],
        resourceBudget: RemoteTaskResourceBudget = RemoteTaskResourceBudget(),
        deadlineAt: Date? = nil,
        idempotencyKey: String? = nil,
        targetNodeID: String? = nil,
        dataTier: MeshDataTier = .explicitRemoteExecution
    ) {
        self.taskID = taskID
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.leaseToken = leaseToken
        self.capabilityVersion = capabilityVersion
        self.toolID = toolID
        self.engineID = engineID
        self.payload = payload
        self.resourceBudget = resourceBudget
        self.deadlineAt = deadlineAt
        self.idempotencyKey = idempotencyKey
        self.targetNodeID = targetNodeID
        self.dataTier = dataTier
    }
}

public enum MeshDispatchOutcome: Sendable, Equatable {
    case succeeded(response: RemoteTaskResponse)
    case failed(response: RemoteTaskResponse)
    case rejected(response: RemoteTaskResponse)
    case cancelled(response: RemoteTaskResponse)
    /// The source could not learn what happened. `detail` says why. The
    /// dispatch is only retryable through `retryIndeterminate` with a key.
    case indeterminate(requestID: String, detail: String)
}

public enum MeshSchedulerError: Error, Equatable, Sendable, NodeStructuredError {
    case modeDenied(current: MeshMode)
    case noEligibleNode(reason: String)
    case targetRefused(nodeID: String, reason: String)
    case identityUnavailable(String)
    case payloadEncodingFailed(String)
    case invalidPlan(String)
    case blindRetryRefused(String)
    case retryMismatch(String)
    case dataPolicyRefused(String)
    case transportUnavailable(String)
    case cancelRefused(reason: String)

    public var category: NodeErrorCategory {
        switch self {
        case .modeDenied, .targetRefused: return .permission
        case .noEligibleNode, .transportUnavailable: return .externalDependency
        case .identityUnavailable: return .permission
        case .payloadEncodingFailed, .invalidPlan, .cancelRefused: return .userInput
        case .blindRetryRefused, .retryMismatch: return .nonRetryable
        case .dataPolicyRefused: return .securityViolation
        }
    }
}

/// What the source honestly knows after asking a target to cancel.
public enum MeshRemoteCancelOutcome: Sendable, Equatable {
    /// The dispatch had not left this node; no wire round-trip happened.
    case cancelledLocally(record: MeshDispatchRecord)
    /// The target signed TaskStopped — the only basis for claiming a stop.
    case cancelled(cancelID: String, detail: String)
    /// A definitive, signed refusal.
    case rejected(cancelID: String, reason: MeshCancellationRejectionReason, detail: String)
    /// The target signed "cannot confirm either way".
    case unknown(cancelID: String, detail: String)
    /// The cancel is unconfirmed: no trustworthy answer (transport failure,
    /// invalid answer). The dispatch is not claimed stopped.
    case unconfirmed(requestID: String, cancelID: String, detail: String)
    /// The dispatch had already settled before the cancel arrived.
    case alreadySettled(requestID: String, state: MeshDispatchState)
}

public actor MeshScheduler {
    private let modeGate: MeshModeGate
    private let registry: NodeRegistry
    private let identity: NodeIdentityManager
    private let ledger: MeshTaskLedger
    private let transport: any MeshTransport
    private let responseGraceSeconds: Int
    private let clock: @Sendable () -> Date
    private let audit: MeshAuditLog?
    private var lastLedgerError: String?
    private var lastAuditError: String?

    public init(
        modeGate: MeshModeGate,
        registry: NodeRegistry,
        identity: NodeIdentityManager,
        ledger: MeshTaskLedger,
        transport: any MeshTransport,
        responseGraceSeconds: Int = 30,
        audit: MeshAuditLog? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.modeGate = modeGate
        self.registry = registry
        self.identity = identity
        self.ledger = ledger
        self.transport = transport
        self.responseGraceSeconds = max(0, responseGraceSeconds)
        self.audit = audit
        self.clock = now
    }

    public func reportedLedgerError() -> String? { lastLedgerError }

    /// Mesh audit is secondary to the dispatch it describes: a failed audit
    /// append never rewrites the dispatch outcome, but it is surfaced here
    /// instead of being swallowed.
    public func reportedAuditError() -> String? { lastAuditError }

    // MARK: Selection

    /// Deterministic: the least loaded capable trustworthy node wins; ties
    /// break on node ID so two schedulers make the same choice.
    public func selectNode(engineID: EngineKind, toolID: String) async -> NodeRecord? {
        let candidates = await registry.trustedRecords().filter { record in
            record.health != .offline
                && record.engines.contains(engineID.rawValue)
                && record.tools.contains(toolID)
        }
        return candidates.min { lhs, rhs in
            let left = lhs.load.activeTasks + lhs.load.queuedTasks
            let right = rhs.load.activeTasks + rhs.load.queuedTasks
            if left != right { return left < right }
            return lhs.nodeID < rhs.nodeID
        }
    }

    private func resolveTarget(_ plan: MeshDispatchPlan) async throws -> NodeRecord {
        if let explicit = plan.targetNodeID {
            guard let record = await registry.record(nodeID: explicit) else {
                throw MeshSchedulerError.targetRefused(nodeID: explicit, reason: "not registered on this source")
            }
            guard record.isTrusted else {
                throw MeshSchedulerError.targetRefused(nodeID: explicit, reason: "trust status is \(record.trustStatus.rawValue)")
            }
            guard record.health != .offline else {
                throw MeshSchedulerError.targetRefused(nodeID: explicit, reason: "node is currently offline")
            }
            guard record.engines.contains(plan.engineID.rawValue) else {
                throw MeshSchedulerError.targetRefused(nodeID: explicit, reason: "does not advertise \(plan.engineID.rawValue)")
            }
            guard record.tools.contains(plan.toolID) else {
                throw MeshSchedulerError.targetRefused(nodeID: explicit, reason: "does not advertise \(plan.toolID)")
            }
            return record
        }
        guard let record = await selectNode(engineID: plan.engineID, toolID: plan.toolID) else {
            throw MeshSchedulerError.noEligibleNode(
                reason: "no trusted node advertises \(plan.engineID.rawValue) + \(plan.toolID)"
            )
        }
        return record
    }

    // MARK: Dispatch

    public func dispatch(_ plan: MeshDispatchPlan) async throws -> MeshDispatchOutcome {
        do {
            return try await dispatchInner(plan)
        } catch {
            if case let .dataPolicyRefused(detail)? = error as? MeshSchedulerError {
                await noteAudit(.dataPolicyRefused, subject: plan.taskID, detail: detail)
            } else {
                await noteAudit(.dispatchRefused, subject: plan.taskID, detail: String(describing: error))
            }
            throw error
        }
    }

    private func dispatchInner(_ plan: MeshDispatchPlan) async throws -> MeshDispatchOutcome {
        let mode = await modeGate.current()
        guard mode >= .controlledRemoteExecution else {
            throw MeshSchedulerError.modeDenied(current: mode)
        }
        // P3-09: classification and the never-on-the-wire scan run before the
        // registry, the ledger or the transport see anything.
        let violations = RemoteDataPolicy.inspect(
            tier: plan.dataTier,
            targetNodeID: plan.targetNodeID,
            payload: plan.payload
        )
        guard violations.isEmpty else {
            throw MeshSchedulerError.dataPolicyRefused(RemoteDataPolicy.describe(violations))
        }
        let target = try await resolveTarget(plan)
        guard let localIdentity = await identity.current(), localIdentity.revokedAt == nil else {
            throw MeshSchedulerError.identityUnavailable("this node has no usable identity")
        }
        // The wire precondition is consulted only after every local refusal has
        // kept its precedence; the ledger still has not heard of this task.
        guard await transport.isConnected() else {
            throw MeshSchedulerError.transportUnavailable("the mesh transport has no usable channel")
        }
        let payloadText = try encodePayload(plan.payload)
        let deadline = plan.deadlineAt ?? clock().addingTimeInterval(TimeInterval(plan.resourceBudget.timeoutSeconds))
        guard deadline > clock() else {
            throw MeshSchedulerError.invalidPlan("the deadline is already past")
        }

        let requestID = RemoteTaskProtocol.requestIDPrefix + UUID().uuidString.lowercased()
        var request = RemoteTaskRequest.make(
            requestID: requestID,
            taskID: plan.taskID,
            executionID: "rexec-" + UUID().uuidString.lowercased(),
            sourceNodeID: localIdentity.nodeID,
            targetNodeID: target.nodeID,
            agentID: plan.agentID,
            deviceFingerprint: plan.deviceFingerprint,
            leaseID: plan.leaseID,
            leaseToken: plan.leaseToken,
            capabilityVersion: plan.capabilityVersion,
            toolID: plan.toolID,
            engineID: plan.engineID,
            payload: payloadText,
            resourceBudget: plan.resourceBudget,
            deadlineAt: deadline,
            issuedAt: clock(),
            idempotencyKey: plan.idempotencyKey
        )
        request.signature = try await identity.signPayload(request.signingBody)

        do {
            try await ledger.begin(
                requestID: requestID,
                taskID: plan.taskID,
                sourceNodeID: localIdentity.nodeID,
                targetNodeID: target.nodeID,
                agentID: plan.agentID,
                deviceFingerprint: plan.deviceFingerprint,
                leaseID: plan.leaseID,
                capabilityVersion: plan.capabilityVersion,
                toolID: plan.toolID,
                engineID: plan.engineID.rawValue,
                idempotencyKey: plan.idempotencyKey,
                inputDigest: request.inputDigest,
                timeoutSeconds: plan.resourceBudget.timeoutSeconds,
                maxOutputBytes: plan.resourceBudget.maxOutputBytes,
                deadlineAt: deadline
            )
        } catch {
            throw MeshSchedulerError.invalidPlan("the ledger refused the dispatch: \(error)")
        }

        await noteAudit(
            .dispatchRecorded,
            subject: requestID,
            detail: "\(plan.toolID) → \(target.nodeID) tier=\(plan.dataTier.rawValue)"
        )
        let outcome = await attempt(request, target: target)
        await noteAudit(Self.auditKind(for: outcome), subject: requestID, detail: Self.auditDetail(for: outcome))
        return outcome
    }

    /// Re-sends an indeterminate dispatch. Requires an idempotency key on the
    /// original plan and the digest-identical payload; anything else is a
    /// blind retry of a possibly non-idempotent task and is refused.
    public func retryIndeterminate(
        requestID: String,
        leaseToken: String,
        capabilityVersion: Int,
        payload: [String: JSONValue]
    ) async throws -> MeshDispatchOutcome {
        do {
            return try await retryIndeterminateInner(
                requestID: requestID,
                leaseToken: leaseToken,
                capabilityVersion: capabilityVersion,
                payload: payload
            )
        } catch {
            if case let .dataPolicyRefused(detail)? = error as? MeshSchedulerError {
                await noteAudit(.dataPolicyRefused, subject: requestID, detail: detail)
            } else {
                await noteAudit(.dispatchRefused, subject: requestID, detail: "retry: \(String(describing: error))")
            }
            throw error
        }
    }

    private func retryIndeterminateInner(
        requestID: String,
        leaseToken: String,
        capabilityVersion: Int,
        payload: [String: JSONValue]
    ) async throws -> MeshDispatchOutcome {
        let mode = await modeGate.current()
        guard mode >= .controlledRemoteExecution else {
            throw MeshSchedulerError.modeDenied(current: mode)
        }
        guard let record = await ledger.record(requestID: requestID) else {
            throw MeshSchedulerError.retryMismatch("unknown request \(requestID)")
        }
        guard record.state == .indeterminate else {
            throw MeshSchedulerError.retryMismatch("only an indeterminate dispatch can be retried (state: \(record.state.rawValue))")
        }
        guard record.idempotencyKey != nil else {
            throw MeshSchedulerError.blindRetryRefused(requestID)
        }
        guard capabilityVersion == record.capabilityVersion else {
            throw MeshSchedulerError.retryMismatch(
                "the retry changes the capability version (\(record.capabilityVersion) → \(capabilityVersion))"
            )
        }
        let payloadText = try encodePayload(payload)
        guard MeshCrypto.sha256Hex(payloadText) == record.inputDigest else {
            throw MeshSchedulerError.retryMismatch("the retry payload differs from the original dispatch")
        }
        var violations: [RemoteDataPolicyViolation] = []
        RemoteDataPolicy.scan(object: payload, into: &violations)
        guard violations.isEmpty else {
            throw MeshSchedulerError.dataPolicyRefused(RemoteDataPolicy.describe(violations))
        }
        guard let engine = EngineKind(rawValue: record.engineID) else {
            throw MeshSchedulerError.retryMismatch("unknown engine \(record.engineID) in the ledger")
        }
        guard let target = await registry.record(nodeID: record.targetNodeID), target.isTrusted else {
            throw MeshSchedulerError.targetRefused(nodeID: record.targetNodeID, reason: "the target is no longer trusted")
        }
        guard let localIdentity = await identity.current(), localIdentity.revokedAt == nil else {
            throw MeshSchedulerError.identityUnavailable("this node has no usable identity")
        }

        var request = RemoteTaskRequest.make(
            requestID: record.requestID,
            taskID: record.taskID,
            executionID: "rexec-" + UUID().uuidString.lowercased(),
            sourceNodeID: localIdentity.nodeID,
            targetNodeID: record.targetNodeID,
            agentID: record.agentID,
            deviceFingerprint: record.deviceFingerprint,
            leaseID: record.leaseID,
            leaseToken: leaseToken,
            capabilityVersion: capabilityVersion,
            toolID: record.toolID,
            engineID: engine,
            payload: payloadText,
            resourceBudget: RemoteTaskResourceBudget(
                timeoutSeconds: record.timeoutSeconds,
                maxOutputBytes: record.maxOutputBytes
            ),
            deadlineAt: record.deadlineAt,
            issuedAt: clock(),
            idempotencyKey: record.idempotencyKey
        )
        request.signature = try await identity.signPayload(request.signingBody)

        do {
            try await ledger.beginRetryAttempt(requestID: record.requestID)
        } catch {
            throw MeshSchedulerError.retryMismatch("the ledger refused the retry: \(error)")
        }
        await noteAudit(.retryAttempted, subject: record.requestID, detail: "attempt \(record.attempts + 1)")
        let outcome = await sendAndRecord(request, target: target)
        await noteAudit(Self.auditKind(for: outcome), subject: record.requestID, detail: Self.auditDetail(for: outcome))
        return outcome
    }

    public func cancel(requestID: String) async throws -> MeshDispatchRecord {
        let record = try await ledger.cancel(requestID: requestID)
        await noteAudit(.dispatchCancelled, subject: requestID, detail: "state=\(record.state.rawValue)")
        return record
    }

    /// The signed remote-cancellation round-trip (R-41). Only a target-signed
    /// `TaskStopped` moves a dispatched record to `.cancelled`; a lost or
    /// untrustworthy answer leaves the record unsettled and reports
    /// `unconfirmed` — never a stop the source cannot prove.
    public func requestRemoteCancel(
        requestID: String,
        reason: String
    ) async throws -> MeshRemoteCancelOutcome {
        guard let record = await ledger.record(requestID: requestID) else {
            throw MeshSchedulerError.cancelRefused(reason: "unknown request \(requestID)")
        }
        switch record.state {
        case .queued:
            let cancelled = try await ledger.cancel(requestID: requestID)
            await noteAudit(.dispatchCancelled, subject: requestID, detail: "cancelled before dispatch")
            return .cancelledLocally(record: cancelled)
        case .succeeded, .failed, .rejected, .cancelled:
            return .alreadySettled(requestID: requestID, state: record.state)
        case .dispatched, .indeterminate:
            break
        }
        if record.cancelState == .confirmed {
            return .alreadySettled(requestID: requestID, state: record.state)
        }
        if record.cancelState == .requested, let existing = record.cancelID {
            throw MeshSchedulerError.cancelRefused(reason: "cancel \(existing) is already in flight")
        }
        guard let localIdentity = await identity.current(), localIdentity.revokedAt == nil else {
            throw MeshSchedulerError.identityUnavailable("this node has no usable identity")
        }
        guard let target = await registry.record(nodeID: record.targetNodeID) else {
            await noteAudit(
                .cancellationRequested,
                subject: requestID,
                detail: "no registry record for \(record.targetNodeID); no signed cancel was sent"
            )
            return .unconfirmed(
                requestID: requestID,
                cancelID: "",
                detail: "the target is no longer in the registry; the stop cannot be requested"
            )
        }
        let cancelID = MeshCancelProtocol.cancelIDPrefix + UUID().uuidString.lowercased()
        let now = clock()
        var cancel = MeshCancelRequest(
            cancelID: cancelID,
            requestID: record.requestID,
            taskID: record.taskID,
            executionID: nil,
            sourceNodeID: localIdentity.nodeID,
            targetNodeID: record.targetNodeID,
            reason: String(reason.prefix(MeshCancelProtocol.maximumReasonChars)),
            issuedAt: now,
            deadlineAt: now.addingTimeInterval(MeshCancelProtocol.replayWindowSeconds)
        )
        cancel.signature = try await identity.signPayload(cancel.signingBody)
        do {
            try await ledger.markCancelRequested(requestID: requestID, cancelID: cancelID)
        } catch {
            throw MeshSchedulerError.cancelRefused(reason: "the ledger refused the cancel: \(error)")
        }
        await noteAudit(.cancellationRequested, subject: requestID, detail: "cancel=\(cancelID)")

        let answer: MeshCancelAnswer
        do {
            let transport = self.transport
            answer = try await withDeadline(seconds: responseGraceSeconds + 30) {
                try await transport.sendCancel(cancel)
            }
        } catch {
            await noteAudit(
                .cancellationUnknown,
                subject: requestID,
                detail: "cancel=\(cancelID) has no trustworthy answer: \(error)"
            )
            return .unconfirmed(
                requestID: requestID,
                cancelID: cancelID,
                detail: "no trustworthy cancel answer: \(error); the target may still be running"
            )
        }
        do {
            try MeshCancelValidator.validate(
                answer: answer,
                against: cancel,
                targetPublicKey: target.publicKey,
                targetKeyVersion: target.keyVersion,
                now: clock()
            )
        } catch {
            await noteAudit(
                .cancellationUnknown,
                subject: requestID,
                detail: "cancel=\(cancelID) answer failed validation: \(error)"
            )
            return .unconfirmed(
                requestID: requestID,
                cancelID: cancelID,
                detail: "the cancel answer failed validation: \(error); the target may still be running"
            )
        }
        switch answer.result {
        case let .stopped(stopped):
            do {
                try await ledger.markCancelConfirmed(
                    requestID: requestID,
                    detail: "target stopped the execution: \(stopped.detail)"
                )
            } catch {
                noteLedgerError("markCancelConfirmed failed: \(error)")
            }
            await noteAudit(.cancellationConfirmed, subject: requestID, detail: "cancel=\(cancelID) \(stopped.detail)")
            return .cancelled(cancelID: cancelID, detail: stopped.detail)
        case let .rejected(rejected):
            do {
                try await ledger.markCancelRefused(
                    requestID: requestID,
                    detail: "\(rejected.reason.rawValue): \(rejected.detail)"
                )
            } catch {
                noteLedgerError("markCancelRefused failed: \(error)")
            }
            await noteAudit(
                .cancellationRefused,
                subject: requestID,
                detail: "cancel=\(cancelID) \(rejected.reason.rawValue): \(rejected.detail)"
            )
            return .rejected(cancelID: cancelID, reason: rejected.reason, detail: rejected.detail)
        case let .unknown(unknown):
            do {
                try await ledger.markCancelUnknown(requestID: requestID, detail: unknown.detail)
            } catch {
                noteLedgerError("markCancelUnknown failed: \(error)")
            }
            await noteAudit(.cancellationUnknown, subject: requestID, detail: "cancel=\(cancelID) \(unknown.detail)")
            return .unknown(cancelID: cancelID, detail: unknown.detail)
        }
    }

    /// Delivers one signed revocation notice and validates the peer's signed
    /// answer. Used by the runtime's outbox loop; no ledger state is touched
    /// here, so a caller cannot mistake a sent notice for an applied one.
    public func sendRevocationNotice(
        _ notice: MeshRevocationNotice,
        targetPublicKey: String,
        targetKeyVersion: Int
    ) async throws -> MeshRevocationAcknowledgement {
        let transport = self.transport
        let acknowledgement = try await withDeadline(seconds: responseGraceSeconds + 30) {
            try await transport.sendRevocation(notice)
        }
        try MeshRevocationValidator.validate(
            acknowledgement: acknowledgement,
            against: notice,
            targetPublicKey: targetPublicKey,
            targetKeyVersion: targetKeyVersion
        )
        return acknowledgement
    }

    public func transportConnected() async -> Bool {
        await transport.isConnected()
    }

    // MARK: Internals

    private func attempt(_ request: RemoteTaskRequest, target: NodeRecord) async -> MeshDispatchOutcome {
        do {
            try await ledger.markDispatched(requestID: request.requestID)
        } catch {
            noteLedgerError("markDispatched failed: \(error)")
            return .indeterminate(requestID: request.requestID, detail: "the ledger refused the attempt record: \(error)")
        }
        return await sendAndRecord(request, target: target)
    }

    private func sendAndRecord(_ request: RemoteTaskRequest, target: NodeRecord) async -> MeshDispatchOutcome {
        let response: RemoteTaskResponse
        do {
            response = try await sendWithDeadline(
                request,
                timeoutSeconds: request.resourceBudget.timeoutSeconds + responseGraceSeconds
            )
        } catch {
            return await indeterminate(
                request,
                detail: "no trustworthy answer: \(error); the target may still be running"
            )
        }

        do {
            try RemoteTaskValidator.validate(
                response: response,
                against: request,
                targetPublicKey: target.publicKey,
                targetKeyVersion: target.keyVersion,
                now: clock()
            )
        } catch {
            return await indeterminate(
                request,
                detail: "the answer failed source-side validation: \(error); the target may still be running"
            )
        }

        let state: MeshDispatchState
        switch response.status {
        case .succeeded: state = .succeeded
        case .failed: state = .failed
        case .rejected: state = .rejected
        case .cancelled: state = .cancelled
        case .accepted, .indeterminate:
            return await indeterminate(request, detail: "the target answered \(response.status.rawValue)")
        }
        do {
            try await ledger.complete(
                requestID: request.requestID,
                state: state,
                resultDigest: response.resultDigest,
                errorCode: response.errorCode?.rawValue,
                detail: response.errorDetail ?? ""
            )
        } catch {
            // The run's truth is known even though our record is not: return
            // the answer and surface the bookkeeping failure separately. The
            // stale non-terminal record degrades to indeterminate on restart.
            noteLedgerError("complete(\(state.rawValue)) failed: \(error)")
        }

        switch state {
        case .succeeded: return .succeeded(response: response)
        case .failed: return .failed(response: response)
        case .rejected: return .rejected(response: response)
        case .cancelled: return .cancelled(response: response)
        case .queued, .dispatched, .indeterminate:
            return .indeterminate(requestID: request.requestID, detail: "unreachable state \(state.rawValue)")
        }
    }

    private func indeterminate(_ request: RemoteTaskRequest, detail: String) async -> MeshDispatchOutcome {
        do {
            try await ledger.markIndeterminate(requestID: request.requestID, detail: detail)
        } catch {
            noteLedgerError("markIndeterminate failed: \(error)")
        }
        return .indeterminate(requestID: request.requestID, detail: detail)
    }

    private func noteLedgerError(_ message: String) {
        lastLedgerError = message
    }

    /// Audit failures are surfaced, not swallowed — but they never rewrite the
    /// dispatch outcome they describe.
    private func noteAudit(_ kind: MeshAuditEventKind, subject: String, detail: String) async {
        guard let audit else { return }
        do {
            try await audit.append(kind: kind, subject: subject, detail: detail)
        } catch {
            lastAuditError = "audit \(kind.rawValue) failed: \(error)"
        }
    }

    private static func auditKind(for outcome: MeshDispatchOutcome) -> MeshAuditEventKind {
        switch outcome {
        case .succeeded: return .dispatchSucceeded
        case .failed: return .dispatchFailed
        case .rejected: return .dispatchRejected
        case .cancelled: return .dispatchCancelled
        case .indeterminate: return .dispatchIndeterminate
        }
    }

    private static func auditDetail(for outcome: MeshDispatchOutcome) -> String {
        switch outcome {
        case let .succeeded(response), let .failed(response), let .rejected(response), let .cancelled(response):
            return "status=\(response.status.rawValue)" + (response.errorCode.map { " code=\($0.rawValue)" } ?? "")
        case let .indeterminate(_, detail):
            return detail
        }
    }

    private func sendWithDeadline(
        _ request: RemoteTaskRequest,
        timeoutSeconds: Int
    ) async throws -> RemoteTaskResponse {
        let transport = self.transport
        return try await withThrowingTaskGroup(of: RemoteTaskResponse?.self) { group in
            group.addTask {
                try await transport.send(request)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds)) * 1_000_000_000)
                return nil
            }
            guard let first = try await group.next() else {
                throw MeshSchedulerError.invalidPlan("the transport produced no result")
            }
            if let response = first {
                group.cancelAll()
                return response
            }
            group.cancelAll()
            throw MeshResponseTimeout(seconds: timeoutSeconds)
        }
    }

    private func withDeadline<T: Sendable>(
        seconds: Int,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(1, seconds)) * 1_000_000_000)
                return nil
            }
            guard let first = try await group.next() else {
                throw MeshSchedulerError.invalidPlan("the operation produced no result")
            }
            if let value = first {
                group.cancelAll()
                return value
            }
            group.cancelAll()
            throw MeshResponseTimeout(seconds: seconds)
        }
    }

    private func encodePayload(_ payload: [String: JSONValue]) throws -> String {
        do {
            let data = try NodeJSON.encoder().encode(JSONValue.object(payload))
            guard let text = String(data: data, encoding: .utf8) else {
                throw MeshSchedulerError.payloadEncodingFailed("the payload did not round-trip as UTF-8")
            }
            return text
        } catch let error as MeshSchedulerError {
            throw error
        } catch {
            throw MeshSchedulerError.payloadEncodingFailed(String(describing: error))
        }
    }
}

private struct MeshResponseTimeout: Error, CustomStringConvertible {
    let seconds: Int
    var description: String { "response timeout after \(seconds) s" }
}
