import XCTest
@testable import PopopxMacNode

/// P3-01: node identity is the root of every later trust claim. These tests
/// attack the lifecycle (creation, rotation, revocation, recovery, failure
/// recording) and the on-disk key handling, not just the happy path.
final class NodeIdentityTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func ledgerURL(_ name: String = "mesh/identity.json") -> URL {
        base.appendingPathComponent(name)
    }

    private func keysDirectory() -> URL {
        base.appendingPathComponent("mesh/keys", isDirectory: true)
    }

    private func makeManager(ledger: URL? = nil) -> NodeIdentityManager {
        NodeIdentityManager(
            ledgerURL: ledger ?? ledgerURL(),
            keyDirectory: keysDirectory()
        )
    }

    func testEnsureIdentityCreatesEd25519KeyRingAndPersists() async throws {
        let manager = makeManager()
        let identity = try await manager.ensureIdentity(nodeID: "node-alpha-01")

        XCTAssertEqual(identity.nodeID, "node-alpha-01")
        XCTAssertEqual(identity.keyVersion, 1)
        XCTAssertTrue(identity.fingerprint.hasPrefix("ed25519:"))
        XCTAssertEqual(identity.fingerprint.count, "ed25519:".count + 32)
        XCTAssertNil(identity.revokedAt)

        // The seed is a 0600 32-byte file in a 0700 directory.
        let store = MeshKeyFileStore(directory: keysDirectory())
        let seedURL = store.seedURL(version: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: seedURL.path))
        let seed = try Data(contentsOf: seedURL)
        XCTAssertEqual(seed.count, 32)
        let seedAttrs = try FileManager.default.attributesOfItem(atPath: seedURL.path)
        XCTAssertEqual((seedAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: keysDirectory().path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // A second manager on the same ledger reads the same identity back.
        let reopened = makeManager()
        let reopenedIdentity = await reopened.current()
        let stored = try XCTUnwrap(reopenedIdentity)
        XCTAssertEqual(stored.nodeID, identity.nodeID)
        XCTAssertEqual(stored.publicKey, identity.publicKey)
        let keyRecordCount = await reopened.allKeyRecords().count
        XCTAssertEqual(keyRecordCount, 1)
    }

    func testEnsureIdentityIsIdempotentAndRefusesInvalidNodeIDs() async throws {
        let manager = makeManager()
        let first = try await manager.ensureIdentity(nodeID: "node-bravo-01")
        let second = try await manager.ensureIdentity(nodeID: "some-other-name")
        XCTAssertEqual(first.nodeID, second.nodeID, "an existing identity must win over the requested id")

        let fresh = makeManager(ledger: base.appendingPathComponent("mesh/identity2.json"))
        do {
            _ = try await fresh.ensureIdentity(nodeID: "UPPER")
            XCTFail("uppercase node ids must be refused")
        } catch let error as NodeIdentityError {
            guard case .invalidNodeID = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testSignedPayloadVerifiesAgainstTheActivePublicKey() async throws {
        let manager = makeManager()
        let identity = try await manager.ensureIdentity(nodeID: "node-charlie-01")
        let signature = try await manager.signPayload("hello-mesh")
        XCTAssertEqual(signature.keyVersion, 1)
        XCTAssertTrue(MeshCrypto.verify(
            body: "hello-mesh",
            signatureBase64URL: signature.signature,
            publicKeyBase64URL: identity.publicKey
        ))
        XCTAssertFalse(MeshCrypto.verify(
            body: "hello-mesg",
            signatureBase64URL: signature.signature,
            publicKeyBase64URL: identity.publicKey
        ), "a changed body must not verify")
    }

    func testRotationRetiresTheOldVersionEverywhere() async throws {
        let manager = makeManager()
        let original = try await manager.ensureIdentity(nodeID: "node-delta-01")
        let oldSignature = try await manager.signPayload("before-rotation")

        let rotated = try await manager.rotateKey()
        XCTAssertEqual(rotated.keyVersion, 2)
        XCTAssertNotEqual(rotated.publicKey, original.publicKey)

        let records = await manager.allKeyRecords()
        XCTAssertEqual(records.count, 2)
        XCTAssertNotNil(records.first { $0.version == 1 }?.retiredAt, "version 1 must be retired in the same write")
        XCTAssertNil(records.first { $0.version == 2 }?.retiredAt)

        // The retired seed file is gone, so the old key cannot sign again.
        let store = MeshKeyFileStore(directory: keysDirectory())
        XCTAssertFalse(store.seedExists(version: 1))
        XCTAssertTrue(store.seedExists(version: 2))

        // An old-version signature no longer verifies against the active key.
        XCTAssertFalse(MeshCrypto.verify(
            body: "before-rotation",
            signatureBase64URL: oldSignature.signature,
            publicKeyBase64URL: rotated.publicKey
        ))

        let reopened = makeManager()
        let reopenedVersion = await reopened.current()?.keyVersion
        XCTAssertEqual(reopenedVersion, 2, "rotation must persist across restart")
    }

    func testRotationRefusesToOverwriteAnExistingSeed() async throws {
        let manager = makeManager()
        _ = try await manager.ensureIdentity(nodeID: "node-echo-01")
        let store = MeshKeyFileStore(directory: keysDirectory())
        _ = try store.loadOrCreateSeed(version: 2)

        do {
            _ = try await manager.rotateKey()
            XCTFail("rotating onto an existing seed version must be refused")
        } catch let error as NodeIdentityError {
            guard case .keyVersionCollision(2) = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testMissingSeedIsARefusalNotASilentRegeneration() async throws {
        let manager = makeManager()
        let identity = try await manager.ensureIdentity(nodeID: "node-foxtrot-01")
        MeshKeyFileStore(directory: keysDirectory()).deleteSeed(version: identity.keyVersion)

        do {
            _ = try await manager.signPayload("needs-the-seed")
            XCTFail("signing without the stored seed must fail")
        } catch let error as NodeIdentityError {
            guard case .keyUnavailable(1) = error else { return XCTFail("unexpected error \(error)") }
        }
        let stillStored = await manager.current()?.publicKey
        XCTAssertEqual(stillStored, identity.publicKey, "the identity is not silently replaced")
    }

    func testRevocationIsStickyAndBlocksSigning() async throws {
        let manager = makeManager()
        _ = try await manager.ensureIdentity(nodeID: "node-golf-01")
        let revoked = try await manager.revokeIdentity()
        XCTAssertNotNil(revoked.revokedAt)
        let again = try await manager.revokeIdentity()
        XCTAssertEqual(again.revokedAt, revoked.revokedAt, "revocation is idempotent and sticky")

        do {
            _ = try await manager.signPayload("after-revocation")
            XCTFail("a revoked identity must not sign")
        } catch let error as NodeIdentityError {
            guard case .identityRevoked = error else { return XCTFail("unexpected error \(error)") }
        }

        do {
            _ = try await manager.rotateKey()
            XCTFail("a revoked identity must not rotate into fresh keys")
        } catch let error as NodeIdentityError {
            guard case .identityRevoked = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testReplacementIdentityRequiresRevocationAndContinuesVersioning() async throws {
        let manager = makeManager()
        _ = try await manager.ensureIdentity(nodeID: "node-hotel-01")

        do {
            _ = try await manager.replacementIdentity(newNodeID: "node-hotel-02")
            XCTFail("replacement before revocation must be refused")
        } catch let error as NodeIdentityError {
            guard case .recoveryRequiresRevocation = error else { return XCTFail("unexpected error \(error)") }
        }

        _ = try await manager.revokeIdentity()
        let replacement = try await manager.replacementIdentity(newNodeID: "node-hotel-02")
        XCTAssertEqual(replacement.nodeID, "node-hotel-02")
        XCTAssertEqual(replacement.keyVersion, 2, "recovery continues version numbers so stale pairings still fail")
        XCTAssertNil(replacement.revokedAt)
        let recoverySignature = try await manager.signPayload("post-recovery")
        XCTAssertTrue(MeshCrypto.verify(
            body: "post-recovery",
            signatureBase64URL: recoverySignature.signature,
            publicKeyBase64URL: replacement.publicKey
        ), "the replacement identity signs under the same manager")
    }

    func testVerificationFailuresAreBoundedAndPersisted() async throws {
        let manager = makeManager()
        _ = try await manager.ensureIdentity(nodeID: "node-india-01")
        for index in 0..<(NodeIdentityManager.failureLimit + 6) {
            try await manager.recordVerificationFailure(peerNodeID: "peer-x", detail: "forged signature #\(index)")
        }
        let failures = await manager.recordedFailures()
        XCTAssertEqual(failures.count, NodeIdentityManager.failureLimit)
        XCTAssertEqual(failures.last?.detail, "forged signature #\(NodeIdentityManager.failureLimit + 5)")

        let reopened = makeManager()
        let persistedFailures = await reopened.recordedFailures().count
        XCTAssertEqual(persistedFailures, NodeIdentityManager.failureLimit, "the trail survives restart")
    }

    func testMeshSignaturesDoNotSignAmbiguousBodies() {
        // Field escaping: a value containing a newline must not forge a second
        // field once the body is reconstructed.
        let body = MeshCrypto.signingBody([("a", "1\nb=2"), ("b", "3")])
        XCTAssertEqual(body, "a=1\\nb=2\nb=3")
        let colliding = MeshCrypto.signingBody([("a", "1\\nb=2")])
        XCTAssertNotEqual(body, colliding + "\nb=3")
    }
}
