import XCTest
@testable import PopopxMacNode

/// P3-11: the hash-chained audit. The chain must link, break at the exact
/// tampered entry, refuse appends while broken, and rotate only as a
/// deliberate operator action — while the scheduler and the recovery
/// coordinator actually write to it at their security decisions.
final class MeshAuditTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!
    private let sourceNode = "source-node-01"
    private let targetNode = "target-node-02"
    private let toolID = "engine.shadow_cos.briefing"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func auditURL(_ name: String = "audit.jsonl") -> URL {
        directory.appendingPathComponent(name)
    }

    private func makeLog(_ name: String = "audit.jsonl") -> MeshAuditLog {
        let clock = self.clock!
        return MeshAuditLog(url: auditURL(name), now: { clock.now })
    }

    // MARK: - Chain mechanics

    func testTheChainLinksEveryEntry() async throws {
        let log = makeLog()
        let first = try await log.append(kind: .dispatchRecorded, subject: "rtask-1", detail: "one")
        let second = try await log.append(kind: .dispatchSucceeded, subject: "rtask-1", detail: "two")
        let third = try await log.append(kind: .recoveryRefused, subject: "rtask-2", detail: "three")
        XCTAssertEqual([first.sequence, second.sequence, third.sequence], [1, 2, 3])
        XCTAssertEqual(first.previousHash, MeshAuditLog.genesis)
        XCTAssertEqual(second.previousHash, first.hash)
        XCTAssertEqual(third.previousHash, second.hash)
        let verification = await log.verify()
        XCTAssertEqual(verification, .valid(count: 3))
    }

    func testTamperingBreaksTheChainAtTheExactEntryAndFreezesAppends() async throws {
        let log = makeLog("tamper.jsonl")
        try await log.append(kind: .dispatchRecorded, subject: "s-1", detail: "one")
        try await log.append(kind: .dispatchSucceeded, subject: "s-2", detail: "two")
        try await log.append(kind: .dispatchFailed, subject: "s-3", detail: "three")

        // Control: an untampered reopen verifies.
        let control = makeLog("tamper.jsonl")
        let controlVerification = await control.verify()
        XCTAssertEqual(controlVerification, .valid(count: 3))

        var raw = try String(contentsOf: auditURL("tamper.jsonl"), encoding: .utf8)
        let anchor = "\"detail\":\"two\""
        XCTAssertEqual(raw.components(separatedBy: anchor).count - 1, 1, "the tamper anchor must appear exactly once")
        raw = raw.replacingOccurrences(of: anchor, with: "\"detail\":\"TWO\"")
        try Data(raw.utf8).write(to: auditURL("tamper.jsonl"))

        let tampered = makeLog("tamper.jsonl")
        let tamperedVerification = await tampered.verify()
        guard case let .broken(sequence, _) = tamperedVerification else {
            return XCTFail("a tampered audit file must not verify")
        }
        XCTAssertEqual(sequence, 2, "the break must be reported at the edited entry")
        let warning = await tampered.loadWarningText()
        XCTAssertNotNil(warning)

        do {
            _ = try await tampered.append(kind: .dispatchRecorded, subject: "s-4", detail: "four")
            XCTFail("a broken chain must refuse further appends")
        } catch let error as MeshAuditError {
            guard case .chainBroken = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testRotationIsADeliberateReanchor() async throws {
        let log = makeLog("rotate.jsonl")
        for index in 1...5 {
            try await log.append(kind: .dispatchRecorded, subject: "s-\(index)", detail: "entry \(index)")
        }
        try await log.rotate(keeping: 2)

        let kept = await log.entriesSnapshot()
        XCTAssertEqual(kept.map(\.sequence), [4, 5])
        XCTAssertTrue(kept.first?.previousHash != MeshAuditLog.genesis, "rotation re-anchors, it does not pretend to start over")
        let anchored = await log.verify()
        XCTAssertEqual(anchored, .valid(count: 2))

        let next = try await log.append(kind: .dispatchSucceeded, subject: "s-6", detail: "entry 6")
        XCTAssertEqual(next.sequence, 6)
        let afterAppend = await log.verify()
        XCTAssertEqual(afterAppend, .valid(count: 3))
    }

    func testARebrokenLogCanOnlyRecoverByExplicitRotation() async throws {
        let log = makeLog("recover.jsonl")
        try await log.append(kind: .dispatchRecorded, subject: "s-1", detail: "one")
        try await log.append(kind: .dispatchRecorded, subject: "s-2", detail: "two")
        try await log.append(kind: .dispatchRecorded, subject: "s-3", detail: "three")

        var raw = try String(contentsOf: auditURL("recover.jsonl"), encoding: .utf8)
        raw = raw.replacingOccurrences(of: "\"detail\":\"one\"", with: "\"detail\":\"ONE\"")
        try Data(raw.utf8).write(to: auditURL("recover.jsonl"))

        let broken = makeLog("recover.jsonl")
        let brokenFlag = await broken.isBroken()
        XCTAssertTrue(brokenFlag)
        try await broken.rotate(keeping: 1)
        let recovered = await broken.verify()
        XCTAssertEqual(recovered, .valid(count: 1))
        let next = try await broken.append(kind: .recoveryResumed, subject: "s-4", detail: "four")
        XCTAssertEqual(next.sequence, 4, "the retained record keeps its original sequence")
    }

    func testTheFileIsOwnerOnlyAndTheChainSurvivesAReopen() async throws {
        let log = makeLog("owner.jsonl")
        try await log.append(kind: .dispatchRecorded, subject: "s-1", detail: "one")
        let attributes = try FileManager.default.attributesOfItem(atPath: auditURL("owner.jsonl").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reopened = makeLog("owner.jsonl")
        let reopenedVerification = await reopened.verify()
        XCTAssertEqual(reopenedVerification, .valid(count: 1))
        let next = try await reopened.append(kind: .dispatchSucceeded, subject: "s-1", detail: "two")
        XCTAssertEqual(next.sequence, 2)
        let finalVerification = await reopened.verify()
        XCTAssertEqual(finalVerification, .valid(count: 2))
    }

    // MARK: - The scheduler and coordinator write to it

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

    private func advertiseTarget(_ identity: NodeIdentityManager) async throws -> NodeRegistry {
        let clock = self.clock!
        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        try await trust(identity, nodeID: targetNode, registry: registry)
        let current = await identity.current()
        let record = try XCTUnwrap(current)
        var heartbeat = NodeHeartbeat(
            nodeID: targetNode,
            keyVersion: record.keyVersion,
            sentAt: clock.now,
            load: .idle,
            selfReportedHealth: .healthy,
            engines: [EngineKind.shadowCos.rawValue],
            tools: [toolID],
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
        heartbeat.signature = try await identity.signPayload(heartbeat.signingBody)
        _ = try await registry.applyHeartbeat(heartbeat)
        return registry
    }

    private func makeWorld(audit: MeshAuditLog, withTarget: Bool) async throws -> (MeshScheduler, MeshTaskLedger, RecordingMeshTransport) {
        let clock = self.clock!
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let registry = withTarget
            ? try await advertiseTarget(target)
            : NodeRegistry(ledgerURL: directory.appendingPathComponent("empty-registry-\(UUID().uuidString).json"), now: { clock.now })
        let modeGate = MeshModeGate()
        try await modeGate.setMode(.trustedNodeManagement, operator: "elliot", acknowledgement: MeshModeGate.trustedAcknowledgement)
        try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)
        let ledger = MeshTaskLedger(
            ledgerURL: directory.appendingPathComponent("dispatches-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let transport = RecordingMeshTransport { _ in throw TestTransportFailure() }
        let scheduler = MeshScheduler(
            modeGate: modeGate,
            registry: registry,
            identity: source,
            ledger: ledger,
            transport: transport,
            responseGraceSeconds: 0,
            audit: audit,
            now: { clock.now }
        )
        return (scheduler, ledger, transport)
    }

    private func plan(_ payload: [String: JSONValue] = ["topic": .string("weekly briefing")]) -> MeshDispatchPlan {
        MeshDispatchPlan(
            taskID: "task-audit-1",
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            leaseToken: "lease-token",
            capabilityVersion: 1,
            toolID: toolID,
            engineID: .shadowCos,
            payload: payload,
            targetNodeID: targetNode
        )
    }

    func testASchedulerDispatchIsAudited() async throws {
        let audit = makeLog("scheduler.jsonl")
        let (scheduler, ledger, _) = try await makeWorld(audit: audit, withTarget: true)

        let outcome = try await scheduler.dispatch(plan())
        guard case let .indeterminate(requestID, _) = outcome else {
            return XCTFail("the failing transport must leave the dispatch indeterminate, got \(outcome)")
        }
        let records = await ledger.allRecords()
        XCTAssertEqual(records.count, 1)

        let entries = await audit.entriesSnapshot()
        XCTAssertEqual(entries.map(\.kind), [.dispatchRecorded, .dispatchIndeterminate])
        XCTAssertEqual(entries.map(\.subject), [requestID, requestID])
        let auditVerification = await audit.verify()
        XCTAssertEqual(auditVerification, .valid(count: 2))
        let auditError = await scheduler.reportedAuditError()
        XCTAssertNil(auditError)
    }

    func testPolicyAndTargetRefusalsAreAudited() async throws {
        let audit = makeLog("refusals.jsonl")
        let (scheduler, _, _) = try await makeWorld(audit: audit, withTarget: true)

        do {
            _ = try await scheduler.dispatch(plan(["password": .string("hunter2")]))
            XCTFail("the secret-shaped payload must be refused")
        } catch let error as MeshSchedulerError {
            guard case .dataPolicyRefused = error else { return XCTFail("unexpected error \(error)") }
        }

        let (emptyScheduler, _, _) = try await makeWorld(audit: audit, withTarget: false)
        do {
            _ = try await emptyScheduler.dispatch(plan())
            XCTFail("the named target is not registered on this source")
        } catch let error as MeshSchedulerError {
            guard case .targetRefused = error else { return XCTFail("unexpected error \(error)") }
        }

        let entries = await audit.entriesSnapshot()
        XCTAssertEqual(entries.map(\.kind), [.dataPolicyRefused, .dispatchRefused])
        XCTAssertTrue(entries[0].detail.contains("sensitiveField@payload.password"))
        let refusalVerification = await audit.verify()
        XCTAssertEqual(refusalVerification, .valid(count: 2))
    }

    func testRecoveryRefusalsAreAudited() async throws {
        let audit = makeLog("recovery.jsonl")
        let clock = self.clock!
        let store = MeshCheckpointStore(
            directory: directory.appendingPathComponent("checkpoints", isDirectory: true),
            now: { clock.now }
        )
        let modeGate = MeshModeGate()
        try await modeGate.setMode(.trustedNodeManagement, operator: "elliot", acknowledgement: MeshModeGate.trustedAcknowledgement)
        try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)
        let coordinator = MeshRecoveryCoordinator(
            store: store,
            modeGate: modeGate,
            registry: NodeRegistry(ledgerURL: directory.appendingPathComponent("r-registry.json"), now: { clock.now }),
            leases: AgentLeaseManager(ledgerURL: directory.appendingPathComponent("r-leases.json"), now: { clock.now }),
            capabilities: AgentCapabilityRegistry(ledgerURL: directory.appendingPathComponent("r-agents.json"), now: { clock.now }),
            approvals: AgentApprovalGate(now: { clock.now }),
            audit: audit,
            now: { clock.now }
        )

        let decision = await coordinator.evaluate(MeshRecoveryRequest(
            taskID: "task-missing",
            leaseToken: "lease-token",
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            parameterDigest: MeshCrypto.sha256Hex("params")
        ))
        guard case let .refused(reason, _) = decision else {
            return XCTFail("a missing checkpoint must be refused, got \(decision)")
        }
        XCTAssertEqual(reason, .checkpointMissing)

        let entries = await audit.entriesSnapshot()
        XCTAssertEqual(entries.map(\.kind), [.recoveryRefused])
        XCTAssertTrue(entries[0].detail.contains("checkpointMissing"))
        let recoveryVerification = await audit.verify()
        XCTAssertEqual(recoveryVerification, .valid(count: 1))
    }
}
