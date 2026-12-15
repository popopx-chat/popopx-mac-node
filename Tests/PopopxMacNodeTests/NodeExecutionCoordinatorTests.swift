import XCTest
import CryptoKit
@testable import PopopxMacNode

/// Phase 2: the single production funnel. Every execution walks
/// principal → capability → zero-trust credential → runtime task → engine,
/// and cancellation is reported in phases, honestly flagging model-backed
/// engines whose compute cannot be physically interrupted.
final class NodeExecutionCoordinatorTests: XCTestCase {
    private actor DeviceDirectory {
        private struct Entry {
            let deviceID: String
            let capabilities: Set<String>
            var revoked = false
        }
        private var entries: [String: Entry] = [:]

        func add(publicKey: String, deviceID: String, capabilities: Set<String>) {
            entries[publicKey] = Entry(deviceID: deviceID, capabilities: capabilities)
        }

        func setRevoked(_ publicKey: String, _ value: Bool) {
            entries[publicKey]?.revoked = value
        }

        func device(_ publicKey: String) -> VerifiedDevice? {
            guard let entry = entries[publicKey] else { return nil }
            return VerifiedDevice(
                deviceID: entry.deviceID,
                publicKeyBase64URL: publicKey,
                admittedCapabilities: entry.capabilities,
                revoked: entry.revoked
            )
        }
    }

    private actor CallRecorder {
        private var calls: [CoordinatorEngineCall] = []
        func record(_ call: CoordinatorEngineCall) { calls.append(call) }
        func count() -> Int { calls.count }
        func first() -> CoordinatorEngineCall? { calls.first }
    }

    private struct Harness {
        let directory: DeviceDirectory
        let registry: VerifiedPrincipalRegistry
        let runtime: ExecutionTaskRuntime
        let sentinel: SentinelEventCollector
        let decision: ZeroTrustDecisionPoint
        let recorder: CallRecorder
        let coordinator: NodeExecutionCoordinator
        let session: VerifiedPrincipalSession
        let publicKey: String
    }

    private static let defaultCapabilities: Set<String> = [
        "engine.solo_autopilot",
        "engine.shadow_cos"
    ]

    private func mintSession(
        registry: VerifiedPrincipalRegistry,
        key: Curve25519.Signing.PrivateKey,
        publicKey: String,
        capabilities: Set<String>
    ) async throws -> VerifiedPrincipalSession {
        let challenge = try await registry.beginChallenge(publicKeyBase64URL: publicKey)
        let signature = try key.signature(for: Data(challenge.signingBody.utf8))
        return try await registry.mint(
            publicKeyBase64URL: publicKey,
            challenge: challenge,
            signatureBase64URL: MeshCrypto.base64URL(signature),
            capabilities: capabilities
        )
    }

    private func makeHarness(
        capabilities: Set<String> = NodeExecutionCoordinatorTests.defaultCapabilities,
        policyRules: [ZeroTrustRule]? = nil,
        sentinelRules: [SentinelRule] = SentinelRule.standard,
        sentinelOverride: SentinelEventCollector? = nil,
        operatorCapabilities: Set<String>? = nil,
        approvalGate: OneShotApprovalGate? = nil,
        behavior: @escaping @Sendable (CoordinatorEngineCall) async -> CommandResult
    ) async throws -> Harness {
        let directory = DeviceDirectory()
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = MeshCrypto.base64URL(key.publicKey.rawRepresentation)
        await directory.add(publicKey: publicKey, deviceID: "device-1", capabilities: capabilities)

        let registry = VerifiedPrincipalRegistry(
            deviceProvider: { key in await directory.device(key) },
            operatorCapabilities: operatorCapabilities
        )
        let session = try await mintSession(
            registry: registry, key: key, publicKey: publicKey, capabilities: capabilities
        )

        let runtime = ExecutionTaskRuntime(deadlineWatchdogs: false)
        let sentinel = sentinelOverride ?? SentinelEventCollector(rules: sentinelRules)
        let signer = ZeroTrustSigner(key: Data(repeating: 0x11, count: 32))
        let policy = ZeroTrustPolicy(rules: policyRules ?? [
            ZeroTrustRule(
                deviceID: "device-1",
                operations: Array(capabilities),
                resourcePrefixes: ["engine:"]
            )
        ])
        let decision = ZeroTrustDecisionPoint(signer: signer, policy: policy)
        let recorder = CallRecorder()
        let coordinator = NodeExecutionCoordinator(
            runtime: runtime,
            decisionPoint: decision,
            sentinel: sentinel,
            registry: registry,
            approvalGate: approvalGate,
            engineExecutor: { call in
                await recorder.record(call)
                return await behavior(call)
            }
        )
        return Harness(
            directory: directory, registry: registry, runtime: runtime,
            sentinel: sentinel, decision: decision, recorder: recorder,
            coordinator: coordinator, session: session, publicKey: publicKey
        )
    }

