import XCTest
@testable import PopopxMacNode

/// P1-07 health and observability: every monitor is a pure projection over data
/// the node already holds, and the assembled report must never carry a token,
/// key, URL path, query string or local path.
final class NodeHealthMonitorTests: XCTestCase {
    private func makeHardware(
        freeDiskGB: Int64 = 512,
        totalDiskGB: Int64 = 1024
    ) -> MacHardwareProfile {
        MacHardwareProfile(
            chipName: "M4 Pro", modelIdentifier: "Mac16,7", cpuArchitecture: "arm64",
            logicalCPUCount: 14, physicalCPUCount: 14, performanceCoreCount: 10,
            efficiencyCoreCount: 4, memoryTotal: ByteCount(48 * 1024 * 1024 * 1024),
            freeDisk: ByteCount(freeDiskGB * 1024 * 1024 * 1024),
            totalDisk: ByteCount(totalDiskGB * 1024 * 1024 * 1024),
            systemVolumeName: "Macintosh HD",
            operatingSystem: "macOS 27", kernelVersion: "27.0.0", serialMasked: "•••••••4"
        )
    }

    private func makeSnapshot(_ configure: (inout ConsoleSnapshot) -> Void = { _ in }) -> ConsoleSnapshot {
        let profile = makeHardware()
        var snapshot = ConsoleSnapshot(
            node: NodeIdentity(nodeId: "test-node", publicKey: "test-key", displayName: "Test Node"),
            hardware: profile,
            plan: ModelPlan.recommend(for: profile),
            load: SystemLoad(
                cpuLoadPercent: 12,
                memoryUsed: ByteCount(8 * 1024 * 1024 * 1024),
                memoryPressure: .nominal,
                activeProcessCount: 240
            ),
            toolchain: [],
            install: InstallState(),
            bridge: BridgeStatus(daemon: .running, websocketConnected: true),
            pairing: nil,
            pairedDevices: [],
            descriptors: [],
            engines: [],
            settings: NodeSettings(),
            mesh: MeshSummary(),
            recentResults: [],
            lockdowns: [],
            vaults: [],
            consoleURL: "http://127.0.0.1:18920/"
        )
        snapshot.model = LocalModelCard.resolve(
            lightweight: false, modelRef: "llama3", modelReady: true, pull: .idle
        )
        configure(&snapshot)
        return snapshot
    }

    private func runtime(listening: Bool = true) -> NodeHealthRuntime {
        NodeHealthRuntime(
            listening: listening, loopback: true, consolePort: 18_920, viewers: 2, uptimeSeconds: 3_600
        )
    }

    private func row(_ report: NodeHealthReport, _ name: String) throws -> DependencyHealthRow {
        try XCTUnwrap(report.dependencies.first { $0.name == name }, "missing dependency row \(name)")
    }

    // MARK: Healthy baseline

