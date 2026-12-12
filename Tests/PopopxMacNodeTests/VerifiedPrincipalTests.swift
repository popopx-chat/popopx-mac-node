import XCTest
import CryptoKit
@testable import PopopxMacNode

/// Phase 1(b): `VerifiedExecutionPrincipal` can only be minted by the
/// registry — a signed challenge proves the pairing key, capabilities are
/// filtered through the live device admission, sessions expire, and a
/// persisted revocation invalidates a live session at the next validation.
final class VerifiedPrincipalTests: XCTestCase {
    private actor DeviceDirectory {
        let deviceID: String
        let publicKey: String
        let capabilities: Set<String>
        private var revoked = false

        init(deviceID: String, publicKey: String, capabilities: Set<String>) {
            self.deviceID = deviceID
            self.publicKey = publicKey
            self.capabilities = capabilities
        }

        func setRevoked(_ value: Bool) { revoked = value }

        func device(_ key: String) -> VerifiedDevice? {
            guard key == publicKey else { return nil }
            return VerifiedDevice(
                deviceID: deviceID,
                publicKeyBase64URL: publicKey,
                admittedCapabilities: capabilities,
                revoked: revoked
            )
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: Date

        init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.now = start
        }

        var current: Date {
            lock.lock()
            defer { lock.unlock() }
            return now
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            now = now.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private struct Fixture {
        let key: Curve25519.Signing.PrivateKey
        let publicKey: String
        let directory: DeviceDirectory
        let registry: VerifiedPrincipalRegistry
        let clock: TestClock
    }

    private func makeFixture(
        capabilities: Set<String> = ["solo.plan", "solo.render_video"],
        operatorCapabilities: Set<String>? = nil
    ) -> Fixture {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        let directory = DeviceDirectory(deviceID: "device-1", publicKey: publicKey, capabilities: capabilities)
        let clock = TestClock()
        let registry = VerifiedPrincipalRegistry(
            deviceProvider: { key in await directory.device(key) },
            clock: { clock.current },
            operatorCapabilities: operatorCapabilities
        )
        return Fixture(key: key, publicKey: publicKey, directory: directory, registry: registry, clock: clock)
    }

    private func mint(
        _ fixture: Fixture,
        capabilities: Set<String>,
        signingKey: Curve25519.Signing.PrivateKey? = nil
    ) async throws -> VerifiedPrincipalSession {
        let challenge = try await fixture.registry.beginChallenge(publicKeyBase64URL: fixture.publicKey)
        let signer = signingKey ?? fixture.key
        let signature = try signer.signature(for: Data(challenge.signingBody.utf8))
        return try await fixture.registry.mint(
            publicKeyBase64URL: fixture.publicKey,
            challenge: challenge,
            signatureBase64URL: MeshCrypto.base64URL(signature),
            capabilities: capabilities
        )
    }

    // MARK: Mint

    func testMintedPrincipalCarriesVerifiedFields() async throws {
        let fixture = makeFixture()
        let session = try await mint(fixture, capabilities: ["solo.plan", "solo.render_video"])
        let principal = session.principal
        XCTAssertEqual(principal.deviceID, "device-1")
        XCTAssertEqual(principal.publicKeyFingerprint, MeshCrypto.fingerprint(publicKeyBase64URL: fixture.publicKey))
        XCTAssertEqual(principal.pairingStatus, .paired)
        XCTAssertEqual(principal.assurance, .signedChallenge)
        XCTAssertEqual(principal.allowedCapabilities, ["solo.plan", "solo.render_video"])
    }

    func testForgedSignatureIsRefusedAndTheChallengeIsConsumed() async throws {
        let fixture = makeFixture()
        let attacker = Curve25519.Signing.PrivateKey()
        let challenge = try await fixture.registry.beginChallenge(publicKeyBase64URL: fixture.publicKey)
        let forged = try attacker.signature(for: Data(challenge.signingBody.utf8))
        do {
            _ = try await fixture.registry.mint(
                publicKeyBase64URL: fixture.publicKey,
                challenge: challenge,
                signatureBase64URL: MeshCrypto.base64URL(forged),
                capabilities: ["solo.plan"]
            )
            XCTFail("a forged proof must be refused")
        } catch {
            XCTAssertEqual(error as? PrincipalRefusal, .invalidProof)
        }
        // One-shot regardless of the outcome: the held challenge is gone.
        let good = try fixture.key.signature(for: Data(challenge.signingBody.utf8))
        do {
            _ = try await fixture.registry.mint(
                publicKeyBase64URL: fixture.publicKey,
                challenge: challenge,
                signatureBase64URL: MeshCrypto.base64URL(good),
                capabilities: ["solo.plan"]
            )
            XCTFail("a consumed challenge must not mint")
        } catch {
            guard case .challengeUnknown = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testExpiredChallengeIsRefused() async throws {
        let fixture = makeFixture()
        let challenge = try await fixture.registry.beginChallenge(publicKeyBase64URL: fixture.publicKey)
        let signature = try fixture.key.signature(for: Data(challenge.signingBody.utf8))
        fixture.clock.advance(120)
        do {
            _ = try await fixture.registry.mint(
                publicKeyBase64URL: fixture.publicKey,
                challenge: challenge,
                signatureBase64URL: MeshCrypto.base64URL(signature),
                capabilities: ["solo.plan"]
            )
            XCTFail("an expired challenge must be refused")
        } catch {
            XCTAssertEqual(error as? PrincipalRefusal, .challengeExpired)
        }
    }

    func testUnknownDeviceIsRefusedAtChallenge() async throws {
        let fixture = makeFixture()
        do {
            _ = try await fixture.registry.beginChallenge(publicKeyBase64URL: "not-a-paired-key")
            XCTFail("an unpaired key must be refused")
        } catch {
            guard case .unknownDevice = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testRevokedDeviceIsRefusedAtChallenge() async throws {
        let fixture = makeFixture()
        await fixture.directory.setRevoked(true)
        do {
            _ = try await fixture.registry.beginChallenge(publicKeyBase64URL: fixture.publicKey)
            XCTFail("a revoked device must be refused")
        } catch {
            guard case .deviceRevoked = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testCapabilityEscalationIsRefusedAtMint() async throws {
        let fixture = makeFixture(capabilities: ["solo.plan"])
        do {
            _ = try await mint(fixture, capabilities: ["solo.plan", "engine.chrono_ark.seal"])
            XCTFail("a capability beyond the admission must be refused")
        } catch {
            guard case .capabilityNotGranted = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    // MARK: Validate

    func testSessionExpiryIsEnforced() async throws {
        let fixture = makeFixture()
        let session = try await mint(fixture, capabilities: ["solo.plan"])
        try await session.validate(capability: "solo.plan")
        fixture.clock.advance(VerifiedPrincipalRegistry.defaultSessionTTL + 1)
        do {
            _ = try await session.validate(capability: "solo.plan")
            XCTFail("an expired session must be refused")
        } catch {
            XCTAssertEqual(error as? PrincipalRefusal, .sessionExpired)
        }
        // Expiry drops the session entirely.
        do {
            _ = try await session.validate()
            XCTFail("a dropped session must be unknown")
        } catch {
            guard case .sessionUnknown = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testPersistedRevocationInvalidatesALiveSession() async throws {
        let fixture = makeFixture()
        let session = try await mint(fixture, capabilities: ["solo.plan"])
        try await session.validate(capability: "solo.plan")

        await fixture.directory.setRevoked(true)
        do {
            _ = try await session.validate(capability: "solo.plan")
            XCTFail("a live session must be invalidated by a persisted revocation")
        } catch {
            guard case .deviceRevoked = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
        let remaining = await fixture.registry.sessionCount()
        XCTAssertEqual(remaining, 0, "the revoked session is dropped, not merely refused")
    }

    func testUngrantedCapabilityIsRefusedAtValidation() async throws {
        let fixture = makeFixture()
        let session = try await mint(fixture, capabilities: ["solo.plan"])
        do {
            _ = try await session.validate(capability: "solo.render_video")
            XCTFail("an ungranted capability must be refused")
        } catch {
            guard case .capabilityNotGranted = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    // MARK: Channel and operator sessions

    func testChannelSessionDerivesCapabilitiesFromTheProvider() async throws {
        let fixture = makeFixture(capabilities: ["engine.phantom_sentinel.lockdown", "solo.plan"])
        let session = try await fixture.registry.mintChannelSession(publicKeyBase64URL: fixture.publicKey)
        XCTAssertEqual(session.principal.assurance, .phoneChannel)
        XCTAssertEqual(
            session.principal.allowedCapabilities,
            ["engine.phantom_sentinel.lockdown", "solo.plan"]
        )
    }

    func testOperatorSessionsAreDisabledByDefault() async throws {
        let fixture = makeFixture()
        do {
            _ = try await fixture.registry.mintOperatorSession(capabilities: ["engine.shadow_cos.briefing"])
            XCTFail("operator sessions must be opt-in at construction")
        } catch {
            XCTAssertEqual(error as? PrincipalRefusal, .operatorSessionsDisabled)
        }
    }

    func testOperatorSessionRespectsItsCeiling() async throws {
        let fixture = makeFixture(operatorCapabilities: ["engine.shadow_cos.briefing"])
        let session = try await fixture.registry.mintOperatorSession(capabilities: ["engine.shadow_cos.briefing"])
        XCTAssertEqual(session.principal.assurance, .operatorLoopback)
        XCTAssertEqual(session.principal.deviceID, "operator-console")
        do {
            _ = try await fixture.registry.mintOperatorSession(capabilities: ["engine.chrono_ark.seal"])
            XCTFail("a capability beyond the operator ceiling must be refused")
        } catch {
            guard case .capabilityNotGranted = error as? PrincipalRefusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }
}
