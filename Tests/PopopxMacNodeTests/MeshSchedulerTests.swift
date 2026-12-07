import XCTest
@testable import PopopxMacNode

/// A transport double that records what the scheduler sent and can answer
/// through any handler — the real executor, a canned reply, or a failure.
actor RecordingMeshTransport: MeshTransport {
    private var handler: @Sendable (RemoteTaskRequest) async throws -> RemoteTaskResponse
    private var received: [RemoteTaskRequest] = []

    init(_ handler: @escaping @Sendable (RemoteTaskRequest) async throws -> RemoteTaskResponse) {
        self.handler = handler
    }

    func setHandler(_ next: @escaping @Sendable (RemoteTaskRequest) async throws -> RemoteTaskResponse) {
        handler = next
    }

    func send(_ request: RemoteTaskRequest) async throws -> RemoteTaskResponse {
        received.append(request)
        return try await handler(request)
    }

    func receivedRequests() -> [RemoteTaskRequest] { received }
}

struct TestTransportFailure: Error, Equatable {}

/// P3-05 + P3-07: source-side selection and delivery. The happy path runs a
/// real target executor over a direct transport; every failure scenario makes
/// the source prove it does not convert uncertainty into a verdict.
final class MeshSchedulerTests: XCTestCase {
    private var directory: URL!
    private var clock: TestClock!
    private var engine: FakeAgentEngine!
    private let sourceNode = "source-node-01"
    private let targetNode = "target-node-02"
    private let toolID = "engine.shadow_cos.briefing"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshSchedulerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        engine = FakeAgentEngine()
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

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