    func testHealthySnapshotReportsOkAtSchemaOne() throws {
        let report = NodeHealthMonitor.assess(snapshot: makeSnapshot(), runtime: runtime())
        XCTAssertEqual(report.schemaVersion, NodeHealthMonitor.schemaVersion)
        XCTAssertEqual(report.schemaVersion, 1)
        XCTAssertEqual(report.overall, .ok)
        XCTAssertEqual(report.console.state, .ok)
        XCTAssertEqual(report.resources.state, .ok)
        XCTAssertEqual(report.scheduler.source, "compute")
        XCTAssertFalse(report.scheduler.enabled, "default compute config is off")
        XCTAssertNil(report.scheduler.successRate, "no terminal jobs means no rate, not zero")
        XCTAssertFalse(report.redaction.isEmpty)

        let data = try XCTUnwrap(NodeJSON.encodeLine(report))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\"schema_version\":1"), "the report must carry its own schema: \(text)")
        XCTAssertTrue(text.contains("\"redaction\""))
    }

    func testConsoleNotListeningIsCritical() {
        let report = NodeHealthMonitor.assess(snapshot: makeSnapshot(), runtime: runtime(listening: false))
        XCTAssertEqual(report.console.state, .critical)
        XCTAssertEqual(report.overall, .critical)
    }

    // MARK: Resource projections

    func testCriticalMemoryPressureIsCriticalEvenUnderLowCpu() {
        var snapshot = makeSnapshot()
        snapshot.load = SystemLoad(
            cpuLoadPercent: 5,
            memoryUsed: ByteCount(44 * 1024 * 1024 * 1024),
            memoryPressure: .critical,
            activeProcessCount: 300
        )
        let report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(report.resources.state, .critical)
        XCTAssertEqual(report.overall, .critical)
        XCTAssertGreaterThan(report.resources.memoryUsedPercent, 90)
    }

    func testDiskBelowTheConfiguredFloorIsCriticalAndNearItDegrades() {
        var settings = NodeSettings()
        settings.mesh.minFreeDiskGB = 40

        var belowFloor = makeSnapshot()
        belowFloor.hardware = makeHardware(freeDiskGB: 20)
        belowFloor.settings = settings
        XCTAssertEqual(
            NodeHealthMonitor.assess(snapshot: belowFloor, runtime: runtime()).resources.state,
            .critical,
            "compute refuses work below the floor, so this is an availability problem"
        )

        var nearFloor = makeSnapshot()
        nearFloor.hardware = makeHardware(freeDiskGB: 50)
        nearFloor.settings = settings
        XCTAssertEqual(
            NodeHealthMonitor.assess(snapshot: nearFloor, runtime: runtime()).resources.state,
            .degraded
        )
    }

    func testLiveDiskSampleOverridesTheLaunchDayProfile() {
        var settings = NodeSettings()
        settings.mesh.minFreeDiskGB = 40

        var snapshot = makeSnapshot()
        snapshot.settings = settings
        snapshot.hardware = makeHardware(freeDiskGB: 512)

        let stale = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(stale.resources.state, .ok, "the launch-day profile alone looks healthy")

        let live = ResourceMonitor.DiskSample(
            freeBytes: 5 * 1024 * 1024 * 1024,
            totalBytes: 1024 * 1024 * 1024 * 1024
        )
        let fresh = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime(), disk: live)
        XCTAssertEqual(fresh.resources.state, .critical, "today's disk wins over the memoised profile")
        XCTAssertLessThan(fresh.resources.freeDiskBytes, 40 * 1024 * 1024 * 1024)
        XCTAssertEqual(fresh.resources.totalDiskBytes, 1024 * 1024 * 1024 * 1024)
    }

    func testHighCpuAloneIsDegradedNotCritical() {
        var snapshot = makeSnapshot()
        snapshot.load = SystemLoad(
            cpuLoadPercent: 91,
            memoryUsed: ByteCount(8 * 1024 * 1024 * 1024),
            memoryPressure: .nominal,
            activeProcessCount: 240
        )
        let report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(report.resources.state, .degraded, "a busy node is not an incident")
        XCTAssertEqual(report.overall, .degraded)
    }

    // MARK: Scheduler metrics

    func testSchedulerMetricsComputeRatesFromAggregates() {
        var compute = ComputeSnapshot.disabled
        compute.enabled = true
        compute.queuedJobs = 2
        compute.activeWorkspaces = 1
        compute.completedJobs = 3
        compute.failedJobs = 1
        compute.cancelledJobs = 1
        compute.totalJobs = 8
        compute.averageDurationSeconds = 2.5

        let metrics = SchedulerMetrics.compute(from: compute)
        XCTAssertEqual(metrics.source, "compute")
        XCTAssertEqual(metrics.queuedJobs, 2)
        XCTAssertEqual(metrics.runningJobs, 1)
        XCTAssertEqual(metrics.completedJobs, 3)
        XCTAssertEqual(try XCTUnwrap(metrics.successRate), 3.0 / 5.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(metrics.failureRate), 1.0 / 5.0, accuracy: 0.0001,
                       "a cancellation is neither success nor failure")
        XCTAssertEqual(metrics.averageDurationSeconds, 2.5)
    }

    func testSchedulerMetricsFromTheRealSchedulerCountsAndTimestamps() async throws {
        let scheduler = EngineScheduler(maximumConcurrency: 4, defaultTimeoutSeconds: 5)
        _ = await scheduler.submit(SchedulerJob(id: "ok-1") {})
        _ = await scheduler.submit(SchedulerJob(id: "ok-2") {})
        _ = await scheduler.submit(SchedulerJob(id: "boom") {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"])
        })
        _ = await scheduler.submit(SchedulerJob(id: "held", requiresApproval: true) {})
        let rejected = await scheduler.reject("held", reason: "test")
        XCTAssertTrue(rejected)

        var records: [SchedulerRecord] = []
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            records = await scheduler.records(limit: 50)
            let terminal = records.filter { $0.state.isTerminal }.count
            if terminal >= 4 { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        let snapshot = await scheduler.snapshot()
        let metrics = SchedulerMetrics.scheduler(snapshot, records: records)
        XCTAssertEqual(metrics.source, "engine-scheduler")
        XCTAssertEqual(metrics.completedJobs, 2)
        XCTAssertEqual(metrics.failedJobs, 1)
        XCTAssertEqual(metrics.cancelledJobs, 1, "a rejected approval-held job is terminal cancelled")
        XCTAssertEqual(metrics.queuedJobs, 0)
        XCTAssertEqual(metrics.runningJobs, 0)
        XCTAssertEqual(metrics.totalJobs, 4)
        XCTAssertEqual(try XCTUnwrap(metrics.successRate), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(metrics.failureRate), 0.25, accuracy: 0.0001)
        let average = try XCTUnwrap(metrics.averageDurationSeconds)
        XCTAssertGreaterThanOrEqual(average, 0)
        XCTAssertLessThan(average, 5)
    }

    // MARK: Engine health

    func testSchedulerQueuesJoinTheReportAdditively() async throws {
        let gateway = CommandGateway(
            scheduler: EngineScheduler(maximumConcurrency: 1, defaultTimeoutSeconds: 5)
        )
        _ = await gateway.submit(id: "q-1") {}
        let deadline = Date().addingTimeInterval(5)
        var records: [SchedulerRecord] = []
        while Date() < deadline {
            records = await gateway.records(limit: 20)
            if records.contains(where: { $0.id == "q-1" && $0.state.isTerminal }) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        var row = SchedulerMetrics.scheduler(await gateway.snapshot(), records: records)
        row.source = "command-gateway"

        let plain = NodeHealthMonitor.assess(snapshot: makeSnapshot(), runtime: runtime())
        let withQueues = NodeHealthMonitor.assess(snapshot: makeSnapshot(), runtime: runtime(), schedulers: [row])
        XCTAssertTrue(plain.schedulerQueues.isEmpty, "the default reports no production scheduler queues")
        XCTAssertEqual(withQueues.schedulerQueues, [row], "production queues ride the report verbatim")
        XCTAssertEqual(withQueues.scheduler, plain.scheduler, "the compute metrics keep their slot")
        XCTAssertEqual(withQueues.overall, plain.overall, "queue metrics are observability, not a health signal")

        let data = try JSONEncoder().encode(withQueues)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("scheduler_queues"), "the additive field keeps a stable coding key")
        XCTAssertTrue(text.contains("command-gateway"))
    }

    // MARK: Engine health

    func testEngineRowsExposeRatesAndStates() throws {
        let rows = EngineHealthMonitor.rows(from: [
            EngineRuntime(kind: .shadowCos, enabled: false, runs: 3, failures: 3),
            EngineRuntime(kind: .chronoArk, enabled: true, busy: true),
            EngineRuntime(kind: .morningTv, enabled: true, runs: 4, failures: 1, lastDurationMs: 900),
            EngineRuntime(kind: .healthSentinel, enabled: true, runs: 4, failures: 3)
        ])
        XCTAssertEqual(rows.count, 4)

        let off = try XCTUnwrap(rows.first { $0.kind == EngineKind.shadowCos.rawValue })
        XCTAssertEqual(off.state, "off")
        XCTAssertEqual(off.successRate, 0, "a disabled engine keeps its history")

        let busy = try XCTUnwrap(rows.first { $0.kind == EngineKind.chronoArk.rawValue })
        XCTAssertEqual(busy.state, "busy")
        XCTAssertNil(busy.successRate, "no runs means no rate")

        let healthy = try XCTUnwrap(rows.first { $0.kind == EngineKind.morningTv.rawValue })
        XCTAssertEqual(healthy.state, "idle")
        XCTAssertEqual(try XCTUnwrap(healthy.successRate), 0.75, accuracy: 0.0001)
        XCTAssertEqual(healthy.lastDurationMs, 900)

        let failing = try XCTUnwrap(rows.first { $0.kind == EngineKind.healthSentinel.rawValue })
        XCTAssertEqual(failing.state, "degraded")
        XCTAssertEqual(try XCTUnwrap(failing.failureRate), 0.75, accuracy: 0.0001)
    }

    // MARK: Dependencies

    func testDependencyStatesTrackBridgeAndModelHonestly() throws {
        var snapshot = makeSnapshot()
        snapshot.bridge = BridgeStatus(daemon: .running, websocketConnected: false)
        var report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(try row(report, "smp-relay").state, .degraded)
        XCTAssertEqual(report.overall, .degraded, "an enabled relay with no control channel is visible")

        snapshot.bridge = BridgeStatus(daemon: .stopped)
        snapshot.model = LocalModelCard.resolve(lightweight: true, modelRef: "", modelReady: false, pull: .idle)
        report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(try row(report, "smp-relay").state, .off)
        XCTAssertEqual(try row(report, "ollama").state, .off, "lightweight mode needs no model")
        XCTAssertEqual(report.overall, .ok, "features that are off are choices, not incidents")

        snapshot.bridge = BridgeStatus(daemon: .missingBinary)
        snapshot.model = LocalModelCard.resolve(lightweight: false, modelRef: "llama3", modelReady: false, pull: .idle)
        report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(try row(report, "smp-relay").state, .unavailable)
        XCTAssertEqual(try row(report, "ollama").state, .degraded)
        XCTAssertEqual(report.overall, .degraded)
    }

    func testEnabledButUnusableGodsEyeDegradesTheOverall() throws {
        var snapshot = makeSnapshot()
        snapshot.godsEye = GodsEyeViewSnapshot(enabled: true, usable: false)
        let report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        XCTAssertEqual(try row(report, "gods-eye").state, .unavailable)
        XCTAssertEqual(report.overall, .degraded)
    }

    func testDependencyDetailsNeverCarrySecretsPathsOrQueries() throws {
        var snapshot = makeSnapshot()
        let webhookSecret = "sk-live-hidden-123"
        let webhookPathToken = "path-token-abc"
        let endpointQuerySecret = "endpoint-secret-xyz"
        let frigatePassword = "frigate-pass-42"
        let homePath = "/Users/owner/private"

        snapshot.settings.sentinel.webhookSecret = webhookSecret
        snapshot.settings.sentinel.webhookURL = "https://hooks.example.com/\(webhookPathToken)?key=\(webhookSecret)"
        snapshot.update = UpdateSnapshot(
            enabled: true, usable: true, manifestHost: "updates.popopx.test", lastCheckAt: Date()
        )
        snapshot.cctvql = CctvQLSnapshot(
            enabled: true, installed: true, usable: true, registered: true,
            transport: "http",
            endpoint: "http://cctv.local:9000/api?token=\(endpointQuerySecret)",
            binaryPath: "\(homePath)/bin/cctvql",
            frigateURL: "https://user:\(frigatePassword)@frigate.local:5000/api"
        )
        snapshot.delistd = DelistdSnapshot(
            enabled: true, installed: true, usable: true, binaryPath: "\(homePath)/bin/delistd"
        )
        snapshot.godsEye = GodsEyeViewSnapshot(
            enabled: true, usable: true, installPath: "\(homePath)/gods-eye", port: 8_888, running: true
        )

        let report = NodeHealthMonitor.assess(snapshot: snapshot, runtime: runtime())
        let data = try XCTUnwrap(NodeJSON.encodeLine(report))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for secret in [webhookSecret, webhookPathToken, endpointQuerySecret, frigatePassword, homePath] {
            XCTAssertFalse(text.contains(secret), "the report leaked \(secret): \(text)")
        }
        XCTAssertTrue(text.contains("frigate.local"), "the host itself is safe to report")
        XCTAssertTrue(text.contains("cctv.local"))
        XCTAssertTrue(text.contains("updates.popopx.test"))
        XCTAssertEqual(try row(report, "cctvql").state, .ok)
        XCTAssertEqual(try row(report, "delistd").state, .ok)
    }

    // MARK: Compute integration

    func testComputeSnapshotCarriesTerminalAggregatesAndAverageDuration() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-compute-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let manager = ComputeManager(
            dependencies: ComputeDependencies(
                workspacesDirectory: base.appendingPathComponent("workspaces", isDirectory: true),
                ledgerURL: base.appendingPathComponent("ledger/compute.json"),
                signer: ComputeReceiptSigner(key: Data("test-key-0123456789".utf8))
            ),
            config: ComputeConfig(enabled: true, profile: .personalNode, defaultRetention: .zeroRetention)
        )
        let accepted = await manager.submit(ComputeJobRequest(
            taskID: "health-1",
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "x", files: [ComputeSeedFile(name: "a.txt", text: "hello")])
        ))
        XCTAssertTrue(accepted.ok)

        var snapshot = await manager.snapshot(load: ComputeDependencies.neutralLoad)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, snapshot.completedJobs == 0 {
            try await Task.sleep(nanoseconds: 30_000_000)
            snapshot = await manager.snapshot(load: ComputeDependencies.neutralLoad)
        }
        XCTAssertEqual(snapshot.completedJobs, 1)
        XCTAssertEqual(snapshot.failedJobs, 0)
        XCTAssertEqual(snapshot.cancelledJobs, 0)
        XCTAssertEqual(snapshot.totalJobs, 1)
        let average = try XCTUnwrap(snapshot.averageDurationSeconds, "a completed job carries both timestamps")
        XCTAssertGreaterThanOrEqual(average, 0)

        let metrics = SchedulerMetrics.compute(from: snapshot)
        XCTAssertEqual(metrics.successRate, 1)
        XCTAssertEqual(metrics.failureRate, 0)
        XCTAssertEqual(metrics.completedJobs, 1)
    }
}
