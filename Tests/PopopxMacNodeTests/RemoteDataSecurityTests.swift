import XCTest
@testable import PopopxMacNode

/// P3-09: remote data classification and the never-on-the-wire scan. The
/// policy is a gate in front of the scheduler, so the tests work both at the
/// classifier level and through a real dispatch that must refuse before the
/// ledger or the transport see anything.
final class RemoteDataSecurityTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteDataSecurityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Classification tiers

    func testLocalOnlyDataIsRefusedOutright() {
        let violations = RemoteDataPolicy.inspect(
            tier: .localOnly,
            targetNodeID: "target-node-02",
            payload: ["topic": .string("quarterly briefing")]
        )
        XCTAssertEqual(violations.map(\.kind), [.localOnlyData])
    }

    func testApprovedTierNeedsAnExplicitlyNamedTarget() {
        let unnamed = RemoteDataPolicy.inspect(tier: .approvedNodesOnly, targetNodeID: nil, payload: [:])
        XCTAssertEqual(unnamed.map(\.kind), [.unapprovedTarget])

        let named = RemoteDataPolicy.inspect(tier: .approvedNodesOnly, targetNodeID: "target-node-02", payload: [:])
        XCTAssertTrue(named.isEmpty)

        let trusted = RemoteDataPolicy.inspect(tier: .trustedNodesOnly, targetNodeID: nil, payload: [:])
        XCTAssertTrue(trusted.isEmpty, "trusted-only data may ride scheduler selection among trusted nodes")

        let explicit = RemoteDataPolicy.inspect(tier: .explicitRemoteExecution, targetNodeID: nil, payload: [:])
        XCTAssertTrue(explicit.isEmpty)
    }

    // MARK: - Secret-shaped fields

    func testSecretShapedFieldNamesAreCaught() {
        let payload: [String: JSONValue] = [
            "client_secret": .string("s3cr3t"),
            "apiKey": .string("whatever"),
            "password": .string("hunter2"),
            "auth": .object(["refresh_token": .string("rt-123")])
        ]
        let violations = RemoteDataPolicy.inspect(tier: .explicitRemoteExecution, targetNodeID: nil, payload: payload)
        let fields = Set(violations.filter { $0.kind == .sensitiveField }.map(\.field))
        XCTAssertTrue(fields.contains("payload.client_secret"))
        XCTAssertTrue(fields.contains("payload.apiKey"))
        XCTAssertTrue(fields.contains("payload.password"))
        XCTAssertTrue(fields.contains("payload.auth.refresh_token"))
    }

    func testSecretMaterialValuesAreCaught() {
        let payload: [String: JSONValue] = [
            "note": .string("-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----")
        ]
        let violations = RemoteDataPolicy.inspect(tier: .explicitRemoteExecution, targetNodeID: nil, payload: payload)
        XCTAssertEqual(violations.map(\.kind), [.secretMaterial])
        XCTAssertEqual(violations.first?.field, "payload.note")
    }

    func testKeychainReferencesAreCaught() {
        let payload: [String: JSONValue] = ["ref": .string("keychain://ppx/device-token")]
        let violations = RemoteDataPolicy.inspect(tier: .explicitRemoteExecution, targetNodeID: nil, payload: payload)
        XCTAssertEqual(violations.map(\.kind), [.keychainReference])
    }

    func testCredentialDirectoriesAreCaught() {
        let payload: [String: JSONValue] = [
            "keyPath": .string("~/.ssh/id_ed25519"),
            "store": .string("/Users/elliot/Library/Keychains/login.keychain-db")
        ]
        let violations = RemoteDataPolicy.inspect(tier: .explicitRemoteExecution, targetNodeID: nil, payload: payload)
        XCTAssertEqual(violations.map(\.kind), [.credentialPath, .credentialPath])
    }

    func testWholeHomeTransfersAreCaught() {
        for home in ["/", "~", "~/", "/Users", "/Users/elliot", "/Users/elliot/"] {
            let violations = RemoteDataPolicy.inspect(
                tier: .explicitRemoteExecution,
                targetNodeID: nil,
                payload: ["root": .string(home)]
            )
            XCTAssertEqual(violations.map(\.kind), [.wholeHomeTransfer], "expected \(home) to be a whole-home transfer")
        }

        let fine = RemoteDataPolicy.inspect(
            tier: .explicitRemoteExecution,
            targetNodeID: nil,
            payload: ["file": .string("/Users/elliot/Documents/brief.txt")]
        )
        XCTAssertTrue(fine.isEmpty, "a file inside the home directory is not a whole-home transfer")
    }

    func testOrdinaryPayloadsPass() {
        let payload: [String: JSONValue] = [
            "topic": .string("weekly briefing"),
            "secretary_name": .string("Ada"),
            "files": .array([.string("notes/today.md")]),
            "budget": .int(120)
        ]
        let violations = RemoteDataPolicy.inspect(tier: .explicitRemoteExecution, targetNodeID: "target-node-02", payload: payload)
        XCTAssertTrue(violations.isEmpty, "a normal briefing payload must pass: \(RemoteDataPolicy.describe(violations))")
    }

    // MARK: - Scheduler gate

    private func makeBareScheduler() async throws -> (MeshScheduler, MeshTaskLedger, RecordingMeshTransport) {
        let clock = self.clock!
        let identity = NodeIdentityManager(
            ledgerURL: directory.appendingPathComponent("bare/identity.json"),
            keyDirectory: directory.appendingPathComponent("bare/keys", isDirectory: true),
            now: { clock.now }
        )
        _ = try await identity.ensureIdentity(nodeID: "source-node-01")
        let modeGate = MeshModeGate()
        try await modeGate.setMode(.trustedNodeManagement, operator: "elliot", acknowledgement: MeshModeGate.trustedAcknowledgement)
        try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)
        let ledger = MeshTaskLedger(
            ledgerURL: directory.appendingPathComponent("bare/dispatches.json"),
            now: { clock.now }
        )
        let transport = RecordingMeshTransport { _ in throw TestTransportFailure() }
        let scheduler = MeshScheduler(
            modeGate: modeGate,
            registry: NodeRegistry(
                ledgerURL: directory.appendingPathComponent("bare/registry.json"),
                now: { clock.now }
            ),
            identity: identity,
            ledger: ledger,
            transport: transport,
            responseGraceSeconds: 0,
            now: { clock.now }
        )
        return (scheduler, ledger, transport)
    }

    private func plan(payload: [String: JSONValue], tier: MeshDataTier = .explicitRemoteExecution) -> MeshDispatchPlan {
        MeshDispatchPlan(
            taskID: "task-policy-1",
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            leaseToken: "lease-token",
            capabilityVersion: 1,
            toolID: "engine.shadow_cos.briefing",
            engineID: .shadowCos,
            payload: payload,
            targetNodeID: "target-node-02",
            dataTier: tier
        )
    }

    func testTheSchedulerRefusesBeforeTheLedgerOrTransportSeeAnything() async throws {
        let (scheduler, ledger, transport) = try await makeBareScheduler()

        do {
            _ = try await scheduler.dispatch(plan(payload: ["password": .string("hunter2")]))
            XCTFail("a secret-shaped payload must be refused")
        } catch let error as MeshSchedulerError {
            guard case let .dataPolicyRefused(detail) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertTrue(detail.contains("sensitiveField@payload.password"))
        }

        do {
            _ = try await scheduler.dispatch(plan(payload: ["topic": .string("ok")], tier: .localOnly))
            XCTFail("local-only data must be refused outright")
        } catch let error as MeshSchedulerError {
            guard case let .dataPolicyRefused(detail) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertTrue(detail.contains("localOnlyData@dataTier"))
        }

        do {
            _ = try await scheduler.dispatch(plan(payload: ["topic": .string("ok")], tier: .approvedNodesOnly))
            XCTFail("the target is named, so this one must proceed past the policy")
        } catch let error as MeshSchedulerError {
            // Named target, clean payload: the next gate is target resolution,
            // and the bare registry knows no such node.
            guard case .targetRefused = error else { return XCTFail("unexpected error \(error)") }
        }

        let records = await ledger.allRecords()
        XCTAssertTrue(records.isEmpty, "no refusal may write a dispatch record")
        let received = await transport.receivedRequests()
        XCTAssertTrue(received.isEmpty, "no refusal may reach the transport")
    }
}
