import XCTest
@testable import PopopxMacNode

/// P2-01: capability evaluation is default-deny and every denial has its own
/// case. These tests drive the real registry and the pure evaluator; nothing
/// is mocked, and persistence results are re-read from disk.
final class AgentCapabilityEvaluationTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCapabilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private var ledgerURL: URL { directory.appendingPathComponent("agents.json") }

    private func makeRegistry(clock: TestClock? = nil) -> AgentCapabilityRegistry {
        let clock = clock ?? TestClock(Date())
        return AgentCapabilityRegistry(ledgerURL: ledgerURL, now: { clock.now })
    }

    private func denial(_ decision: CapabilityDecision) -> CapabilityDenial? {
        if case let .denied(reason, _) = decision { return reason }
        return nil
    }

    private func scopeRequest(
        agent: String = "agent.alpha",
        fingerprint: String = "device-aaa",
        lease: String = "lease-1",
        leaseActive: Bool = true
    ) -> CapabilityRequest {
        CapabilityRequest(
            agentID: agent,
            deviceFingerprint: fingerprint,
            leaseID: lease,
            leaseActive: leaseActive,
            operation: "engine.invoke",
            engine: .shadowCos,
            toolID: "engine.shadow_cos.briefing",
            payloadBytes: 64
        )
    }

    // MARK: - Registry-backed evaluation

    func testDefaultDenyForUnknownAgentAndMissingGrantThenAllowsADeclaredEngine() async throws {
        let registry = makeRegistry()
        let unknown = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(unknown), .agentUnknown)

        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let noGrant = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(noGrant), .grantMissing)

        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"]
            )
        )
        let allowed = await registry.evaluate(scopeRequest())
        guard case let .allowed(approvalRequired) = allowed else {
            return XCTFail("declared engine should be allowed, got \(allowed)")
        }
        XCTAssertFalse(approvalRequired)
    }

    func testUndeclaredEngineToolAndOperationAreEachDenied() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )

        var otherEngine = scopeRequest()
        otherEngine.engine = .chronoArk
        let engineDecision = await registry.evaluate(otherEngine)
        XCTAssertEqual(denial(engineDecision), .engineNotAllowed)

        var otherTool = scopeRequest()
        otherTool.toolID = "engine.chrono_ark.seal"
        let toolDecision = await registry.evaluate(otherTool)
        XCTAssertEqual(denial(toolDecision), .toolNotAllowed)

        var otherOperation = scopeRequest()
        otherOperation.operation = "file.write"
        let operationDecision = await registry.evaluate(otherOperation)
        XCTAssertEqual(denial(operationDecision), .operationNotAllowed)
    }

    func testExpiredCapabilityIsDeniedWithoutTouchingTheGrant() async throws {
        let clock = TestClock(Date())
        let registry = makeRegistry(clock: clock)
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                expiresAt: clock.now.addingTimeInterval(60)
            )
        )
        let beforeExpiry = await registry.evaluate(scopeRequest())
        XCTAssertNil(denial(beforeExpiry))

        clock.now = clock.now.addingTimeInterval(61)
        let afterExpiry = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(afterExpiry), .capabilityExpired)
    }

    func testDeviceFingerprintAndLeaseBindingMustMatch() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        let deviceDecision = await registry.evaluate(scopeRequest(fingerprint: "device-bbb"))
        XCTAssertEqual(denial(deviceDecision), .deviceMismatch)
        let leaseDecision = await registry.evaluate(scopeRequest(lease: "lease-2"))
        XCTAssertEqual(denial(leaseDecision), .leaseBindingMismatch)
        let inactiveDecision = await registry.evaluate(scopeRequest(leaseActive: false))
        XCTAssertEqual(denial(inactiveDecision), .leaseInactive)
    }

    func testSuspendedAndRevokedAgentsAreDeniedAndRevocationIsTerminal() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        _ = try await registry.setAgentStatus(id: "agent.alpha", status: .suspended, reason: "owner pause")
        let suspended = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(suspended), .agentSuspended)

        _ = try await registry.setAgentStatus(id: "agent.alpha", status: .revoked, reason: "owner revoke")
        let revoked = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(revoked), .agentRevoked)

        do {
            _ = try await registry.setAgentStatus(id: "agent.alpha", status: .active)
            XCTFail("revocation must be terminal")
        } catch let error as AgentCapabilityError {
            XCTAssertEqual(error, .invalidStatusTransition(from: "revoked", to: "active"))
        }
    }

    func testRevokedGrantIsDeniedEvenForAnActiveAgent() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let grant = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        _ = try await registry.revokeGrant(id: grant.id)
        let decision = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(decision), .grantRevoked)
    }

    func testBestGrantReturnsTheOnlyUnrevokedGrant() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let grant = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )

        let best = await registry.bestGrant(for: "agent.alpha")
        XCTAssertEqual(best?.id, grant.id)
        XCTAssertNil(best?.revokedAt)
    }

    func testBestGrantKeepsTheEarlierUnrevokedGrantWhenTheNewestIsRevoked() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let earlier = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        let newer = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.chronoArk], tools: ["engine.chrono_ark.seal"])
        )
        _ = try await registry.revokeGrant(id: newer.id)

        let best = await registry.bestGrant(for: "agent.alpha")
        XCTAssertEqual(best?.id, earlier.id)
        XCTAssertEqual(best?.capability.version, earlier.capability.version)

        let decision = await registry.evaluate(scopeRequest())
        XCTAssertNil(denial(decision), "the earlier unrevoked grant must stay operative")
    }

    func testBestGrantReturnsNilAndEvaluationDeniesWhenEveryGrantIsRevoked() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let first = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        let second = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        _ = try await registry.revokeGrant(id: first.id)
        _ = try await registry.revokeGrant(id: second.id)

        let best = await registry.bestGrant(for: "agent.alpha")
        XCTAssertNil(best)
        let decision = await registry.evaluate(scopeRequest())
        XCTAssertEqual(denial(decision), .grantRevoked)
    }

    func testCapabilityVersionIsAssignedByTheRegistryAndStaleBindingsDeny() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let first = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        XCTAssertEqual(first.capability.version, 1)

        var claimed = AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        claimed.version = 99
        let second = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: claimed
        )
        XCTAssertEqual(second.capability.version, 2, "the registry assigns the version, never the caller")

        var stale = scopeRequest()
        stale.capabilityVersionSeen = 1
        let staleDecision = await registry.evaluate(stale)
        XCTAssertEqual(denial(staleDecision), .capabilityVersionStale)

        var current = scopeRequest()
        current.capabilityVersionSeen = 2
        let currentDecision = await registry.evaluate(current)
        XCTAssertNil(denial(currentDecision))
    }

    func testGrantForAnotherAgentIsDeniedByThePureEvaluator() {
        let now = Date()
        let agent = AgentRecord(id: "agent.alpha", name: "Alpha", version: "1", registeredAt: now, capabilityVersion: 1)
        let foreignGrant = CapabilityGrant(
            id: "grant-x",
            agentID: "agent.beta",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(version: 1, engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"]),
            issuedAt: now
        )
        let decision = CapabilityEvaluator().evaluate(
            scopeRequest(),
            agent: agent,
            grant: foreignGrant,
            now: now
        )
        XCTAssertEqual(denial(decision), .grantAgentMismatch)
    }

    func testApprovalRequirementSurfacesFromDeclaredToolsAndOperationPolicies() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                requiresOwnerApprovalFor: ["engine.shadow_cos.briefing"]
            )
        )
        let decision = await registry.evaluate(scopeRequest())
        guard case let .allowed(approvalRequired) = decision else {
            return XCTFail("expected allowed with approval, got \(decision)")
        }
        XCTAssertTrue(approvalRequired)
    }

    func testPayloadAndRunBudgetsDenyWhenExceeded() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                budget: AgentResourceBudget(maxRunsPerHour: 2, maxRuntimeSeconds: 60, maxPayloadBytes: 128)
            )
        )
        var oversized = scopeRequest()
        oversized.payloadBytes = 129
        let oversizedDecision = await registry.evaluate(oversized)
        XCTAssertEqual(denial(oversizedDecision), .payloadTooLarge)

        var exhausted = scopeRequest()
        exhausted.runsInLastHour = 2
        let exhaustedDecision = await registry.evaluate(exhausted)
        XCTAssertEqual(denial(exhaustedDecision), .budgetExhausted)

        var withinBudget = scopeRequest()
        withinBudget.runsInLastHour = 1
        withinBudget.payloadBytes = 128
        let withinDecision = await registry.evaluate(withinBudget)
        XCTAssertNil(denial(withinDecision))
    }

    func testFileAndNetworkScopesArePrefixAndHostCheckedAndWildcardHostIsRefusedAtIssue() async throws {
        let registry = makeRegistry()
        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await registry.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: ["engine.shadow_cos.briefing"],
                fileScope: AgentFileAccessScope(
                    readRoots: ["/tmp/agent-workspace"],
                    writeRoots: [],
                    maxWriteBytes: 0
                ),
                networkScope: AgentNetworkAccessScope(allowedHosts: ["api.example.com"], allowLoopback: false)
            )
        )
        var readInside = scopeRequest()
        readInside.filePath = "/tmp/agent-workspace/report.txt"
        let insideDecision = await registry.evaluate(readInside)
        XCTAssertNil(denial(insideDecision))

        var readSibling = scopeRequest()
        readSibling.filePath = "/tmp/agent-workspace-evil/report.txt"
        let siblingDecision = await registry.evaluate(readSibling)
        XCTAssertEqual(denial(siblingDecision), .fileScopeViolation)

        var readWithWrite = scopeRequest()
        readWithWrite.filePath = "/tmp/agent-workspace/report.txt"
        readWithWrite.fileWrite = true
        let writeDecision = await registry.evaluate(readWithWrite)
        XCTAssertEqual(denial(writeDecision), .fileScopeViolation)

        var goodHost = scopeRequest()
        goodHost.networkHost = "api.example.com"
        let hostDecision = await registry.evaluate(goodHost)
        XCTAssertNil(denial(hostDecision))

        var loopback = scopeRequest()
        loopback.networkHost = "127.0.0.1"
        let loopbackDecision = await registry.evaluate(loopback)
        XCTAssertEqual(denial(loopbackDecision), .networkScopeViolation)

        do {
            _ = try await registry.issueGrant(
                agentID: "agent.alpha",
                deviceFingerprint: "device-aaa",
                leaseID: "lease-1",
                capability: AgentCapability(
                    engines: [.shadowCos],
                    networkScope: AgentNetworkAccessScope(allowedHosts: ["*"])
                )
            )
            XCTFail("a wildcard host scope must be refused")
        } catch {
            XCTAssertEqual(error.nodeErrorCategory, .userInput)
        }
    }

    // MARK: - Persistence

    func testGrantsSurviveARestartAndAuditRecordsTheMutations() async throws {
        let clock = TestClock(Date())
        let first = makeRegistry(clock: clock)
        _ = try await first.registerAgent(id: "agent.alpha", name: "Alpha")
        let grant = try await first.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            capability: AgentCapability(engines: [.shadowCos], tools: ["engine.shadow_cos.briefing"])
        )
        await first.recordAudit(verb: "deny", agentID: "agent.alpha", grantID: grant.id,
                                outcome: "toolNotAllowed", detail: "test")

        let second = makeRegistry(clock: clock)
        let agents = await second.allAgents()
        XCTAssertEqual(agents.map(\.id), ["agent.alpha"])
        let grants = await second.allGrants()
        XCTAssertEqual(grants.map(\.id), [grant.id])
        let audit = await second.auditEvents(limit: 10)
        XCTAssertEqual(audit.map(\.verb), ["register", "grant", "deny"])

        let decision = await second.evaluate(scopeRequest())
        XCTAssertNil(denial(decision))

        let attributes = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(directoryAttributes[.posixPermissions] as? Int, 0o700)
    }

    func testCorruptLedgerIsQuarantinedAndTheStoreStartsEmpty() async throws {
        try Data("not json at all".utf8).write(to: ledgerURL)
        let registry = makeRegistry()
        let agents = await registry.allAgents()
        XCTAssertTrue(agents.isEmpty)
        let warning = await registry.warning()
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning?.contains("corrupt") == true, "warning should name the damage: \(warning ?? "nil")")

        _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(files.contains { $0.contains(".corrupt-") }, "the corrupt original must be kept: \(files)")
    }

    func testNewerSchemaIsReadOnlyAndRefusesWrites() async throws {
        let envelope = """
        {"schema_version": 99, "saved_at": 0, "payload": {}}
        """
        try Data(envelope.utf8).write(to: ledgerURL)
        let registry = makeRegistry()
        do {
            _ = try await registry.registerAgent(id: "agent.alpha", name: "Alpha")
            XCTFail("a newer schema must refuse writes")
        } catch let error as AgentCapabilityError {
            guard case .ledgerReadOnly = error else {
                return XCTFail("expected ledgerReadOnly, got \(error)")
            }
        }
        let healthy = await registry.healthy()
        XCTAssertFalse(healthy)
    }
}

/// A clock the test can step; the registry reads it through a `@Sendable`
/// closure, so the box has to be safe to share.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Date

    init(_ now: Date) {
        stored = now
    }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}
