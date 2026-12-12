import XCTest
@testable import PopopxMacNode

/// Sprint 3 ③: the zero-trust decision point refuses tampered, expired,
/// replayed and revoked-device credentials, and refuses by default.
final class ZeroTrustDecisionPointTests: XCTestCase {
    private let device = "device-1"
    private let taskID = "exec-42"

    private final class ManualClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date = Date(timeIntervalSince1970: 2_000_000)) { self.now = now }
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-zero-trust-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makePolicy() -> ZeroTrustPolicy {
        ZeroTrustPolicy(rules: [
            ZeroTrustRule(
                deviceID: device,
                operations: ["solo.plan", "solo.render_video", "solo.normalize_audio"],
                resourcePrefixes: ["workspace", "clip/"]
            )
        ])
    }

    private func makePoint(
        ledgerURL: URL? = nil,
        clock: ManualClock = ManualClock(),
        policy: ZeroTrustPolicy? = nil
    ) -> ZeroTrustDecisionPoint {
        ZeroTrustDecisionPoint(
            ledgerURL: ledgerURL,
            signer: ZeroTrustSigner(key: Data(repeating: 0x42, count: 32)),
            policy: policy ?? makePolicy(),
            clock: { clock.now }
        )
    }

    // MARK: Policy

    func testEmptyPolicyDeniesEverything() async {
        let point = makePoint(policy: .denyAll)
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("an empty policy must deny")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .policyDenied("no rule admits solo.plan on workspace"))
        }
    }

    func testUnknownDeviceOperationAndResourceAreDenied() async {
        let point = makePoint()
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: "intruder", operation: "solo.plan", resource: "workspace")
            XCTFail("an unknown device must be denied")
        } catch {
            guard let refusal = error as? ZeroTrustRefusal, case .policyDenied = refusal else {
                return XCTFail("unexpected \(error)")
            }
        }
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "shell_exec", resource: "workspace")
            XCTFail("an unlisted operation must be denied")
        } catch {
            guard let refusal = error as? ZeroTrustRefusal, case .policyDenied = refusal else {
                return XCTFail("unexpected \(error)")
            }
        }
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "/etc/passwd")
            XCTFail("an off-prefix resource must be denied")
        } catch {
            guard let refusal = error as? ZeroTrustRefusal, case .policyDenied = refusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testResourcePrefixRespectsComponentBoundaries() async throws {
        let point = makePoint()
        _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace/a.mp4")
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace2/a.mp4")
            XCTFail("a sibling sharing the literal prefix must not match")
        } catch {
            guard let refusal = error as? ZeroTrustRefusal, case .policyDenied = refusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testWildcardResourcePrefixAdmitsAnyResourceButNotAnyOperation() async {
        let policy = ZeroTrustPolicy(rules: [
            ZeroTrustRule(deviceID: device, operations: ["solo.plan"], resourcePrefixes: ["*"])
        ])
        let point = makePoint(policy: policy)
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "clip.mp3")
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "/any/where")
        } catch {
            XCTFail("a wildcard resource prefix must admit any resource: \(error)")
        }
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "shell_exec", resource: "clip.mp3")
            XCTFail("a wildcard resource prefix must not widen the operation list")
        } catch {
            guard let refusal = error as? ZeroTrustRefusal, case .policyDenied = refusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    // MARK: One-time redemption

    func testRedeemSucceedsOnceAndReplayIsRefused() async throws {
        let point = makePoint()
        let credential = try await point.authorize(
            taskID: taskID, deviceID: device, operation: "solo.render_video", resource: "clip/intro.mp4")
        let grant = try await point.redeem(
            credential, taskID: taskID, deviceID: device, operation: "solo.render_video", resource: "clip/intro.mp4")
        XCTAssertEqual(grant.nonce, credential.nonce)
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.render_video", resource: "clip/intro.mp4")
            XCTFail("a redeemed credential must never redeem twice")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .replayed(credential.nonce))
        }
    }

    func testReplayIsRefusedAcrossARestart() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("zero-trust.json")
        let first = makePoint(ledgerURL: url)
        let credential = try await first.authorize(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        _ = try await first.redeem(
            credential, taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")

        let clock = ManualClock()
        let second = makePoint(ledgerURL: url, clock: clock)
        do {
            _ = try await second.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("the persisted nonce ledger must survive a restart")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .replayed(credential.nonce))
        }
    }

    // MARK: Tamper / binding

    func testTamperedCredentialIsRefused() async throws {
        let point = makePoint()
        var credential = try await point.authorize(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        credential.operation = "solo.render_video"
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.render_video", resource: "workspace")
            XCTFail("editing a signed field must invalidate the HMAC")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .tampered)
        }
    }

    func testBindingMismatchIsRefused() async throws {
        let point = makePoint()
        let credential = try await point.authorize(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.normalize_audio", resource: "workspace")
            XCTFail("a credential is bound to its operation")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .bindingMismatch("operation"))
        }
    }

    // MARK: Clock

    func testExpiredCredentialIsRefused() async throws {
        let clock = ManualClock()
        let point = makePoint(clock: clock)
        let credential = try await point.authorize(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        clock.now = clock.now.addingTimeInterval(121)
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("an expired credential must be refused")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .expired)
        }
    }

    func testFutureIssuedCredentialIsRefused() async throws {
        let clock = ManualClock()
        let point = makePoint(clock: clock)
        let signer = ZeroTrustSigner(key: Data(repeating: 0x42, count: 32))
        let issued = clock.now.addingTimeInterval(60)
        let expiry = clock.now.addingTimeInterval(120)
        let body = ZeroTrustSigner.body(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace",
            nonce: "nonce-future", issuedAt: issued, expiresAt: expiry
        )
        let credential = ZeroTrustCredential(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace",
            nonce: "nonce-future", issuedAt: issued, expiresAt: expiry,
            signature: signer.signature(for: body)
        )
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("a credential from the future must be refused")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .notYetValid)
        }
    }

    // MARK: Revocation

    func testRevokedDeviceCannotAuthorize() async throws {
        let point = makePoint()
        try await point.revoke(deviceID: device)
        do {
            _ = try await point.authorize(taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("a revoked device must be denied")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .deviceRevoked(device))
        }
    }

    func testRevocationBetweenAuthorizeAndRedeemRefuses() async throws {
        let point = makePoint()
        let credential = try await point.authorize(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        try await point.revoke(deviceID: device)
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("revocation must beat a minted credential")
        } catch {
            XCTAssertEqual(error as? ZeroTrustRefusal, .deviceRevoked(device))
        }
    }

    func testRevocationPersistsAcrossRestart() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("zero-trust.json")
        let first = makePoint(ledgerURL: url)
        try await first.revoke(deviceID: device)
        let second = makePoint(ledgerURL: url)
        let revoked = await second.isRevoked(device)
        XCTAssertTrue(revoked)
    }

    // MARK: Fail closed on an unusable ledger

    func testReadOnlyLedgerRefusesRedemption() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("zero-trust.json")
        let future = """
        {"schema_version": 99, "saved_at": \(Int(Date().timeIntervalSince1970)), "payload": {"revokedDevices": [], "nonces": []}}
        """
        try Data(future.utf8).write(to: url)
        let point = makePoint(ledgerURL: url)
        let credential = try await point.authorize(
            taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
        do {
            _ = try await point.redeem(
                credential, taskID: taskID, deviceID: device, operation: "solo.plan", resource: "workspace")
            XCTFail("without a writable nonce ledger the PDP must fail closed")
        } catch {
            guard let refusal = error as? ZeroTrustRefusal, case .ledgerUnavailable = refusal else {
                return XCTFail("unexpected \(error)")
            }
        }
    }
}