    private func okBehavior(_ call: CoordinatorEngineCall) async -> CommandResult {
        CommandResult(
            engine: EngineKind(rawValue: call.engine) ?? .soloAutopilot,
            ok: true,
            headline: "engine card for \(call.action)"
        )
    }

    /// Sleeps cooperatively, so a cancellation lets the task settle.
    private let cooperativeHang: @Sendable (CoordinatorEngineCall) async -> CommandResult = { call in
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        return CommandResult(
            engine: EngineKind(rawValue: call.engine) ?? .soloAutopilot,
            ok: true,
            headline: "late completion"
        )
    }

    private func waitForRunning(
        _ coordinator: NodeExecutionCoordinator,
        timeout: TimeInterval = 5
    ) async -> CoordinatorTaskSummary? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let running = await coordinator.snapshot().activeTasks.first(where: { $0.state == "running" }) {
                return running
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    // MARK: The funnel

    func testSuccessfulExecutionWalksTheWholeFunnel() async throws {
        let harness = try await makeHarness(behavior: okBehavior)
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: ["topic": .string("demo")],
            origin: .localConsole,
            correlationID: "corr-42"
        )
        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(report.correlationID, "corr-42")
        XCTAssertTrue(report.taskID.hasPrefix("exec-"))
        XCTAssertEqual(report.engineResult?.headline, "engine card for run")

        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 1)
        let call = await harness.recorder.first()
        XCTAssertEqual(call?.taskID, report.taskID)
        XCTAssertEqual(call?.correlationID, "corr-42")
        XCTAssertEqual(call?.origin, .localConsole)
        XCTAssertEqual(call?.payload["topic"], .string("demo"))

