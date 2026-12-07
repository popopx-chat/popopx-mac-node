//
//  CheckpointStore.swift
//  PopopxMacNode — P3-08: durable task checkpoints and guarded recovery.
//
//  A checkpoint records *where a mesh task got to* — never how to authorize
//  it. It persists identity facts, the lease binding, the capability version,
//  the parameter digest and a small opaque progress state, sealed with an
//  HMAC-SHA256 under a key that is purpose-separated from the node's Ed25519
//  identity (a signing key must not double as a MAC key). No lease token, no
//  approval receipt, no secret material is ever written.
//
//  A valid seal only proves the file was written by this node. Resuming still
//  re-runs the whole authorization chain at recovery time: Mode 3 must still
//  be active, the target must still be trusted, the remote lease must still
//  authorize the exact tool/engine, the capability version must not have
//  moved, and any required owner approval must still exist, still match the
//  checkpoint's facts, and not have expired. Approval redemption itself stays
//  with the execution pipeline — recovery only proves the approval is *still
//  there*, so a receipt burned here cannot mask a failed resume.
//

import CryptoKit
import Foundation

// MARK: - Errors

public enum MeshCheckpointError: Error, Equatable, Sendable, NodeStructuredError {
    case checkpointMissing(String)
    case checkpointInvalid(String)
    case versionUnsupported(Int)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .checkpointMissing: return .userInput
        case .checkpointInvalid: return .securityViolation
        case .versionUnsupported: return .nonRetryable
        case .ledgerReadOnly: return .permission
        }
    }
}

// MARK: - Checkpoint

public struct MeshCheckpoint: Codable, Sendable, Equatable, Identifiable {
    public static let currentVersion = 1

    public var id: String { taskID }
    public var version: Int
    public var taskID: String
    public var requestID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var toolID: String
    public var engineID: String
    public var capabilityVersion: Int
    /// Digest of the call parameters — the parameters themselves never enter
    /// the checkpoint, and the digest is what an approval binds.
    public var parameterDigest: String
    public var approvalRequestID: String?
    /// Opaque progress marker supplied by the work being checkpointed.
    public var step: String
    /// Monotonic per task; a lower number than the store holds is impossible.
    public var sequence: Int
    public var state: [String: JSONValue]
    public var createdAt: Date
    public var updatedAt: Date
    /// HMAC-SHA256 over `computedBody` with the checkpoint store's own key.
    public var checksum: String

    /// The canonical bytes the checksum covers. Fixed order, escaped values,
    /// state reduced to its digest so the seal never depends on JSON key order.
    public var computedBody: String {
        MeshCrypto.signingBody([
            ("mesh-checkpoint.v1", String(version)),
            ("task", taskID),
            ("request", requestID),
            ("source", sourceNodeID),
            ("target", targetNodeID),
            ("agent", agentID),
            ("device", deviceFingerprint),
            ("lease", leaseID),
            ("tool", toolID),
            ("engine", engineID),
            ("capabilityVersion", String(capabilityVersion)),
            ("parameterDigest", parameterDigest),
            ("approval", approvalRequestID ?? "-"),
            ("step", step),
            ("sequence", String(sequence)),
            ("stateDigest", MeshCrypto.canonicalDigest(state)),
            ("createdAt", String(Int(createdAt.timeIntervalSince1970))),
            ("updatedAt", String(Int(updatedAt.timeIntervalSince1970)))
        ])
    }
}

public struct MeshCheckpointDraft: Sendable {
    public var taskID: String
    public var requestID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var toolID: String
    public var engineID: String
    public var capabilityVersion: Int
    public var parameterDigest: String
    public var approvalRequestID: String?
    public var step: String
    public var state: [String: JSONValue]

