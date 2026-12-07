import Foundation
import XCTest
@testable import PopopxMacNode

/// P3.1 (R-52): revocation and key-rotation propagation. Local revocation is
/// immediate; the wire notice is persisted before any send; "acknowledged" is
/// only recorded when the peer signed that it applied the change; an
/// unreachable peer leaves a visible propagation-incomplete count; a stale
/// pending notice is re-signed under the same noticeID; and the whole outbox
/// survives a restart.
final class MeshRevocationPropagationTests: XCTestCase {
    private var base: URL!
    private var clock: TestClock!

    private let nodeA = "rev-node-a"
    private let nodeB = "rev-node-b"
    private let toolID = "engine.shadow_cos.briefing"

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-revocation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: - Fixtures

    private struct RevNode {
        let dir: URL
        let leases: AgentLeaseManager
        let transport: SwitchableMeshTransport
        let runtime: MeshRuntime
    }

    private func makeNode(
        _ name: String,
        nodeID: String,
        dir overrideDir: URL? = nil,
        transportConnected: Bool = true
    ) async throws -> RevNode {
        let dir: URL
        if let overrideDir {
            dir = overrideDir
        } else {
            dir = base.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let clock = self.clock!
        let leases = AgentLeaseManager(
            ledgerURL: dir.appendingPathComponent("leases.json"),
            now: { clock.now }
        )
        let pipeline = AgentExecutionPipeline(
            capabilities: AgentCapabilityRegistry(ledgerURL: dir.appendingPathComponent("agents.json"), now: { clock.now }),
            tools: ToolRegistry(ledgerURL: dir.appendingPathComponent("tools.json")),
            approvals: AgentApprovalGate(now: { clock.now }),
            dedup: DeduplicationStore(ledgerURL: dir.appendingPathComponent("dedup.json"), now: { clock.now }),
            tasks: AgentTaskStore(ledgerURL: dir.appendingPathComponent("tasks.json")),
            leases: leases,
            scheduler: EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600),
            engineProvider: { _ in nil },
            waitGraceSeconds: 1,
            now: { clock.now }
        )
        let transport = SwitchableMeshTransport(connected: transportConnected)
        let paths = MeshRuntimePaths(
            identityLedger: dir.appendingPathComponent("mesh-identity.json"),
            keyDirectory: dir.appendingPathComponent("mesh-keys", isDirectory: true),
            pairingLedger: dir.appendingPathComponent("mesh-pairing.json"),
            registryLedger: dir.appendingPathComponent("mesh-registry.json"),
            dispatchLedger: dir.appendingPathComponent("mesh-dispatch.json"),
            auditLog: dir.appendingPathComponent("mesh-audit.json"),
            revocationOutbox: dir.appendingPathComponent("mesh-revocations.json")
        )
        let runtime = try await MeshRuntime.assemble(
            configuration: MeshRuntimeConfiguration(
                paths: paths,
                nodeID: nodeID,
                deviceID: "device-\(name)",
                platform: "macOS",
                initialMode: .trustedNodeManagement,
                offlineAfterSeconds: 90,
                responseGraceSeconds: 2,
                transport: transport
            ),
            leases: leases,
            pipeline: pipeline,
            now: { clock.now }
        )
        return RevNode(dir: dir, leases: leases, transport: transport, runtime: runtime)
    }

    private func pairingRecord(peerNodeID: String, identity: MeshNodeIdentity) -> PairingRecord {
        PairingRecord(
            peerNodeID: peerNodeID,
            peerPublicKey: identity.publicKey,
            peerKeyVersion: identity.keyVersion,
            peerFingerprint: identity.fingerprint,
            credentialID: "cred-\(UUID().uuidString)",
            role: .inbound,
            pairedAt: clock.now,
            revokedAt: nil,
            credentialExpiresAt: nil,
            revokedKeyVersions: []
        )
    }