        let counters = await harness.decision.counters()
        XCTAssertEqual(counters["issued"], 1)
        XCTAssertEqual(counters["redeemed"], 1)
        let events = await harness.sentinel.eventCount()
        XCTAssertEqual(events, 0, "a clean run records no sentinel event")

        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.subject, "engine:solo_autopilot.run")
        XCTAssertEqual(record?.state, .completed)
    }

    /// 阶段三(4)：审计写入失败必须拒绝高风险操作。The sentinel admits an
    /// irreversible engine only after its admission row is on disk; an
    /// unwritable ledger blocks the operation before the engine runs.
    func testUnwritableAuditLedgerBlocksAHighRiskEngineBeforeExecution() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-audit-gate-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let ledgerURL = directory.appendingPathComponent("sentinel.json")
        // A newer schema puts the collector into its read-only state without
        // touching permissions, which keeps the fixture deterministic.
        try Data(#"{"schema_version": 99, "saved_at": "2026-12-12T00:00:00Z", "payload": {"entries": []}}"#.utf8)
            .write(to: ledgerURL)
        let sentinel = SentinelEventCollector(ledgerURL: ledgerURL)
        let warning = await sentinel.warning()
        XCTAssertNotNil(warning, "fixture must put the collector in its read-only state")

        let harness = try await makeHarness(
            capabilities: ["engine.phantom_sentinel"],
            sentinelOverride: sentinel,
            behavior: okBehavior
        )
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "phantom_sentinel",
            action: "lockdown",
            payload: [:],
            origin: .phoneCommand
        )
        XCTAssertEqual(report.outcome, .blocked)
        XCTAssertTrue(report.detail.contains("audit trail unavailable"), report.detail)
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0, "the engine must never run without an audit trail")
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .failed)
    }

    private func makeApprovalGate() -> OneShotApprovalGate {
        OneShotApprovalGate(
            signer: OneShotApprovalSigner(key: Data(repeating: 0x22, count: 32))
        )
    }

    func testHighRiskEngineWithAWritableLedgerExecutesAfterTheAdmissionRow() async throws {
        let harness = try await makeHarness(
            capabilities: ["engine.phantom_sentinel"],
            behavior: okBehavior
        )
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "phantom_sentinel",
            action: "lockdown",
            payload: [:],
            origin: .phoneCommand
        )
        XCTAssertEqual(report.outcome, .completed)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.map(\.event.kind), ["operation_admitted", "completed"])
        let admitted = trail[0].event
        XCTAssertEqual(admitted.severity, .info)
        XCTAssertEqual(admitted.evidence["taskID"], report.taskID)
        XCTAssertEqual(admitted.evidence["engine"], "phantom_sentinel")
        XCTAssertEqual(admitted.evidence["action"], "lockdown")
        let completed = trail[1].event
        XCTAssertEqual(completed.severity, .info)
        XCTAssertEqual(completed.evidence["taskID"], report.taskID)
        XCTAssertEqual(completed.evidence["engine"], "phantom_sentinel")
        XCTAssertEqual(completed.evidence["action"], "lockdown")
        XCTAssertEqual(completed.evidence["checksum"]?.count, 64)
        XCTAssertTrue(completed.detail.contains("completed"), completed.detail)

        // The control: an ordinary engine still writes no admission row.
        let ordinary = try await makeHarness(behavior: okBehavior)
        _ = await ordinary.coordinator.execute(
            session: ordinary.session,
            engine: "solo_autopilot",
            action: "run",
            payload: [:],
            origin: .localConsole
        )
        let events = await ordinary.sentinel.eventCount()
        XCTAssertEqual(events, 0)
    }

    func testCompletedAuditChecksumMatchesTheProducedArtifact() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-audit-artifact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let artifact = directory.appendingPathComponent("watermarked.mp4")
        let bytes = Data(repeating: 0x5A, count: 4096)
        try bytes.write(to: artifact)
        let expected = try XCTUnwrap(UpdateDigest.sha256Hex(ofFile: artifact))

        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            behavior: { call in
                CommandResult(
                    engine: .zeroTrustWarroom,
                    ok: true,
                    headline: "watermarked",
                    artifacts: [artifact.path]
                )
            }
        )
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "status",
            payload: [:],
            origin: .localConsole
        )
        XCTAssertEqual(report.outcome, .completed)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.map(\.event.kind), ["operation_admitted", "completed"])
        let completed = trail[1].event
        XCTAssertEqual(completed.evidence["checksum"], expected)
        XCTAssertEqual(completed.evidence["artifactCount"], "1")
        XCTAssertEqual(completed.evidence["artifact"], artifact.path)
        XCTAssertEqual(completed.evidence["taskID"], report.taskID)
    }

    func testUnknownEngineIsRefusedBeforeAnyTask() async throws {
        let harness = try await makeHarness(behavior: okBehavior)
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "nonexistent_engine",
            action: "run",
            payload: [:],
            origin: .localConsole
        )
        XCTAssertEqual(report.outcome, .refused)
        XCTAssertEqual(report.taskID, "-")
        XCTAssertTrue(report.detail.contains("unknown engine"))
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0)
        let records = await harness.runtime.allRecords()
        XCTAssertTrue(records.isEmpty)
    }

    func testRevokedDeviceIsRefusedAndAudited() async throws {
        let harness = try await makeHarness(behavior: okBehavior)
        // Revoke the session's own device in the live directory.
        await harness.directory.setRevoked(harness.publicKey, true)
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: [:],
            origin: .phoneCommand
        )
        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("revoked"), report.detail)
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertTrue(trail.contains { $0.event.kind == "auth_failure" })
    }

    func testPolicyDenialRefusesBeforeDispatch() async throws {
        let harness = try await makeHarness(policyRules: [], behavior: okBehavior)
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: [:],
            origin: .localConsole
        )
        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("authorization refused"), report.detail)
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertTrue(trail.contains { $0.event.kind == "policy_denial" })
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .failed)
        let counters = await harness.decision.counters()
        XCTAssertEqual(counters["refused"], 1)
    }

    func testFailedEngineMapsToFailureAndRecordsTheEvent() async throws {
        let harness = try await makeHarness(behavior: { call in
            CommandResult(
                engine: EngineKind(rawValue: call.engine) ?? .soloAutopilot,
                ok: false,
                headline: "boom"
            )
        })
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: [:],
            origin: .agentPipeline
        )
        XCTAssertEqual(report.outcome, .failed)
        XCTAssertEqual(report.engineResult?.headline, "boom")
        let trail = await harness.sentinel.auditTrail()
        XCTAssertTrue(trail.contains { $0.event.kind == "step_failed" })
    }

    func testPauseRuleMapsAFailureToPaused() async throws {
        let rules = [SentinelRule(kind: "step_failed", action: .pauseTask, reason: "pause on failure")]
        let harness = try await makeHarness(sentinelRules: rules, behavior: { call in
            CommandResult(
                engine: EngineKind(rawValue: call.engine) ?? .soloAutopilot,
                ok: false,
                headline: "boom"
            )
        })
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: [:],
            origin: .agentPipeline
        )
        XCTAssertEqual(report.outcome, .paused)
    }

    // MARK: Cancellation phases

    func testCooperativeCancelReportsStoppingThenTerminates() async throws {
        let harness = try await makeHarness(behavior: cooperativeHang)
        let execution = Task {
            await harness.coordinator.execute(
                session: harness.session,
                engine: "solo_autopilot",
                action: "run",
                payload: [:],
                origin: .phoneCommand
            )
        }
        let maybeRunning = await waitForRunning(harness.coordinator)
        let running = try XCTUnwrap(maybeRunning)
        let cancellation = await harness.coordinator.cancel(
            taskID: running.taskID, session: harness.session, reason: "user asked"
        )
        XCTAssertEqual(cancellation.phase, .executionStopping)
        XCTAssertFalse(cancellation.engineMayKeepRunning)

        let report = await execution.value
        XCTAssertEqual(report.outcome, .cancelled)
        let snapshot = await harness.coordinator.snapshot()
        XCTAssertEqual(snapshot.stateCounts["cancelled"], 1)
    }

    func testModelEngineCancelFlagsEngineMayKeepRunning() async throws {
        let harness = try await makeHarness(behavior: cooperativeHang)
        let execution = Task {
            await harness.coordinator.execute(
                session: harness.session,
                engine: "shadow_cos",
                action: "briefing",
                payload: [:],
                origin: .localConsole
            )
        }
        let maybeRunning = await waitForRunning(harness.coordinator)
        let running = try XCTUnwrap(maybeRunning)
        let cancellation = await harness.coordinator.cancel(
            taskID: running.taskID, session: harness.session, reason: "stop"
        )
        XCTAssertEqual(cancellation.phase, .executionStopping)
        XCTAssertTrue(cancellation.engineMayKeepRunning, "loopback model inference cannot be physically interrupted")
        _ = await execution.value
    }

    func testNonOwnerCannotCancelAnotherDevicesTask() async throws {
        let harness = try await makeHarness(behavior: cooperativeHang)
        let key2 = Curve25519.Signing.PrivateKey()
        let publicKey2 = MeshCrypto.base64URL(key2.publicKey.rawRepresentation)
        await harness.directory.add(
            publicKey: publicKey2, deviceID: "device-2",
            capabilities: NodeExecutionCoordinatorTests.defaultCapabilities
        )
        let session2 = try await mintSession(
            registry: harness.registry, key: key2, publicKey: publicKey2,
            capabilities: NodeExecutionCoordinatorTests.defaultCapabilities
        )
        let execution = Task {
            await harness.coordinator.execute(
                session: harness.session,
                engine: "solo_autopilot",
                action: "run",
                payload: [:],
                origin: .phoneCommand
            )
        }
        let maybeRunning = await waitForRunning(harness.coordinator)
        let running = try XCTUnwrap(maybeRunning)
        let refusal = await harness.coordinator.cancel(
            taskID: running.taskID, session: session2, reason: "not mine"
        )
        XCTAssertEqual(refusal.phase, .cancellationFailed)
        XCTAssertTrue(refusal.detail.contains("does not own"), refusal.detail)
        // The owner can still stop it.
        let ownerCancel = await harness.coordinator.cancel(
            taskID: running.taskID, session: harness.session, reason: "mine"
        )
        XCTAssertEqual(ownerCancel.phase, .executionStopping)
        _ = await execution.value
    }

    func testOperatorSessionCanCancelAcrossDevices() async throws {
        let harness = try await makeHarness(
            operatorCapabilities: ["runtime.cancel"],
            behavior: cooperativeHang
        )
        let operatorSession = try await harness.registry.mintOperatorSession(capabilities: ["runtime.cancel"])

        let execution = Task {
            await harness.coordinator.execute(
                session: harness.session,
                engine: "solo_autopilot",
                action: "run",
                payload: [:],
                origin: .phoneCommand
            )
        }
        let maybeRunning = await waitForRunning(harness.coordinator)
        let running = try XCTUnwrap(maybeRunning)
        let cancellation = await harness.coordinator.cancel(
            taskID: running.taskID, session: operatorSession, reason: "operator stop"
        )
        XCTAssertEqual(cancellation.phase, .executionStopping)
        _ = await execution.value
    }

    func testDeadlineTickCancelsTheRunningTask() async throws {
        let harness = try await makeHarness(behavior: cooperativeHang)
        let execution = Task {
            await harness.coordinator.execute(
                session: harness.session,
                engine: "solo_autopilot",
                action: "run",
                payload: [:],
                origin: .localConsole,
                timeoutSeconds: 0.05
            )
        }
        let maybeRunning = await waitForRunning(harness.coordinator)
        _ = try XCTUnwrap(maybeRunning)
        await harness.coordinator.tick(now: Date().addingTimeInterval(30))
        let report = await execution.value
        XCTAssertEqual(report.outcome, .cancelled)
        XCTAssertTrue(report.detail.contains("deadline"), report.detail)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertTrue(trail.isEmpty, "a deadline sweep is not a sentinel failure event")
    }

    // MARK: Human approval gate

    func testWarroomWatermarkWithoutCredentialPausesInAwaitingApproval() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: okBehavior
        )
        let payload: [String: JSONValue] = [
            "source": .string("clip.mp4"),
            "owner": .string("owner-a")
        ]
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "embed",
            payload: payload,
            origin: .localConsole
        )
        XCTAssertEqual(report.outcome, .paused)
        XCTAssertTrue(report.detail.contains("awaitingApproval"), report.detail)
        let expected = NodeExecutionCoordinator.approvalBinding(
            engine: "zero_trust_warroom", action: "embed", payload: payload)
        XCTAssertEqual(report.approvalKind, expected.kind)
        XCTAssertEqual(report.approvalTarget, expected.target)
        XCTAssertEqual(report.approvalDigest, expected.digest)
        let approvalID = try XCTUnwrap(report.approvalID)
        XCTAssertNil(report.engineResult)

        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .awaitingApproval)
        XCTAssertEqual(record?.gates, [.identity, .authorization, .approval])
        XCTAssertEqual(record?.satisfied, [.identity, .authorization])
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0, "no engine dispatch before the human approval is consumed")
        let events = await harness.sentinel.eventCount()
        XCTAssertEqual(events, 0, "a paused approval has not been admitted yet")

        let ticketValue = await gate.ticket(id: approvalID)
        let ticket = try XCTUnwrap(ticketValue)
        XCTAssertEqual(ticket.binding.kind, expected.kind)
        XCTAssertEqual(ticket.binding.target, expected.target)
        XCTAssertEqual(ticket.binding.digest, expected.digest)
        let mappedTask = await harness.coordinator.taskID(forApprovalID: approvalID)
        XCTAssertEqual(mappedTask, report.taskID)
    }

    func testApprovedWarroomEmbedExecutesOnceAndClosesTheAuditTrail() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: okBehavior
        )
        let payload: [String: JSONValue] = ["source": .string("clip.mp4")]
        let pending = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "embed",
            payload: payload,
            origin: .localConsole
        )
        XCTAssertEqual(pending.outcome, .paused)
        let approvalID = try XCTUnwrap(pending.approvalID)
        let ticketValue = await gate.ticket(id: approvalID)
        let ticket = try XCTUnwrap(ticketValue)
        let decided = try await gate.decide(
            id: approvalID, verb: "approve", receipt: ticket.receipt)
        XCTAssertEqual(decided, .approved)

        let final = await harness.coordinator.resolveApproval(
            taskID: pending.taskID,
            session: harness.session,
            approvalID: approvalID,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(final.outcome, .completed)
        XCTAssertEqual(final.taskID, pending.taskID)
        XCTAssertEqual(final.approvalID, approvalID)
        XCTAssertEqual(final.approvalDigest, pending.approvalDigest)
        XCTAssertEqual(final.engineResult?.headline, "engine card for embed")
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 1)
        let record = await harness.runtime.record(pending.taskID)
        XCTAssertEqual(record?.state, .completed)
        XCTAssertEqual(record?.gates, [.identity, .authorization, .approval])
        XCTAssertEqual(record?.satisfied, [.identity, .authorization, .approval])
        let gateState = await gate.state(id: approvalID)
        XCTAssertEqual(gateState, .consumed)

        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.map(\.event.kind), ["operation_admitted", "completed"])
        let admitted = trail[0].event
        XCTAssertEqual(admitted.evidence["taskID"], pending.taskID)
        XCTAssertEqual(admitted.evidence["engine"], "zero_trust_warroom")
        XCTAssertEqual(admitted.evidence["action"], "embed")
        XCTAssertEqual(admitted.evidence["approvalID"], approvalID)
        XCTAssertEqual(admitted.evidence["approvalDigest"], pending.approvalDigest)
        let completed = trail[1].event
        XCTAssertEqual(completed.evidence["taskID"], pending.taskID)
        XCTAssertEqual(completed.evidence["engine"], "zero_trust_warroom")
        XCTAssertEqual(completed.evidence["action"], "embed")
        XCTAssertEqual(completed.evidence["approvalID"], approvalID)
        XCTAssertEqual(completed.evidence["checksum"]?.count, 64)

        // One-shot: the consumed credential cannot authorize a second run.
        do {
            _ = try await gate.authorize(
                id: approvalID,
                receipt: ticket.receipt,
                kind: ticket.binding.kind,
                target: ticket.binding.target,
                digest: ticket.binding.digest
            )
            XCTFail("a consumed approval must not authorize twice")
        } catch let error as OneShotApprovalError {
            XCTAssertEqual(error, .alreadyUsed)
        }
        let mappedAfter = await harness.coordinator.taskID(forApprovalID: approvalID)
        XCTAssertNil(mappedAfter)
        let replay = await harness.coordinator.resolveApproval(
            taskID: pending.taskID,
            session: harness.session,
            approvalID: approvalID,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(replay.outcome, .refused)
        let callsAfterReplay = await harness.recorder.count()
        XCTAssertEqual(callsAfterReplay, 1)
    }

    func testExecuteConsumesAnExternallyApprovedTicketAndRefusesReuse() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: okBehavior
        )
        let payload: [String: JSONValue] = [
            "source": .string("clip.mp4"),
            "leak": .string("owner-a")
        ]
        let binding = NodeExecutionCoordinator.approvalBinding(
            engine: "zero_trust_warroom", action: "trace", payload: payload)
        let ticket = try await gate.request(
            kind: binding.kind,
            target: binding.target,
            digest: binding.digest,
            title: "approve trace"
        )
        _ = try await gate.decide(id: ticket.id, verb: "approve", receipt: ticket.receipt)
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "trace",
            payload: payload,
            origin: .localConsole,
            approvalID: ticket.id,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(report.approvalID, ticket.id)
        XCTAssertEqual(report.approvalDigest, binding.digest)
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 1)
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.gates, [.identity, .authorization, .approval])
        XCTAssertEqual(record?.satisfied, [.identity, .authorization, .approval])
        let gateState = await gate.state(id: ticket.id)
        XCTAssertEqual(gateState, .consumed)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.map(\.event.kind), ["operation_admitted", "completed"])

        let replayed = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "trace",
            payload: payload,
            origin: .localConsole,
            approvalID: ticket.id,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(replayed.outcome, .refused)
        XCTAssertTrue(replayed.detail.contains("already used"), replayed.detail)
        let callsAfterReplay = await harness.recorder.count()
        XCTAssertEqual(callsAfterReplay, 1)
        let replayedRecord = await harness.runtime.record(replayed.taskID)
        XCTAssertEqual(replayedRecord?.state, .awaitingApproval)
        XCTAssertEqual(replayedRecord?.satisfied, [.identity, .authorization])
    }

    func testTamperedWarroomPayloadFailsWithBindingMismatch() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: okBehavior
        )
        let approvedPayload: [String: JSONValue] = [
            "source": .string("clip.mp4"),
            "leak": .string("owner-a")
        ]
        let binding = NodeExecutionCoordinator.approvalBinding(
            engine: "zero_trust_warroom", action: "embed", payload: approvedPayload)
        let ticket = try await gate.request(
            kind: binding.kind,
            target: binding.target,
            digest: binding.digest,
            title: "approve embed"
        )
        _ = try await gate.decide(id: ticket.id, verb: "approve", receipt: ticket.receipt)

        let tampered: [String: JSONValue] = [
            "source": .string("clip.mp4"),
            "leak": .string("owner-b")
        ]
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "embed",
            payload: tampered,
            origin: .localConsole,
            approvalID: ticket.id,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(report.outcome, .refused)
        XCTAssertTrue(report.detail.contains("bindingMismatch"), report.detail)
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0, "a payload changed after approval must never reach the engine")
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .awaitingApproval)
        let gateState = await gate.state(id: ticket.id)
        XCTAssertEqual(gateState, .approved, "the mismatched credential is not consumed")
        let trail = await harness.sentinel.auditTrail()
        XCTAssertTrue(trail.contains { entry in
            entry.event.kind == "policy_denial"
                && (entry.event.evidence["approvalError"]?.contains("bindingMismatch") ?? false)
        })
        XCTAssertFalse(trail.contains { $0.event.kind == "operation_admitted" })
    }

    func testUnapprovedWarroomCredentialPausesWithoutDispatch() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: okBehavior
        )
        let payload: [String: JSONValue] = ["source": .string("clip.mp4")]
        let binding = NodeExecutionCoordinator.approvalBinding(
            engine: "zero_trust_warroom", action: "embed", payload: payload)
        let ticket = try await gate.request(
            kind: binding.kind,
            target: binding.target,
            digest: binding.digest,
            title: "approve embed"
        )
        let report = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "embed",
            payload: payload,
            origin: .localConsole,
            approvalID: ticket.id,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(report.outcome, .paused)
        XCTAssertTrue(report.detail.contains("not been approved"), report.detail)
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0)
        let record = await harness.runtime.record(report.taskID)
        XCTAssertEqual(record?.state, .awaitingApproval)
        let gateState = await gate.state(id: ticket.id)
        XCTAssertEqual(gateState, .pendingUserApproval)
    }

    func testExplicitRequiresApprovalFlagGatesAndAuditsAnOrdinaryEngine() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(approvalGate: gate, behavior: okBehavior)
        let payload: [String: JSONValue] = [
            "topic": .string("demo"),
            "requiresApproval": .bool(true)
        ]
        let pending = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: payload,
            origin: .localConsole
        )
        XCTAssertEqual(pending.outcome, .paused)
        let approvalID = try XCTUnwrap(pending.approvalID)
        let record = await harness.runtime.record(pending.taskID)
        XCTAssertEqual(record?.state, .awaitingApproval)
        XCTAssertEqual(record?.gates, [.identity, .authorization, .approval])
        let calls = await harness.recorder.count()
        XCTAssertEqual(calls, 0)

        let ticketValue = await gate.ticket(id: approvalID)
        let ticket = try XCTUnwrap(ticketValue)
        _ = try await gate.decide(id: approvalID, verb: "approve", receipt: ticket.receipt)
        let final = await harness.coordinator.resolveApproval(
            taskID: pending.taskID,
            session: harness.session,
            approvalID: approvalID,
            approvalReceipt: ticket.receipt
        )
        XCTAssertEqual(final.outcome, .completed)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.map(\.event.kind), ["operation_admitted", "completed"])
    }

    func testWarroomCancellationAfterApprovalRecordsCancelledAuditEvent() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: cooperativeHang
        )
        let payload: [String: JSONValue] = ["source": .string("clip.mp4")]
        let binding = NodeExecutionCoordinator.approvalBinding(
            engine: "zero_trust_warroom", action: "embed", payload: payload)
        let ticket = try await gate.request(
            kind: binding.kind,
            target: binding.target,
            digest: binding.digest,
            title: "approve embed"
        )
        _ = try await gate.decide(id: ticket.id, verb: "approve", receipt: ticket.receipt)
        let execution = Task {
            await harness.coordinator.execute(
                session: harness.session,
                engine: "zero_trust_warroom",
                action: "embed",
                payload: payload,
                origin: .localConsole,
                approvalID: ticket.id,
                approvalReceipt: ticket.receipt
            )
        }
        let maybeRunning = await waitForRunning(harness.coordinator)
        let running = try XCTUnwrap(maybeRunning)
        let cancellation = await harness.coordinator.cancel(
            taskID: running.taskID, session: harness.session, reason: "stop export")
        XCTAssertNotEqual(cancellation.phase, .cancellationFailed)
        let report = await execution.value
        XCTAssertEqual(report.outcome, .cancelled)
        let trail = await harness.sentinel.auditTrail()
        XCTAssertEqual(trail.map(\.event.kind), ["operation_admitted", "cancelled"])
        XCTAssertEqual(trail[1].event.evidence["taskID"], report.taskID)
        XCTAssertEqual(trail[1].event.evidence["approvalID"], ticket.id)
        XCTAssertEqual(trail[1].event.evidence["engine"], "zero_trust_warroom")
        XCTAssertEqual(trail[1].event.evidence["action"], "embed")
    }

    func testCancellingOrRejectingAPendingApprovalRevokesTheTicket() async throws {
        let gate = makeApprovalGate()
        let harness = try await makeHarness(
            capabilities: ["engine.zero_trust_warroom"],
            approvalGate: gate,
            behavior: okBehavior
        )
        let payload: [String: JSONValue] = ["source": .string("clip.mp4")]
        let pending = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "embed",
            payload: payload,
            origin: .localConsole
        )
        let approvalID = try XCTUnwrap(pending.approvalID)
        let _ = await harness.coordinator.cancel(
            taskID: pending.taskID, session: harness.session, reason: "owner changed mind")
        let record = await harness.runtime.record(pending.taskID)
        XCTAssertEqual(record?.state, .cancelled)
        let gateState = await gate.state(id: approvalID)
        XCTAssertEqual(gateState, .denied)
        let mapped = await harness.coordinator.taskID(forApprovalID: approvalID)
        XCTAssertNil(mapped)

        let second = await harness.coordinator.execute(
            session: harness.session,
            engine: "zero_trust_warroom",
            action: "embed",
            payload: payload,
            origin: .localConsole
        )
        let secondID = try XCTUnwrap(second.approvalID)
        let cancelled = await harness.coordinator.cancelPendingApproval(
            approvalID: secondID, reason: "owner rejected")
        XCTAssertTrue(cancelled)
        let secondRecord = await harness.runtime.record(second.taskID)
        XCTAssertEqual(secondRecord?.state, .cancelled)
        let secondGateState = await gate.state(id: secondID)
        XCTAssertEqual(secondGateState, .denied)
    }

    // MARK: Snapshot

    func testSnapshotExposesRuntimeTruth() async throws {
        let harness = try await makeHarness(behavior: okBehavior)
        let first = await harness.coordinator.execute(
            session: harness.session,
            engine: "solo_autopilot",
            action: "run",
            payload: [:],
            origin: .localConsole,
            correlationID: "corr-a"
        )
        _ = await harness.coordinator.execute(
            session: harness.session,
            engine: "shadow_cos",
            action: "briefing",
            payload: [:],
            origin: .phoneCommand,
            correlationID: "corr-b"
        )
        let snapshot = await harness.coordinator.snapshot()
        XCTAssertEqual(snapshot.stateCounts["completed"], 2)
        XCTAssertTrue(snapshot.activeTasks.isEmpty)
        XCTAssertEqual(snapshot.recentTerminal.count, 2)
        let entry = snapshot.recentTerminal.first { $0.taskID == first.taskID }
        XCTAssertEqual(entry?.correlationID, "corr-a")
        XCTAssertEqual(entry?.engine, "solo_autopilot")
        XCTAssertEqual(entry?.origin, .localConsole)
        XCTAssertEqual(snapshot.decisionCounters["issued"], 2)
        XCTAssertEqual(snapshot.decisionCounters["redeemed"], 2)
        XCTAssertEqual(snapshot.sentinelEventCount, 0)
        XCTAssertNil(snapshot.runtimeWarning)
    }
}