    public init(
        taskID: String,
        requestID: String,
        sourceNodeID: String,
        targetNodeID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        toolID: String,
        engineID: String,
        capabilityVersion: Int,
        parameterDigest: String,
        approvalRequestID: String? = nil,
        step: String,
        state: [String: JSONValue] = [:]
    ) {
        self.taskID = taskID
        self.requestID = requestID
        self.sourceNodeID = sourceNodeID
        self.targetNodeID = targetNodeID
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.leaseID = leaseID
        self.toolID = toolID
        self.engineID = engineID
        self.capabilityVersion = capabilityVersion
        self.parameterDigest = parameterDigest
        self.approvalRequestID = approvalRequestID
        self.step = step
        self.state = state
    }
}

// MARK: - Store

/// One JSON ledger of checkpoints plus a purpose-separated HMAC key file. The
/// key lives in its own 0700 directory / 0600 file and is never the node's
/// signing seed: compromise of the checkpoint seal must not yield a signing
/// oracle, and vice versa.
public actor MeshCheckpointStore {
    public static let maxStateBytes = 65_536

    private struct CheckpointLedgerState: Codable, Sendable {
        var checkpoints: [MeshCheckpoint]
    }

    private let ledger: AgentJSONLedger<CheckpointLedgerState>
    private let keys: MeshKeyFileStore
    private let clock: @Sendable () -> Date
    private var checkpoints: [MeshCheckpoint]
    private let writesBlocked: Bool
    private let warning: String?

    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<CheckpointLedgerState>(
            url: directory.appendingPathComponent("checkpoints.json"),
            schemaVersion: 1,
            makeEmpty: { CheckpointLedgerState(checkpoints: []) }
        )
        let loaded = ledger.load()
        self.ledger = ledger
        self.keys = MeshKeyFileStore(directory: directory.appendingPathComponent("keys", isDirectory: true))
        self.clock = now
        self.checkpoints = loaded.state.checkpoints
        self.writesBlocked = loaded.readOnly
        self.warning = loaded.warning
    }

    public func storeWarning() -> String? { warning }

    public func keyFileURL() -> URL {
        keys.seedURL(version: 1)
    }

    // MARK: Reads

    /// Loads and verifies one checkpoint. A tampered seal, an unknown newer
    /// version or a missing record all fail closed — recovery never treats an
    /// unverifiable checkpoint as "close enough".
    public func checkpoint(taskID: String) throws -> MeshCheckpoint {
        guard let record = checkpoints.first(where: { $0.taskID == taskID }) else {
            throw MeshCheckpointError.checkpointMissing(taskID)
        }
        guard record.version <= MeshCheckpoint.currentVersion else {
            throw MeshCheckpointError.versionUnsupported(record.version)
        }
        let key = try hmacKey()
        guard MeshCrypto.hmacSHA256Hex(key: key, message: record.computedBody) == record.checksum else {
            throw MeshCheckpointError.checkpointInvalid("checkpoint \(taskID) failed its integrity check")
        }
        return record
    }

    public func allCheckpoints() -> [MeshCheckpoint] {
        checkpoints.sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: Mutations

    /// Writes the next sequence for a task. The identity facts of a task are
    /// immutable once recorded: a "checkpoint" that changes its lease, tool,
    /// engine, capability version or parameter digest on the same key is a
    /// different task wearing the same name and is refused.
    @discardableResult
    public func save(_ draft: MeshCheckpointDraft) throws -> MeshCheckpoint {
        try requireWritable()
        guard !draft.taskID.isEmpty, !draft.requestID.isEmpty else {
            throw MeshCheckpointError.checkpointInvalid("task and request ids are required")
        }
        guard (1...80).contains(draft.step.count) else {
            throw MeshCheckpointError.checkpointInvalid("step must be 1–80 characters")
        }
        let stateBytes: Int
        do {
            stateBytes = try NodeJSON.encoder().encode(JSONValue.object(draft.state)).count
        } catch {
            throw MeshCheckpointError.checkpointInvalid("checkpoint state is not encodable: \(error)")
        }
        guard stateBytes <= Self.maxStateBytes else {
            throw MeshCheckpointError.checkpointInvalid("checkpoint state is \(stateBytes) B, limit \(Self.maxStateBytes) B")
        }

        let now = clock()
        let previous = checkpoints.first { $0.taskID == draft.taskID }
        var checkpoint = MeshCheckpoint(
            version: MeshCheckpoint.currentVersion,
            taskID: draft.taskID,
            requestID: draft.requestID,
            sourceNodeID: draft.sourceNodeID,
            targetNodeID: draft.targetNodeID,
            agentID: draft.agentID,
            deviceFingerprint: draft.deviceFingerprint,
            leaseID: draft.leaseID,
            toolID: draft.toolID,
            engineID: draft.engineID,
            capabilityVersion: draft.capabilityVersion,
            parameterDigest: draft.parameterDigest,
            approvalRequestID: draft.approvalRequestID,
            step: draft.step,
            sequence: (previous?.sequence ?? 0) + 1,
            state: draft.state,
            createdAt: previous?.createdAt ?? now,
            updatedAt: now,
            checksum: ""
        )
        if let previous {
            guard previous.requestID == checkpoint.requestID,
                  previous.sourceNodeID == checkpoint.sourceNodeID,
                  previous.targetNodeID == checkpoint.targetNodeID,
                  previous.agentID == checkpoint.agentID,
                  previous.deviceFingerprint == checkpoint.deviceFingerprint,
                  previous.leaseID == checkpoint.leaseID,
                  previous.toolID == checkpoint.toolID,
                  previous.engineID == checkpoint.engineID,
                  previous.capabilityVersion == checkpoint.capabilityVersion,
                  previous.parameterDigest == checkpoint.parameterDigest else {
                throw MeshCheckpointError.checkpointInvalid("a checkpoint cannot change the task it belongs to")
            }
        }
        checkpoint.checksum = MeshCrypto.hmacSHA256Hex(key: try hmacKey(), message: checkpoint.computedBody)

        let prior = checkpoints
        checkpoints.removeAll { $0.taskID == draft.taskID }
        checkpoints.append(checkpoint)
        do {
            try persist()
        } catch {
            checkpoints = prior
            throw error
        }
        return checkpoint
    }

    public func remove(taskID: String) throws {
        try requireWritable()
        guard checkpoints.contains(where: { $0.taskID == taskID }) else {
            throw MeshCheckpointError.checkpointMissing(taskID)
        }
        let prior = checkpoints
        checkpoints.removeAll { $0.taskID == taskID }
        do {
            try persist()
        } catch {
            checkpoints = prior
            throw error
        }
    }

    // MARK: Internals

    private func hmacKey() throws -> Data {
        try keys.loadOrCreateSeed(version: 1)
    }

    private func requireWritable() throws {
        if writesBlocked {
            throw MeshCheckpointError.ledgerReadOnly(warning ?? "the checkpoint ledger is read-only")
        }
    }

    private func persist() throws {
        try ledger.save(CheckpointLedgerState(checkpoints: checkpoints.sorted { $0.createdAt < $1.createdAt }))
    }
}

