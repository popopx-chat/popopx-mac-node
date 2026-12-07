import CryptoKit
import XCTest
@testable import PopopxMacNode

/// P3-10: the health snapshot is the operator's honest mirror — mode, peer
/// trust breakdown, dispatch-state distribution, and the age of the oldest
/// indeterminate record (the number that matters when answers stop coming).
final class NodeHealthTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NodeHealthTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func begin(_ ledger: MeshTaskLedger, requestID: String) async throws {
        try await ledger.begin(
            requestID: requestID,
            taskID: "task-\(requestID)",
            sourceNodeID: "source-node-01",
            targetNodeID: "target-node-02",
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capabilityVersion: 1,
            toolID: "engine.shadow_cos.briefing",
            engineID: EngineKind.shadowCos.rawValue,
            idempotencyKey: nil,
            inputDigest: MeshCrypto.sha256Hex(requestID),
            timeoutSeconds: 120,
            maxOutputBytes: 262_144,
            deadlineAt: clock.now.addingTimeInterval(120)
        )
    }

    func testTheSnapshotCountsEveryLedgerStateAndDating() async throws {
        let clock = self.clock!
        let ledger = MeshTaskLedger(
            ledgerURL: directory.appendingPathComponent("dispatches.json"),
            now: { clock.now }
        )
        try await begin(ledger, requestID: "rtask-queued")
        try await begin(ledger, requestID: "rtask-dispatched")
        try await ledger.markDispatched(requestID: "rtask-dispatched")
        try await begin(ledger, requestID: "rtask-indeterminate")
        try await ledger.markDispatched(requestID: "rtask-indeterminate")
        try await ledger.markIndeterminate(requestID: "rtask-indeterminate", detail: "transport died")
        let indeterminateAt = clock.now
        clock.now = clock.now.addingTimeInterval(30)
        try await begin(ledger, requestID: "rtask-succeeded")
        try await ledger.markDispatched(requestID: "rtask-succeeded")
        try await ledger.complete(requestID: "rtask-succeeded", state: .succeeded, resultDigest: "d", errorCode: nil, detail: "")
        clock.now = clock.now.addingTimeInterval(30)
        try await begin(ledger, requestID: "rtask-cancelled")
        _ = try await ledger.cancel(requestID: "rtask-cancelled")

        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry.json"),
            now: { clock.now }
        )
        let collector = MeshHealthCollector(
            registry: registry,
            modeGate: MeshModeGate(),
            ledger: ledger,
            now: { clock.now }
        )
        let snapshot = await collector.snapshot()
        XCTAssertEqual(snapshot.mode, .discoveryOnly)
        XCTAssertEqual(snapshot.ledger.total, 5)
        XCTAssertEqual(snapshot.ledger.queued, 1)
        XCTAssertEqual(snapshot.ledger.dispatched, 1)
        XCTAssertEqual(snapshot.ledger.indeterminate, 1)
        XCTAssertEqual(snapshot.ledger.succeeded, 1)
        XCTAssertEqual(snapshot.ledger.cancelled, 1)
        XCTAssertEqual(snapshot.ledger.resolvedCount, 2)
        XCTAssertEqual(snapshot.ledger.oldestIndeterminateAt, indeterminateAt)
        XCTAssertNil(snapshot.nodeID, "no identity was wired, so the snapshot says so rather than inventing one")
    }

    func testNodeCountsDistinguishTrustOnlineAndRevocation() async throws {
        let clock = self.clock!
        let identity = NodeIdentityManager(
            ledgerURL: directory.appendingPathComponent("identity.json"),
            keyDirectory: directory.appendingPathComponent("keys", isDirectory: true),
            now: { clock.now }
        )
        let identityNow = try await identity.ensureIdentity(nodeID: "source-node-01")
        XCTAssertEqual(identityNow.nodeID, "source-node-01")

        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry.json"),
            now: { clock.now }
        )
        let trustedIdentity = NodeIdentityManager(
            ledgerURL: directory.appendingPathComponent("trusted/identity.json"),
            keyDirectory: directory.appendingPathComponent("trusted/keys", isDirectory: true),
            now: { clock.now }
        )
        let trustedNow = try await trustedIdentity.ensureIdentity(nodeID: "node-trusted")
        let randomKey = Curve25519.Signing.PrivateKey()
        let randomPublicKey = MeshCrypto.base64URL(randomKey.publicKey.rawRepresentation)

        _ = try await registry.observe(nodeID: "node-trusted", deviceID: "d-1", publicKey: trustedNow.publicKey, keyVersion: trustedNow.keyVersion, nodeVersion: "1.0.0", platform: "macOS")
        _ = try await registry.adoptPairing(
            pairing: PairingRecord(
                peerNodeID: "node-trusted",
                peerPublicKey: trustedNow.publicKey,
                peerKeyVersion: trustedNow.keyVersion,
                peerFingerprint: trustedNow.fingerprint,
                credentialID: "cred-\(UUID().uuidString)",
                role: .inbound,
                pairedAt: clock.now,
                revokedAt: nil,
                credentialExpiresAt: nil,
                revokedKeyVersions: []
            ),
            deviceID: "d-1",
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await registry.markTrusted(nodeID: "node-trusted", operator: "elliot")
        _ = try await registry.observe(nodeID: "node-seen", deviceID: "d-2", publicKey: randomPublicKey, keyVersion: 1, nodeVersion: "1.0.0", platform: "macOS")
        _ = try await registry.observe(nodeID: "node-revoked", deviceID: "d-3", publicKey: randomPublicKey, keyVersion: 1, nodeVersion: "1.0.0", platform: "macOS")
        _ = try await registry.revokeNode(nodeID: "node-revoked", reason: "retired")

        // A signed heartbeat is what makes a node "online": unknown or offline
        // states must not be counted as reachable.
        var heartbeat = NodeHeartbeat(
            nodeID: "node-trusted",
            keyVersion: trustedNow.keyVersion,
            sentAt: clock.now,
            load: .idle,
            selfReportedHealth: .healthy,
            engines: [EngineKind.shadowCos.rawValue],
            tools: [],
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
        heartbeat.signature = try await trustedIdentity.signPayload(heartbeat.signingBody)
        _ = try await registry.applyHeartbeat(heartbeat)

        let modeGate = MeshModeGate()
        try await modeGate.setMode(.trustedNodeManagement, operator: "elliot", acknowledgement: MeshModeGate.trustedAcknowledgement)
        try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)

        let ledger = MeshTaskLedger(
            ledgerURL: directory.appendingPathComponent("dispatches.json"),
            now: { clock.now }
        )
        let collector = MeshHealthCollector(
            identity: identity,
            registry: registry,
            modeGate: modeGate,
            ledger: ledger,
            now: { clock.now }
        )
        let snapshot = await collector.snapshot()
        XCTAssertEqual(snapshot.nodeID, "source-node-01")
        XCTAssertEqual(snapshot.mode, .controlledRemoteExecution)
        XCTAssertEqual(snapshot.nodes.total, 3)
        XCTAssertEqual(snapshot.nodes.trusted, 1)
        XCTAssertEqual(snapshot.nodes.online, 1, "only the heartbeat-healthy node is online")
        XCTAssertEqual(snapshot.nodes.revoked, 1)
        XCTAssertTrue(snapshot.warnings.isEmpty)
    }
}
