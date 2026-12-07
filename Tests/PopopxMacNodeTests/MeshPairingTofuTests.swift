import XCTest
@testable import PopopxMacNode

/// P3.1 (R-50): the pairing TOFU fix. The guest completes a pairing only with
/// the host fingerprint its operator actually saw; a substituted challenge key
/// is refused before the credential is even checked; an expired challenge is
/// dead; and a post-rotation pairing carries the new key version — the
/// confirmation, never the first connection, is what makes the peer trusted.
final class MeshPairingTofuTests: XCTestCase {
    private var base: URL!
    private var clock: TestClock!

    private final class TestNode {
        let identity: NodeIdentityManager
        let gate: MeshModeGate
        let pairing: NodePairingManager
        init(identity: NodeIdentityManager, gate: MeshModeGate, pairing: NodePairingManager) {
            self.identity = identity
            self.gate = gate
            self.pairing = pairing
        }
    }

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-tofu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeNode(_ name: String, nodeID: String) async throws -> TestNode {
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clock = self.clock!
        let identity = NodeIdentityManager(
            ledgerURL: dir.appendingPathComponent("identity.json"),
            keyDirectory: dir.appendingPathComponent("keys", isDirectory: true),
            now: { clock.now }
        )
        _ = try await identity.ensureIdentity(nodeID: nodeID)
        let gate = MeshModeGate()
        try await gate.setMode(.trustedNodeManagement, operator: "ops", acknowledgement: MeshModeGate.trustedAcknowledgement)
        let pairing = NodePairingManager(
            ledgerURL: dir.appendingPathComponent("pairing.json"),
            identityManager: identity,
            modeGate: gate,
            now: { clock.now }
        )
        return TestNode(identity: identity, gate: gate, pairing: pairing)
    }

    /// The full protocol up to (but excluding) the guest's accept, which is
    /// the step every test below attacks.
    private func prepareAcceptance(
        guest: TestNode,
        host: TestNode
    ) async throws -> (request: PairingRequest, challenge: PairingChallenge, credential: NodeCredential) {
        let hostValue = await host.identity.current()
        let hostID = try XCTUnwrap(hostValue).nodeID
        let request = try await guest.pairing.makeRequest(targetNodeID: hostID)
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)
        try await host.pairing.submitProof(proof)
        let fingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: request.publicKey)
        let credential = try await host.pairing.approve(
            requestID: request.requestID,
            operator: "ops",
            fingerprintSeen: fingerprint
        )
        return (request, challenge, credential)
    }

    func testTheGuestRefusesAHostFingerprintTheOperatorWasNotShown() async throws {
        let guest = try await makeNode("guest", nodeID: "tofu-guest")
        let host = try await makeNode("host", nodeID: "tofu-host")
        let prepared = try await prepareAcceptance(guest: guest, host: host)

        do {
            _ = try await guest.pairing.accept(
                credential: prepared.credential,
                for: prepared.request,
                challenge: prepared.challenge,
                confirmingHostFingerprint: "ed25519:00000000000000000000000000000000"
            )
            XCTFail("a pairing completed against a fingerprint the operator never saw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .hostFingerprintMismatch)
        }
        let stored = await guest.pairing.pairingRecord(peerNodeID: "tofu-host")
        XCTAssertNil(stored, "a refused pairing must leave no record behind")

        // Control: the same materials with the operator-confirmed fingerprint
        // do complete — the refusal above was about the confirmation, not the
        // protocol being broken.
        let record = try await guest.pairing.accept(
            credential: prepared.credential,
            for: prepared.request,
            challenge: prepared.challenge,
            confirmingHostFingerprint: prepared.challenge.targetFingerprint
        )
        XCTAssertEqual(record.peerNodeID, "tofu-host")
        XCTAssertEqual(record.peerFingerprint, prepared.challenge.targetFingerprint)
    }

    func testAChallengeKeySubstitutedInFlightIsRefused() async throws {
        let guest = try await makeNode("guest", nodeID: "tofu-guest")
        let host = try await makeNode("host", nodeID: "tofu-host")
        let attacker = try await makeNode("attacker", nodeID: "tofu-attacker")
        let prepared = try await prepareAcceptance(guest: guest, host: host)

        let attackerValue = await attacker.identity.current()
        let attackerIdentity = try XCTUnwrap(attackerValue)
        var substituted = prepared.challenge
        // MITM: the challenge now carries the attacker's key while claiming to
        // answer the same request. The stored fingerprint no longer matches.
        substituted.targetPublicKey = attackerIdentity.publicKey

        do {
            _ = try await guest.pairing.accept(
                credential: prepared.credential,
                for: prepared.request,
                challenge: substituted,
                confirmingHostFingerprint: substituted.targetFingerprint
            )
            XCTFail("a challenge with a swapped key was accepted")
        } catch let error as PairingError {
            guard case .credentialInvalid = error else {
                return XCTFail("unexpected refusal \(error)")
            }
        }
        let stored = await guest.pairing.pairingRecord(peerNodeID: "tofu-host")
        XCTAssertNil(stored)
    }

    func testTheChallengeExpires() async throws {
        let guest = try await makeNode("guest", nodeID: "tofu-guest")
        let host = try await makeNode("host", nodeID: "tofu-host")
        let prepared = try await prepareAcceptance(guest: guest, host: host)

        clock.now = prepared.challenge.expiresAt.addingTimeInterval(1)
        do {
            _ = try await guest.pairing.accept(
                credential: prepared.credential,
                for: prepared.request,
                challenge: prepared.challenge,
                confirmingHostFingerprint: prepared.challenge.targetFingerprint
            )
            XCTFail("an expired challenge completed a pairing")
        } catch let error as PairingError {
            XCTAssertEqual(error, .expired(prepared.challenge.expiresAt))
        }
    }

    func testAFreshPairingAfterRotationCarriesTheNewKeyVersion() async throws {
        let guest = try await makeNode("guest", nodeID: "tofu-guest")
        let host = try await makeNode("host", nodeID: "tofu-host")

        let rotated = try await host.identity.rotateKey()
        XCTAssertEqual(rotated.keyVersion, 2)

        let prepared = try await prepareAcceptance(guest: guest, host: host)
        // The challenge carries the *new* key version: a rotation is learned
        // through a fresh operator-confirmed pairing, not silently.
        XCTAssertEqual(prepared.challenge.targetKeyVersion, 2)
        XCTAssertEqual(prepared.challenge.targetFingerprint, rotated.fingerprint)
        let record = try await guest.pairing.accept(
            credential: prepared.credential,
            for: prepared.request,
            challenge: prepared.challenge,
            confirmingHostFingerprint: rotated.fingerprint
        )
        XCTAssertEqual(record.peerKeyVersion, 2)
        XCTAssertEqual(record.peerPublicKey, rotated.publicKey)
    }
}