// MARK: - Recovery

public struct MeshRecoveryRequest: Sendable, Equatable {
    public var taskID: String
    /// Presented at recovery time; never persisted in the checkpoint.
    public var leaseToken: String
    public var agentID: String
    public var deviceFingerprint: String
    public var parameterDigest: String
    /// When the checkpoint did not bind one, recovery may name the approval.
    public var approvalRequestID: String?

    public init(
        taskID: String,
        leaseToken: String,
        agentID: String,
        deviceFingerprint: String,
        parameterDigest: String,
        approvalRequestID: String? = nil
    ) {
        self.taskID = taskID
        self.leaseToken = leaseToken
        self.agentID = agentID
        self.deviceFingerprint = deviceFingerprint
        self.parameterDigest = parameterDigest
        self.approvalRequestID = approvalRequestID
    }
}

public enum MeshRecoveryRefusal: String, Sendable, Equatable, CaseIterable {
    case modeInsufficient
    case checkpointMissing
    case checkpointInvalid
    case checkpointStale
    case factMismatch
    case nodeUntrusted
    case leaseRefused
    case capabilityChanged
    case capabilityRefused
    case approvalRequired
    case approvalRefused
}

public enum MeshRecoveryDecision: Sendable, Equatable {
    case resumable(checkpoint: MeshCheckpoint)
    case refused(reason: MeshRecoveryRefusal, detail: String)
}

