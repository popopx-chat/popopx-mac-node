import XCTest
@testable import PopopxMacNode

/// P2-05: the integration contract is versioned, compatibility-checked, and
/// registered integrations survive restarts without being invalidated by a
/// newer registration.
final class IntegrationVersioningTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IntegrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private var ledgerURL: URL { directory.appendingPathComponent("integrations.json") }

    private let host120 = ContractVersion(major: 1, minor: 2, patch: 0)

    private func makeContract(
        id: String = "popopx.hub-connector",
        version: String = "1.0.0",
        minimumHost: String = "1.0.0",
        maximumHost: String? = nil
    ) -> IntegrationContract {
        IntegrationContract(
            id: id,
            name: "Hub connector",
            version: ContractVersion(version)!,
            compatibility: ContractCompatibility(
                minimumHostVersion: ContractVersion(minimumHost)!,
                maximumHostVersion: maximumHost.flatMap(ContractVersion.init)
            ),
            requiredOperations: ["engine.invoke"],
            allowedEngines: [EngineKind.shadowCos.rawValue],
            budget: IntegrationBudget(maxRunsPerHour: 60, maxRuntimeSeconds: 120, maxPayloadBytes: 64 * 1024),
            timeoutSeconds: 30,
            errorModel: ["denied", "timeout"],
            healthCheckPath: "/healthz"
        )
    }

    private func makeRegistry() -> IntegrationRegistry {
        IntegrationRegistry(ledgerURL: ledgerURL, hostVersion: host120)
    }

    func testRegistrationPersistsAndIsAudited() async throws {
        let registry = makeRegistry()
        let stored = try await registry.register(makeContract())
        XCTAssertEqual(stored.version.description, "1.0.0")
        XCTAssertNotNil(stored.registeredAt)

        let reopened = makeRegistry()
        let restored = await reopened.contract("popopx.hub-connector")
        XCTAssertEqual(restored?.name, "Hub connector")
        XCTAssertEqual(restored?.version.description, "1.0.0")
        let audit = await reopened.auditEvents(limit: 10)
        XCTAssertEqual(audit.map(\.verb), ["register"])
        XCTAssertEqual(audit.first?.outcome, "ok")
    }

    func testOlderContractsStayRegisteredWhenANewerVersionArrives() async throws {
        let registry = makeRegistry()
        _ = try await registry.register(makeContract(version: "1.0.0"))
        _ = try await registry.register(makeContract(version: "1.1.0"))

        let latest = await registry.contract("popopx.hub-connector")
        XCTAssertEqual(latest?.version.description, "1.1.0", "the newest compatible contract is live")
        let history = await registry.versionHistory("popopx.hub-connector")
        XCTAssertEqual(history.map(\.version.description), ["1.0.0", "1.1.0"], "the old contract remains on record")

        let checker = IntegrationCompatibilityChecker(hostVersion: host120)
        XCTAssertEqual(checker.check(makeContract(version: "1.0.0")), .compatible)
        let active = await registry.activeContracts()
        XCTAssertEqual(active.map(\.version.description), ["1.1.0"])
    }

    func testIncompatibleVersionsAreRefused() async throws {
        let registry = makeRegistry()

        do {
            _ = try await registry.register(makeContract(version: "2.0.0"))
            XCTFail("a different contract major must be refused")
        } catch let error as IntegrationContractError {
            guard case let .incompatibleVersion(_, detail) = error else {
                return XCTFail("expected incompatibleVersion, got \(error)")
            }
            XCTAssertTrue(detail.contains("major"), detail)
        }

        do {
            _ = try await registry.register(makeContract(version: "1.5.0"))
            XCTFail("a contract newer than the host must be refused")
        } catch let error as IntegrationContractError {
            guard case let .incompatibleVersion(_, detail) = error else {
                return XCTFail("expected incompatibleVersion, got \(error)")
            }
            XCTAssertTrue(detail.contains("newer than host"), detail)
        }

        do {
            _ = try await registry.register(makeContract(version: "1.2.0", minimumHost: "2.0.0"))
            XCTFail("a contract whose window excludes the host must be refused")
        } catch let error as IntegrationContractError {
            guard case let .incompatibleVersion(_, detail) = error else {
                return XCTFail("expected incompatibleVersion, got \(error)")
            }
            XCTAssertTrue(detail.contains("does not include host"), detail)
        }
    }

    func testDuplicateAndStaleVersionsAreRefused() async throws {
        let registry = makeRegistry()
        _ = try await registry.register(makeContract(version: "1.1.0"))

        do {
            _ = try await registry.register(makeContract(version: "1.1.0"))
            XCTFail("the same version must be a duplicate")
        } catch let error as IntegrationContractError {
            XCTAssertEqual(error, .duplicateVersion(id: "popopx.hub-connector", version: "1.1.0"))
        }

        do {
            _ = try await registry.register(makeContract(version: "1.0.0"))
            XCTFail("a lower version must be stale")
        } catch let error as IntegrationContractError {
            XCTAssertEqual(error, .staleVersion(id: "popopx.hub-connector", current: "1.1.0", candidate: "1.0.0"))
        }
    }

    func testIncompleteContractsAreRejectedWithIssues() async throws {
        let registry = makeRegistry()

        var emptyOperations = makeContract()
        emptyOperations.requiredOperations = []
        do {
            _ = try await registry.register(emptyOperations)
            XCTFail("a contract with no operations must be refused")
        } catch let error as IntegrationContractError {
            guard case let .invalidContract(detail) = error else {
                return XCTFail("expected invalidContract, got \(error)")
            }
            XCTAssertTrue(detail.contains("requiredOperations"), detail)
        }

        var noSurface = makeContract()
        noSurface.allowedEngines = []
        noSurface.allowedTools = []
        do {
            _ = try await registry.register(noSurface)
            XCTFail("a contract with no engine/tool surface must be refused")
        } catch let error as IntegrationContractError {
            guard case let .invalidContract(detail) = error else {
                return XCTFail("expected invalidContract, got \(error)")
            }
            XCTAssertTrue(detail.contains("engine or tool"), detail)
        }

        var badHealth = makeContract()
        badHealth.healthCheckPath = "healthz"
        do {
            _ = try await registry.register(badHealth)
            XCTFail("a health path without a leading slash must be refused")
        } catch let error as IntegrationContractError {
            guard case let .invalidContract(detail) = error else {
                return XCTFail("expected invalidContract, got \(error)")
            }
            XCTAssertTrue(detail.contains("healthCheckPath"), detail)
        }

        var emptyErrorModel = makeContract()
        emptyErrorModel.errorModel = []
        do {
            _ = try await registry.register(emptyErrorModel)
            XCTFail("a contract without an error model must be refused")
        } catch let error as IntegrationContractError {
            guard case let .invalidContract(detail) = error else {
                return XCTFail("expected invalidContract, got \(error)")
            }
            XCTAssertTrue(detail.contains("errorModel"), detail)
        }
    }

    func testRevocationIsStickyAndPersists() async throws {
        let registry = makeRegistry()
        _ = try await registry.register(makeContract(version: "1.0.0"))
        let revoked = try await registry.revoke(id: "popopx.hub-connector")
        XCTAssertTrue(revoked.isRevoked)
        let active = await registry.activeContracts()
        XCTAssertTrue(active.isEmpty)

        do {
            _ = try await registry.register(makeContract(version: "1.9.0"))
            XCTFail("a revoked id stays dead")
        } catch let error as IntegrationContractError {
            XCTAssertEqual(error, .revokedContract("popopx.hub-connector"))
        }

        do {
            _ = try await registry.revoke(id: "popopx.missing")
            XCTFail("revoking an unknown contract must be refused")
        } catch let error as IntegrationContractError {
            XCTAssertEqual(error, .unknownContract("popopx.missing"))
        }

        let reopened = makeRegistry()
        let reopenedContract = await reopened.contract("popopx.hub-connector")
        XCTAssertTrue(reopenedContract?.isRevoked ?? false)
        let audit = await reopened.auditEvents(limit: 10)
        XCTAssertEqual(audit.map(\.verb), ["register", "revoke"])
    }

    func testHealthMonitorTransitions() async throws {
        let clock = TestClock(Date())
        let monitor = IntegrationHealthMonitor(clock: { clock.now }, timeout: 60, failureThreshold: 3)

        let unknown = await monitor.state(id: "popopx.hub-connector")
        XCTAssertEqual(unknown, .unknown)

        let healthy = await monitor.recordHeartbeat(id: "popopx.hub-connector")
        XCTAssertEqual(healthy, .healthy)

        clock.now = clock.now.addingTimeInterval(61)
        let stale = await monitor.state(id: "popopx.hub-connector")
        XCTAssertEqual(stale, .degraded, "a heartbeat older than the window degrades")

        let firstFailure = await monitor.recordFailure(id: "popopx.hub-connector", reason: "probe refused")
        XCTAssertEqual(firstFailure, .degraded)
        _ = await monitor.recordFailure(id: "popopx.hub-connector", reason: "probe refused")
        let failedOut = await monitor.recordFailure(id: "popopx.hub-connector", reason: "probe refused")
        XCTAssertEqual(failedOut, .unhealthy)

        let recovered = await monitor.recordHeartbeat(id: "popopx.hub-connector")
        XCTAssertEqual(recovered, .healthy, "a fresh heartbeat clears the failure streak")

        let snapshot = await monitor.snapshot()
        XCTAssertEqual(snapshot.map(\.contractID), ["popopx.hub-connector"])
        XCTAssertEqual(snapshot.first?.consecutiveFailures, 0)
    }
}
