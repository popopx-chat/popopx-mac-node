import XCTest
@testable import PopopxMacNode

/// P3-02: two fully independent nodes pair in-process with real Ed25519
/// envelopes. The tests attack the protocol: replay, expiry, MITM key
/// substitution, revoked peers, and tampered credentials.
final class NodePairingTests: XCTestCase {
    private var base: URL!
    private var clock: PairingClock!

    private final class PairingClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private struct TestNode {
        let dir: URL
        let identity: NodeIdentityManager
        let gate: MeshModeGate
        let pairing: NodePairingManager
    }

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-pairing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = PairingClock(Date(timeIntervalSince1970: 1_800_000_000))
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
        let pairing = NodePairingManager(
            ledgerURL: dir.appendingPathComponent("pairing.json"),
            identityManager: identity,
            modeGate: gate,
            now: { clock.now }
        )
        return TestNode(dir: dir, identity: identity, gate: gate, pairing: pairing)
    }

    private func makePair(_ guest: TestNode, _ host: TestNode) async throws {
        try await guest.gate.setMode(.trustedNodeManagement, operator: "ops", acknowledgement: MeshModeGate.trustedAcknowledgement)
        try await host.gate.setMode(.trustedNodeManagement, operator: "ops", acknowledgement: MeshModeGate.trustedAcknowledgement)
    }

    private func nodeID(of node: TestNode) async -> String {
        await node.identity.current()?.nodeID ?? ""
    }

    @discardableResult
    private func completePairing(
        from guest: TestNode,
        to host: TestNode,
        operatorName: String = "ops"
    ) async throws -> (request: PairingRequest, challenge: PairingChallenge, credential: NodeCredential, record: PairingRecord) {
        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)
        try await host.pairing.submitProof(proof)
        let fingerprint = MeshCrypto.fingerprint(publicKeyBase64URL: request.publicKey)
        let credential = try await host.pairing.approve(requestID: request.requestID, operator: operatorName, fingerprintSeen: fingerprint)
        // R-50: the guest's accept carries the host fingerprint the operator
        // read off the host; the pair is only completed when both sides saw
        // the same value.
        let record = try await guest.pairing.accept(
            credential: credential,
            for: request,
            challenge: challenge,
            confirmingHostFingerprint: challenge.targetFingerprint
        )
        return (request, challenge, credential, record)
    }

    // MARK: Mode gating

    func testPairingIsRefusedInDiscoveryOnlyMode() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")

        do {
            _ = try await guest.pairing.makeRequest(targetNodeID: "host-node-01")
            XCTFail("Mode 1 must not mint pairing requests")
        } catch let error as MeshModeError {
            XCTAssertEqual(error, .modeDenied(required: .trustedNodeManagement, current: .discoveryOnly))
        }

        let request = PairingRequest(
            requestID: "pair-\(UUID().uuidString)",
            sourceNodeID: "guest-node-01",
            targetNodeID: "host-node-01",
            sourceDeviceID: "device",
            publicKey: "unused",
            keyVersion: 1,
            nonce: "nonce",
            issuedAt: clock.now,
            expiresAt: clock.now.addingTimeInterval(60)
        )
        do {
            _ = try await host.pairing.receiveRequest(request)
            XCTFail("Mode 1 must not accept pairing requests")
        } catch let error as MeshModeError {
            XCTAssertEqual(error, .modeDenied(required: .trustedNodeManagement, current: .discoveryOnly))
        }
    }

    func testDowngradingMidSessionBlocksApproval() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)
        try await host.pairing.submitProof(proof)

        try await host.gate.setMode(.discoveryOnly, operator: "ops")
        do {
            _ = try await host.pairing.approve(
                requestID: request.requestID,
                operator: "ops",
                fingerprintSeen: MeshCrypto.fingerprint(publicKeyBase64URL: request.publicKey)
            )
            XCTFail("approval must consult the current mode")
        } catch let error as MeshModeError {
            XCTAssertEqual(error, .modeDenied(required: .trustedNodeManagement, current: .discoveryOnly))
        }
    }

    // MARK: Happy path

    func testFullPairingBothSidesRecordTheSamePeer() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let result = try await completePairing(from: guest, to: host)

        let currentHostIdentity = await host.identity.current()
        let hostIdentity = try XCTUnwrap(currentHostIdentity)
        XCTAssertEqual(result.record.peerNodeID, hostIdentity.nodeID)
        XCTAssertEqual(result.record.peerPublicKey, hostIdentity.publicKey)
        XCTAssertEqual(result.record.peerFingerprint, hostIdentity.fingerprint)
        XCTAssertEqual(result.record.role, .outbound)
        XCTAssertEqual(result.record.peerKeyVersion, 1)
        XCTAssertFalse(result.record.isRevoked)

        let storedHostRecord = await host.pairing.pairingRecord(peerNodeID: "guest-node-01")
        let hostRecord = try XCTUnwrap(storedHostRecord)
        XCTAssertEqual(hostRecord.role, .inbound)
        XCTAssertEqual(hostRecord.peerFingerprint, MeshCrypto.fingerprint(publicKeyBase64URL: result.request.publicKey))

        let guestSeesPairing = await guest.pairing.isPaired(peerNodeID: "host-node-01")
        let hostSeesPairing = await host.pairing.isPaired(peerNodeID: "guest-node-01")
        XCTAssertTrue(guestSeesPairing)
        XCTAssertTrue(hostSeesPairing)

        // The credential is signed by the host and verifies offline.
        XCTAssertTrue(MeshCrypto.verify(
            body: result.credential.bindingBody,
            signatureBase64URL: result.credential.signature,
            publicKeyBase64URL: hostIdentity.publicKey
        ))
        XCTAssertEqual(result.credential.targetKeyVersion, hostIdentity.keyVersion)
    }

    func testApprovalRequiresAVerifiedProofFirst() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        _ = try await host.pairing.receiveRequest(request)

        do {
            _ = try await host.pairing.approve(
                requestID: request.requestID,
                operator: "ops",
                fingerprintSeen: MeshCrypto.fingerprint(publicKeyBase64URL: request.publicKey)
            )
            XCTFail("approval before proof verification must be refused")
        } catch let error as PairingError {
            XCTAssertEqual(error, .approvalRequired)
        }
    }

    func testFingerprintMismatchRefusesThePairing() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)
        try await host.pairing.submitProof(proof)

        let wrongFingerprint = await host.identity.current()?.fingerprint ?? "wrong"
        do {
            _ = try await host.pairing.approve(
                requestID: request.requestID,
                operator: "ops",
                fingerprintSeen: wrongFingerprint
            )
            XCTFail("a fingerprint the operator did not literally confirm must be refused")
        } catch let error as PairingError {
            XCTAssertEqual(error, .fingerprintMismatch)
        }
    }

    // MARK: MITM / tampering

    func testMITMSubstitutedKeyCannotPassTheFingerprintGate() async throws {
        // An attacker replays a challenge meant for the victim's request but
        // proves possession of its own key; the human confirms the *victim's*
        // fingerprint, so approval dies even though the proof is valid.
        let victim = try await makeNode("victim", nodeID: "victim-node-01")
        let attacker = try await makeNode("attacker", nodeID: "attacker-node-02")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(attacker, host)
        try await makePair(victim, host)

        let victimRequest = try await victim.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let victimChallenge = try await host.pairing.receiveRequest(victimRequest)

        // The attacker's own request runs to a valid proof on the same host.
        let attackerRequest = try await attacker.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let attackerChallenge = try await host.pairing.receiveRequest(attackerRequest)
        let attackerProof = try await attacker.pairing.answer(challenge: attackerChallenge, for: attackerRequest)
        try await host.pairing.submitProof(attackerProof)

        do {
            _ = try await host.pairing.approve(
                requestID: attackerRequest.requestID,
                operator: "ops",
                fingerprintSeen: MeshCrypto.fingerprint(publicKeyBase64URL: victimRequest.publicKey)
            )
            XCTFail("a substituted key must not pass the victim's fingerprint confirmation")
        } catch let error as PairingError {
            XCTAssertEqual(error, .fingerprintMismatch)
        }
        _ = victimChallenge
    }

    func testProofSignedByTheWrongKeyIsRefused() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let impostor = try await makeNode("impostor", nodeID: "impostor-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)
        try await makePair(impostor, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)

        // The impostor signs the guest's challenge nonce with its own key.
        let forged = PairingProof(
            requestID: request.requestID,
            challengeNonce: challenge.challengeNonce,
            signature: try await impostor.identity.signPayload(MeshCrypto.signingBody([
                ("pairing-proof.v1", request.requestID),
                ("challengeNonce", challenge.challengeNonce),
                ("source", "guest-node-01"),
            ]))
        )
        do {
            try await host.pairing.submitProof(forged)
            XCTFail("a proof must verify against the key in the request")
        } catch let error as PairingError {
            XCTAssertEqual(error, .proofInvalid)
        }
    }

    func testEvidenceMustMatchTheChallengeNonceAndVersion() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let realProof = try await guest.pairing.answer(challenge: challenge, for: request)

        let wrongNonce = PairingProof(requestID: realProof.requestID, challengeNonce: "0" + realProof.challengeNonce, signature: realProof.signature)
        do {
            try await host.pairing.submitProof(wrongNonce)
            XCTFail("a proof bound to another nonce must be refused")
        } catch let error as PairingError {
            XCTAssertEqual(error, .proofInvalid)
        }

        // A challenge minted for a different request cannot be answered.
        let otherRequest = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        do {
            _ = try await guest.pairing.answer(challenge: challenge, for: otherRequest)
            XCTFail("a challenge must answer exactly the request it was minted for")
        } catch let error as PairingError {
            guard case .credentialInvalid = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testTamperedCredentialIsRefusedByTheGuest() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)
        try await host.pairing.submitProof(proof)
        let credential = try await host.pairing.approve(
            requestID: request.requestID,
            operator: "ops",
            fingerprintSeen: MeshCrypto.fingerprint(publicKeyBase64URL: request.publicKey)
        )

        var tampered = credential
        tampered.targetNodeID = "some-other-host"
        do {
            _ = try await guest.pairing.accept(
                credential: tampered,
                for: request,
                challenge: challenge,
                confirmingHostFingerprint: challenge.targetFingerprint
            )
            XCTFail("a credential naming another pair must be refused")
        } catch let error as PairingError {
            guard case .credentialInvalid = error else { return XCTFail("unexpected error \(error)") }
        }

        var reSignedByNobody = credential
        reSignedByNobody.signature = MeshCrypto.base64URL(MeshCrypto.randomBytes(64))
        do {
            _ = try await guest.pairing.accept(
                credential: reSignedByNobody,
                for: request,
                challenge: challenge,
                confirmingHostFingerprint: challenge.targetFingerprint
            )
            XCTFail("a credential with a garbage signature must be refused")
        } catch let error as PairingError {
            guard case .credentialInvalid = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    // MARK: Replay / expiry / duplicates

    func testDuplicateStartWhileSessionLiveIsDistinguishedFromReplay() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        _ = try await host.pairing.receiveRequest(request)
        do {
            _ = try await host.pairing.receiveRequest(request)
            XCTFail("a second start of a live session must be refused")
        } catch let error as PairingError {
            XCTAssertEqual(error, .duplicateRequest(request.requestID))
        }
    }

    func testApprovedRequestCannotBeReplayedEvenAcrossRestart() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let result = try await completePairing(from: guest, to: host)

        let restarted = NodePairingManager(
            ledgerURL: host.dir.appendingPathComponent("pairing.json"),
            identityManager: host.identity,
            modeGate: host.gate,
            now: { self.clock.now }
        )
        let restartedSeesPairing = await restarted.isPaired(peerNodeID: "guest-node-01")
        XCTAssertTrue(restartedSeesPairing, "the record survives restart")
        do {
            _ = try await restarted.receiveRequest(result.request)
            XCTFail("a consumed request id must be refused after restart")
        } catch let error as PairingError {
            XCTAssertEqual(error, .replayRefused(result.request.requestID))
        }
    }

    func testExpiredRequestIsRefused() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)
        let currentGuestIdentity = await guest.identity.current()
        let guestIdentity = try XCTUnwrap(currentGuestIdentity)

        let stale = PairingRequest(
            requestID: "pair-\(UUID().uuidString)",
            sourceNodeID: guestIdentity.nodeID,
            targetNodeID: await nodeID(of: host),
            sourceDeviceID: guestIdentity.deviceID,
            publicKey: guestIdentity.publicKey,
            keyVersion: guestIdentity.keyVersion,
            nonce: MeshCrypto.randomToken(),
            issuedAt: clock.now.addingTimeInterval(-600),
            expiresAt: clock.now.addingTimeInterval(-1)
        )
        do {
            _ = try await host.pairing.receiveRequest(stale)
            XCTFail("an expired pairing request must be refused")
        } catch let error as PairingError {
            guard case .expired = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testProofAfterChallengeExpiryIsRefused() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)

        clock.advance(PairingProtocol.sessionTTLSeconds + 1)
        do {
            try await host.pairing.submitProof(proof)
            XCTFail("a proof after the session window must be refused")
        } catch let error as PairingError {
            guard case .expired = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testDeniedRequestConsumesTheID() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        let request = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        let challenge = try await host.pairing.receiveRequest(request)
        let proof = try await guest.pairing.answer(challenge: challenge, for: request)
        try await host.pairing.submitProof(proof)

        _ = try await host.pairing.deny(requestID: request.requestID, operator: "ops")
        do {
            _ = try await host.pairing.approve(requestID: request.requestID, operator: "ops", fingerprintSeen: MeshCrypto.fingerprint(publicKeyBase64URL: request.publicKey))
            XCTFail("a denied request cannot be approved")
        } catch let error as PairingError {
            XCTAssertEqual(error, .unknownSession(request.requestID))
        }
        do {
            _ = try await host.pairing.receiveRequest(request)
            XCTFail("a denied request id is consumed")
        } catch let error as PairingError {
            XCTAssertEqual(error, .replayRefused(request.requestID))
        }
        let deniedRecord = await host.pairing.pairingRecord(peerNodeID: "guest-node-01")
        XCTAssertNil(deniedRecord)
    }

    // MARK: Revocation and re-pairing

    func testRevokedPeerMustRotateBeforeRePairingAndOldKeyNeverReturns() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)

        try await completePairing(from: guest, to: host)
        let revokedCandidate = try await host.pairing.revokePeer(peerNodeID: "guest-node-01")
        let revoked = try XCTUnwrap(revokedCandidate)
        XCTAssertTrue(revoked.isRevoked)
        XCTAssertTrue(revoked.revokedKeyVersions.contains(1))
        let stillPairedAfterRevoke = await host.pairing.isPaired(peerNodeID: "guest-node-01")
        XCTAssertFalse(stillPairedAfterRevoke)

        // Same key, new request id: still refused — revocation is sticky.
        let staleRequest = try await guest.pairing.makeRequest(targetNodeID: await nodeID(of: host))
        do {
            _ = try await host.pairing.receiveRequest(staleRequest)
            XCTFail("a revoked key must not re-pair")
        } catch let error as PairingError {
            XCTAssertEqual(error, .peerRevoked("guest-node-01"))
        }

        // Rotation to a fresh key version opens exactly one path back.
        _ = try await guest.identity.rotateKey()
        let result = try await completePairing(from: guest, to: host)
        XCTAssertEqual(result.record.peerKeyVersion, 1, "the guest's outbound record names the host's (unrotated) key version")
        let repairedCandidate = await host.pairing.pairingRecord(peerNodeID: "guest-node-01")
        let record = try XCTUnwrap(repairedCandidate)
        XCTAssertEqual(record.peerKeyVersion, 2)
        XCTAssertFalse(record.isRevoked)
        XCTAssertTrue(record.revokedKeyVersions.contains(1), "version 1 stays burned")
        let pairedAfterRepair = await host.pairing.isPaired(peerNodeID: "guest-node-01")
        XCTAssertTrue(pairedAfterRepair)
    }

    func testStaleKeyVersionAgainstAnActivePairingIsRefused() async throws {
        let guest = try await makeNode("guest", nodeID: "guest-node-01")
        let host = try await makeNode("host", nodeID: "host-node-01")
        try await makePair(guest, host)
        try await completePairing(from: guest, to: host)

        // The guest rotates and re-pairs, so the host's record moves to v2.
        _ = try await guest.identity.rotateKey()
        try await completePairing(from: guest, to: host)

        let guestIdentity = try unwrapAwait(await guest.identity.current())
        let stale = PairingRequest(
            requestID: "pair-\(UUID().uuidString)",
            sourceNodeID: guestIdentity.nodeID,
            targetNodeID: await nodeID(of: host),
            sourceDeviceID: guestIdentity.deviceID,
            publicKey: guestIdentity.publicKey,
            keyVersion: 1,
            nonce: MeshCrypto.randomToken(),
            issuedAt: clock.now,
            expiresAt: clock.now.addingTimeInterval(60)
        )
        do {
            _ = try await host.pairing.receiveRequest(stale)
            XCTFail("a lower key version must not shadow the paired version")
        } catch let error as PairingError {
            XCTAssertEqual(error, .staleKeyVersion(offered: 1, current: 2))
        }
    }
}