/// Re-validates every authorization fact before a checkpoint is resumed. The
/// checkpoint seal proves authenticity; it proves nothing about *current*
/// authority, which is exactly what this coordinator re-checks against live
/// state on every resume.
public actor MeshRecoveryCoordinator {
    public static let defaultResumeWindowSeconds: TimeInterval = 3_600

    private let store: MeshCheckpointStore
    private let modeGate: MeshModeGate
    private let registry: NodeRegistry
    private let leases: AgentLeaseManager
    private let capabilities: AgentCapabilityRegistry
    private let approvals: AgentApprovalGate
    private let clock: @Sendable () -> Date
    private let resumeWindowSeconds: TimeInterval
    private let audit: MeshAuditLog?
    private var lastAuditError: String?

    public init(
        store: MeshCheckpointStore,
        modeGate: MeshModeGate,
        registry: NodeRegistry,
        leases: AgentLeaseManager,
        capabilities: AgentCapabilityRegistry,
        approvals: AgentApprovalGate,
        resumeWindowSeconds: TimeInterval = MeshRecoveryCoordinator.defaultResumeWindowSeconds,
        audit: MeshAuditLog? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.modeGate = modeGate
        self.registry = registry
        self.leases = leases
        self.capabilities = capabilities
        self.approvals = approvals
        self.resumeWindowSeconds = max(0, resumeWindowSeconds)
        self.audit = audit
        self.clock = now
    }

    public func reportedAuditError() -> String? { lastAuditError }

    public func evaluate(_ request: MeshRecoveryRequest) async -> MeshRecoveryDecision {
        let decision = await evaluateInner(request)
        switch decision {
        case let .resumable(checkpoint):
            await noteAudit(
                .recoveryResumed,
                subject: request.taskID,
                detail: "step=\(checkpoint.step) sequence=\(checkpoint.sequence)"
            )
        case let .refused(reason, detail):
            await noteAudit(.recoveryRefused, subject: request.taskID, detail: "\(reason.rawValue): \(detail)")
        }
        return decision
    }

    private func noteAudit(_ kind: MeshAuditEventKind, subject: String, detail: String) async {
        guard let audit else { return }
        do {
            try await audit.append(kind: kind, subject: subject, detail: detail)
        } catch {
            lastAuditError = "audit \(kind.rawValue) failed: \(error)"
        }
    }

    private func evaluateInner(_ request: MeshRecoveryRequest) async -> MeshRecoveryDecision {
        let now = clock()

        // 1. Remote execution must still be enabled; a checkpoint never
        //    un-downgrades the node.
        let mode = await modeGate.current()
        guard mode >= .controlledRemoteExecution else {
            return .refused(reason: .modeInsufficient, detail: "mode \(mode.rawValue) does not permit remote execution")
        }

        // 2. The checkpoint itself must exist and verify.
        let checkpoint: MeshCheckpoint
        do {
            checkpoint = try await store.checkpoint(taskID: request.taskID)
        } catch let error as MeshCheckpointError {
            switch error {
            case .checkpointMissing:
                return .refused(reason: .checkpointMissing, detail: "no checkpoint for \(request.taskID)")
            case .versionUnsupported:
                return .refused(reason: .checkpointInvalid, detail: "checkpoint version is newer than this build")
            case .checkpointInvalid, .ledgerReadOnly:
                return .refused(reason: .checkpointInvalid, detail: String(describing: error))
            }
        } catch {
            return .refused(reason: .checkpointInvalid, detail: String(describing: error))
        }

        // 3. Staleness, both directions.
        let age = now.timeIntervalSince(checkpoint.updatedAt)
        guard age <= resumeWindowSeconds else {
            return .refused(reason: .checkpointStale, detail: "checkpoint is \(Int(age)) s old, window is \(Int(resumeWindowSeconds)) s")
        }
        guard age >= -120 else {
            return .refused(reason: .checkpointInvalid, detail: "checkpoint timestamp is \(Int(-age)) s in the future")
        }

        // 4. The live request must still describe the same call.
        guard checkpoint.agentID == request.agentID,
              checkpoint.deviceFingerprint == request.deviceFingerprint,
              checkpoint.parameterDigest == request.parameterDigest else {
            return .refused(reason: .factMismatch, detail: "the recovery request does not match the checkpoint's agent, device or parameter digest")
        }

        // 5. The target node itself must still be trusted.
        let targetRecord = await registry.record(nodeID: checkpoint.targetNodeID)
        guard targetRecord?.isTrusted == true else {
            return .refused(reason: .nodeUntrusted, detail: "target \(checkpoint.targetNodeID) is no longer trusted")
        }

        // 6. The remote lease must still authorize this exact tool/engine pair.
        guard let engine = EngineKind(rawValue: checkpoint.engineID) else {
            return .refused(reason: .checkpointInvalid, detail: "checkpoint names unknown engine \(checkpoint.engineID)")
        }
        do {
            _ = try await leases.authorizeRemote(
                token: request.leaseToken,
                sourceNodeID: checkpoint.sourceNodeID,
                targetNodeID: checkpoint.targetNodeID,
                toolID: checkpoint.toolID,
                engine: engine
            )
        } catch {
            return .refused(reason: .leaseRefused, detail: String(describing: error))
        }

        // 7. Capability re-evaluation, bound to the version the checkpoint was
        //    taken under. Budget counters are re-checked at the execution
        //    stage; recovery proves authority, not quota headroom.
        let decision = await capabilities.evaluate(CapabilityRequest(
            agentID: checkpoint.agentID,
            deviceFingerprint: checkpoint.deviceFingerprint,
            leaseID: checkpoint.leaseID,
            leaseActive: true,
            operation: "engine.invoke",
            engine: engine,
            toolID: checkpoint.toolID,
            payloadBytes: 0,
            requiresApproval: false,
            capabilityVersionSeen: checkpoint.capabilityVersion
        ))
        switch decision {
        case let .denied(reason, detail):
            if reason == .capabilityVersionStale {
                return .refused(reason: .capabilityChanged, detail: detail)
            }
            return .refused(reason: .capabilityRefused, detail: "\(reason.rawValue): \(detail)")
        case let .allowed(approvalRequired):
            // 8. Approval presence — required by policy, or claimed by the
            //    checkpoint itself. Redemption stays with the pipeline.
            let approvalID = request.approvalRequestID ?? checkpoint.approvalRequestID
            if approvalRequired || checkpoint.approvalRequestID != nil {
                guard let approvalID else {
                    return .refused(reason: .approvalRequired, detail: "this task needs an owner approval that is not bound to the checkpoint")
                }
                guard let approvalRequest = await approvals.request(approvalID) else {
                    return .refused(reason: .approvalRefused, detail: "approval \(approvalID) is unknown to this process (approvals do not survive a restart)")
                }
                let factsMatch = approvalRequest.agentID == checkpoint.agentID
                    && approvalRequest.deviceFingerprint == checkpoint.deviceFingerprint
                    && approvalRequest.leaseID == checkpoint.leaseID
                    && approvalRequest.toolID == checkpoint.toolID
                    && approvalRequest.engine == checkpoint.engineID
                    && approvalRequest.parameterDigest == checkpoint.parameterDigest
                    && approvalRequest.capabilityVersion == checkpoint.capabilityVersion
                guard factsMatch else {
                    return .refused(reason: .approvalRefused, detail: "the bound approval was granted for different facts")
                }
                guard let receipt = await approvals.receipt(forRequest: approvalID) else {
                    return .refused(reason: .approvalRefused, detail: "approval \(approvalID) has no owner decision (pending or denied)")
                }
                guard receipt.expiresAt > now else {
                    return .refused(reason: .approvalRefused, detail: "approval receipt expired at \(receipt.expiresAt)")
                }
            }
            return .resumable(checkpoint: checkpoint)
        }
    }
}
