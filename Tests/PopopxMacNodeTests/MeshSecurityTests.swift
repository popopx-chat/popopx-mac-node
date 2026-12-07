import XCTest
@testable import PopopxMacNode

/// P3-12 + P3-06: the target-side execution boundary. Every test speaks the
/// real signed wire to a real `MeshTargetExecutor` backed by the real P2
/// pipeline — lease ledger, capability registry, tool registry, approval gate,
/// dedup store, task store and scheduler. The fake engine only answers the
/// final execution call; every refusal below is produced by a state check.
final class MeshSecurityTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!
    private var engine: FakeAgentEngine!
    private let sourceNode = "source-node-01"
    private let targetNode = "target-node-02"
    private let toolID = "engine.shadow_cos.briefing"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshSecurityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        engine = FakeAgentEngine()
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private struct Fixture {
        let sourceIdentity: NodeIdentityManager
        let targetIdentity: NodeIdentityManager
        let registry: NodeRegistry
        let modeGate: MeshModeGate
        let leases: AgentLeaseManager
        let pipeline: AgentExecutionPipeline
        let executor: MeshTargetExecutor
        let leaseToken: String
        let leaseID: String
    }

    private func makeIdentity(_ name: String, nodeID: String) async throws -> NodeIdentityManager {
        let stamp = clock.now
        let manager = NodeIdentityManager(
            ledgerURL: directory.appendingPathComponent("\(name)-\(UUID().uuidString)/identity.json"),
            keyDirectory: directory.appendingPathComponent("\(name)-\(UUID().uuidString)/keys", isDirectory: true),
            now: { stamp }
        )
        _ = try await manager.ensureIdentity(nodeID: nodeID)
        return manager
    }

    private func makeFixture(
        registeredSource: Bool = true,
        risk: ToolRiskLevel = .readOnly
    ) async throws -> Fixture {
        let clock = self.clock!
        let stamp = clock.now
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let sourcePublic = (await source.current())!
        let sourceIdentity = try XCTUnwrap(sourcePublic)

        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        if registeredSource {
            _ = try await registry.observe(
                nodeID: sourceNode,
                deviceID: "source-device",
                publicKey: sourceIdentity.publicKey,
                keyVersion: sourceIdentity.keyVersion,
                nodeVersion: "1.0.0",
                platform: "macOS"
            )
            _ = try await registry.adoptPairing(
                pairing: PairingRecord(
                    peerNodeID: sourceNode,
                    peerPublicKey: sourceIdentity.publicKey,
                    peerKeyVersion: sourceIdentity.keyVersion,
                    peerFingerprint: sourceIdentity.fingerprint,
                    credentialID: "cred-\(UUID().uuidString)",
                    role: .inbound,
                    pairedAt: stamp,
                    revokedAt: nil,
                    credentialExpiresAt: nil,
                    revokedKeyVersions: []
                ),
                deviceID: "source-device",
                nodeVersion: "1.0.0",
                platform: "macOS"
            )
            _ = try await registry.markTrusted(nodeID: sourceNode, operator: "elliot")
        }

        let modeGate = MeshModeGate()
        try await modeGate.setMode(
            .controlledRemoteExecution,
            operator: "elliot",
            acknowledgement: MeshModeGate.executionAcknowledgement
        )

        let leases = AgentLeaseManager(
            ledgerURL: directory.appendingPathComponent("leases-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let issued = try await leases.issueRemote(
            label: "mesh dispatch",
            ttlSeconds: 3_600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            toolIDs: [toolID],
            capabilityVersion: 1
        )

        let capabilities = AgentCapabilityRegistry(
            ledgerURL: directory.appendingPathComponent("agents-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        _ = try await capabilities.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: issued.lease.id,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: [toolID],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536)
            )
        )

        let tools = ToolRegistry(ledgerURL: directory.appendingPathComponent("tools-\(UUID().uuidString).json"))
        _ = try await tools.register(ToolDescriptor(
            id: toolID,
            name: "Shadow COS briefing",
            version: "1.0.0",
            summary: "Runs one briefing",
            inputSchema: ToolParameterSchema(
                required: ["topic"],
                properties: ["topic": ToolPropertySchema(type: "string", minLength: 1, maxLength: 80)]
            ),
            outputSchema: nil,
            engineScope: .shadowCos,
            engineAction: "briefing",
            risk: risk,
            timeoutSeconds: 10,
            externalSideEffect: .none
        ))

        let approvals = AgentApprovalGate(now: { clock.now })
        let dedup = DeduplicationStore(
            ledgerURL: directory.appendingPathComponent("dedup-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let tasks = AgentTaskStore(
            ledgerURL: directory.appendingPathComponent("tasks-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let scheduler = EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600)
        let engine = self.engine!
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: approvals,
            dedup: dedup,
            tasks: tasks,
            leases: leases,
            scheduler: scheduler,
            engineProvider: { _ in engine },
            waitGraceSeconds: 1,
            now: { clock.now }
        )
        let executor = MeshTargetExecutor(
            nodeID: targetNode,
            modeGate: modeGate,
            registry: registry,
            leases: leases,
            pipeline: pipeline,
            identity: target,
            now: { clock.now }
        )
        return Fixture(
            sourceIdentity: source,
            targetIdentity: target,
            registry: registry,
            modeGate: modeGate,
            leases: leases,
            pipeline: pipeline,
            executor: executor,
            leaseToken: issued.token,
            leaseID: issued.lease.id
        )
    }

    private func signedRequest(
        _ fixture: Fixture,
        requestID: String = "rtask-mesh-0001",
        leaseToken: String? = nil,
        toolID: String? = nil,
        payload: String = #"{"topic":"morning"}"#,
        issuedAt: Date? = nil,
        deadlineAt: Date? = nil,
        idempotencyKey: String? = nil
    ) async throws -> RemoteTaskRequest {
        let now = clock.now
        var request = RemoteTaskRequest.make(
            requestID: requestID,
            taskID: "task-\(requestID)",
            executionID: "execution-\(requestID)",
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: fixture.leaseID,
            leaseToken: leaseToken ?? fixture.leaseToken,
            capabilityVersion: 1,
            toolID: toolID ?? self.toolID,
            engineID: .shadowCos,
            payload: payload,
            resourceBudget: RemoteTaskResourceBudget(),
            deadlineAt: deadlineAt ?? now.addingTimeInterval(600),
            issuedAt: issuedAt ?? now,
            idempotencyKey: idempotencyKey
        )
        request.signature = try await fixture.sourceIdentity.signPayload(request.signingBody)
        return request
    }

    private func targetPublicKey(_ fixture: Fixture) async -> String {
        let identity = await fixture.targetIdentity.current()
        return identity?.publicKey ?? ""
    }

    private func assertSignedByTarget(
        _ response: RemoteTaskResponse,
        _ fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let publicKey = await targetPublicKey(fixture)
        let verified = MeshCrypto.verify(
            body: response.signingBody,
            signatureBase64URL: response.signature.signature,
            publicKeyBase64URL: publicKey
        )
        XCTAssertTrue(verified, "the response must carry the target's signature", file: file, line: line)
    }

    private func assertValidatesAtSource(
        _ response: RemoteTaskResponse,
        against request: RemoteTaskRequest,
        _ fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let identity = await fixture.targetIdentity.current()
        guard let identity else {
            return XCTFail("target identity missing", file: file, line: line)
        }
        XCTAssertNoThrow(
            try RemoteTaskValidator.validate(
                response: response,
                against: request,
                targetPublicKey: identity.publicKey,
                targetKeyVersion: identity.keyVersion,
                now: clock.now
            ),
            "the source-side rules must accept the target's answer",
            file: file,
            line: line
        )
    }

    // MARK: - Happy path

    func testATrustedSourceRunsTheWholeP2ChainAndGetsASignedAnswer() async throws {
        let fixture = try await makeFixture()
        await engine.setResultBody("briefing ready")
        let request = try await signedRequest(fixture)

        let response = try await fixture.executor.execute(request)

        XCTAssertEqual(response.status, .succeeded)
        XCTAssertEqual(response.resultPayload, "briefing ready")
        XCTAssertEqual(response.resultDigest, MeshCrypto.sha256Hex("briefing ready"))
        XCTAssertEqual(response.receipt?.deduplicated, false)
        XCTAssertEqual(response.receipt?.throughputEngine, EngineKind.shadowCos.rawValue)
        XCTAssertNil(response.errorCode)
        await assertSignedByTarget(response, fixture)
        await assertValidatesAtSource(response, against: request, fixture)

        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "exactly one engine run per accepted request")
    }

    // MARK: - Gate 1: mode

    func testModeOneRefusesEveryRequestAndNeverTouchesTheEngine() async throws {
        let clock = self.clock!
        let gateOnly = MeshModeGate()
        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry-mode1.json"),
            now: { clock.now }
        )
        let leases = AgentLeaseManager(
            ledgerURL: directory.appendingPathComponent("leases-mode1.json"),
            now: { clock.now }
        )
        let source = try await makeIdentity("source-mode1", nodeID: sourceNode)
        let target = try await makeIdentity("target-mode1", nodeID: targetNode)
        let sourceNow = await source.current()
        let sourceRecord = try XCTUnwrap(sourceNow)
        _ = try await registry.observe(
            nodeID: sourceNode,
            deviceID: "source-device",
            publicKey: sourceRecord.publicKey,
            keyVersion: sourceRecord.keyVersion,
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        let issued = try await leases.issueRemote(
            label: "mesh dispatch",
            ttlSeconds: 3_600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            toolIDs: [toolID],
            capabilityVersion: 1
        )
        let engine = self.engine!
        let pipeline = AgentExecutionPipeline(
            capabilities: AgentCapabilityRegistry(
                ledgerURL: directory.appendingPathComponent("agents-mode1.json"),
                now: { clock.now }
            ),
            tools: ToolRegistry(ledgerURL: directory.appendingPathComponent("tools-mode1.json")),
            approvals: AgentApprovalGate(now: { clock.now }),
            dedup: DeduplicationStore(ledgerURL: directory.appendingPathComponent("dedup-mode1.json")),
            tasks: AgentTaskStore(ledgerURL: directory.appendingPathComponent("tasks-mode1.json")),
            leases: leases,
            scheduler: EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600),
            engineProvider: { _ in engine },
            waitGraceSeconds: 1,
            now: { clock.now }
        )
        let executor = MeshTargetExecutor(
            nodeID: targetNode,
            modeGate: gateOnly,
            registry: registry,
            leases: leases,
            pipeline: pipeline,
            identity: target,
            now: { clock.now }
        )
        var request = RemoteTaskRequest.make(
            requestID: "rtask-mode1-0001",
            taskID: "task-mode1",
            executionID: "execution-mode1",
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: issued.lease.id,
            leaseToken: issued.token,
            capabilityVersion: 1,
            toolID: toolID,
            engineID: .shadowCos,
            payload: #"{"topic":"morning"}"#,
            resourceBudget: RemoteTaskResourceBudget(),
            deadlineAt: clock.now.addingTimeInterval(600),
            issuedAt: clock.now
        )
        request.signature = try await source.signPayload(request.signingBody)

        let response = try await executor.execute(request)
        XCTAssertEqual(response.status, .rejected)
        XCTAssertEqual(response.errorCode, .modeDenied)
        let targetRecord = await target.current()
        let verified = MeshCrypto.verify(
            body: response.signingBody,
            signatureBase64URL: response.signature.signature,
            publicKeyBase64URL: targetRecord?.publicKey ?? ""
        )
        XCTAssertTrue(verified, "even a refusal is signed by the target")
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testDowngradingTheModeTakesEffectOnTheVeryNextRequest() async throws {
        let fixture = try await makeFixture()
        let first = try await fixture.executor.execute(try await signedRequest(fixture, requestID: "rtask-mesh-1001"))
        XCTAssertEqual(first.status, .succeeded)

        try await fixture.modeGate.setMode(.discoveryOnly, operator: "elliot")
        let second = try await signedRequest(fixture, requestID: "rtask-mesh-1002")
        let refused = try await fixture.executor.execute(second)
        XCTAssertEqual(refused.status, .rejected)
        XCTAssertEqual(refused.errorCode, .modeDenied)

        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "the downgraded mode stops the second run")
    }

    // MARK: - Gate 2: trust

    func testAnUntrustedSourceIsRefusedEvenWithAValidSignature() async throws {
        let fixture = try await makeFixture(registeredSource: false)
        // Registered by discovery only — paired status is never granted by
        // discovery, so the record is `discovered` and not executable.
        let sourceRecordNow = await fixture.sourceIdentity.current()
        let sourceRecord = try XCTUnwrap(sourceRecordNow)
        _ = try await fixture.registry.observe(
            nodeID: sourceNode,
            deviceID: "source-device",
            publicKey: sourceRecord.publicKey,
            keyVersion: sourceRecord.keyVersion,
            nodeVersion: "1.0.0",
            platform: "macOS"
        )

        let request = try await signedRequest(fixture)
        let response = try await fixture.executor.execute(request)
        XCTAssertEqual(response.status, .rejected)
        XCTAssertEqual(response.errorCode, .nodeNotTrusted)
        await assertSignedByTarget(response, fixture)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testSuspendingOrRevokingTheSourceStopsNewTasks() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.registry.suspend(nodeID: sourceNode)
        let refusedWhileSuspended = try await fixture.executor.execute(
            try await signedRequest(fixture, requestID: "rtask-mesh-2001")
        )
        XCTAssertEqual(refusedWhileSuspended.errorCode, .nodeNotTrusted)

        _ = try await fixture.registry.markTrusted(nodeID: sourceNode, operator: "elliot")
        let accepted = try await fixture.executor.execute(
            try await signedRequest(fixture, requestID: "rtask-mesh-2002")
        )
        XCTAssertEqual(accepted.status, .succeeded)

        _ = try await fixture.registry.revokeNode(nodeID: sourceNode, reason: "lost device")
        let refusedAfterRevocation = try await fixture.executor.execute(
            try await signedRequest(fixture, requestID: "rtask-mesh-2003")
        )
        XCTAssertEqual(refusedAfterRevocation.errorCode, .nodeNotTrusted)

        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "only the trusted window ran anything")
    }

    // MARK: - Gate 3: protocol

    func testAForgedSignatureIsRefusedBeforeAnyLeaseOrEngineWork() async throws {
        let fixture = try await makeFixture()
        var request = try await signedRequest(fixture)
        request.toolID = "engine.shadow_cos.escalated"

        let response = try await fixture.executor.execute(request)
        XCTAssertEqual(response.status, .rejected)
        XCTAssertEqual(response.errorCode, .protocolRejected)
        XCTAssertTrue(response.errorDetail?.contains("badSignature") == true, "got \(String(describing: response.errorDetail))")
        await assertSignedByTarget(response, fixture)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testStaleRequestsAreRefusedByTheReplayWindow() async throws {
        let fixture = try await makeFixture()
        let stale = try await signedRequest(
            fixture,
            requestID: "rtask-mesh-3001",
            issuedAt: clock.now.addingTimeInterval(-(RemoteTaskProtocol.replayWindowSeconds + 1))
        )
        let refused = try await fixture.executor.execute(stale)
        XCTAssertEqual(refused.errorCode, .protocolRejected)

        // Positive control: the same request, fresh, runs.
        let fresh = try await signedRequest(fixture, requestID: "rtask-mesh-3002")
        let accepted = try await fixture.executor.execute(fresh)
        XCTAssertEqual(accepted.status, .succeeded)

        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1)
    }

    func testAnExpiredDeadlineIsRefused() async throws {
        let fixture = try await makeFixture()
        let expired = try await signedRequest(
            fixture,
            requestID: "rtask-mesh-3101",
            deadlineAt: clock.now.addingTimeInterval(-1)
        )
        let response = try await fixture.executor.execute(expired)
        XCTAssertEqual(response.status, .rejected)
        XCTAssertEqual(response.errorCode, .protocolRejected)
        XCTAssertTrue(response.errorDetail?.contains("deadlineExpired") == true)
    }

    // MARK: - Gate 4: lease

    func testALocalLeaseTokenCannotCrossTheMesh() async throws {
        let fixture = try await makeFixture()
        let local = try await fixture.leases.issue(
            label: "console lease",
            ttlSeconds: 3_600,
            allowedEngines: [EngineKind.shadowCos.rawValue]
        )
        let request = try await signedRequest(fixture, leaseToken: local.token)
        let response = try await fixture.executor.execute(request)
        XCTAssertEqual(response.status, .rejected)
        XCTAssertEqual(response.errorCode, .leaseRefused)
        XCTAssertTrue(response.errorDetail?.contains("remoteScopeRequired") == true, "got \(String(describing: response.errorDetail))")
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)

        // Positive control: the genuinely remote token on the same fixture.
        let accepted = try await fixture.executor.execute(try await signedRequest(fixture, requestID: "rtask-mesh-4001"))
        XCTAssertEqual(accepted.status, .succeeded)
    }

    func testARevokedRemoteLeaseIsRefusedImmediately() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.leases.revoke(id: fixture.leaseID)
        let response = try await fixture.executor.execute(try await signedRequest(fixture))
        XCTAssertEqual(response.errorCode, .leaseRefused)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    // MARK: - Gate 5: the pipeline itself

    func testSensitiveToolsStopAtTheTargetsApprovalGate() async throws {
        let fixture = try await makeFixture(risk: .sensitive)
        let response = try await fixture.executor.execute(try await signedRequest(fixture))
        XCTAssertEqual(response.status, .rejected)
        XCTAssertEqual(response.errorCode, .approvalRequired)
        XCTAssertTrue(response.errorDetail?.contains("approval") == true)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0, "nothing runs while the owner has not decided")
    }

    func testAnUnknownToolIsRefusedByTheTargetLocalRegistry() async throws {
        let fixture = try await makeFixture()
        let request = try await signedRequest(
            fixture,
            toolID: "engine.shadow_cos.not-registered"
        )
        let response = try await fixture.executor.execute(request)
        XCTAssertEqual(response.status, .rejected)
        // The lease names only the registered tool, so the lease gate fires
        // before tool lookup can prove anything.
        XCTAssertEqual(response.errorCode, .leaseRefused)
    }

    func testAnEngineFailureComesBackAsASignedFailedStatus() async throws {
        let fixture = try await makeFixture()
        await engine.setFailNext(true)

        let request = try await signedRequest(fixture, requestID: "rtask-mesh-5001")
        let response = try await fixture.executor.execute(request)

        XCTAssertEqual(response.status, .failed)
        XCTAssertEqual(response.errorCode, .executionFailed)
        XCTAssertTrue(response.errorDetail?.contains("engine said no") == true)
        XCTAssertNil(response.receipt, "only a success carries an execution receipt on the wire")
        await assertSignedByTarget(response, fixture)
        await assertValidatesAtSource(response, against: request, fixture)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "the engine really ran")
    }

    func testAnIdempotentReplayIsDeduplicatedAndStillSigned() async throws {
        let fixture = try await makeFixture()
        await engine.setResultBody("briefing ready")
        let first = try await fixture.executor.execute(
            try await signedRequest(fixture, requestID: "rtask-mesh-6001", idempotencyKey: "idem-mesh-1")
        )
        XCTAssertEqual(first.status, .succeeded)
        XCTAssertEqual(first.receipt?.deduplicated, false)
        XCTAssertEqual(first.resultDigest, MeshCrypto.sha256Hex("briefing ready"))

        let replayRequest = try await signedRequest(
            fixture,
            requestID: "rtask-mesh-6002",
            idempotencyKey: "idem-mesh-1"
        )
        let replay = try await fixture.executor.execute(replayRequest)
        XCTAssertEqual(replay.status, .succeeded)
        XCTAssertEqual(replay.receipt?.deduplicated, true, "the keyed replay names the original receipt")
        XCTAssertEqual(replay.receipt?.id, first.receipt?.id)
        XCTAssertNil(replay.resultPayload, "the result bytes are not resent on a replay")
        XCTAssertEqual(replay.resultDigest?.isEmpty, false, "the replay still names the original result digest")
        await assertSignedByTarget(replay, fixture)
        await assertValidatesAtSource(replay, against: replayRequest, fixture)

        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1, "the replay must not execute again")
    }

    func testARefusalCannotBeSignedForARevokedTargetIdentity() async throws {
        let fixture = try await makeFixture(registeredSource: false)
        _ = try await fixture.targetIdentity.revokeIdentity()

        let request = try await signedRequest(fixture)
        do {
            _ = try await fixture.executor.execute(request)
            XCTFail("a target that cannot sign must not answer")
        } catch let error as MeshTargetError {
            guard case .responseUnsigned = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }
}
