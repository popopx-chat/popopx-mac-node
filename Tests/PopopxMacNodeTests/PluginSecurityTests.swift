import XCTest
@testable import PopopxMacNode

/// P2-06: plugins can be registered and verified as metadata, but execution is
/// always refused in this build — registration must never read as “runnable”.
final class PluginSecurityTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private var ledgerURL: URL { directory.appendingPathComponent("plugins.json") }

    private func makePlugin(
        id: String = "popopx.camera-bridge",
        trust: PluginTrustLevel = .untrusted
    ) -> PluginRecord {
        PluginRecord(
            id: id,
            name: "Camera bridge",
            version: "1.0.0",
            trustLevel: trust,
            artifactReference: "sha256:0123456789abcdef",
            declaredEngines: [EngineKind.phantomSentinel.rawValue],
            declaredTools: [],
            declaredOperations: ["engine.invoke"],
            registeredAt: Date.distantPast,
            verifiedAt: nil,
            verifiedBy: nil,
            revokedAt: nil
        )
    }

    func testRegistrationStoresMetadataAndAudits() async throws {
        let registry = PluginRegistry(ledgerURL: ledgerURL)
        let stored = try await registry.register(makePlugin())
        XCTAssertEqual(stored.trustLevel, .untrusted)
        XCTAssertNil(stored.verifiedAt)

        let reopened = PluginRegistry(ledgerURL: ledgerURL)
        let restored = await reopened.plugin("popopx.camera-bridge")
        XCTAssertEqual(restored?.name, "Camera bridge")
        let audit = await reopened.auditEvents(limit: 10)
        XCTAssertEqual(audit.map(\.verb), ["register"])
        XCTAssertTrue(audit.first?.detail.contains("blocked") ?? false)
    }

    func testBuiltInAndMalformedPluginsAreRefused() async throws {
        let registry = PluginRegistry(ledgerURL: ledgerURL)

        do {
            _ = try await registry.register(makePlugin(trust: .builtIn))
            XCTFail("built-in plugins cannot arrive through the registration API")
        } catch let error as PluginRegistryError {
            guard case .invalidPlugin = error else {
                return XCTFail("expected invalidPlugin, got \(error)")
            }
        }

        var badVersion = makePlugin(id: "popopx.bad-version")
        badVersion.version = "1.0"
        do {
            _ = try await registry.register(badVersion)
            XCTFail("a non-semver plugin version must be refused")
        } catch let error as PluginRegistryError {
            guard case .invalidPlugin = error else {
                return XCTFail("expected invalidPlugin, got \(error)")
            }
        }

        _ = try await registry.register(makePlugin())
        do {
            _ = try await registry.register(makePlugin())
            XCTFail("a duplicate plugin id must be refused")
        } catch let error as PluginRegistryError {
            XCTAssertEqual(error, .duplicatePlugin("popopx.camera-bridge"))
        }
    }

    func testVerificationRequiresAnOperatorAndDoesNotEnableExecution() async throws {
        let registry = PluginRegistry(ledgerURL: ledgerURL)
        _ = try await registry.register(makePlugin())

        do {
            _ = try await registry.verify(id: "popopx.camera-bridge", verifiedBy: "  ")
            XCTFail("verification without a named operator must be refused")
        } catch let error as PluginRegistryError {
            guard case .invalidTrustTransition = error else {
                return XCTFail("expected invalidTrustTransition, got \(error)")
            }
        }

        let verified = try await registry.verify(id: "popopx.camera-bridge", verifiedBy: "owner")
        XCTAssertEqual(verified.trustLevel, .verified)
        XCTAssertEqual(verified.verifiedBy, "owner")
        let verdict = await registry.executionVerdict(pluginID: "popopx.camera-bridge")
        guard case let .refused(reason) = verdict else {
            return XCTFail("verification must not enable execution")
        }
        XCTAssertTrue(reason.contains("BLOCKED"), reason)
        XCTAssertFalse(verdict.isAllowed)
    }

    func testExecutionIsRefusedForEveryTrustLevel() async throws {
        let registry = PluginRegistry(ledgerURL: ledgerURL)
        _ = try await registry.register(makePlugin(id: "popopx.untrusted-one"))
        _ = try await registry.register(makePlugin(id: "popopx.verified-one"))
        _ = try await registry.verify(id: "popopx.verified-one", verifiedBy: "owner")

        for id in ["popopx.untrusted-one", "popopx.verified-one", "popopx.never-registered"] {
            let verdict = await registry.executionVerdict(pluginID: id)
            guard case let .refused(reason) = verdict else {
                return XCTFail("\(id) must be refused, got \(verdict)")
            }
            XCTAssertFalse(verdict.isAllowed)
            XCTAssertTrue(reason.contains("BLOCKED") || reason.contains("revoked"), reason)
        }
    }

    func testRevocationIsStickyAndRefusesExecution() async throws {
        let registry = PluginRegistry(ledgerURL: ledgerURL)
        _ = try await registry.register(makePlugin())
        let revoked = try await registry.revoke(id: "popopx.camera-bridge")
        XCTAssertTrue(revoked.isRevoked)

        let verdict = await registry.executionVerdict(pluginID: "popopx.camera-bridge")
        guard case let .refused(reason) = verdict else {
            return XCTFail("a revoked plugin must be refused")
        }
        XCTAssertTrue(reason.contains("revoked"), reason)

        do {
            _ = try await registry.register(makePlugin())
            XCTFail("a revoked plugin id stays dead")
        } catch let error as PluginRegistryError {
            XCTAssertEqual(error, .revokedPlugin("popopx.camera-bridge"))
        }

        let reopened = PluginRegistry(ledgerURL: ledgerURL)
        let restored = await reopened.plugin("popopx.camera-bridge")
        XCTAssertTrue(restored?.isRevoked ?? false)
        let audit = await reopened.auditEvents(limit: 10)
        XCTAssertEqual(audit.map(\.verb), ["register", "revoke"])
    }
}
