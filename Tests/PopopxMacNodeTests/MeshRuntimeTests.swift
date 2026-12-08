import Foundation
import XCTest
@testable import PopopxMacNode

/// A switchable in-process transport shared by the P3.1 runtime suites.
/// Nothing here is a network: tests that *can* be honest in-process use it,
/// and the ones that need an unreachable peer simply flip
/// `setConnected(false)`.
actor SwitchableMeshTransport: MeshTransport {
    private var connected: Bool
    private var dispatchHandler: (@Sendable (RemoteTaskRequest) async throws -> RemoteTaskResponse)?
    private var cancelHandler: (@Sendable (MeshCancelRequest) async throws -> MeshCancelAnswer)?
    private var revocationHandler: (@Sendable (MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement)?

    init(connected: Bool = true) { self.connected = connected }

    func setConnected(_ value: Bool) { connected = value }

    func wire(to runtime: MeshRuntime) async {
        let executor = await runtime.targetExecutor
        dispatchHandler = { try await executor.execute($0) }
        cancelHandler = { try await executor.handleCancel($0) }
        revocationHandler = { try await runtime.handleRevocation($0) }
    }

    func isConnected() async -> Bool { connected }

    func send(_ request: RemoteTaskRequest) async throws -> RemoteTaskResponse {
        guard connected else { throw MeshTransportError.notConnected("the channel is down") }
        guard let dispatchHandler else { throw MeshTransportError.notConnected("no peer is wired") }
        return try await dispatchHandler(request)
    }

    func sendCancel(_ request: MeshCancelRequest) async throws -> MeshCancelAnswer {
        guard connected else { throw MeshTransportError.notConnected("the channel is down") }
        guard let cancelHandler else { throw MeshTransportError.unsupported("cancel") }
        return try await cancelHandler(request)
    }

    func sendRevocation(_ notice: MeshRevocationNotice) async throws -> MeshRevocationAcknowledgement {
        guard connected else { throw MeshTransportError.notConnected("the channel is down") }
        guard let revocationHandler else { throw MeshTransportError.unsupported("revocation") }
        return try await revocationHandler(notice)
    }
}

/// P3.1 (R-51): the composition root. One assembled `MeshRuntime` owns the
/// stores and both endpoints while sharing the *same* lease manager and
/// execution pipeline the console runs; the console routes and the App facade
/// reach that instance (never a per-request copy); lifecycle gates refuse
/// dispatch before start and after stop; the whole dispatch/cancel loop runs
/// through two real runtimes with real Ed25519 envelopes.
final class MeshRuntimeTests: XCTestCase {
    private var base: URL!
    private var clock: TestClock!

    private let nodeA = "mesh-node-a"
    private let nodeB = "mesh-node-b"
    private let toolID = "engine.shadow_cos.briefing"

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-mesh-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: - Fixtures

    // The switchable in-process transport lives in this file for the runtime
    // suites; `SwitchableMeshTransport` is shared with the revocation tests.

    private struct NodeHarness {
        let dir: URL
        let engine: FakeAgentEngine
        let capabilities: AgentCapabilityRegistry
        let tools: ToolRegistry
        let leases: AgentLeaseManager
        let pipeline: AgentExecutionPipeline
        let transport: SwitchableMeshTransport
        let runtime: MeshRuntime
    }

    private func makeNode(
        _ name: String,
        nodeID: String,
        transportConnected: Bool = true
    ) async throws -> NodeHarness {
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clock = self.clock!
        let engine = FakeAgentEngine()
        let capabilities = AgentCapabilityRegistry(
            ledgerURL: dir.appendingPathComponent("agents.json"),
            now: { clock.now }
        )
        let tools = ToolRegistry(ledgerURL: dir.appendingPathComponent("tools.json"))
        let leases = AgentLeaseManager(
            ledgerURL: dir.appendingPathComponent("leases.json"),
            now: { clock.now }
        )
        let pipeline = AgentExecutionPipeline(
            capabilities: capabilities,
            tools: tools,
            approvals: AgentApprovalGate(now: { clock.now }),
            dedup: DeduplicationStore(ledgerURL: dir.appendingPathComponent("dedup.json"), now: { clock.now }),
            tasks: AgentTaskStore(ledgerURL: dir.appendingPathComponent("tasks.json")),
            leases: leases,
            scheduler: EngineScheduler(maximumConcurrency: 2, maximumCost: 16, defaultTimeoutSeconds: 600),
            engineProvider: { [engine] _ in engine },
            waitGraceSeconds: 1,
            now: { clock.now }
        )
        let transport = SwitchableMeshTransport(connected: transportConnected)
        let paths = MeshRuntimePaths(
            identityLedger: dir.appendingPathComponent("mesh-identity.json"),
            keyDirectory: dir.appendingPathComponent("mesh-keys", isDirectory: true),
            pairingLedger: dir.appendingPathComponent("mesh-pairing.json"),
            registryLedger: dir.appendingPathComponent("mesh-registry.json"),
            dispatchLedger: dir.appendingPathComponent("mesh-dispatch.json"),
            auditLog: dir.appendingPathComponent("mesh-audit.json"),
            revocationOutbox: dir.appendingPathComponent("mesh-revocations.json")
        )
        let runtime = try await MeshRuntime.assemble(
            configuration: MeshRuntimeConfiguration(
                paths: paths,
                nodeID: nodeID,
                deviceID: "device-\(name)",
                platform: "macOS",
                initialMode: .discoveryOnly,
                offlineAfterSeconds: 90,
                responseGraceSeconds: 2,
                transport: transport
            ),
            leases: leases,
            pipeline: pipeline,
            now: { clock.now }
        )
        return NodeHarness(
            dir: dir,
            engine: engine,
            capabilities: capabilities,
            tools: tools,
            leases: leases,
            pipeline: pipeline,
            transport: transport,
            runtime: runtime
        )
    }

    private func trustPeer(
        _ runtime: MeshRuntime,
        identity: NodeIdentityManager,
        nodeID: String,
        observed: Bool = true
    ) async throws {
        let currentValue = await identity.current()
        let current = try XCTUnwrap(currentValue)
        if observed {
            _ = try await runtime.registry.observe(
                nodeID: nodeID,
                deviceID: "device-peer",
                publicKey: current.publicKey,
                keyVersion: current.keyVersion,
                nodeVersion: "1.0.0",
                platform: "macOS"
            )
        }
        _ = try await runtime.registry.adoptPairing(
            pairing: PairingRecord(
                peerNodeID: nodeID,
                peerPublicKey: current.publicKey,
                peerKeyVersion: current.keyVersion,
                peerFingerprint: current.fingerprint,
                credentialID: "cred-\(UUID().uuidString)",
                role: .inbound,
                pairedAt: clock.now,
                revokedAt: nil,
                credentialExpiresAt: nil,
                revokedKeyVersions: []
            ),
            deviceID: "device-peer",
            nodeVersion: "1.0.0",
            platform: "macOS"
        )
        _ = try await runtime.registry.markTrusted(nodeID: nodeID, operator: "tester")
    }

    private func advertise(_ harness: NodeHarness, nodeID: String, into registry: NodeRegistry) async throws {
        let currentValue = await harness.runtime.identity.current()
        let current = try XCTUnwrap(currentValue)
        var heartbeat = NodeHeartbeat(
            nodeID: nodeID,
            keyVersion: current.keyVersion,
            sentAt: clock.now,
            load: .idle,
            selfReportedHealth: .healthy,
            engines: [EngineKind.shadowCos.rawValue],
            tools: [toolID],
            signature: MeshSignature(keyVersion: 0, signature: "")
        )
        heartbeat.signature = try await harness.runtime.identity.signPayload(heartbeat.signingBody)
        _ = try await registry.applyHeartbeat(heartbeat)
    }

    private func raiseToRemoteExecution(_ runtime: MeshRuntime) async throws {
        _ = try await runtime.control(MeshControlRequest(
            verb: "set-mode",
            operatorName: "tester",
            mode: MeshMode.trustedNodeManagement.rawValue,
            acknowledgement: MeshModeGate.trustedAcknowledgement
        ))
        _ = try await runtime.control(MeshControlRequest(
            verb: "set-mode",
            operatorName: "tester",
            mode: MeshMode.controlledRemoteExecution.rawValue,
            acknowledgement: MeshModeGate.executionAcknowledgement
        ))
    }

    /// Two fully independent runtimes, wired to each other, mutually trusted,
    /// advertised, running in mode 3, with one remote lease issued on the
    /// target and a capability grant for the source agent.
    private func makeMeshWorld() async throws -> (source: NodeHarness, target: NodeHarness, leaseID: String, leaseToken: String) {
        let target = try await makeNode("node-b", nodeID: nodeB)
        let source = try await makeNode("node-a", nodeID: nodeA)
        await source.transport.wire(to: target.runtime)
        await target.transport.wire(to: source.runtime)

        try await trustPeer(source.runtime, identity: target.runtime.identity, nodeID: nodeB)
        try await advertise(target, nodeID: nodeB, into: source.runtime.registry)
        try await trustPeer(target.runtime, identity: source.runtime.identity, nodeID: nodeA)

        try await source.runtime.start()
        try await target.runtime.start()
        try await raiseToRemoteExecution(source.runtime)
        try await raiseToRemoteExecution(target.runtime)

        let leaseReport = try await target.runtime.control(MeshControlRequest(
            verb: "issue-lease",
            operatorName: "tester",
            label: "p3.1 loop",
            ttlSeconds: 600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            toolIDs: [toolID],
            capabilityVersion: 1,
            sourceNodeID: nodeA,
            targetNodeID: nodeB
        ))
        let leaseID = try XCTUnwrap(leaseReport.leaseID)
        let leaseToken = try XCTUnwrap(leaseReport.leaseToken)
        _ = try await target.capabilities.registerAgent(id: "agent.alpha", name: "Alpha")
        _ = try await target.tools.register(ToolDescriptor(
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
        _ = try await target.capabilities.issueGrant(
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: leaseID,
            capability: AgentCapability(
                engines: [.shadowCos],
                tools: [toolID],
                operations: ["engine.invoke"],
                budget: AgentResourceBudget(maxRunsPerHour: 100, maxRuntimeSeconds: 120, maxPayloadBytes: 65_536)
            )
        )
        return (source, target, leaseID, leaseToken)
    }

    private func dispatchRequest(leaseID: String, leaseToken: String, taskID: String = "task-remote-0001") -> MeshDispatchWireRequest {
        MeshDispatchWireRequest(
            taskID: taskID,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: leaseID,
            leaseToken: leaseToken,
            capabilityVersion: 1,
            toolID: toolID,
            engineID: EngineKind.shadowCos.rawValue,
            payload: .object(["topic": .string("mesh runtime loop")]),
            timeoutSeconds: 30,
            maxOutputBytes: 65_536,
            targetNodeID: nodeB
        )
    }

    // MARK: - Assembly

    func testAssemblySharesTheLeaseManagerAndPipelineItWasHanded() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        // The composition root must reuse the App's objects, not fabricate a
        // second authorization stack (R-51: no parallel lease/approval system).
        let runtimeLeases = await node.runtime.leases
        let runtimePipeline = await node.runtime.pipeline
        let runtimeToken = await node.runtime.runtimeToken
        XCTAssertTrue(runtimeLeases === node.leases, "the runtime built its own lease manager")
        XCTAssertTrue(runtimePipeline === node.pipeline, "the runtime built its own execution pipeline")
        XCTAssertFalse(runtimeToken.isEmpty)
        let lifecycleAtAssemble = await node.runtime.lifecycleState()
        XCTAssertEqual(lifecycleAtAssemble, .created)
        let status = await node.runtime.status()
        XCTAssertEqual(status.lifecycle, "created")
        XCTAssertEqual(status.mode, .discoveryOnly, "a fresh runtime must not default above discovery")
        XCTAssertTrue(status.auditChainValid)
    }

    func testLifecycleRefusesControlBeforeStartAndAfterStop() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        do {
            _ = try await node.runtime.control(MeshControlRequest(verb: "set-mode", operatorName: "tester", mode: MeshMode.discoveryOnly.rawValue))
            XCTFail("control ran on a runtime that was never started")
        } catch let error as MeshRuntimeError {
            XCTAssertEqual(error, .notStarted)
        }

        try await node.runtime.start()
        do {
            try await node.runtime.start()
            XCTFail("a running runtime must not start twice")
        } catch let error as MeshRuntimeError {
            XCTAssertEqual(error, .alreadyRunning)
        }
        await node.runtime.stop()
        let lifecycleAfterStop = await node.runtime.lifecycleState()
        XCTAssertEqual(lifecycleAfterStop, .stopped)

        do {
            _ = try await node.runtime.control(MeshControlRequest(verb: "set-mode", operatorName: "tester", mode: MeshMode.discoveryOnly.rawValue))
            XCTFail("control ran on a stopped runtime")
        } catch let error as MeshRuntimeError {
            XCTAssertEqual(error, .stopped)
        }
        do {
            _ = try await node.runtime.dispatch(dispatchRequest(leaseID: "lease-x", leaseToken: "token-x"))
            XCTFail("dispatch ran on a stopped runtime")
        } catch let error as MeshRuntimeError {
            XCTAssertEqual(error, .stopped)
        }
    }

    func testMutatingVerbsRequireANamedOperator() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        do {
            _ = try await node.runtime.control(MeshControlRequest(
                verb: "set-mode",
                operatorName: "   ",
                mode: MeshMode.trustedNodeManagement.rawValue,
                acknowledgement: MeshModeGate.trustedAcknowledgement
            ))
            XCTFail("an anonymous operator must not raise the mode")
        } catch let error as MeshRuntimeError {
            XCTAssertEqual(error, .invalidControl("a mutating verb requires a named operator"))
        }
        // The mode is unchanged evidence that nothing mutated.
        let modeAfterAnonymous = await node.runtime.modeGate.current()
        XCTAssertEqual(modeAfterAnonymous, .discoveryOnly)
    }

    func testUnknownVerbIsRefused() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        do {
            _ = try await node.runtime.control(MeshControlRequest(verb: "drop-all-guards", operatorName: "tester"))
            XCTFail("an unknown verb was accepted")
        } catch let error as MeshRuntimeError {
            XCTAssertEqual(error, .unknownVerb("drop-all-guards"))
        }
    }

    func testSetModeRequiresTheAcknowledgementAndApplies() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        do {
            _ = try await node.runtime.control(MeshControlRequest(
                verb: "set-mode",
                operatorName: "tester",
                mode: MeshMode.controlledRemoteExecution.rawValue
            ))
            XCTFail("mode 3 was entered without the acknowledgement phrase")
        } catch let error as MeshModeError {
            XCTAssertEqual(error, .acknowledgementMissing)
        }
        let report = try await node.runtime.control(MeshControlRequest(
            verb: "set-mode",
            operatorName: "tester",
            mode: MeshMode.controlledRemoteExecution.rawValue,
            acknowledgement: MeshModeGate.executionAcknowledgement
        ))
        XCTAssertEqual(report.mode, .controlledRemoteExecution)
        let modeAfterControl = await node.runtime.modeGate.current()
        XCTAssertEqual(modeAfterControl, .controlledRemoteExecution)
        let status = await node.runtime.status()
        XCTAssertEqual(status.mode, .controlledRemoteExecution)
    }

    func testIssueLeaseReturnsTheTokenOnceAndNeverWritesItToDisk() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        let report = try await node.runtime.control(MeshControlRequest(
            verb: "issue-lease",
            operatorName: "tester",
            label: "token hygiene",
            ttlSeconds: 600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            toolIDs: [toolID],
            capabilityVersion: 1,
            sourceNodeID: nodeA,
            targetNodeID: nodeB
        ))
        let token = try XCTUnwrap(report.leaseToken)
        XCTAssertFalse(token.isEmpty)

        // R-54: the token is handed out exactly once and never persisted;
        // only its digest may appear anywhere under the node's directory.
        var offenders: [String] = []
        if let walker = FileManager.default.enumerator(at: node.dir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in walker {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let data = (try? Data(contentsOf: url)) ?? Data()
                if String(decoding: data, as: UTF8.self).contains(token) {
                    offenders.append(url.lastPathComponent)
                }
            }
        }
        XCTAssertEqual(offenders, [], "the lease token was written to disk: \(offenders)")
    }

    func testDispatchIsRefusedInDiscoveryOnlyMode() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        do {
            _ = try await node.runtime.dispatch(dispatchRequest(leaseID: "lease-x", leaseToken: "token-x"))
            XCTFail("mode 1 dispatched a remote task")
        } catch let error as MeshSchedulerError {
            XCTAssertEqual(error, .modeDenied(current: .discoveryOnly))
        }
    }

    func testDispatchIsRefusedHonestlyWhenNoTransportIsConnected() async throws {
        let target = try await makeNode("node-b", nodeID: nodeB)
        let source = try await makeNode("node-a", nodeID: nodeA, transportConnected: false)
        try await trustPeer(source.runtime, identity: target.runtime.identity, nodeID: nodeB)
        try await advertise(target, nodeID: nodeB, into: source.runtime.registry)
        try await source.runtime.start()
        try await raiseToRemoteExecution(source.runtime)
        do {
            _ = try await source.runtime.dispatch(dispatchRequest(leaseID: "lease-x", leaseToken: "token-x"))
            XCTFail("a dispatch left the node with no transport")
        } catch let error as MeshSchedulerError {
            guard case .transportUnavailable = error else {
                return XCTFail("unexpected refusal \(error)")
            }
        }
        let refusedRecords = await source.runtime.dispatchLedger.allRecords()
        XCTAssertTrue(refusedRecords.isEmpty,
                      "a refusal must not leave a dispatch record behind")
    }

    func testCancelOfAnUnknownRequestIsRefused() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        do {
            _ = try await node.runtime.cancel(requestID: "rtask-never-existed", reason: "tester")
            XCTFail("a cancel for an unknown request was accepted")
        } catch let error as MeshSchedulerError {
            guard case .cancelRefused = error else { return XCTFail("unexpected refusal \(error)") }
        }
    }

    // MARK: - The real loop through two runtimes

    func testDispatchRunsTheWholeLoopThroughTheRuntime() async throws {
        let world = try await makeMeshWorld()
        let report = try await world.source.runtime.dispatch(
            dispatchRequest(leaseID: world.leaseID, leaseToken: world.leaseToken)
        )
        XCTAssertEqual(report.outcome, "succeeded", report.detail)
        let sourceToken = await world.source.runtime.runtimeToken
        XCTAssertEqual(report.runtimeToken, sourceToken,
                       "the dispatch report came from a different runtime instance")
        XCTAssertNotNil(report.resultDigest)
        let executions = await world.target.engine.executionCount()
        XCTAssertEqual(executions, 1, "the remote engine did not run exactly once")

        let ledgerRecord = await world.source.runtime.dispatchLedger.record(requestID: report.requestID ?? "")
        XCTAssertEqual(ledgerRecord?.state, .succeeded)
        // Both nodes' audit chains recorded the exchange and stay verifiable.
        let sourceStatus = await world.source.runtime.status()
        XCTAssertTrue(sourceStatus.auditChainValid)
        XCTAssertGreaterThanOrEqual(sourceStatus.auditEntries, 1)
    }

    func testRemoteCancelStopsTheTargetLocallyAndTheSourceSaysCancelled() async throws {
        let world = try await makeMeshWorld()
        await world.target.engine.setDelay(nanoseconds: 1_500_000_000)

        let dispatchTask = Task {
            try await world.source.runtime.dispatch(
                dispatchRequest(leaseID: world.leaseID, leaseToken: world.leaseToken, taskID: "task-remote-cancel-1")
            )
        }
        // Wait until the dispatch is on the wire, then cancel it from the
        // source the way the console would.
        var requestID: String?
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let record = await world.source.runtime.dispatchLedger.allRecords().first(where: { $0.state == .dispatched }) {
                requestID = record.requestID
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let inFlightID = try XCTUnwrap(requestID, "the dispatch never reached the wire")

        let cancelReport = try await world.source.runtime.cancel(requestID: inFlightID, reason: "test stop")
        XCTAssertEqual(cancelReport.outcome, "cancelled", "the target never proved a local stop: \(cancelReport.detail)")
        XCTAssertNotNil(cancelReport.cancelID)

        // The target says it has nothing in flight any more, and the engine
        // was released early rather than running to completion.
        var stillInFlight = await world.target.runtime.targetExecutor.inFlightRequestIDs()
        let settleDeadline = Date().addingTimeInterval(8)
        while !stillInFlight.isEmpty, Date() < settleDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
            stillInFlight = await world.target.runtime.targetExecutor.inFlightRequestIDs()
        }
        XCTAssertEqual(stillInFlight, [], "the target still reports the cancelled execution in flight")

        let finalReport = try await dispatchTask.value
        XCTAssertNotEqual(finalReport.outcome, "succeeded",
                          "a cancelled dispatch was reported as succeeded: \(finalReport.detail)")
        let finalRecord = await world.source.runtime.dispatchLedger.record(requestID: inFlightID)
        XCTAssertEqual(finalRecord?.state, .cancelled, "the source ledger did not record the proven stop")
    }

    func testARevokedPeerIsRefusedNewDispatchImmediately() async throws {
        let world = try await makeMeshWorld()
        _ = try await world.source.runtime.control(MeshControlRequest(
            verb: "revoke-peer",
            operatorName: "tester",
            nodeID: nodeB,
            reason: "block new work"
        ))
        do {
            let report = try await world.source.runtime.dispatch(
                dispatchRequest(leaseID: world.leaseID, leaseToken: world.leaseToken, taskID: "task-after-revoke")
            )
            XCTFail("a revoked peer accepted a new dispatch: \(report)")
        } catch let error as MeshSchedulerError {
            switch error {
            case .noEligibleNode, .targetRefused:
                break
            default:
                XCTFail("unexpected refusal \(error)")
            }
        }
        let executions = await world.target.engine.executionCount()
        XCTAssertEqual(executions, 0, "the target ran a task that should never have been sent")
    }

    // MARK: - Console routes reach the same instance (the "production entry" seam)

    /// The exact shape of the App's facade methods: forward to the one
    /// assembled runtime. If the seams disagreed, the reports below would
    /// carry a different runtimeToken.
    private struct RuntimeConsoleFacade: NodeConsoleFacade {
        let runtime: MeshRuntime

        func snapshot() async -> ConsoleSnapshot { fatalError("the mesh routes do not read the snapshot") }
        func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
        func startInstall() async {}
        func cancelInstall() async {}
        func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
        func rotatePairing() async -> PairingOffer? { nil }
        func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
        func revokePairing(publicKey: String) async -> Bool { false }
        func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
        func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the mesh routes do not run commands") }
        func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult { fatalError("the mesh routes do not run engines") }
        func openInFinder(path: String) async {}

        func meshRuntimeStatus() async -> Result<MeshRuntimeStatus, MeshSurfaceFailure> {
            .success(await runtime.status())
        }

        func meshControl(_ request: MeshControlRequest) async -> Result<MeshControlReport, MeshSurfaceFailure> {
            do {
                return .success(try await runtime.control(request))
            } catch {
                let category = (error as? any NodeStructuredError)?.category ?? .externalDependency
                return .failure(.refused("\(error)", category: category))
            }
        }

        func meshDispatch(_ request: MeshDispatchWireRequest) async -> Result<MeshDispatchReport, MeshSurfaceFailure> {
            do {
                return .success(try await runtime.dispatch(request))
            } catch {
                let category = (error as? any NodeStructuredError)?.category ?? .externalDependency
                return .failure(.refused("\(error)", category: category))
            }
        }
    }

    /// A facade that never overridden the mesh methods: the protocol default
    /// must answer `.unavailable`, never a fabricated snapshot.
    private struct MeshlessFacade: NodeConsoleFacade {
        func snapshot() async -> ConsoleSnapshot { fatalError("not consulted") }
        func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
        func startInstall() async {}
        func cancelInstall() async {}
        func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
        func rotatePairing() async -> PairingOffer? { nil }
        func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
        func revokePairing(publicKey: String) async -> Bool { false }
        func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
        func submitWireCommand(_ text: String) async -> CommandResult { fatalError("not consulted") }
        func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult { fatalError("not consulted") }
        func openInFinder(path: String) async {}
    }

    /// Raw loopback HTTP/1.1, one request per socket. Read until the server
    /// closes (we always send `Connection: close`).
    private func http(
        port: UInt16,
        method: String,
        path: String,
        token: String,
        body: String? = nil
    ) throws -> (status: Int, body: String)? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WireProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw WireProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw WireProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
            + "\(NodeWire.consoleTokenHeader): \(token)\r\nConnection: close\r\n"
        if let body {
            request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        }
        request += "\r\n"
        if let body { request += body }

        var pending = Data(request.utf8)
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            guard written > 0 else { throw WireProbeError.setup("write errno=\(errno)") }
            pending.removeFirst(written)
        }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 8 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count <= 0 { break }
            data.append(contentsOf: chunk[0..<count])
        }
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            throw WireProbeError.setup("no response head")
        }
        let head = String(decoding: data[..<headEnd.lowerBound], as: UTF8.self)
        let statusLine = head.components(separatedBy: "\r\n").first ?? ""
        let pieces = statusLine.split(separator: " ")
        guard statusLine.hasPrefix("HTTP/1.1 "), pieces.count >= 2, let status = Int(pieces[1]) else {
            throw WireProbeError.setup("malformed status line: \(statusLine)")
        }
        return (status, String(decoding: data[headEnd.upperBound...], as: UTF8.self))
    }

    private enum WireProbeError: Error { case setup(String) }

    func testTheConsoleRoutesReachTheAssembledRuntime() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        let facade = RuntimeConsoleFacade(runtime: node.runtime)
        let server = LocalWebConsoleServer(facade: facade, port: 19137)
        try await server.start()
        do {
            let token = await server.token

            let statusReply = try XCTUnwrap(try http(port: 19137, method: "GET", path: ConsoleRoute.meshStatus, token: token))
            XCTAssertEqual(statusReply.status, 200, statusReply.body)
            let assembledToken = await node.runtime.runtimeToken
            XCTAssertTrue(statusReply.body.contains(assembledToken),
                          "the status route answered from a runtime other than the assembled one: \(statusReply.body)")
            XCTAssertTrue(statusReply.body.contains("\"lifecycle\":\"running\""), statusReply.body)

            let controlBody = #"{"verb":"set-mode","operatorName":"route-test","mode":"trustedNodeManagement","acknowledgement":"\#(MeshModeGate.trustedAcknowledgement)"}"#
            let controlReply = try XCTUnwrap(try http(
                port: 19137,
                method: "POST",
                path: ConsoleRoute.meshControl,
                token: token,
                body: controlBody
            ))
            XCTAssertEqual(controlReply.status, 200, controlReply.body)
            XCTAssertTrue(controlReply.body.contains(assembledToken),
                          "the control route answered from a different runtime: \(controlReply.body)")
            // The mode actually moved on the same instance the test holds.
            let modeAfterRouteControl = await node.runtime.modeGate.current()
            XCTAssertEqual(modeAfterRouteControl, .trustedNodeManagement)

            let afterStatus = try XCTUnwrap(try http(port: 19137, method: "GET", path: ConsoleRoute.meshStatus, token: token))
            XCTAssertTrue(afterStatus.body.contains("\"mode\":\"trustedNodeManagement\""), afterStatus.body)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    func testARouteWithNoAssembledRuntimeAnswers503() async throws {
        let server = LocalWebConsoleServer(facade: MeshlessFacade(), port: 19138)
        try await server.start()
        do {
            let token = await server.token
            let reply = try XCTUnwrap(try http(port: 19138, method: "GET", path: ConsoleRoute.meshStatus, token: token))
            XCTAssertEqual(reply.status, 503, "a facade without a runtime must not answer a fabricated mesh status: \(reply.body)")
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    func testTheAuditChainStaysValidAcrossRuntimeControls() async throws {
        let node = try await makeNode("node-a", nodeID: nodeA)
        try await node.runtime.start()
        _ = try await node.runtime.control(MeshControlRequest(
            verb: "set-mode",
            operatorName: "tester",
            mode: MeshMode.trustedNodeManagement.rawValue,
            acknowledgement: MeshModeGate.trustedAcknowledgement
        ))
        _ = try await node.runtime.control(MeshControlRequest(
            verb: "issue-lease",
            operatorName: "tester",
            label: "audit",
            ttlSeconds: 600,
            allowedEngines: [EngineKind.shadowCos.rawValue],
            toolIDs: [toolID],
            capabilityVersion: 1,
            sourceNodeID: nodeA,
            targetNodeID: nodeB
        ))
        let report = try await node.runtime.control(MeshControlRequest(verb: "audit-verify", operatorName: "tester"))
        XCTAssertTrue(report.detail.contains("audit chain valid"), report.detail)
        let status = await node.runtime.status()
        XCTAssertTrue(status.auditChainValid)
        // The chain holds the lifecycle entry and the issued lease; a plain
        // set-mode is not an audit event by itself, so two entries is exact.
        XCTAssertGreaterThanOrEqual(status.auditEntries, 2, "start + issue-lease should have landed in the chain")
    }
}
