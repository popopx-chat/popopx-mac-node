import XCTest
@testable import PopopxMacNode

/// P3-08: checkpoints survive crashes but never survive scrutiny. These tests
/// treat the checkpoint file as hostile input — tampered seals, future versions,
/// renamed facts — and prove that recovery re-runs the whole authorization
/// chain (mode, trust, lease, capability version, approval) against live state
/// before anything is allowed to resume.
final class CheckpointRecoveryTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!
    private let sourceNode = "source-node-01"
    private let targetNode = "target-node-02"
    private let toolID = "engine.shadow_cos.briefing"
    private let agentID = "agent.alpha"
    private let device = "device-aaa"
    private var paramDigest: String { MeshCrypto.sha256Hex("params-v1") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CheckpointRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

    private func makeIdentity(_ name: String, nodeID: String) async throws -> NodeIdentityManager {
        let stamp = clock.now
        let manager = NodeIdentityManager(
            ledgerURL: directory.appendingPathComponent("\(name)-\(UUID().uuidString)/identity.json"),
            keyDirectory: directory.appendingPathComponent("\(name)-\(UUID().uuidString)/keys", isDirectory: true),
            now: { stamp }
        )
        _ = try await manager.ensureIdentity(nodeID: nodeID)
        return manager
    }

    private func trust(_ identity: NodeIdentityManager, nodeID: String, registry: NodeRegistry) async throws {
        let stamp = clock.now
        let current = await identity.current()
        let record = try XCTUnwrap(current)
        _ = try await registry.observe(
            nodeID: nodeID,
            deviceID: "device-x",
            publicKey: record.publicKey,
            keyVersion: record.keyVersion,
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await registry.adoptPairing(
            pairing: PairingRecord(
                peerNodeID: nodeID,
                peerPublicKey: record.publicKey,
                peerKeyVersion: record.keyVersion,
                peerFingerprint: record.fingerprint,
                credentialID: "cred-\(UUID().uuidString)",
                role: .inbound,
                pairedAt: stamp,
                revokedAt: nil,
                credentialExpiresAt: nil,
                revokedKeyVersions: []
            ),
            deviceID: "device-x",
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await registry.markTrusted(nodeID: nodeID, operator: "elliot")
    }

    private struct World {
        let checkpointDirectory: URL
        let store: MeshCheckpointStore
        let coordinator: MeshRecoveryCoordinator
        let registry: NodeRegistry
        let modeGate: MeshModeGate
        let leases: AgentLeaseManager
        let capabilities: AgentCapabilityRegistry
        let approvals: AgentApprovalGate
        let leaseToken: String
        let leaseID: String
        let grantID: String
        let capabilityVersion: Int
    }

    private func makeWorld(
        requireApproval: Bool = false,
        resumeWindowSeconds: TimeInterval = MeshRecoveryCoordinator.defaultResumeWindowSeconds,
        approvals: AgentApprovalGate? = nil
    ) async throws -> World {
        let clock = self.clock!
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        try await trust(source, nodeID: sourceNode, registry: registry)
        try await trust(target, nodeID: targetNode, registry: registry)

        let modeGate = MeshModeGate()
        try await modeGate.setMode(.trustedNodeManagement, operator: "elliot", acknowledgement: MeshModeGate.trustedAcknowledgement)
        try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)

        let leases = AgentLeaseManager(
            ledgerURL: directory.appendingPathComponent("leases-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let issued = try await leases.issueRemote(
            label: "mesh recovery",
            ttlSeconds: 3_600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            toolIDs: [toolID],
            capabilityVersion: 1
        )

        let capabilities = AgentCapabilityRegistry(
            ledgerURL: directory.appendingPathComponent("agents-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        _ = try await capabilities.registerAgent(id: agentID, name: "Alpha")
        let grant = try await capabilities.issueGrant(
            agentID: agentID,
            deviceFingerprint: device,
            leaseID: issued.lease.id,
            capability: AgentCapability(
                version: 1,
                engines: [.shadowCos],
                tools: [toolID],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536),
                requiresOwnerApprovalFor: requireApproval ? [toolID] : []
            )
        )

        let approvals = approvals ?? AgentApprovalGate(now: { clock.now })
        let checkpointDirectory = directory.appendingPathComponent("checkpoints-\(UUID().uuidString)", isDirectory: true)
        let store = MeshCheckpointStore(directory: checkpointDirectory, now: { clock.now })
        let coordinator = MeshRecoveryCoordinator(
            store: store,
            modeGate: modeGate,
            registry: registry,
            leases: leases,
            capabilities: capabilities,
            approvals: approvals,
            resumeWindowSeconds: resumeWindowSeconds,
            now: { clock.now }
        )
        return World(
            checkpointDirectory: checkpointDirectory,
            store: store,
            coordinator: coordinator,
            registry: registry,
            modeGate: modeGate,
            leases: leases,
            capabilities: capabilities,
            approvals: approvals,
            leaseToken: issued.token,
            leaseID: issued.lease.id,
            grantID: grant.id,
            capabilityVersion: grant.capability.version
        )
    }

    private func draft(
        _ world: World,
        taskID: String = "task-checkpoint-1",
        requestID: String = "rtask-checkpoint-1",
        step: String = "step-1",
        state: [String: JSONValue] = ["progress": .int(1)],
        approvalRequestID: String? = nil,
        toolID: String? = nil,
        parameterDigest: String? = nil,
        capabilityVersion: Int? = nil
    ) -> MeshCheckpointDraft {
        MeshCheckpointDraft(
            taskID: taskID,
            requestID: requestID,
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            agentID: agentID,
            deviceFingerprint: device,
            leaseID: world.leaseID,
            toolID: toolID ?? self.toolID,
            engineID: EngineKind.shadowCos.rawValue,
            capabilityVersion: capabilityVersion ?? world.capabilityVersion,
            parameterDigest: parameterDigest ?? paramDigest,
            approvalRequestID: approvalRequestID,
            step: step,
            state: state
        )
    }

    private func recoveryRequest(
        _ world: World,
        taskID: String = "task-checkpoint-1",
        deviceFingerprint: String? = nil,
        approvalRequestID: String? = nil
    ) -> MeshRecoveryRequest {
        MeshRecoveryRequest(
            taskID: taskID,
            leaseToken: world.leaseToken,
            agentID: agentID,
            deviceFingerprint: deviceFingerprint ?? device,
            parameterDigest: paramDigest,
            approvalRequestID: approvalRequestID
        )
    }

    private func approvalRequest(
        id: String,
        world: World,
        parameterDigest: String? = nil,
        expiresIn: TimeInterval = 300
    ) -> AgentApprovalRequest {
        let now = clock.now
        return AgentApprovalRequest(
            id: id,
            agentID: agentID,
            deviceFingerprint: device,
            leaseID: world.leaseID,
            toolID: toolID,
            engine: EngineKind.shadowCos.rawValue,
            parameterDigest: parameterDigest ?? paramDigest,
            capabilityVersion: world.capabilityVersion,
            risk: .readOnly,
            sideEffect: .none,
            requestedAt: now,
            expiresAt: now.addingTimeInterval(expiresIn),
            reason: "checkpoint recovery tests"
        )
    }

    private func checkpointFile(_ world: World) -> URL {
        world.checkpointDirectory.appendingPathComponent("checkpoints.json")
    }

    private func rewriteCheckpointFile(_ world: World, replacing old: String, with new: String) throws {
        let url = checkpointFile(world)
        var raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(raw.components(separatedBy: old).count - 1, 1, "the tamper anchor must appear exactly once")
        raw = raw.replacingOccurrences(of: old, with: new)
        try Data(raw.utf8).write(to: url)
    }

    // MARK: - Happy path

    func testAResumeRevalidatesTheWholeChainAndSucceeds() async throws {
        let world = try await makeWorld()
        let saved = try await world.store.save(draft(world))
        XCTAssertEqual(saved.sequence, 1)
        XCTAssertEqual(saved.version, MeshCheckpoint.currentVersion)
        XCTAssertFalse(saved.checksum.isEmpty)

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .resumable(checkpoint) = decision else {
            return XCTFail("a fully valid checkpoint must resume, got \(decision)")
        }
        XCTAssertEqual(checkpoint.taskID, saved.taskID)
        XCTAssertEqual(checkpoint.step, "step-1")
        XCTAssertEqual(checkpoint.state["progress"], .int(1))

        // The seal key is separate from the identity keys and locked down.
        let keyURL = await world.store.keyFileURL()
        let attributes = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // The lease token is presented at recovery, never persisted.
        let raw = try String(contentsOf: checkpointFile(world), encoding: .utf8)
        XCTAssertFalse(raw.contains(world.leaseToken), "checkpoints must not store lease tokens")
    }

    // MARK: - Hostile checkpoint files

    func testATamperedSealIsRefused() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))

        let control = MeshCheckpointStore(directory: world.checkpointDirectory, now: { self.clock.now })
        _ = try await control.checkpoint(taskID: "task-checkpoint-1")

        try rewriteCheckpointFile(world, replacing: "\"step\" : \"step-1\"", with: "\"step\" : \"step-9\"")

        let tampered = MeshCheckpointStore(directory: world.checkpointDirectory, now: { self.clock.now })
        do {
            _ = try await tampered.checkpoint(taskID: "task-checkpoint-1")
            XCTFail("a tampered checkpoint must fail its integrity check")
        } catch let error as MeshCheckpointError {
            guard case .checkpointInvalid = error else { return XCTFail("unexpected error \(error)") }
        }

        let coordinator = MeshRecoveryCoordinator(
            store: tampered,
            modeGate: world.modeGate,
            registry: world.registry,
            leases: world.leases,
            capabilities: world.capabilities,
            approvals: world.approvals,
            now: { self.clock.now }
        )
        let decision = await coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a tampered checkpoint must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .checkpointInvalid)
    }

    func testANewerCheckpointFormatIsRefused() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))
        try rewriteCheckpointFile(world, replacing: "\"version\" : 1", with: "\"version\" : 9")

        let newer = MeshCheckpointStore(directory: world.checkpointDirectory, now: { self.clock.now })
        do {
            _ = try await newer.checkpoint(taskID: "task-checkpoint-1")
            XCTFail("a checkpoint from a newer build must be refused")
        } catch let error as MeshCheckpointError {
            guard case .versionUnsupported(9) = error else { return XCTFail("unexpected error \(error)") }
        }

        let coordinator = MeshRecoveryCoordinator(
            store: newer,
            modeGate: world.modeGate,
            registry: world.registry,
            leases: world.leases,
            capabilities: world.capabilities,
            approvals: world.approvals,
            now: { self.clock.now }
        )
        let decision = await coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, detail) = decision else {
            return XCTFail("a newer checkpoint format must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .checkpointInvalid)
        XCTAssertTrue(detail.contains("newer"))
    }

    func testASealCannotSpliceATasksFacts() async throws {
        let world = try await makeWorld()
        let first = try await world.store.save(draft(world))

        do {
            _ = try await world.store.save(draft(world, step: "step-2", toolID: "engine.other.tool"))
            XCTFail("a checkpoint may not change its tool on the same task id")
        } catch let error as MeshCheckpointError {
            guard case .checkpointInvalid = error else { return XCTFail("unexpected error \(error)") }
        }

        clock.now = clock.now.addingTimeInterval(5)
        let second = try await world.store.save(draft(world, step: "step-2", state: ["progress": .int(2)]))
        XCTAssertEqual(second.sequence, 2)
        XCTAssertEqual(second.createdAt, first.createdAt, "the sequence advances; the task's birth time does not")
        XCTAssertGreaterThan(second.updatedAt, second.createdAt)

        try await world.store.remove(taskID: "task-checkpoint-1")
        do {
            _ = try await world.store.checkpoint(taskID: "task-checkpoint-1")
            XCTFail("a removed checkpoint is missing")
        } catch let error as MeshCheckpointError {
            XCTAssertEqual(error, .checkpointMissing("task-checkpoint-1"))
        }
    }

    // MARK: - Live-state refusals

    func testADowngradedModeRefusesTheResume() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))
        try await world.modeGate.setMode(.trustedNodeManagement, operator: "elliot")

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a downgraded node must not resume remote work, got \(decision)")
        }
        XCTAssertEqual(reason, .modeInsufficient)
    }

    func testARevokedLeaseRefusesTheResume() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))
        _ = try await world.leases.revoke(id: world.leaseID)

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a revoked lease must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .leaseRefused)
    }

    func testACapabilityVersionChangeRefusesTheResume() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))
        _ = try await world.capabilities.issueGrant(
            agentID: agentID,
            deviceFingerprint: device,
            leaseID: world.leaseID,
            capability: AgentCapability(
                version: 2,
                engines: [.shadowCos],
                tools: [toolID],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536)
            )
        )

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a moved capability version must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .capabilityChanged)
    }

    func testARevokedGrantRefusesTheResume() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))
        _ = try await world.capabilities.revokeGrant(id: world.grantID)

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a revoked grant must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .capabilityRefused)
    }

    func testAnUntrustedTargetRefusesTheResume() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))
        _ = try await world.registry.revokeNode(nodeID: targetNode, reason: "decommissioned")

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a revoked target must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .nodeUntrusted)
    }

    func testAnExpiredCheckpointIsStale() async throws {
        let world = try await makeWorld(resumeWindowSeconds: 60)
        try await world.store.save(draft(world))
        clock.now = clock.now.addingTimeInterval(61)

        let decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a checkpoint past the resume window must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .checkpointStale)
    }

    func testALiveRequestThatDiffersFromTheCheckpointIsRefused() async throws {
        let world = try await makeWorld()
        try await world.store.save(draft(world))

        let decision = await world.coordinator.evaluate(recoveryRequest(world, deviceFingerprint: "device-evil"))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a mismatched recovery request must not resume, got \(decision)")
        }
        XCTAssertEqual(reason, .factMismatch)
    }

    // MARK: - Approval re-validation

    func testApprovalMustStillExistMatchAndBeUnexpired() async throws {
        let world = try await makeWorld(requireApproval: true)

        // Policy demands approval, checkpoint binds none.
        try await world.store.save(draft(world))
        var decision = await world.coordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, detail) = decision else {
            return XCTFail("policy-required approval must block the resume, got \(decision)")
        }
        XCTAssertEqual(reason, .approvalRequired)
        XCTAssertTrue(detail.contains("owner approval"))

        // Bound approval, still pending.
        try await world.approvals.propose(approvalRequest(id: "approval-good", world: world))
        try await world.store.save(draft(world, taskID: "task-pending", approvalRequestID: "approval-good"))
        decision = await world.coordinator.evaluate(recoveryRequest(world, taskID: "task-pending"))
        guard case let .refused(reason2, detail2) = decision else {
            return XCTFail("a pending approval must block the resume, got \(decision)")
        }
        XCTAssertEqual(reason2, .approvalRefused)
        XCTAssertTrue(detail2.contains("no owner decision"))

        // Owner approves — now the same checkpoint resumes.
        _ = try await world.approvals.decide(requestID: "approval-good", verb: "approved")
        decision = await world.coordinator.evaluate(recoveryRequest(world, taskID: "task-pending"))
        guard case let .resumable(checkpoint) = decision else {
            return XCTFail("an approved, bound approval must unblock the resume, got \(decision)")
        }
        XCTAssertEqual(checkpoint.approvalRequestID, "approval-good")

        // Approval bound to different facts is refused even when approved.
        try await world.approvals.propose(approvalRequest(id: "approval-bad", world: world, parameterDigest: MeshCrypto.sha256Hex("other-params")))
        _ = try await world.approvals.decide(requestID: "approval-bad", verb: "approved")
        try await world.store.save(draft(world, taskID: "task-bad", approvalRequestID: "approval-bad"))
        decision = await world.coordinator.evaluate(recoveryRequest(world, taskID: "task-bad"))
        guard case let .refused(reason3, detail3) = decision else {
            return XCTFail("an approval for different facts must block the resume, got \(decision)")
        }
        XCTAssertEqual(reason3, .approvalRefused)
        XCTAssertTrue(detail3.contains("different facts"))

        // An expired receipt is refused.
        try await world.approvals.propose(approvalRequest(id: "approval-expiring", world: world, expiresIn: 10))
        _ = try await world.approvals.decide(requestID: "approval-expiring", verb: "approved")
        try await world.store.save(draft(world, taskID: "task-expiring", approvalRequestID: "approval-expiring"))
        clock.now = clock.now.addingTimeInterval(11)
        decision = await world.coordinator.evaluate(recoveryRequest(world, taskID: "task-expiring"))
        guard case let .refused(reason4, detail4) = decision else {
            return XCTFail("an expired approval must block the resume, got \(decision)")
        }
        XCTAssertEqual(reason4, .approvalRefused)
        XCTAssertTrue(detail4.contains("expired"))
    }

    func testARestartDestroysPendingApprovals() async throws {
        let world = try await makeWorld(requireApproval: true)
        try await world.approvals.propose(approvalRequest(id: "approval-restart", world: world))
        _ = try await world.approvals.decide(requestID: "approval-restart", verb: "approved")
        try await world.store.save(draft(world, approvalRequestID: "approval-restart"))

        // Receipts are process-scoped: a fresh gate (the restart) knows nothing.
        let restartedCoordinator = MeshRecoveryCoordinator(
            store: world.store,
            modeGate: world.modeGate,
            registry: world.registry,
            leases: world.leases,
            capabilities: world.capabilities,
            approvals: AgentApprovalGate(now: { self.clock.now }),
            now: { self.clock.now }
        )
        let decision = await restartedCoordinator.evaluate(recoveryRequest(world))
        guard case let .refused(reason, detail) = decision else {
            return XCTFail("a pre-restart approval must not survive, got \(decision)")
        }
        XCTAssertEqual(reason, .approvalRefused)
        XCTAssertTrue(detail.contains("do not survive a restart"))
    }

    // MARK: - Persistence edges

    func testANewerLedgerSchemaMakesTheStoreReadOnly() async throws {
        let checkpointsDirectory = directory.appendingPathComponent("future-store", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointsDirectory, withIntermediateDirectories: true)
        try Data(#"{"schema_version": 9, "payload": {"checkpoints": []}}"#.utf8)
            .write(to: checkpointsDirectory.appendingPathComponent("checkpoints.json"))

        let store = MeshCheckpointStore(directory: checkpointsDirectory, now: { self.clock.now })
        let warning = await store.storeWarning()
        XCTAssertNotNil(warning, "a newer schema must warn")

        let world = try await makeWorld()
        do {
            _ = try await store.save(draft(world))
            XCTFail("a read-only checkpoint ledger must refuse writes")
        } catch let error as MeshCheckpointError {
            guard case .ledgerReadOnly = error else { return XCTFail("unexpected error \(error)") }
        }
    }
}
