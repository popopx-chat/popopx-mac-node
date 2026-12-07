//
//  MeshRuntime.swift
//  PopopxMacNode — P3.1 (R-51): the single managed mesh runtime.
//
//  This is the composition root the brief demands: exactly one object graph
//  owns the mesh stores (identity, registry, pairing, mode gate, dispatch
//  ledger, audit chain, revocation outbox) and the two endpoints
//  (MeshScheduler on the source side, MeshTargetExecutor on the target side),
//  while reusing the *same* AgentLeaseManager and AgentExecutionPipeline the
//  console already runs. Nothing here creates a second authorization system:
//  every gate still lives in the P1/P2 components this file merely wires.
//
//  At runtime the mesh is reachable through `control`, `dispatch`, `cancel`
//  and `status` — the three console routes and the App facade forward here —
//  and the App's NodeConsole creates, starts and stops this one instance.
//  Nothing is constructed per request.
//

import Foundation

// MARK: - Configuration

public struct MeshRuntimePaths: Sendable, Equatable {
    public var identityLedger: URL
    public var keyDirectory: URL
    public var pairingLedger: URL
    public var registryLedger: URL
    public var dispatchLedger: URL
    public var auditLog: URL
    public var revocationOutbox: URL

    public init(
        identityLedger: URL,
        keyDirectory: URL,
        pairingLedger: URL,
        registryLedger: URL,
        dispatchLedger: URL,
        auditLog: URL,
        revocationOutbox: URL
    ) {
        self.identityLedger = identityLedger
        self.keyDirectory = keyDirectory
        self.pairingLedger = pairingLedger
        self.registryLedger = registryLedger
        self.dispatchLedger = dispatchLedger
        self.auditLog = auditLog
        self.revocationOutbox = revocationOutbox
    }
}

public struct MeshRuntimeConfiguration: Sendable {
    public var paths: MeshRuntimePaths
    public var nodeID: String
    public var deviceID: String?
    public var platform: String
    public var initialMode: MeshMode
    public var offlineAfterSeconds: TimeInterval
    public var responseGraceSeconds: Int
    public var transport: any MeshTransport

    public init(
        paths: MeshRuntimePaths,
        nodeID: String,
        deviceID: String? = nil,
        platform: String = "macOS",
        initialMode: MeshMode = .discoveryOnly,
        offlineAfterSeconds: TimeInterval = 90,
        responseGraceSeconds: Int = 30,
        transport: any MeshTransport
    ) {
        self.paths = paths
        self.nodeID = nodeID
        self.deviceID = deviceID
        self.platform = platform
        self.initialMode = initialMode
        self.offlineAfterSeconds = offlineAfterSeconds
        self.responseGraceSeconds = responseGraceSeconds
        self.transport = transport
    }
}

// MARK: - Wire models

public struct MeshControlRequest: Codable, Sendable, Equatable {
    public var verb: String
    public var operatorName: String
    public var nodeID: String?
    public var peerNodeID: String?
    public var leaseID: String?
    public var mode: String?
    public var acknowledgement: String?
    public var reason: String?
    public var label: String?
    public var ttlSeconds: Int?
    public var allowedEngines: [String]?
    public var toolIDs: [String]?
    public var capabilityVersion: Int?
    public var sourceNodeID: String?
    public var targetNodeID: String?
    public var skewToleranceSeconds: Int?
    public var requestID: String?
    public var deviceID: String?
    public var nodeVersion: String?
    public var platform: String?
    public var approvalRequestID: String?
    public var approved: Bool?

    public init(
        verb: String,
        operatorName: String,
        nodeID: String? = nil,
        peerNodeID: String? = nil,
        leaseID: String? = nil,
        mode: String? = nil,
        acknowledgement: String? = nil,
        reason: String? = nil,
        label: String? = nil,
        ttlSeconds: Int? = nil,
        allowedEngines: [String]? = nil,
        toolIDs: [String]? = nil,
        capabilityVersion: Int? = nil,
        sourceNodeID: String? = nil,
        targetNodeID: String? = nil,
        skewToleranceSeconds: Int? = nil,
        requestID: String? = nil,
        deviceID: String? = nil,
        nodeVersion: String? = nil,
        platform: String? = nil,
        approvalRequestID: String? = nil,
        approved: Bool? = nil
    ) {
        self.verb = verb
        self.operatorName = operatorName
        self.nodeID = nodeID
        self.peerNodeID = peerNodeID
        self.leaseID = leaseID
        self.mode = mode
        self.acknowledgement = acknowledgement
        self.reason = reason
        self.label = label
        self.ttlSeconds = ttlSeconds
        self.allowedEngines = allowedEngines
        self.toolIDs = toolIDs
        self.capabilityVersion = capabilityVersion
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.skewToleranceSeconds = skewToleranceSeconds
        self.requestID = requestID
        self.deviceID = deviceID
        self.nodeVersion = nodeVersion
        self.platform = platform
        self.approvalRequestID = approvalRequestID
        self.approved = approved
    }
}