    private func trustPeer(_ runtime: MeshRuntime, identity: NodeIdentityManager, nodeID: String) async throws {
        let currentValue = await identity.current()
        let current = try XCTUnwrap(currentValue)
        _ = try await runtime.registry.observe(
            nodeID: nodeID,
            deviceID: "device-peer",
            publicKey: current.publicKey,
            keyVersion: current.keyVersion,
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await runtime.registry.adoptPairing(
            pairing: pairingRecord(peerNodeID: nodeID, identity: current),
            deviceID: "device-peer",
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await runtime.registry.markTrusted(nodeID: nodeID, operator: "tester")
    }

    /// Two mutually trusted runtimes with transports wired in both directions.
    private func makePair() async throws -> (a: RevNode, b: RevNode) {
        let b = try await makeNode("node-b", nodeID: nodeB)
        let a = try await makeNode("node-a", nodeID: nodeA)
        await a.transport.wire(to: b.runtime)
        await b.transport.wire(to: a.runtime)
        try await trustPeer(a.runtime, identity: b.runtime.identity, nodeID: nodeB)
        try await trustPeer(b.runtime, identity: a.runtime.identity, nodeID: nodeA)
        try await a.runtime.start()
        try await b.runtime.start()
        return (a, b)
    }

    private func auditKinds(_ runtime: MeshRuntime) async -> [MeshAuditEventKind] {
        await runtime.audit.entriesSnapshot().map(\.kind)
    }

    // MARK: - Tests

    func testRevocationIsLocalFirstAndCompleteOnlyOnTheTargetsAck() async throws {
        let (a, b) = try await makePair()
        let report = try await a.runtime.control(MeshControlRequest(
            verb: "revoke-peer",
            operatorName: "tester",
            nodeID: nodeB,
            reason: "test revocation"
        ))
        // Local-first: the registry entry is revoked before any wire claim.
        let revokedRecord = await a.runtime.registry.record(nodeID: nodeB)
        XCTAssertEqual(revokedRecord?.trustStatus, .revoked)
        XCTAssertTrue(revokedRecord?.isRevoked == true)
        // The wired peer applied it and signed the acknowledgement, so the
        // outbox has nothing left pending — and the count is real, not assumed.
        XCTAssertEqual(report.revocationPending, 0)
        let pending = await a.runtime.revocationOutbox.propagationIncompleteCount()
        XCTAssertEqual(pending, 0)
        let aKinds = await auditKinds(a.runtime)
        XCTAssertTrue(aKinds.contains(.revocationIssued), "\(aKinds)")
        XCTAssertTrue(aKinds.contains(.revocationAcknowledged), "\(aKinds)")
        // The target's side is evidenced by its own audit chain, not by the
        // source's optimism.
        let bKinds = await auditKinds(b.runtime)
        XCTAssertTrue(bKinds.contains(.revocationApplied), "the target never recorded applying the notice: \(bKinds)")
    }

    func testAnUnreachableTargetLeavesPropagationIncompleteAndARetryCompletesIt() async throws {
        let (a, b) = try await makePair()
        await a.transport.setConnected(false)

        let report = try await a.runtime.control(MeshControlRequest(
            verb: "revoke-node",
            operatorName: "tester",
            nodeID: nodeB,
            reason: "while unreachable"
        ))
        XCTAssertEqual(report.revocationPending, 1, "an undelivered notice must stay visible")
        let status = await a.runtime.status()
        XCTAssertEqual(status.revocationPending, 1)
        // "Sent" is not "revoked": the target heard nothing yet.
        let bStillTrusts = await b.runtime.registry.record(nodeID: nodeA)
        XCTAssertEqual(bStillTrusts?.trustStatus, .trusted)

        await a.transport.setConnected(true)
        _ = try await a.runtime.control(MeshControlRequest(verb: "retry-revocations", operatorName: "tester"))
        let pendingAfter = await a.runtime.revocationOutbox.propagationIncompleteCount()
        XCTAssertEqual(pendingAfter, 0, "the retry over a live channel did not complete the propagation")
        // Now the target signed that it applied the change.
        let bKinds = await auditKinds(b.runtime)
        XCTAssertTrue(bKinds.contains(.revocationApplied), "\(bKinds)")
    }

    func testARevocationNoticeIsAppliedByTheTargetOnlyAfterSignatureValidation() async throws {
        let (a, b) = try await makePair()
        let notice = try await a.runtime.issueNotice(
            kind: .nodeRevoked,
            targetNodeID: nodeB,
            revokedNodeID: nodeB,
            leaseID: nil,
            keyVersion: nil,
            reason: "signed notice"
        )
        // Tamper with the first significant character of the signature — a
        // deterministic corruption the MAC cannot ignore.
        var tampered = notice
        let first = try XCTUnwrap(tampered.signature.signature.first)
        tampered.signature.signature = (first == "A" ? "B" : "A") + String(tampered.signature.signature.dropFirst())
        do {
            _ = try await b.runtime.handleRevocation(tampered)
            XCTFail("a tampered notice was applied")
        } catch let error as MeshRevocationValidationError {
            XCTAssertEqual(error, .badSignature)
        }
        // The control: the untampered notice is accepted and answered as applied.
        let acknowledgement = try await b.runtime.handleRevocation(notice)
        XCTAssertTrue(acknowledgement.applied, acknowledgement.detail)
        XCTAssertEqual(acknowledgement.targetNodeID, nodeB)
    }

    func testAKeyRotationNoticeSuspendsTheSenderOnceThePeerHasTheNewKey() async throws {
        let (a, b) = try await makePair()
        _ = try await a.runtime.control(MeshControlRequest(verb: "rotate-key", operatorName: "tester"))

        // Honest phase one: the notice is signed with the *new* key version,
        // and the peer still holds the old one — its validator refuses, the
        // notice stays pending, and the peer's trust is untouched. A rotation
        // is learned through re-pairing, never through an unverifiable notice.
        let stillPending = await a.runtime.revocationOutbox.propagationIncompleteCount()
        XCTAssertEqual(stillPending, 1, "a notice the peer cannot verify must stay pending")
        let bViewBefore = await b.runtime.registry.record(nodeID: nodeA)
        XCTAssertEqual(bViewBefore?.trustStatus, .trusted)
        XCTAssertEqual(bViewBefore?.keyVersion, 1)

        // Phase two: the peer re-pairs with the rotated key (the operator
        // confirmed it out of band), then the pending notice is retried.
        let rotatedValue = await a.runtime.identity.current()
        let rotated = try XCTUnwrap(rotatedValue)
        XCTAssertEqual(rotated.keyVersion, 2)
        _ = try await b.runtime.registry.adoptPairing(
            pairing: pairingRecord(peerNodeID: nodeA, identity: rotated),
            deviceID: "device-peer",
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await a.runtime.control(MeshControlRequest(verb: "retry-revocations", operatorName: "tester"))

        let bViewAfter = await b.runtime.registry.record(nodeID: nodeA)
        XCTAssertEqual(bViewAfter?.trustStatus, .suspended,
                       "the key-rotation notice did not suspend the sender at the peer")
        let pendingAfter = await a.runtime.revocationOutbox.propagationIncompleteCount()
        XCTAssertEqual(pendingAfter, 0)
        let bKinds = await auditKinds(b.runtime)
        XCTAssertTrue(bKinds.contains(.revocationApplied), "\(bKinds)")
    }

    func testTheOutboxSurvivesARestartAndReSignsAStaleNotice() async throws {
        let (a, b) = try await makePair()
        // Issue a remote-scope lease on A, then revoke it while B is unreachable.
        let lease = try await a.runtime.control(MeshControlRequest(
            verb: "issue-lease",
            operatorName: "tester",
            label: "restart probe",
            ttlSeconds: 3_600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            toolIDs: [toolID],
            capabilityVersion: 1,
            sourceNodeID: nodeA,
            targetNodeID: nodeB
        ))
        let leaseID = try XCTUnwrap(lease.leaseID)
        await a.transport.setConnected(false)
        _ = try await a.runtime.control(MeshControlRequest(
            verb: "revoke-lease",
            operatorName: "tester",
            leaseID: leaseID,
            reason: "restart probe revocation"
        ))
        let pendingBeforeRestart = await a.runtime.revocationOutbox.propagationIncompleteCount()
        XCTAssertEqual(pendingBeforeRestart, 1)

        // The notice goes stale on the shelf; a restart must recover the
        // pending record, re-sign it under the same noticeID and deliver.
        clock.now = clock.now.addingTimeInterval(200)
        await a.runtime.stop()
        let restarted = try await makeNode("node-a", nodeID: nodeA, dir: a.dir, transportConnected: true)
        await restarted.transport.wire(to: b.runtime)
        try await restarted.runtime.start()
        let pending = await restarted.runtime.revocationOutbox.propagationIncompleteCount()
        XCTAssertEqual(pending, 0, "the restarted runtime did not complete the pending propagation")
        let bKinds = await auditKinds(b.runtime)
        XCTAssertTrue(bKinds.contains(.revocationApplied), "the target never applied the re-signed notice: \(bKinds)")
        let restartedStatus = await restarted.runtime.status()
        XCTAssertTrue(restartedStatus.auditChainValid, "\(restartedStatus.warnings)")
        XCTAssertEqual(restartedStatus.revocationPending, 0)
    }
}