    private func trust(
        _ identity: NodeIdentityManager,
        nodeID: String,
        registry: NodeRegistry,
        deviceID: String = "device-x"
    ) async throws {
        let stamp = clock.now
        let current = await identity.current()
        let record = try XCTUnwrap(current)
        _ = try await registry.observe(
            nodeID: nodeID,
            deviceID: deviceID,
            publicKey: record.publicKey,
            keyVersion: record.keyVersion,
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await registry.adoptPairing(
            pairing: PairingRecord(
                peerNodeID: nodeID,
                peerPublicKey: record.publicKey,
                peerKeyVersion: record.keyVersion,
                peerFingerprint: record.fingerprint,
                credentialID: "cred-\(UUID().uuidString)",
                role: .inbound,
                pairedAt: stamp,
                revokedAt: nil,
                credentialExpiresAt: nil,
                revokedKeyVersions: []
            ),
            deviceID: deviceID,
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await registry.markTrusted(nodeID: nodeID, operator: "elliot")
    }

    private func advertise(
        _ identity: NodeIdentityManager,
        nodeID: String,
        registry: NodeRegistry,
        load: NodeLoad = .idle,
        health: MeshNodeHealthState = .healthy,
        engines: [String]? = nil,
        tools: [String]? = nil
    ) async throws {
        let current = await identity.current()
        let record = try XCTUnwrap(current)
        var heartbeat = NodeHeartbeat(
            nodeID: nodeID,
            keyVersion: record.keyVersion,
            sentAt: clock.now,
            load: load,
            selfReportedHealth: health,
            engines: engines ?? [EngineKind.shadowCos.rawValue],
            tools: tools ?? [toolID],
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
        heartbeat.signature = try await identity.signPayload(heartbeat.signingBody)
        _ = try await registry.applyHeartbeat(heartbeat)
    }

    private struct World {
        let sourceIdentity: NodeIdentityManager
        let targetIdentity: NodeIdentityManager
        let registry: NodeRegistry
        let modeGate: MeshModeGate
        let leases: AgentLeaseManager
        let executor: MeshTargetExecutor
        let ledger: MeshTaskLedger
        let transport: RecordingMeshTransport
        let scheduler: MeshScheduler
        let leaseToken: String
        let leaseID: String
    }

    private func makeWorld(mode: MeshMode = .controlledRemoteExecution) async throws -> World {
        let clock = self.clock!
        let source = try await makeIdentity("source", nodeID: sourceNode)
        let target = try await makeIdentity("target", nodeID: targetNode)
        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        try await trust(source, nodeID: sourceNode, registry: registry)
        try await trust(target, nodeID: targetNode, registry: registry)
        try await advertise(target, nodeID: targetNode, registry: registry)

        let modeGate = MeshModeGate()
        if mode > .discoveryOnly {
            try await modeGate.setMode(.trustedNodeManagement, operator: "elliot", acknowledgement: MeshModeGate.trustedAcknowledgement)
        }
        if mode >= .controlledRemoteExecution {
            try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)
        }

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
            risk: .readOnly,
            timeoutSeconds: 10,
            externalSideEffect: .none
        ))
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: AgentApprovalGate(now: { clock.now }),
            dedup: DeduplicationStore(ledgerURL: directory.appendingPathComponent("dedup-\(UUID().uuidString).json"), now: { clock.now }),
            tasks: AgentTaskStore(ledgerURL: directory.appendingPathComponent("tasks-\(UUID().uuidString).json")),
            leases: leases,
            scheduler: EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600),
            engineProvider: { [engine = self.engine!] _ in engine },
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
        let transport = RecordingMeshTransport { request in
            try await executor.execute(request)
        }
        let ledger = MeshTaskLedger(
            ledgerURL: directory.appendingPathComponent("dispatches-\(UUID().uuidString).json"),
            now: { clock.now }
        )
        let scheduler = MeshScheduler(
            modeGate: modeGate,
            registry: registry,
            identity: source,
            ledger: ledger,
            transport: transport,
            responseGraceSeconds: 0,
            now: { clock.now }
        )
        return World(
            sourceIdentity: source,
            targetIdentity: target,
            registry: registry,
            modeGate: modeGate,
            leases: leases,
            executor: executor,
            ledger: ledger,
            transport: transport,
            scheduler: scheduler,
            leaseToken: issued.token,
            leaseID: issued.lease.id
        )
    }

    private func plan(
        _ world: World,
        taskID: String = "task-mesh-1",
        target: String? = nil,
        idempotencyKey: String? = nil,
        payload: [String: JSONValue] = ["topic": .string("morning")],
        budget: RemoteTaskResourceBudget = RemoteTaskResourceBudget()
    ) -> MeshDispatchPlan {
        MeshDispatchPlan(
            taskID: taskID,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: world.leaseID,
            leaseToken: world.leaseToken,
            capabilityVersion: 1,
            toolID: toolID,
            engineID: .shadowCos,
            payload: payload,
            resourceBudget: budget,
            idempotencyKey: idempotencyKey,
            targetNodeID: target
        )
    }

    // MARK: - Mode gate

    func testModeOneRefusesDispatchAndLeavesNothingInTheLedger() async throws {
        let world = try await makeWorld(mode: .discoveryOnly)
        do {
            _ = try await world.scheduler.dispatch(plan(world))
            XCTFail("dispatch without Mode 3 must be refused")
        } catch let error as MeshSchedulerError {
            XCTAssertEqual(error, .modeDenied(current: .discoveryOnly))
        }
        let records = await world.ledger.allRecords()
        XCTAssertTrue(records.isEmpty, "nothing may be recorded for a refused dispatch")
        let sent = await world.transport.receivedRequests()
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: - Dispatch

    func testDispatchRunsTheTargetAndRecordsTheTerminalOutcome() async throws {
        let world = try await makeWorld()
        await engine.setResultBody("remote briefing")

        let outcome = try await world.scheduler.dispatch(plan(world))
        guard case let .succeeded(response) = outcome else {
            return XCTFail("expected succeeded, got \(outcome)")
        }
        XCTAssertEqual(response.targetNodeID, targetNode)
        XCTAssertEqual(response.resultPayload, "remote briefing")

        let record = await world.ledger.record(requestID: response.requestID)
        let stored = try XCTUnwrap(record)
        XCTAssertEqual(stored.state, .succeeded)
        XCTAssertEqual(stored.attempts, 1)
        XCTAssertEqual(stored.resultDigest, MeshCrypto.sha256Hex("remote briefing"))
        XCTAssertEqual(stored.targetNodeID, targetNode)

        let sent = await world.transport.receivedRequests()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.sourceNodeID, sourceNode)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 1)
    }

    func testSelectionPicksTheLeastLoadedNodeThatAdvertisesTheTool() async throws {
        let clock = self.clock!
        let source = try await makeIdentity("source-sel", nodeID: sourceNode)
        let busy = try await makeIdentity("busy", nodeID: "busy-node-03")
        let idle = try await makeIdentity("idle", nodeID: "idle-node-04")
        let registry = NodeRegistry(
            ledgerURL: directory.appendingPathComponent("registry-sel.json"),
            now: { clock.now }
        )
        try await trust(source, nodeID: sourceNode, registry: registry)
        try await trust(busy, nodeID: "busy-node-03", registry: registry)
        try await trust(idle, nodeID: "idle-node-04", registry: registry)
        try await advertise(busy, nodeID: "busy-node-03", registry: registry, load: NodeLoad(activeTasks: 5, queuedTasks: 2))
        try await advertise(idle, nodeID: "idle-node-04", registry: registry, load: NodeLoad(activeTasks: 1, queuedTasks: 0))

        let modeGate = MeshModeGate()
        try await modeGate.setMode(.controlledRemoteExecution, operator: "elliot", acknowledgement: MeshModeGate.executionAcknowledgement)
        let chosen = await MeshScheduler(
            modeGate: modeGate,
            registry: registry,
            identity: source,
            ledger: MeshTaskLedger(ledgerURL: directory.appendingPathComponent("ledger-sel.json"), now: { clock.now }),
            transport: RecordingMeshTransport { _ in throw TestTransportFailure() },
            now: { clock.now }
        ).selectNode(engineID: .shadowCos, toolID: toolID)
        XCTAssertEqual(chosen?.nodeID, "idle-node-04")

        // A node that does not advertise the tool is never chosen.
        let toolOnlyElsewhere = await MeshScheduler(
            modeGate: modeGate,
            registry: registry,
            identity: source,
            ledger: MeshTaskLedger(ledgerURL: directory.appendingPathComponent("ledger-sel2.json"), now: { clock.now }),
            transport: RecordingMeshTransport { _ in throw TestTransportFailure() },
            now: { clock.now }
        ).selectNode(engineID: .shadowCos, toolID: "engine.shadow_cos.unadvertised")
        XCTAssertNil(toolOnlyElsewhere)
    }

    func testNoEligibleNodeRefusesBeforeAnythingLeavesTheNode() async throws {
        let world = try await makeWorld()
        // The only target stops advertising the tool.
        try await advertise(world.targetIdentity, nodeID: targetNode, registry: world.registry, tools: [])

        do {
            _ = try await world.scheduler.dispatch(plan(world))
            XCTFail("a dispatch with no eligible node must be refused")
        } catch let error as MeshSchedulerError {
            guard case .noEligibleNode = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        let records = await world.ledger.allRecords()
        XCTAssertTrue(records.isEmpty)
        let sent = await world.transport.receivedRequests()
        XCTAssertTrue(sent.isEmpty)
    }

    func testAnExplicitUntrustedTargetIsRefused() async throws {
        let world = try await makeWorld()
        let pairedOnly = try await makeIdentity("paired-only", nodeID: "paired-node-05")
        try await trust(pairedOnly, nodeID: "paired-node-05", registry: world.registry)
        _ = try await world.registry.suspend(nodeID: "paired-node-05")

        do {
            _ = try await world.scheduler.dispatch(plan(world, target: "paired-node-05"))
            XCTFail("a suspended explicit target must be refused")
        } catch let error as MeshSchedulerError {
            guard case .targetRefused = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        let sent = await world.transport.receivedRequests()
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: - Uncertainty is not failure

    func testTransportFailureIsIndeterminateAndAKeyedRetryCanFinish() async throws {
        let world = try await makeWorld()
        await engine.setResultBody("recovered briefing")
        await world.transport.setHandler { _ in throw TestTransportFailure() }

        let first = try await world.scheduler.dispatch(plan(world, idempotencyKey: "idem-sched-1"))
        guard case let .indeterminate(requestID, detail) = first else {
            return XCTFail("expected indeterminate, got \(first)")
        }
        XCTAssertTrue(detail.contains("no trustworthy answer"))
        var record = await world.ledger.record(requestID: requestID)
        XCTAssertEqual(record?.state, .indeterminate)

        // The caller re-supplies the short-lived token and the payload; the
        // scheduler rebuilds the same request ID and key.
        let executor = world.executor
        await world.transport.setHandler { request in try await executor.execute(request) }
        let second = try await world.scheduler.retryIndeterminate(
            requestID: requestID,
            leaseToken: world.leaseToken,
            capabilityVersion: 1,
            payload: ["topic": .string("morning")]
        )
        guard case let .succeeded(response) = second else {
            return XCTFail("expected succeeded after retry, got \(second)")
        }
        XCTAssertEqual(response.requestID, requestID, "the retry keeps the original request identity")
        XCTAssertEqual(response.resultPayload, "recovered briefing")

        record = await world.ledger.record(requestID: requestID)
        XCTAssertEqual(record?.state, .succeeded)
        XCTAssertEqual(record?.attempts, 2)
    }

    func testBlindRetryOfANonIdempotentDispatchIsRefused() async throws {
        let world = try await makeWorld()
        await world.transport.setHandler { _ in throw TestTransportFailure() }
        let first = try await world.scheduler.dispatch(plan(world))
        guard case let .indeterminate(requestID, _) = first else {
            return XCTFail("expected indeterminate, got \(first)")
        }

        do {
            _ = try await world.scheduler.retryIndeterminate(
                requestID: requestID,
                leaseToken: world.leaseToken,
                capabilityVersion: 1,
                payload: ["topic": .string("morning")]
            )
            XCTFail("a non-idempotent dispatch must never be blind-retried")
        } catch let error as MeshSchedulerError {
            XCTAssertEqual(error, .blindRetryRefused(requestID))
        }
    }

    func testRetryWithADifferentPayloadOrCapabilityVersionIsRefused() async throws {
        let world = try await makeWorld()
        await world.transport.setHandler { _ in throw TestTransportFailure() }
        let first = try await world.scheduler.dispatch(plan(world, idempotencyKey: "idem-sched-2"))
        guard case let .indeterminate(requestID, _) = first else {
            return XCTFail("expected indeterminate, got \(first)")
        }

        do {
            _ = try await world.scheduler.retryIndeterminate(
                requestID: requestID,
                leaseToken: world.leaseToken,
                capabilityVersion: 1,
                payload: ["topic": .string("midnight")]
            )
            XCTFail("a changed payload is a new task, not a retry")
        } catch let error as MeshSchedulerError {
            guard case .retryMismatch = error else { return XCTFail("unexpected error \(error)") }
        }

        do {
            _ = try await world.scheduler.retryIndeterminate(
                requestID: requestID,
                leaseToken: world.leaseToken,
                capabilityVersion: 2,
                payload: ["topic": .string("morning")]
            )
            XCTFail("a retry must not change the capability version")
        } catch let error as MeshSchedulerError {
            guard case .retryMismatch = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testAnAnswerSignedByTheWrongKeyIsTreatedAsIndeterminate() async throws {
        let world = try await makeWorld()
        let impostor = try await makeIdentity("impostor", nodeID: "impostor-node-06")
        await world.transport.setHandler { request in
            var response = RemoteTaskResponse(
                requestID: request.requestID,
                taskID: request.taskID,
                executionID: request.executionID,
                targetNodeID: request.targetNodeID,
                status: .succeeded,
                inputDigest: request.inputDigest,
                resultPayload: "forged result",
                resultDigest: MeshCrypto.sha256Hex("forged result"),
                receipt: RemoteExecutionReceipt(
                    id: "receipt-forged",
                    throughputEngine: EngineKind.shadowCos.rawValue,
                    startedAt: request.issuedAt,
                    finishedAt: request.issuedAt.addingTimeInterval(1),
                    outputBytes: 13
                ),
                issuedAt: request.issuedAt.addingTimeInterval(1),
                signature: MeshSignature(keyVersion: 0, signature: "")
            )
            response.signature = try await impostor.signPayload(response.signingBody)
            return response
        }

        let outcome = try await world.scheduler.dispatch(plan(world))
        guard case let .indeterminate(requestID, detail) = outcome else {
            return XCTFail("expected indeterminate, got \(outcome)")
        }
        XCTAssertTrue(detail.contains("failed source-side validation"), "got \(detail)")
        let record = await world.ledger.record(requestID: requestID)
        XCTAssertEqual(record?.state, .indeterminate, "a forged answer proves nothing about the run")
    }

    func testAStalledTransportTimedOutBecomesIndeterminate() async throws {
        let world = try await makeWorld()
        await world.transport.setHandler { _ in
            try await Task.sleep(nanoseconds: 1_500_000_000)
            throw TestTransportFailure()
        }

        let outcome = try await world.scheduler.dispatch(
            plan(world, budget: RemoteTaskResourceBudget(timeoutSeconds: 1, maxOutputBytes: 1024))
        )
        guard case let .indeterminate(requestID, detail) = outcome else {
            return XCTFail("expected indeterminate, got \(outcome)")
        }
        XCTAssertTrue(detail.contains("timeout"), "got \(detail)")
        let record = await world.ledger.record(requestID: requestID)
        XCTAssertEqual(record?.state, .indeterminate)
        let executions = await engine.executionCount()
        XCTAssertEqual(executions, 0)
    }

    func testCancelOfAnIndeterminateDispatchStaysHonest() async throws {
        let world = try await makeWorld()
        await world.transport.setHandler { _ in throw TestTransportFailure() }
        let first = try await world.scheduler.dispatch(plan(world))
        guard case let .indeterminate(requestID, _) = first else {
            return XCTFail("expected indeterminate, got \(first)")
        }

        let record = try await world.scheduler.cancel(requestID: requestID)
        XCTAssertEqual(record.state, .indeterminate, "a cancel cannot prove the target stopped")
        XCTAssertTrue(record.detail.contains("may still be running"))
    }
}