public struct MeshControlReport: Codable, Sendable, Equatable {
    public var verb: String
    public var runtimeToken: String
    public var detail: String
    public var mode: MeshMode
    public var revocationPending: Int
    public var leaseID: String?
    /// Returned exactly once, on issue-lease; never written to a ledger.
    public var leaseToken: String?
    public var affected: Int?
}

public struct MeshDispatchWireRequest: Codable, Sendable, Equatable {
    public var taskID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var leaseToken: String
    public var capabilityVersion: Int
    public var toolID: String
    public var engineID: String
    public var payload: JSONValue?
    public var timeoutSeconds: Int?
    public var maxOutputBytes: Int?
    public var idempotencyKey: String?
    public var targetNodeID: String?

    public init(
        taskID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        leaseToken: String,
        capabilityVersion: Int,
        toolID: String,
        engineID: String,
        payload: JSONValue? = nil,
        timeoutSeconds: Int? = nil,
        maxOutputBytes: Int? = nil,
        idempotencyKey: String? = nil,
        targetNodeID: String? = nil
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
        self.timeoutSeconds = timeoutSeconds
        self.maxOutputBytes = maxOutputBytes
        self.idempotencyKey = idempotencyKey
        self.targetNodeID = targetNodeID
    }
}

public struct MeshDispatchReport: Codable, Sendable, Equatable {
    public var runtimeToken: String
    public var outcome: String
    public var requestID: String?
    public var detail: String
    public var status: String?
    public var resultDigest: String?
}

public struct MeshCancelReport: Codable, Sendable, Equatable {
    public var runtimeToken: String
    public var requestID: String
    public var outcome: String
    public var cancelID: String?
    public var detail: String
}

public struct MeshRevocationDeliveryReport: Codable, Sendable, Equatable {
    public var attempted: Int
    public var acknowledged: Int
    public var failed: Int
    public var pending: Int
}

public struct MeshRuntimeStatus: Codable, Sendable, Equatable {
    public var runtimeToken: String
    public var nodeID: String
    public var lifecycle: String
    public var mode: MeshMode
    public var transportConnected: Bool
    public var health: MeshHealthSnapshot
    public var revocationPending: Int
    public var auditEntries: Int
    public var auditChainValid: Bool
    public var warnings: [String]
}

public enum MeshRuntimeLifecycle: String, Sendable, Equatable {
    case created
    case running
    case stopped
}

public enum MeshRuntimeError: Error, Equatable, Sendable, NodeStructuredError {
    case notStarted
    case alreadyRunning
    case stopped
    case invalidControl(String)
    case unknownVerb(String)
    case dispatchRefused(String)
    case cancelRefused(String)

    public var category: NodeErrorCategory {
        switch self {
        case .notStarted, .stopped: return .permission
        case .alreadyRunning: return .nonRetryable
        case .invalidControl, .unknownVerb, .dispatchRefused, .cancelRefused: return .userInput
        }
    }
}

/// Secondary audit failures are surfaced through status warnings instead of
/// being silently dropped (the primary action is never rewritten).
public actor MeshRuntimeFaultLog {
    private var entries: [String] = []

    public init() {}

    public func record(_ message: String) {
        entries.append(message)
        if entries.count > 32 { entries.removeFirst(entries.count - 32) }
    }

    public func snapshot() -> [String] { entries }
}

// MARK: - Runtime

