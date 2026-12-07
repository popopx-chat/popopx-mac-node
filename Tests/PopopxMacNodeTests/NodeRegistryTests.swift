import XCTest
@testable import PopopxMacNode

/// P3-03: the registry is a projection of peers, never a trust factory.
/// Heartbeats must carry a signature by the paired key at the paired version;
/// liveness is an overlay that must never read as revocation.
final class NodeRegistryTests: XCTestCase {
    private var base: URL!
    private var clock: RegistryClock!

    private final class RegistryClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = RegistryClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeRegistry(offlineAfterSeconds: TimeInterval = 60, file: String = "nodes.json") -> NodeRegistry {
        let clock = self.clock!
        return NodeRegistry(
            ledgerURL: base.appendingPathComponent(file),
            offlineAfterSeconds: offlineAfterSeconds,
            now: { clock.now }
        )
    }

    private func makePeer(_ name: String, nodeID: String) async throws -> NodeIdentityManager {
        let directory = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clock = self.clock!
        let manager = NodeIdentityManager(
            ledgerURL: directory.appendingPathComponent("identity.json"),
            keyDirectory: directory.appendingPathComponent("keys", isDirectory: true),
            now: { clock.now }
        )
        _ = try await manager.ensureIdentity(nodeID: nodeID)
        return manager
    }

    private func pairingRecord(for identity: MeshNodeIdentity) -> PairingRecord {
        PairingRecord(
            peerNodeID: identity.nodeID,
            peerPublicKey: identity.publicKey,
            peerKeyVersion: identity.keyVersion,
            peerFingerprint: identity.fingerprint,
            credentialID: "credential-test",
            role: .inbound,
            pairedAt: clock.now,
            revokedAt: nil,
            credentialExpiresAt: nil,
            revokedKeyVersions: []
        )
    }

    private func makeHeartbeat(
        peer: NodeIdentityManager,
        nodeID: String,
        keyVersion: Int,
        sentAt: Date,
        load: NodeLoad = .idle,
        health: MeshNodeHealthState = .healthy,
        engines: [String] = ["edge_compute_mesh"],
        tools: [String] = []
    ) async throws -> NodeHeartbeat {
        var heartbeat = NodeHeartbeat(
            nodeID: nodeID,
            keyVersion: keyVersion,
            sentAt: sentAt,
            load: load,
            selfReportedHealth: health,
            engines: engines,
            tools: tools,
            signature: MeshSignature(keyVersion: keyVersion, signature: "placeholder")
        )
        heartbeat.signature = try await peer.signPayload(heartbeat.signingBody)
        return heartbeat
    }

    // MARK: Discovery

