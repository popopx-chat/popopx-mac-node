import XCTest
@testable import PopopxMacNode

/// P2-02: the tool registry is a catalog plus a schema gate; registration is
/// not an execution right. These tests register real descriptors against the
/// real P1 routing catalog and drive the real preparation path.
final class ToolRegistryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolRegistryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private var ledgerURL: URL { directory.appendingPathComponent("tools.json") }

    private func makeRegistry() -> ToolRegistry {
        ToolRegistry(ledgerURL: ledgerURL)
    }

    private func briefingSchema() -> ToolParameterSchema {
        ToolParameterSchema(
            required: ["topic"],
            properties: [
                "topic": ToolPropertySchema(type: "string", minLength: 1, maxLength: 80),
                "tone": ToolPropertySchema(type: "string", enumValues: ["calm", "urgent"]),
                "limit": ToolPropertySchema(type: "integer", minimum: 1, maximum: 10),
                "tags": ToolPropertySchema(type: "array", items: ToolArrayItemSchema(type: "string"))
            ]
        )
    }

    private func briefingTool(version: String = "1.0.0") -> ToolDescriptor {
        ToolDescriptor(
            id: "engine.shadow_cos.briefing",
            name: "Shadow COS briefing",
            version: version,
            summary: "Runs one briefing",
            inputSchema: briefingSchema(),
            engineScope: .shadowCos,
            engineAction: "briefing",
            risk: .readOnly
        )
    }

    func testRegisterPreparesAndSurvivesARestart() async throws {
        let registry = makeRegistry()
        let stored = try await registry.register(briefingTool())
        XCTAssertEqual(stored.id, "engine.shadow_cos.briefing")

        let preparation = try await registry.prepare(
            id: "engine.shadow_cos.briefing",
            arguments: ["topic": .string("morning"), "tone": .string("calm"), "limit": .int(3)]
        )
        XCTAssertEqual(preparation.descriptor.engineAction, "briefing")
        XCTAssertEqual(preparation.guarantee, .atLeastOnce)
        XCTAssertFalse(preparation.requiresOwnerApproval)

        let reopened = makeRegistry()
        let reopenedDescriptor = await reopened.descriptor(id: "engine.shadow_cos.briefing")
        XCTAssertEqual(reopenedDescriptor?.version, "1.0.0")
        let audit = await reopened.auditEvents(limit: 10)
        XCTAssertEqual(audit.map(\.verb), ["register"])
    }

    func testUnknownRevokedAndDisabledToolsAreRefusedAtPreparation() async throws {
        let registry = makeRegistry()
        do {
            _ = try await registry.prepare(id: "engine.shadow_cos.briefing", arguments: [:])
            XCTFail("an unregistered tool must not prepare")
        } catch let error as ToolRegistryError {
            XCTAssertEqual(error, .unknownTool("engine.shadow_cos.briefing"))
        }

        _ = try await registry.register(briefingTool())
        _ = try await registry.setAvailability(.disabled, id: "engine.shadow_cos.briefing")
        do {
            _ = try await registry.prepare(id: "engine.shadow_cos.briefing", arguments: ["topic": .string("x")])
            XCTFail("a disabled tool must not prepare")
        } catch let error as ToolRegistryError {
            XCTAssertEqual(error, .unavailableTool("engine.shadow_cos.briefing"))
        }

        _ = try await registry.setAvailability(.available, id: "engine.shadow_cos.briefing")
        _ = try await registry.revoke(id: "engine.shadow_cos.briefing")
        do {
            _ = try await registry.prepare(id: "engine.shadow_cos.briefing", arguments: ["topic": .string("x")])
            XCTFail("a revoked tool must not prepare")
        } catch let error as ToolRegistryError {
            XCTAssertEqual(error, .revokedTool("engine.shadow_cos.briefing"))
        }
        let available = await registry.availableTools()
        XCTAssertTrue(available.isEmpty)
    }

    func testSchemaViolationsAreRejectedWithSpecificIssues() async throws {
        let registry = makeRegistry()
        _ = try await registry.register(briefingTool())

        func issues(_ arguments: [String: JSONValue]) async -> String {
            do {
                _ = try await registry.prepare(id: "engine.shadow_cos.briefing", arguments: arguments)
                return "none"
            } catch let error as ToolRegistryError {
                if case let .invalidArguments(detail) = error { return detail }
                return "\(error)"
            } catch {
                return "\(error)"
            }
        }

        let missing = await issues([:])
        XCTAssertTrue(missing.contains("missing required argument 'topic'"), missing)

        let wrongType = await issues(["topic": .int(3)])
        XCTAssertTrue(wrongType.contains("must be a string"), wrongType)

        let wrongEnum = await issues(["topic": .string("x"), "tone": .string("loud")])
        XCTAssertTrue(wrongEnum.contains("must be one of"), wrongEnum)

        let unknownKey = await issues(["topic": .string("x"), "extra": .bool(true)])
        XCTAssertTrue(unknownKey.contains("unexpected argument 'extra'"), unknownKey)

        let outOfRange = await issues(["topic": .string("x"), "limit": .int(11)])
        XCTAssertTrue(outOfRange.contains("above 10.0"), outOfRange)

        let badArray = await issues(["topic": .string("x"), "tags": .array([.int(1)])])
        XCTAssertTrue(badArray.contains("tags[0]' must be a string"), badArray)

        let valid = await issues(["topic": .string("x"), "tags": .array([.string("a")])])
        XCTAssertEqual(valid, "none")
    }

    func testRegistrationCrossChecksTheP1RoutingCatalog() async throws {
        let registry = makeRegistry()
        var unroutable = briefingTool()
        unroutable.engineAction = "no_such_action"
        do {
            _ = try await registry.register(unroutable)
            XCTFail("an action the engine does not route must be refused")
        } catch let error as ToolRegistryError {
            guard case let .invalidDescriptor(detail) = error else {
                return XCTFail("expected invalidDescriptor, got \(error)")
            }
            XCTAssertTrue(detail.contains("does not route"), detail)
        }

        var downgraded = ToolDescriptor(
            id: "engine.zerotrace_studio.shred",
            name: "Shred",
            version: "1.0.0",
            summary: "Destroys files",
            inputSchema: ToolParameterSchema(),
            engineScope: .zerotraceStudio,
            engineAction: "shred",
            risk: .readOnly
        )
        do {
            _ = try await registry.register(downgraded)
            XCTFail("a destructive action cannot be registered as readOnly")
        } catch let error as ToolRegistryError {
            guard case let .invalidDescriptor(detail) = error else {
                return XCTFail("expected invalidDescriptor, got \(error)")
            }
            XCTAssertTrue(detail.contains("destructive"), detail)
        }

        downgraded.risk = .destructive
        let stored = try await registry.register(downgraded)
        let preparation = try await registry.prepare(id: stored.id, arguments: [:])
        XCTAssertTrue(preparation.requiresOwnerApproval, "destructive tools always ask the owner")
    }

    func testSchemaOutsideTheSupportedSubsetIsRefused() async throws {
        let registry = makeRegistry()
        var tool = briefingTool()
        tool.inputSchema = ToolParameterSchema(
            required: ["topic"],
            properties: ["topic": ToolPropertySchema(type: "string", minLength: 5, maxLength: 2)]
        )
        do {
            _ = try await registry.register(tool)
            XCTFail("maxLength < minLength must be refused at registration")
        } catch let error as ToolRegistryError {
            guard case .invalidDescriptor = error else {
                return XCTFail("expected invalidDescriptor, got \(error)")
            }
        }

        tool.inputSchema = ToolParameterSchema(
            required: ["missing"],
            properties: [:]
        )
        do {
            _ = try await registry.register(tool)
            XCTFail("a required property without a declaration must be refused")
        } catch let error as ToolRegistryError {
            guard case let .invalidDescriptor(detail) = error else {
                return XCTFail("expected invalidDescriptor, got \(error)")
            }
            XCTAssertTrue(detail.contains("no declaration"), detail)
        }
    }

    func testVersionUpdatesAreSemverOrderedAndRevocationIsSticky() async throws {
        let registry = makeRegistry()
        _ = try await registry.register(briefingTool(version: "1.9.0"))
        do {
            _ = try await registry.register(briefingTool(version: "1.9.0"))
            XCTFail("same version must be a duplicate")
        } catch let error as ToolRegistryError {
            XCTAssertEqual(error, .duplicateID("engine.shadow_cos.briefing"))
        }
        do {
            _ = try await registry.register(briefingTool(version: "1.8.9"))
            XCTFail("a lower version must be stale")
        } catch let error as ToolRegistryError {
            guard case .staleVersion = error else {
                return XCTFail("expected staleVersion, got \(error)")
            }
        }
        let upgraded = try await registry.register(briefingTool(version: "1.10.0"))
        XCTAssertEqual(upgraded.version, "1.10.0", "semver compares numerically, not lexically")

        _ = try await registry.revoke(id: "engine.shadow_cos.briefing")
        do {
            _ = try await registry.register(briefingTool(version: "2.0.0"))
            XCTFail("a revoked tool ID stays dead")
        } catch let error as ToolRegistryError {
            XCTAssertEqual(error, .revokedTool("engine.shadow_cos.briefing"))
        }
    }

    func testRegistrationGrantsNoExecutionRight() async throws {
        let registry = makeRegistry()
        _ = try await registry.register(briefingTool())

        // The tool exists, but a capability registry with no grant still
        // denies the request: the catalog says "what", the grant says "who".
        let capabilities = AgentCapabilityRegistry(
            ledgerURL: directory.appendingPathComponent("agents.json")
        )
        _ = try await capabilities.registerAgent(id: "agent.alpha", name: "Alpha")
        let request = CapabilityRequest(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            leaseActive: true,
            operation: "engine.invoke",
            engine: .shadowCos,
            toolID: "engine.shadow_cos.briefing"
        )
        let decision = await capabilities.evaluate(request)
        guard case let .denied(reason, _) = decision else {
            return XCTFail("registration must not imply a capability, got \(decision)")
        }
        XCTAssertEqual(reason, .grantMissing)
    }

    func testVisibilityFlagsAndPayloadLimit() async throws {
        let registry = makeRegistry()
        var tool = briefingTool()
        tool.maxPayloadBytes = 32
        _ = try await registry.register(tool)

        do {
            _ = try await registry.prepare(
                id: tool.id,
                arguments: ["topic": .string(String(repeating: "x", count: 64))]
            )
            XCTFail("payload over the descriptor limit must be refused")
        } catch let error as ToolRegistryError {
            guard case let .invalidArguments(detail) = error else {
                return XCTFail("expected invalidArguments, got \(error)")
            }
            XCTAssertTrue(detail.contains("payload"), detail)
        }
    }
}