public actor MeshRuntime {
    public let runtimeToken: String
    public let nodeID: String
    public let identity: NodeIdentityManager
    public let registry: NodeRegistry
    public let pairing: NodePairingManager
    public let modeGate: MeshModeGate
    public let dispatchLedger: MeshTaskLedger
    public let audit: MeshAuditLog
    public let revocationOutbox: MeshRevocationOutbox
    public let scheduler: MeshScheduler
    public let targetExecutor: MeshTargetExecutor
    public let health: MeshHealthCollector
    public let leases: AgentLeaseManager
    public let pipeline: AgentExecutionPipeline
    public let faults: MeshRuntimeFaultLog

    private let transport: any MeshTransport
    private let clock: @Sendable () -> Date
    private var lifecycle: MeshRuntimeLifecycle = .created

    private init(
        runtimeToken: String,
        nodeID: String,
        identity: NodeIdentityManager,
        registry: NodeRegistry,
        pairing: NodePairingManager,
        modeGate: MeshModeGate,
        dispatchLedger: MeshTaskLedger,
        audit: MeshAuditLog,
        revocationOutbox: MeshRevocationOutbox,
        scheduler: MeshScheduler,
        targetExecutor: MeshTargetExecutor,
        health: MeshHealthCollector,
        leases: AgentLeaseManager,
        pipeline: AgentExecutionPipeline,
        transport: any MeshTransport,
        faults: MeshRuntimeFaultLog,
        clock: @escaping @Sendable () -> Date
    ) {
        self.runtimeToken = runtimeToken
        self.nodeID = nodeID
        self.identity = identity
        self.registry = registry
        self.pairing = pairing
        self.modeGate = modeGate
        self.dispatchLedger = dispatchLedger
        self.audit = audit
        self.revocationOutbox = revocationOutbox
        self.scheduler = scheduler
        self.targetExecutor = targetExecutor
        self.health = health
        self.leases = leases
        self.pipeline = pipeline
        self.transport = transport
        self.faults = faults
        self.clock = clock
    }

    /// Builds the one object graph. Identity is created on first run; the
    /// other stores load (with quarantine semantics) and every side endpoint
    /// shares the supplied lease manager and execution pipeline.
    public static func assemble(
        configuration: MeshRuntimeConfiguration,
        leases: AgentLeaseManager,
        pipeline: AgentExecutionPipeline,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> MeshRuntime {
        let identity = NodeIdentityManager(
            ledgerURL: configuration.paths.identityLedger,
            keyDirectory: configuration.paths.keyDirectory,
            now: now
        )
        let local = try await identity.ensureIdentity(
            nodeID: configuration.nodeID,
            deviceID: configuration.deviceID,
            platform: configuration.platform
        )
        let modeGate = MeshModeGate(mode: configuration.initialMode)
        let registry = NodeRegistry(
            ledgerURL: configuration.paths.registryLedger,
            offlineAfterSeconds: configuration.offlineAfterSeconds,
            now: now
        )
        let pairing = NodePairingManager(
            ledgerURL: configuration.paths.pairingLedger,
            identityManager: identity,
            modeGate: modeGate,
            now: now
        )
        let ledger = MeshTaskLedger(ledgerURL: configuration.paths.dispatchLedger, now: now)
        let audit = MeshAuditLog(url: configuration.paths.auditLog, now: now)
        let outbox = MeshRevocationOutbox(ledgerURL: configuration.paths.revocationOutbox, now: now)
        let scheduler = MeshScheduler(
            modeGate: modeGate,
            registry: registry,
            identity: identity,
            ledger: ledger,
            transport: configuration.transport,
            responseGraceSeconds: configuration.responseGraceSeconds,
            audit: audit,
            now: now
        )
        let executor = MeshTargetExecutor(
            nodeID: local.nodeID,
            modeGate: modeGate,
            registry: registry,
            leases: leases,
            pipeline: pipeline,
            identity: identity,
            now: now
        )
        let health = MeshHealthCollector(
            identity: identity,
            registry: registry,
            modeGate: modeGate,
            ledger: ledger,
            now: now
        )
        let faults = MeshRuntimeFaultLog()
        let runtime = MeshRuntime(
            runtimeToken: "mesh-runtime-" + UUID().uuidString.lowercased(),
            nodeID: local.nodeID,
            identity: identity,
            registry: registry,
            pairing: pairing,
            modeGate: modeGate,
            dispatchLedger: ledger,
            audit: audit,
            revocationOutbox: outbox,
            scheduler: scheduler,
            targetExecutor: executor,
            health: health,
            leases: leases,
            pipeline: pipeline,
            transport: configuration.transport,
            faults: faults,
            clock: now
        )
        await runtime.configureObservers()
        return runtime
    }

    /// One-directional wiring only: decision events from the shared pipeline
    /// and the pairing manager land in this runtime's audit chain. The
    /// observers cannot veto or rewrite the operations they describe.
    private func configureObservers() async {
        let audit = self.audit
        let faults = self.faults
        await pipeline.setAuditObserver { event in
            let kind: MeshAuditEventKind
            switch event.kind {
            case .approvalConsumed: kind = .approvalConsumed
            case .executionCompleted: kind = .executionCompleted
            case .executionFailed: kind = .executionFailed
            }
            let subject = event.taskID.isEmpty ? event.requestID : event.taskID
            do {
                try await audit.append(kind: kind, subject: subject, detail: event.detail)
            } catch {
                await faults.record("audit \(kind.rawValue) failed: \(error)")
            }
        }
        await pairing.setEventObserver { event in
            let kind: MeshAuditEventKind
            let subject: String
            let detail: String
            switch event {
            case let .pairingCreated(peerNodeID, requestID):
                kind = .pairingCreated
                subject = peerNodeID
                detail = "request=\(requestID)"
            case let .pairingConfirmed(peerNodeID):
                kind = .pairingConfirmed
                subject = peerNodeID
                detail = "guest confirmed the host fingerprint"
            case let .pairingRevoked(peerNodeID):
                kind = .pairingRevoked
                subject = peerNodeID
                detail = "pairing revoked"
            }
            do {
                try await audit.append(kind: kind, subject: subject, detail: detail)
            } catch {
                await faults.record("audit \(kind.rawValue) failed: \(error)")
            }
        }
    }

    // MARK: Lifecycle

    public func lifecycleState() -> MeshRuntimeLifecycle { lifecycle }

    public func start() async throws {
        guard lifecycle == .created else {
            if lifecycle == .running { throw MeshRuntimeError.alreadyRunning }
            throw MeshRuntimeError.stopped
        }
        lifecycle = .running
        _ = try? await audit.append(
            kind: .dispatchRecorded,
            subject: nodeID,
            detail: "mesh runtime started"
        )
        _ = await deliverPendingRevocations()
    }

    public func stop() async {
        guard lifecycle == .running else {
            lifecycle = .stopped
            return
        }
        lifecycle = .stopped
        _ = try? await audit.append(kind: .dispatchRecorded, subject: nodeID, detail: "mesh runtime stopped")
    }

    private func requireRunning() throws {
        switch lifecycle {
        case .running: return
        case .created: throw MeshRuntimeError.notStarted
        case .stopped: throw MeshRuntimeError.stopped
        }
    }

    // MARK: Status

    public func status() async -> MeshRuntimeStatus {
        let mode = await modeGate.current()
        let connected = await scheduler.transportConnected()
        let pending = await revocationOutbox.propagationIncompleteCount()
        let snapshot = await health.snapshot()
        let verification = await audit.verify()
        let entries = await audit.entriesSnapshot()
        var warnings = snapshot.warnings
        if let warning = await dispatchLedger.ledgerWarning() {
            warnings.append("dispatch ledger: \(warning)")
        }
        if let warning = await revocationOutbox.loadWarning() {
            warnings.append("revocation outbox: \(warning)")
        }
        if let error = await scheduler.reportedLedgerError() {
            warnings.append("scheduler ledger: \(error)")
        }
        if let error = await scheduler.reportedAuditError() {
            warnings.append("scheduler audit: \(error)")
        }
        let faultList = await faults.snapshot()
        warnings.append(contentsOf: faultList.map { "runtime: \($0)" })
        let auditValid: Bool
        switch verification {
        case .valid:
            auditValid = true
        case let .broken(sequence, reason):
            auditValid = false
            warnings.append("audit chain broken at \(sequence): \(reason)")
        }
        return MeshRuntimeStatus(
            runtimeToken: runtimeToken,
            nodeID: nodeID,
            lifecycle: lifecycle.rawValue,
            mode: mode,
            transportConnected: connected,
            health: snapshot,
            revocationPending: pending,
            auditEntries: entries.count,
            auditChainValid: auditValid,
            warnings: warnings
        )
    }

    // MARK: Control surface

    public func control(_ request: MeshControlRequest) async throws -> MeshControlReport {
        let verb = request.verb.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verb.isEmpty else {
            throw MeshRuntimeError.invalidControl("the control verb is empty")
        }
        let operatorName = request.operatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        let mutating: Set<String> = [
            "set-mode", "trust-node", "suspend-node", "revoke-node", "revoke-peer",
            "issue-lease", "revoke-lease", "rotate-key", "cancel-task", "adopt-pairing",
        ]
        if mutating.contains(verb) {
            guard !operatorName.isEmpty else {
                throw MeshRuntimeError.invalidControl("a mutating verb requires a named operator")
            }
            try requireRunning()
        }
        switch verb {
        case "set-mode":
            guard let raw = request.mode, let mode = MeshMode(rawValue: raw) else {
                throw MeshRuntimeError.invalidControl("set-mode requires a known mode")
            }
            let applied = try await modeGate.setMode(mode, operator: operatorName, acknowledgement: request.acknowledgement)
            return try await report(verb: verb, detail: "mode is now \(applied.rawValue)")
        case "trust-node":
            guard let node = request.nodeID ?? request.peerNodeID else {
                throw MeshRuntimeError.invalidControl("trust-node requires nodeID")
            }
            let record = try await registry.markTrusted(nodeID: node, operator: operatorName)
            try await noteAudit(.nodeTrusted, subject: node, detail: "by \(operatorName); status=\(record.trustStatus.rawValue)")
            return try await report(verb: verb, detail: "node \(node) is trusted")
        case "suspend-node":
            guard let node = request.nodeID ?? request.peerNodeID else {
                throw MeshRuntimeError.invalidControl("suspend-node requires nodeID")
            }
            let record = try await registry.suspend(nodeID: node)
            try await noteAudit(.nodeSuspended, subject: node, detail: "by \(operatorName)")
            return try await report(verb: verb, detail: "node \(node) is \(record.trustStatus.rawValue)")
        case "revoke-node", "revoke-peer":
            guard let node = request.nodeID ?? request.peerNodeID else {
                throw MeshRuntimeError.invalidControl("\(verb) requires nodeID")
            }
            let report = try await revokeNode(node, reason: request.reason ?? "operator revocation", operatorName: operatorName)
            return report
        case "issue-lease":
            let issued = try await leases.issueRemote(
                label: request.label ?? "remote-lease",
                ttlSeconds: request.ttlSeconds ?? 3600,
                allowedEngines: request.allowedEngines ?? [],
                sourceNodeID: request.sourceNodeID ?? nodeID,
                targetNodeID: request.targetNodeID ?? "",
                toolIDs: request.toolIDs ?? [],
                capabilityVersion: request.capabilityVersion ?? 1,
                skewToleranceSeconds: request.skewToleranceSeconds ?? 30,
                source: "mesh-runtime"
            )
            try await noteAudit(
                .leaseIssued,
                subject: issued.lease.id,
                detail: "scope \(request.sourceNodeID ?? nodeID) → \(request.targetNodeID ?? "?") tools=\(request.toolIDs?.count ?? 0) by \(operatorName)"
            )
            var response = try await report(verb: verb, detail: "lease issued; the token is returned once and never persisted")
            response.leaseID = issued.lease.id
            response.leaseToken = issued.token
            return response
        case "revoke-lease":
            guard let leaseID = request.leaseID else {
                throw MeshRuntimeError.invalidControl("revoke-lease requires leaseID")
            }
            let row = try await leases.revoke(id: leaseID, source: "mesh-runtime")
            try await noteAudit(.leaseRevoked, subject: leaseID, detail: "by \(operatorName)")
            if let scope = row?.remoteScope {
                let peer = scope.sourceNodeID == nodeID ? scope.targetNodeID : scope.sourceNodeID
                if peer != nodeID {
                    let notice = try await issueNotice(
                        kind: .leaseRevoked,
                        targetNodeID: peer,
                        revokedNodeID: nil,
                        leaseID: leaseID,
                        keyVersion: nil,
                        reason: request.reason ?? "lease revoked by \(nodeID)"
                    )
                    _ = notice
                    _ = await deliverPendingRevocations()
                }
            }
            var response = try await report(verb: verb, detail: row == nil ? "no such lease" : "lease revoked")
            response.leaseID = leaseID
            return response
        case "rotate-key":
            let rotated = try await identity.rotateKey()
            try await noteAudit(.keyRotated, subject: nodeID, detail: "key version \(rotated.keyVersion) by \(operatorName)")
            let peers = await registry.trustedRecords()
            for peer in peers {
                _ = try await issueNotice(
                    kind: .keyRotated,
                    targetNodeID: peer.nodeID,
                    revokedNodeID: nil,
                    leaseID: nil,
                    keyVersion: rotated.keyVersion,
                    reason: "the node rotated its signing key; re-pair to confirm"
                )
            }
            let delivery = await deliverPendingRevocations()
            return try await report(
                verb: verb,
                detail: "key version \(rotated.keyVersion); peers must re-pair (notices acked \(delivery.acknowledged)/\(delivery.attempted))"
            )
        case "retry-revocations":
            let delivery = await deliverPendingRevocations()
            return try await report(
                verb: verb,
                detail: "attempted \(delivery.attempted), acknowledged \(delivery.acknowledged), failed \(delivery.failed), pending \(delivery.pending)"
            )
        case "audit-verify":
            let entries = await audit.entriesSnapshot()
            switch await audit.verify() {
            case let .valid(count):
                return try await report(verb: verb, detail: "audit chain valid across \(count) of \(entries.count) entries")
            case let .broken(sequence, reason):
                throw MeshRuntimeError.invalidControl("audit chain broken at \(sequence): \(reason)")
            }
        case "audit-approval":
            guard let approvalID = request.approvalRequestID, let approved = request.approved else {
                throw MeshRuntimeError.invalidControl("audit-approval requires approvalRequestID and approved")
            }
            try await noteAudit(
                approved ? .approvalGranted : .approvalDenied,
                subject: approvalID,
                detail: "by \(operatorName.isEmpty ? "console" : operatorName)"
            )
            return try await report(verb: verb, detail: approved ? "approval granted" : "approval denied")
        case "adopt-pairing":
            guard let peer = request.peerNodeID ?? request.nodeID else {
                throw MeshRuntimeError.invalidControl("adopt-pairing requires peerNodeID")
            }
            guard let pairingRecord = await pairing.pairingRecord(peerNodeID: peer) else {
                throw MeshRuntimeError.invalidControl("no pairing record for \(peer)")
            }
            let adopted = try await registry.adoptPairing(
                pairing: pairingRecord,
                deviceID: request.deviceID ?? "mesh-device-unknown",
                nodeVersion: request.nodeVersion ?? "unknown",
                platform: request.platform ?? "unknown"
            )
            return try await report(verb: verb, detail: "peer adopted as \(adopted.trustStatus.rawValue)")
        case "cancel-task":
            guard let requestID = request.requestID else {
                throw MeshRuntimeError.invalidControl("cancel-task requires requestID")
            }
            let outcome = try await cancel(requestID: requestID, reason: request.reason ?? "operator cancellation")
            return try await report(verb: verb, detail: "cancel outcome \(outcome.outcome)")
        case "cancel-in-flight":
            guard let node = request.nodeID ?? request.peerNodeID else {
                throw MeshRuntimeError.invalidControl("cancel-in-flight requires nodeID")
            }
            let stopped = await targetExecutor.cancelInFlight(fromSourceNode: node, reason: request.reason ?? "operator")
            var response = try await report(verb: verb, detail: "stopped \(stopped.count) in-flight executions")
            response.affected = stopped.count
            return response
        default:
            throw MeshRuntimeError.unknownVerb(verb)
        }
    }

    private func report(verb: String, detail: String) async throws -> MeshControlReport {
        let mode = await modeGate.current()
        let pending = await revocationOutbox.propagationIncompleteCount()
        return MeshControlReport(
            verb: verb,
            runtimeToken: runtimeToken,
            detail: detail,
            mode: mode,
            revocationPending: pending,
            leaseID: nil,
            leaseToken: nil,
            affected: nil
        )
    }

    // MARK: Dispatch / cancel

    public func dispatch(_ request: MeshDispatchWireRequest) async throws -> MeshDispatchReport {
        try requireRunning()
        guard let engine = EngineKind(rawValue: request.engineID) else {
            throw MeshRuntimeError.dispatchRefused("unknown engine \(request.engineID)")
        }
        var payload: [String: JSONValue] = [:]
        if let raw = request.payload {
            guard case let .object(object) = raw else {
                throw MeshRuntimeError.dispatchRefused("the payload must be a JSON object")
            }
            payload = object
        }
        let plan = MeshDispatchPlan(
            taskID: request.taskID,
            agentID: request.agentID,
            deviceFingerprint: request.deviceFingerprint,
            leaseID: request.leaseID,
            leaseToken: request.leaseToken,
            capabilityVersion: request.capabilityVersion,
            toolID: request.toolID,
            engineID: engine,
            payload: payload,
            resourceBudget: RemoteTaskResourceBudget(
                timeoutSeconds: request.timeoutSeconds ?? RemoteTaskResourceBudget().timeoutSeconds,
                maxOutputBytes: request.maxOutputBytes ?? RemoteTaskResourceBudget().maxOutputBytes
            ),
            deadlineAt: nil,
            idempotencyKey: request.idempotencyKey,
            targetNodeID: request.targetNodeID,
            dataTier: .explicitRemoteExecution
        )
        let outcome = try await scheduler.dispatch(plan)
        switch outcome {
        case let .succeeded(response):
            return MeshDispatchReport(
                runtimeToken: runtimeToken,
                outcome: "succeeded",
                requestID: response.requestID,
                detail: response.receipt.map { "receipt=\($0.id)" } ?? "succeeded",
                status: response.status.rawValue,
                resultDigest: response.resultDigest
            )
        case let .failed(response):
            return MeshDispatchReport(
                runtimeToken: runtimeToken,
                outcome: "failed",
                requestID: response.requestID,
                detail: response.errorDetail ?? "failed",
                status: response.status.rawValue,
                resultDigest: response.resultDigest
            )
        case let .rejected(response):
            return MeshDispatchReport(
                runtimeToken: runtimeToken,
                outcome: "rejected",
                requestID: response.requestID,
                detail: response.errorDetail ?? "rejected",
                status: response.status.rawValue,
                resultDigest: nil
            )
        case let .cancelled(response):
            return MeshDispatchReport(
                runtimeToken: runtimeToken,
                outcome: "cancelled",
                requestID: response.requestID,
                detail: response.errorDetail ?? "cancelled",
                status: response.status.rawValue,
                resultDigest: nil
            )
        case let .indeterminate(requestID, detail):
            return MeshDispatchReport(
                runtimeToken: runtimeToken,
                outcome: "indeterminate",
                requestID: requestID,
                detail: detail,
                status: nil,
                resultDigest: nil
            )
        }
    }

    /// QUEUED dispatch: cancelled locally, no wire claim. Anything the target
    /// may already be running goes through the signed cancel round-trip.
    public func cancel(requestID: String, reason: String) async throws -> MeshCancelReport {
        try requireRunning()
        let outcome = try await scheduler.requestRemoteCancel(requestID: requestID, reason: reason)
        switch outcome {
        case .cancelledLocally:
            return MeshCancelReport(
                runtimeToken: runtimeToken,
                requestID: requestID,
                outcome: "cancelled_locally",
                cancelID: nil,
                detail: "the dispatch never left this node"
            )
        case let .cancelled(cancelID, detail):
            return MeshCancelReport(
                runtimeToken: runtimeToken,
                requestID: requestID,
                outcome: "cancelled",
                cancelID: cancelID,
                detail: detail
            )
        case let .rejected(cancelID, reason, detail):
            return MeshCancelReport(
                runtimeToken: runtimeToken,
                requestID: requestID,
                outcome: "rejected",
                cancelID: cancelID,
                detail: "\(reason.rawValue): \(detail)"
            )
        case let .unknown(cancelID, detail):
            return MeshCancelReport(
                runtimeToken: runtimeToken,
                requestID: requestID,
                outcome: "cancellation_unknown",
                cancelID: cancelID,
                detail: detail
            )
        case let .unconfirmed(_, cancelID, detail):
            return MeshCancelReport(
                runtimeToken: runtimeToken,
                requestID: requestID,
                outcome: "unconfirmed",
                cancelID: cancelID.isEmpty ? nil : cancelID,
                detail: detail
            )
        case let .alreadySettled(_, state):
            return MeshCancelReport(
                runtimeToken: runtimeToken,
                requestID: requestID,
                outcome: "already_settled",
                cancelID: nil,
                detail: "the dispatch already settled as \(state.rawValue)"
            )
        }
    }

    // MARK: Revocation (R-52)

    /// Local-first revocation: registry, leases, pairing and in-flight work
    /// are updated before any notice is sent, and the notice stays in the
    /// outbox until the peer signs that it applied the same change.
    public func revokeNode(
        _ targetNodeID: String,
        reason: String,
        operatorName: String
    ) async throws -> MeshControlReport {
        try requireRunning()
        var affected = 0
        if await registry.record(nodeID: targetNodeID) != nil {
            _ = try await registry.revokeNode(nodeID: targetNodeID, reason: reason)
            affected += 1
        }
        affected += (try? await leases.revokeForNode(targetNodeID, source: "mesh-runtime")) ?? 0
        _ = try await pairing.revokePeer(peerNodeID: targetNodeID)
        let stopped = await targetExecutor.cancelInFlight(
            fromSourceNode: targetNodeID,
            reason: "node revoked: \(reason)"
        )
        try await noteAudit(
            .nodeUntrusted,
            subject: targetNodeID,
            detail: "revoked by \(operatorName.isEmpty ? "console" : operatorName): \(reason); stopped \(stopped.count) in-flight"
        )
        if await registry.record(nodeID: targetNodeID) != nil {
            _ = try await issueNotice(
                kind: .nodeRevoked,
                targetNodeID: targetNodeID,
                revokedNodeID: targetNodeID,
                leaseID: nil,
                keyVersion: nil,
                reason: reason
            )
        }
        _ = await deliverPendingRevocations()
        var report = try await self.report(
            verb: "revoke-node",
            detail: "revoked locally; notice delivery is tracked in the outbox"
        )
        report.affected = affected
        return report
    }

    /// Builds, signs and persists one notice before any delivery attempt.
    @discardableResult
    public func issueNotice(
        kind: MeshRevocationKind,
        targetNodeID: String,
        revokedNodeID: String?,
        leaseID: String?,
        keyVersion: Int?,
        reason: String
    ) async throws -> MeshRevocationNotice {
        let local = try await signedNotice(
            noticeID: MeshRevocationProtocol.noticeIDPrefix + UUID().uuidString.lowercased(),
            kind: kind,
            targetNodeID: targetNodeID,
            revokedNodeID: revokedNodeID,
            leaseID: leaseID,
            keyVersion: keyVersion,
            reason: reason
        )
        do {
            try await revocationOutbox.enqueue(notice: local)
        } catch MeshRevocationOutboxError.duplicateNotice(_) {
            // A retry of the same verb is idempotent.
        }
        try await noteAudit(
            .revocationIssued,
            subject: local.noticeID,
            detail: "\(kind.rawValue) → \(targetNodeID)"
        )
        return local
    }

    private func signedNotice(
        noticeID: String,
        kind: MeshRevocationKind,
        targetNodeID: String,
        revokedNodeID: String?,
        leaseID: String?,
        keyVersion: Int?,
        reason: String
    ) async throws -> MeshRevocationNotice {
        let now = clock()
        var notice = MeshRevocationNotice(
            noticeID: noticeID,
            kind: kind,
            sourceNodeID: nodeID,
            targetNodeID: targetNodeID,
            revokedNodeID: revokedNodeID,
            leaseID: leaseID,
            keyVersion: keyVersion,
            reason: String(reason.prefix(MeshRevocationProtocol.maximumReasonChars)),
            issuedAt: now,
            expiresAt: now.addingTimeInterval(600)
        )
        notice.signature = try await identity.signPayload(notice.signingBody)
        return notice
    }

    public func deliverPendingRevocations() async -> MeshRevocationDeliveryReport {
        let pending = await revocationOutbox.pendingRecords()
        var attempted = 0
        var acknowledged = 0
        var failed = 0
        for record in pending {
            attempted += 1
            var notice = record.notice
            guard await registry.record(nodeID: notice.targetNodeID) != nil else {
                _ = try? await revocationOutbox.markAttempt(
                    noticeID: notice.noticeID,
                    error: "the target is no longer in the registry"
                )
                failed += 1
                continue
            }
            let stale = abs(clock().timeIntervalSince(notice.issuedAt)) > MeshRevocationProtocol.replayWindowSeconds
                || clock() >= notice.expiresAt
            if stale {
                do {
                    notice = try await signedNotice(
                        noticeID: notice.noticeID,
                        kind: notice.kind,
                        targetNodeID: notice.targetNodeID,
                        revokedNodeID: notice.revokedNodeID,
                        leaseID: notice.leaseID,
                        keyVersion: notice.keyVersion,
                        reason: notice.reason
                    )
                    try await revocationOutbox.refreshNotice(notice)
                } catch {
                    await faults.record("revocation refresh failed: \(error)")
                    failed += 1
                    continue
                }
            }
            guard let target = await registry.record(nodeID: notice.targetNodeID) else {
                failed += 1
                continue
            }
            do {
                let acknowledgement = try await scheduler.sendRevocationNotice(
                    notice,
                    targetPublicKey: target.publicKey,
                    targetKeyVersion: target.keyVersion
                )
                if acknowledgement.applied {
                    try await revocationOutbox.markAcknowledged(
                        noticeID: notice.noticeID,
                        acknowledgement: acknowledgement
                    )
                    _ = try? await noteAudit(
                        .revocationAcknowledged,
                        subject: notice.noticeID,
                        detail: "peer applied \(notice.kind.rawValue)"
                    )
                    acknowledged += 1
                } else {
                    try await revocationOutbox.markRefused(
                        noticeID: notice.noticeID,
                        acknowledgement: acknowledgement
                    )
                    _ = try? await noteAudit(
                        .revocationDeliveryFailed,
                        subject: notice.noticeID,
                        detail: "peer refused: \(acknowledgement.detail)"
                    )
                    failed += 1
                }
            } catch {
                _ = try? await revocationOutbox.markAttempt(
                    noticeID: notice.noticeID,
                    error: "\(error)"
                )
                _ = try? await noteAudit(
                    .revocationDeliveryFailed,
                    subject: notice.noticeID,
                    detail: "delivery pending: \(error)"
                )
                failed += 1
            }
        }
        let stillPending = await revocationOutbox.propagationIncompleteCount()
        return MeshRevocationDeliveryReport(
            attempted: attempted,
            acknowledged: acknowledged,
            failed: failed,
            pending: stillPending
        )
    }

    /// Applies a peer's signed revocation on this node and answers with a
    /// signed acknowledgement that says `applied` only after the effects are
    /// persisted. The sender's key never comes from the notice.
    public func handleRevocation(_ notice: MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement {
        guard let source = await registry.record(nodeID: notice.sourceNodeID) else {
            throw MeshRevocationValidationError.malformedField("unknown source node \(notice.sourceNodeID)")
        }
        try MeshRevocationValidator.validate(
            notice: notice,
            expectedTargetNodeID: nodeID,
            sourcePublicKey: source.publicKey,
            sourceKeyVersion: source.keyVersion,
            now: clock()
        )
        var applied = true
        var detail = ""
        switch notice.kind {
        case .nodeRevoked:
            guard let revoked = notice.revokedNodeID else {
                applied = false
                detail = "the notice names no node"
                break
            }
            do {
                if await registry.record(nodeID: revoked) != nil {
                    _ = try await registry.revokeNode(nodeID: revoked, reason: "revoked by \(notice.sourceNodeID): \(notice.reason)")
                }
                _ = try? await leases.revokeForNode(revoked, source: "mesh-revocation")
                _ = try await pairing.revokePeer(peerNodeID: revoked)
                let stopped = await targetExecutor.cancelInFlight(
                    fromSourceNode: revoked,
                    reason: "node revoked by \(notice.sourceNodeID)"
                )
                detail = "node \(revoked) revoked; stopped \(stopped.count) in-flight"
            } catch {
                applied = false
                detail = "\(error)"
            }
        case .leaseRevoked:
            guard let leaseID = notice.leaseID else {
                applied = false
                detail = "the notice names no lease"
                break
            }
            do {
                _ = try await leases.revoke(id: leaseID, source: "mesh-revocation")
                detail = "lease \(leaseID) revoked"
            } catch {
                applied = false
                detail = "\(error)"
            }
        case .keyRotated:
            do {
                _ = try await registry.suspend(nodeID: notice.sourceNodeID)
                detail = "sender suspended until a confirmed re-pair; new key version \(notice.keyVersion.map(String.init) ?? "?") is not trusted"
            } catch {
                applied = false
                detail = "\(error)"
            }
        }
        try await noteAudit(
            applied ? .revocationApplied : .revocationDeliveryFailed,
            subject: notice.noticeID,
            detail: "\(notice.kind.rawValue): \(detail)"
        )
        var acknowledgement = MeshRevocationAcknowledgement(
            noticeID: notice.noticeID,
            sourceNodeID: notice.sourceNodeID,
            targetNodeID: nodeID,
            applied: applied,
            detail: detail,
            receivedAt: clock()
        )
        acknowledgement.signature = try await identity.signPayload(acknowledgement.signingBody)
        return acknowledgement
    }

    // MARK: Audit helper

    private func noteAudit(_ kind: MeshAuditEventKind, subject: String, detail: String) async throws {
        do {
            try await audit.append(kind: kind, subject: subject, detail: detail)
        } catch {
            await faults.record("audit \(kind.rawValue) failed: \(error)")
            throw error
        }
    }
}