    func testObserveWritesDiscoveredAndNeverTrust() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())

        let record = try await registry.observe(
            nodeID: identity.nodeID,
            deviceID: identity.deviceID,
            publicKey: identity.publicKey,
            keyVersion: identity.keyVersion,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        XCTAssertEqual(record.trustStatus, .discovered)
        XCTAssertFalse(record.isTrusted)
        XCTAssertFalse(record.trustStatus.isExecutable, "discovery must never grant execution")

        // Re-observation of the same identity is harmless.
        let again = try await registry.observe(
            nodeID: identity.nodeID,
            deviceID: identity.deviceID,
            publicKey: identity.publicKey,
            keyVersion: identity.keyVersion,
            nodeVersion: "1.0.4",
            platform: "macOS"
        )
        XCTAssertEqual(again.trustStatus, .discovered)
    }

    func testDiscoveryRefusesSilentKeySwapOnAKnownNode() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.observe(
            nodeID: identity.nodeID,
            deviceID: identity.deviceID,
            publicKey: identity.publicKey,
            keyVersion: identity.keyVersion,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )

        do {
            _ = try await registry.observe(
                nodeID: identity.nodeID,
                deviceID: identity.deviceID,
                publicKey: MeshCrypto.base64URL(MeshCrypto.randomBytes(32)),
                keyVersion: identity.keyVersion,
                nodeVersion: "1.0.3",
                platform: "macOS"
            )
            XCTFail("discovery must never replace the key of a known node")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .identityChanged("peer-node-01"))
        }
    }

    // MARK: Trust lifecycle

    func testPairThenTrustIsTwoSeparateOperatorSteps() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())

        let paired = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        XCTAssertEqual(paired.trustStatus, .paired)
        XCTAssertFalse(paired.isTrusted, "pairing alone must not grant execution")

        do {
            _ = try await registry.markTrusted(nodeID: identity.nodeID, operator: "  ")
            XCTFail("trusting a node requires a named operator")
        } catch {
            // expected
        }

        let trusted = try await registry.markTrusted(nodeID: identity.nodeID, operator: "ops")
        XCTAssertEqual(trusted.trustStatus, .trusted)
        XCTAssertTrue(trusted.isTrusted)

        let suspended = try await registry.suspend(nodeID: identity.nodeID)
        XCTAssertEqual(suspended.trustStatus, .suspended)
        XCTAssertFalse(suspended.isTrusted)

        let restored = try await registry.markTrusted(nodeID: identity.nodeID, operator: "ops")
        XCTAssertEqual(restored.trustStatus, .trusted)
    }

    func testRevocationIsStickyForEveryLaterMutation() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )

        let revoked = try await registry.revokeNode(nodeID: identity.nodeID, reason: "test")
        XCTAssertTrue(revoked.isRevoked)
        XCTAssertEqual(revoked.trustStatus, .revoked)

        do {
            _ = try await registry.markTrusted(nodeID: identity.nodeID, operator: "ops")
            XCTFail("revocation must not be reversible")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .revokedNode(identity.nodeID))
        }

        do {
            _ = try await registry.observe(
                nodeID: identity.nodeID,
                deviceID: identity.deviceID,
                publicKey: identity.publicKey,
                keyVersion: identity.keyVersion,
                nodeVersion: "1.0.3",
                platform: "macOS"
            )
            XCTFail("a revoked node cannot re-enter through discovery")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .revokedNode(identity.nodeID))
        }

        let heartbeat = try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now)
        do {
            _ = try await registry.applyHeartbeat(heartbeat)
            XCTFail("a revoked node must not heartbeat back into the registry")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .revokedNode(identity.nodeID))
        }
        let rejections = await registry.heartbeatRejections()
        XCTAssertEqual(rejections.count, 1)
    }

    // MARK: Heartbeats

    func testSignedHeartbeatUpdatesLoadEnginesAndHealth() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )

        let heartbeat = try await makeHeartbeat(
            peer: peer,
            nodeID: identity.nodeID,
            keyVersion: identity.keyVersion,
            sentAt: clock.now,
            load: NodeLoad(activeTasks: 3, queuedTasks: 2),
            health: .degraded,
            engines: ["edge_compute_mesh", "shadow_cos"],
            tools: ["terminal"]
        )
        let updated = try await registry.applyHeartbeat(heartbeat)
        XCTAssertEqual(updated.load, NodeLoad(activeTasks: 3, queuedTasks: 2))
        XCTAssertEqual(updated.health, .degraded)
        XCTAssertEqual(updated.engines, ["edge_compute_mesh", "shadow_cos"])
        XCTAssertEqual(updated.tools, ["terminal"])
        XCTAssertEqual(updated.lastSeenAt, heartbeat.sentAt)
    }

    func testForgedHeartbeatIsCountedAndIgnored() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let forger = try await makePeer("forger", nodeID: "forger-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )

        let forged = try await makeHeartbeat(
            peer: forger,
            nodeID: identity.nodeID,
            keyVersion: identity.keyVersion,
            sentAt: clock.now,
            load: NodeLoad(activeTasks: 99, queuedTasks: 99),
            health: .healthy
        )
        do {
            _ = try await registry.applyHeartbeat(forged)
            XCTFail("a heartbeat signed by another key must be refused")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .heartbeatRejected("heartbeat signature invalid"))
        }

        // A signature over a *different* body is equally useless.
        var mutated = try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now)
        mutated.load = NodeLoad(activeTasks: 5, queuedTasks: 1)
        do {
            _ = try await registry.applyHeartbeat(mutated)
            XCTFail("mutating a signed body must invalidate the signature")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .heartbeatRejected("heartbeat signature invalid"))
        }

        let record = try unwrapAwait(await registry.record(nodeID: identity.nodeID))
        XCTAssertEqual(record.load, .idle, "refused heartbeats never mutate the record")
        let rejections = await registry.heartbeatRejections()
        XCTAssertEqual(rejections.count, 2)
    }

    func testUnpairedAndUnknownNodesCannotHeartbeat() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())

        let heartbeat = try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now)
        do {
            _ = try await registry.applyHeartbeat(heartbeat)
            XCTFail("an unknown node cannot heartbeat")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .unknownNode(identity.nodeID))
        }

        _ = try await registry.observe(
            nodeID: identity.nodeID,
            deviceID: identity.deviceID,
            publicKey: identity.publicKey,
            keyVersion: identity.keyVersion,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        do {
            _ = try await registry.applyHeartbeat(heartbeat)
            XCTFail("a discovered-only node cannot heartbeat into a paired state")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .heartbeatRejected("node \(identity.nodeID) is not paired"))
        }
    }

    func testHeartbeatAtAnUnpairedKeyVersionIsAnIdentityChange() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )

        let rotatedVersion = try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: 2, sentAt: clock.now)
        do {
            _ = try await registry.applyHeartbeat(rotatedVersion)
            XCTFail("the registry must never follow a key version it did not pair")
        } catch let error as NodeRegistryError {
            XCTAssertEqual(error, .identityChanged(identity.nodeID))
        }
    }

    // MARK: Liveness overlay

    func testOfflineIsALivenessOverlayRestoredByASignedHeartbeat() async throws {
        let registry = makeRegistry(offlineAfterSeconds: 60)
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        _ = try await registry.markTrusted(nodeID: identity.nodeID, operator: "ops")
        _ = try await registry.applyHeartbeat(try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now))

        clock.advance(61)
        let changed = try await registry.refreshAvailability()
        XCTAssertEqual(changed.count, 1)
        let offline = try unwrapAwait(await registry.record(nodeID: identity.nodeID))
        XCTAssertEqual(offline.trustStatus, .offline)
        XCTAssertEqual(offline.health, .offline)
        XCTAssertEqual(offline.trustBeforeOffline, .trusted)
        XCTAssertFalse(offline.isRevoked, "silence is an availability event, not revocation")

        let recovered = try await registry.applyHeartbeat(
            try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now)
        )
        XCTAssertEqual(recovered.trustStatus, .trusted, "a signed heartbeat restores exactly the prior trust")
        XCTAssertNil(recovered.trustBeforeOffline)
        XCTAssertEqual(recovered.health, .healthy)
    }

    func testOfflineSweepSkipsDiscoveredAndRevokedRecords() async throws {
        let registry = makeRegistry(offlineAfterSeconds: 60)
        let discoveredPeer = try await makePeer("discovered", nodeID: "discovered-node-01")
        let revokedPeer = try await makePeer("revoked", nodeID: "revoked-node-01")
        let discoveredIdentity = try unwrapAwait(await discoveredPeer.current())
        let revokedIdentity = try unwrapAwait(await revokedPeer.current())

        _ = try await registry.observe(
            nodeID: discoveredIdentity.nodeID,
            deviceID: discoveredIdentity.deviceID,
            publicKey: discoveredIdentity.publicKey,
            keyVersion: discoveredIdentity.keyVersion,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: revokedIdentity),
            deviceID: revokedIdentity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        _ = try await registry.revokeNode(nodeID: revokedIdentity.nodeID, reason: "test")

        clock.advance(3_600)
        let changed = try await registry.refreshAvailability()
        XCTAssertTrue(changed.isEmpty)
        let discovered = try unwrapAwait(await registry.record(nodeID: discoveredIdentity.nodeID))
        XCTAssertEqual(discovered.trustStatus, .discovered)
        let revoked = try unwrapAwait(await registry.record(nodeID: revokedIdentity.nodeID))
        XCTAssertEqual(revoked.trustStatus, .revoked)
    }

    func testStaleHeartbeatNeverMovesLastSeenBackwards() async throws {
        let registry = makeRegistry()
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        let fresh = try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now)
        _ = try await registry.applyHeartbeat(fresh)

        let staleSentAt = clock.now.addingTimeInterval(-30)
        let stale = try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: staleSentAt)
        let updated = try await registry.applyHeartbeat(stale)
        XCTAssertEqual(updated.lastSeenAt, fresh.sentAt, "lastSeenAt is monotonic even for an older signed heartbeat")
    }

    // MARK: Persistence

    func testRecordsSurviveRestart() async throws {
        let peer = try await makePeer("peer", nodeID: "peer-node-01")
        let identity = try unwrapAwait(await peer.current())
        let registry = makeRegistry()
        _ = try await registry.adoptPairing(
            pairing: pairingRecord(for: identity),
            deviceID: identity.deviceID,
            nodeVersion: "1.0.3",
            platform: "macOS"
        )
        _ = try await registry.markTrusted(nodeID: identity.nodeID, operator: "ops")
        _ = try await registry.applyHeartbeat(
            try await makeHeartbeat(peer: peer, nodeID: identity.nodeID, keyVersion: identity.keyVersion, sentAt: clock.now, engines: ["shadow_cos"])
        )

        let reopened = makeRegistry()
        let record = try unwrapAwait(await reopened.record(nodeID: identity.nodeID))
        XCTAssertEqual(record.trustStatus, .trusted)
        XCTAssertEqual(record.engines, ["shadow_cos"])
        XCTAssertEqual(record.keyVersion, identity.keyVersion)
        let trusted = await reopened.trustedRecords()
        XCTAssertEqual(trusted.map(\.nodeID), [identity.nodeID])
    }
}
