import Foundation

/// P1-07 health and observability: one redacted report assembled from data the
/// node already holds. Every monitor here is a pure projection — nothing dials,
/// spawns or reads a file. That is deliberate: `/api/health` is polled, so it
/// must cost a snapshot read and nothing more. Live probes stay where they
/// already live (the assistant doctor, the update check, the discovery scan).
///
/// Redaction rule for every section: numbers, enum cases and URL *hosts* only.
/// No token, key, URL path/query, filesystem path or free-text component error
/// ever enters the report, because such text is the exact place a secret leaks.
public enum NodeHealthState: String, Codable, Sendable, Equatable, CaseIterable {
    case ok
    case degraded
    case critical

    var severity: Int {
        switch self {
        case .ok: return 0
        case .degraded: return 1
        case .critical: return 2
        }
    }

    /// The worse of two states. `overall` folds section states through this.
    public static func worst(_ lhs: NodeHealthState, _ rhs: NodeHealthState) -> NodeHealthState {
        lhs.severity >= rhs.severity ? lhs : rhs
    }
}

/// Where the console is answering and for how long. Supplied by the server, not
/// the facade: listening/port/viewer facts live with the listener.
public struct NodeHealthRuntime: Codable, Sendable, Equatable {
    public var listening: Bool
    public var loopback: Bool
    public var consolePort: UInt16
    public var viewers: Int
    public var uptimeSeconds: Int

    public init(listening: Bool, loopback: Bool, consolePort: UInt16, viewers: Int, uptimeSeconds: Int) {
        self.listening = listening
        self.loopback = loopback
        self.consolePort = consolePort
        self.viewers = max(0, viewers)
        self.uptimeSeconds = max(0, uptimeSeconds)
    }
}

public struct ConsoleHealthSection: Codable, Sendable, Equatable {
    public var state: NodeHealthState
    public var listening: Bool
    public var loopback: Bool
    public var port: UInt16
    public var viewers: Int
    public var uptimeSeconds: Int

    public init(runtime: NodeHealthRuntime) {
        self.state = runtime.listening ? .ok : .critical
        self.listening = runtime.listening
        self.loopback = runtime.loopback
        self.port = runtime.consolePort
        self.viewers = runtime.viewers
        self.uptimeSeconds = runtime.uptimeSeconds
    }
}

/// CPU, memory and disk. `state` follows the authoritative signals: kernel
/// memory pressure, and free disk against the configured floor (below the floor
/// the compute scheduler refuses work, so it is a real availability problem —
/// not a cosmetic gauge). Raw percentages stay informational.
public struct ResourceHealthSection: Codable, Sendable, Equatable {
    public var state: NodeHealthState
    public var cpuLoadPercent: Double
    public var memoryUsedBytes: Int64
    public var memoryTotalBytes: Int64
    public var memoryUsedPercent: Double
    public var memoryPressure: String
    public var freeDiskBytes: Int64
    public var totalDiskBytes: Int64
    public var diskFreePercent: Double
    /// The `mesh.minFreeDiskGB` floor the state was judged against.
    public var diskFloorBytes: Int64
    public var activeProcessCount: Int
    public var throughputMBps: Double?
    public var sampledAt: Date

    public init(
        state: NodeHealthState,
        cpuLoadPercent: Double,
        memoryUsedBytes: Int64,
        memoryTotalBytes: Int64,
        memoryUsedPercent: Double,
        memoryPressure: String,
        freeDiskBytes: Int64,
        totalDiskBytes: Int64,
        diskFreePercent: Double,
        diskFloorBytes: Int64,
        activeProcessCount: Int,
        throughputMBps: Double?,
        sampledAt: Date
    ) {
        self.state = state
        self.cpuLoadPercent = cpuLoadPercent
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryUsedPercent = memoryUsedPercent
        self.memoryPressure = memoryPressure
        self.freeDiskBytes = freeDiskBytes
        self.totalDiskBytes = totalDiskBytes
        self.diskFreePercent = diskFreePercent
        self.diskFloorBytes = diskFloorBytes
        self.activeProcessCount = activeProcessCount
        self.throughputMBps = throughputMBps
        self.sampledAt = sampledAt
    }
}

public enum ResourceMonitor {
    public static let cpuDegradedPercent = 85.0
    public static let memoryDegradedPercent = 90.0

    /// Free/total bytes of the system volume, read at call time. The hardware
    /// profile memoises its disk numbers for the whole process, so a health
    /// poll must not judge today's disk against a launch-day sample.
    public struct DiskSample: Sendable, Equatable {
        public var freeBytes: Int64
        public var totalBytes: Int64

        public init(freeBytes: Int64, totalBytes: Int64) {
            self.freeBytes = max(0, freeBytes)
            self.totalBytes = max(0, totalBytes)
        }

        public static func live(path: String = "/") -> DiskSample {
            let values = try? FileManager.default.attributesOfFileSystem(forPath: path)
            return DiskSample(
                freeBytes: (values?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0,
                totalBytes: (values?[.systemSize] as? NSNumber)?.int64Value ?? 0
            )
        }
    }

    public static func assess(
        load: SystemLoad,
        hardware: MacHardwareProfile,
        minimumFreeDiskGB: Int,
        disk: DiskSample? = nil
    ) -> ResourceHealthSection {
        let totalMemory = max(0, hardware.memoryTotal.bytes)
        let memoryPercent = totalMemory > 0
            ? Double(max(0, load.memoryUsed.bytes)) / Double(totalMemory) * 100
            : 0
        // A caller with no live sample falls back to the profile's numbers,
        // which are launch-time — honest, but only as fresh as the process.
        let diskFree = disk.map(\.freeBytes) ?? hardware.freeDisk.bytes
        let diskTotal = disk.map(\.totalBytes) ?? hardware.totalDisk.bytes
        let totalDisk = max(0, diskTotal)
        let freeDisk = max(0, diskFree)
        let diskPercent = totalDisk > 0 ? Double(freeDisk) / Double(totalDisk) * 100 : 0
        let floorBytes = Int64(max(0, minimumFreeDiskGB)) * 1_073_741_824

        let state: NodeHealthState
        if load.memoryPressure == .critical || (floorBytes > 0 && freeDisk < floorBytes) {
            state = .critical
        } else if load.memoryPressure == .warning
                    || load.cpuLoadPercent >= cpuDegradedPercent
                    || memoryPercent >= memoryDegradedPercent
                    || (floorBytes > 0 && freeDisk < floorBytes * 3 / 2) {
            state = .degraded
        } else {
            state = .ok
        }

        return ResourceHealthSection(
            state: state,
            cpuLoadPercent: load.cpuLoadPercent,
            memoryUsedBytes: max(0, load.memoryUsed.bytes),
            memoryTotalBytes: totalMemory,
            memoryUsedPercent: memoryPercent,
            memoryPressure: load.memoryPressure.rawValue,
            freeDiskBytes: freeDisk,
            totalDiskBytes: totalDisk,
            diskFreePercent: diskPercent,
            diskFloorBytes: floorBytes,
            activeProcessCount: max(0, load.activeProcessCount),
            throughputMBps: load.throughputMBps,
            sampledAt: load.sampledAt
        )
    }
}

/// Task counts, queue depth, success/failure rates and average execution time.
/// One shape serves both sources: the compute executor's aggregate and the
/// production `EngineScheduler` queues' own snapshot + records (wired since
/// P1-03). `failureRate` counts failed *and* timed-out tasks; a cancellation
/// is neither a success nor a failure.
public struct SchedulerMetrics: Codable, Sendable, Equatable {
    public var source: String
    public var enabled: Bool
    public var acceptingJobs: Bool
    public var maximumConcurrency: Int
    public var queuedJobs: Int
    public var runningJobs: Int
    public var completedJobs: Int
    public var failedJobs: Int
    public var cancelledJobs: Int
    public var timedOutJobs: Int
    public var totalJobs: Int
    public var successRate: Double?
    public var failureRate: Double?
    public var averageDurationSeconds: Double?

    public init(
        source: String,
        enabled: Bool,
        acceptingJobs: Bool,
        maximumConcurrency: Int,
        queuedJobs: Int,
        runningJobs: Int,
        completedJobs: Int,
        failedJobs: Int,
        cancelledJobs: Int,
        timedOutJobs: Int,
        totalJobs: Int,
        averageDurationSeconds: Double?
    ) {
        self.source = source
        self.enabled = enabled
        self.acceptingJobs = acceptingJobs
        self.maximumConcurrency = max(1, maximumConcurrency)
        self.queuedJobs = max(0, queuedJobs)
        self.runningJobs = max(0, runningJobs)
        self.completedJobs = max(0, completedJobs)
        self.failedJobs = max(0, failedJobs)
        self.cancelledJobs = max(0, cancelledJobs)
        self.timedOutJobs = max(0, timedOutJobs)
        self.totalJobs = max(0, totalJobs)
        self.averageDurationSeconds = averageDurationSeconds
        let terminal = self.completedJobs + self.failedJobs + self.cancelledJobs + self.timedOutJobs
        if terminal > 0 {
            self.successRate = Double(self.completedJobs) / Double(terminal)
            self.failureRate = Double(self.failedJobs + self.timedOutJobs) / Double(terminal)
        } else {
            self.successRate = nil
            self.failureRate = nil
        }
    }

    public static func compute(from snapshot: ComputeSnapshot) -> SchedulerMetrics {
        SchedulerMetrics(
            source: "compute",
            enabled: snapshot.enabled,
            acceptingJobs: snapshot.enabled,
            maximumConcurrency: snapshot.concurrencyLimit,
            queuedJobs: snapshot.queuedJobs,
            runningJobs: snapshot.activeWorkspaces,
            completedJobs: snapshot.completedJobs,
            failedJobs: snapshot.failedJobs,
            cancelledJobs: snapshot.cancelledJobs,
            timedOutJobs: 0,
            totalJobs: snapshot.totalJobs,
            averageDurationSeconds: snapshot.averageDurationSeconds
        )
    }

    /// The same metrics for the `EngineScheduler` actor. Durations come from
    /// records that carry both timestamps; rates from terminal states only.
    public static func scheduler(_ snapshot: SchedulerSnapshot, records: [SchedulerRecord]) -> SchedulerMetrics {
        let durations = records.compactMap { record -> TimeInterval? in
            guard let started = record.startedAt, let finished = record.finishedAt,
                  finished >= started else { return nil }
            return finished.timeIntervalSince(started)
        }
        let completed = snapshot.counts[.succeeded] ?? 0
        let failed = snapshot.counts[.failed] ?? 0
        let cancelled = snapshot.counts[.cancelled] ?? 0
        let timedOut = snapshot.counts[.timedOut] ?? 0
        let pending = snapshot.counts[.pending] ?? 0
        let queued = snapshot.counts[.queued] ?? 0
        let waiting = snapshot.counts[.waitingApproval] ?? 0
        let running = snapshot.counts[.running] ?? 0
        return SchedulerMetrics(
            source: "engine-scheduler",
            enabled: true,
            acceptingJobs: snapshot.acceptingJobs,
            maximumConcurrency: snapshot.maximumConcurrency,
            queuedJobs: pending + queued + waiting,
            runningJobs: running,
            completedJobs: completed,
            failedJobs: failed,
            cancelledJobs: cancelled,
            timedOutJobs: timedOut,
            totalJobs: pending + queued + waiting + running + completed + failed + cancelled + timedOut,
            averageDurationSeconds: durations.isEmpty
                ? nil
                : durations.reduce(0, +) / Double(durations.count)
        )
    }
}

public struct EngineHealthRow: Codable, Sendable, Equatable {
    public var kind: String
    /// `off` | `idle` | `busy` | `degraded`.
    public var state: String
    public var enabled: Bool
    public var busy: Bool
    public var runs: Int
    public var failures: Int
    /// successes / runs; nil before the first run.
    public var successRate: Double?
    public var failureRate: Double?
    public var lastRunAt: Date?
    public var lastDurationMs: Int?
    public var artifactsProduced: Int
}

public enum EngineHealthMonitor {
    /// `degraded` means the engine is enabled and at least half of its recorded
    /// runs failed — a recent-failure signal, not a live probe.
    public static let degradedFailureRate = 0.5

    public static func rows(from runtimes: [EngineRuntime]) -> [EngineHealthRow] {
        runtimes.map { runtime in
            let runs = max(0, runtime.runs)
            let failures = max(0, min(runtime.failures, runs))
            let successRate = runs > 0 ? Double(runs - failures) / Double(runs) : nil
            let failureRate = runs > 0 ? Double(failures) / Double(runs) : nil
            let state: String
            if !runtime.enabled {
                state = "off"
            } else if let failureRate, failureRate >= degradedFailureRate {
                state = "degraded"
            } else if runtime.busy {
                state = "busy"
            } else {
                state = "idle"
            }
            return EngineHealthRow(
                kind: runtime.kind.rawValue,
                state: state,
                enabled: runtime.enabled,
                busy: runtime.busy,
                runs: runs,
                failures: failures,
                successRate: successRate,
                failureRate: failureRate,
                lastRunAt: runtime.lastRunAt,
                lastDurationMs: runtime.lastDurationMs,
                artifactsProduced: max(0, runtime.artifactsProduced)
            )
        }
    }
}

public enum DependencyState: String, Codable, Sendable, Equatable {
    case ok
    case degraded
    case unavailable
    case off

    public var isTrouble: Bool { self == .degraded || self == .unavailable }
}

public struct DependencyHealthRow: Codable, Sendable, Equatable {
    public var name: String
    /// `local` (this Mac) or `network` (leaves the machine when used).
    public var kind: String
    /// Whether the integration is switched on; an `off` row is a choice, not a fault.
    public var enabled: Bool
    public var state: DependencyState
    /// Short invariant facts only — never endpoint URLs, paths or error prose.
    public var detail: String
}

public enum DependencyHealthMonitor {
    /// One row per integration, derived from the last locally recorded state.
    /// This is not a liveness probe: `ok` here means "no local evidence of a
    /// problem", and the report says so in `redaction`.
    public static func rows(from snapshot: ConsoleSnapshot) -> [DependencyHealthRow] {
        var rows: [DependencyHealthRow] = []
        rows.append(ollamaRow(snapshot.model))
        rows.append(bridgeRow(snapshot.bridge))
        rows.append(privacyRow(snapshot.privacy))
        rows.append(godsEyeRow(snapshot.godsEye))
        rows.append(updateRow(snapshot.update))
        rows.append(cctvqlRow(snapshot.cctvql))
        rows.append(externalIMRow(snapshot.externalIM))
        rows.append(delistdRow(snapshot.delistd))
        return rows
    }

    static func host(of raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty { return host }
        // A bare host ("updates.example.com") parses as a URL *path*, not an
        // authority, so accept it only when it is unambiguously a hostname.
        if !trimmed.contains("/"), !trimmed.contains(" "), !trimmed.contains("@"),
           trimmed.contains(".") {
            return trimmed
        }
        return ""
    }

    private static func ollamaRow(_ model: LocalModelCard) -> DependencyHealthRow {
        let state: DependencyState
        let detail: String
        switch model.mode.mode {
        case .lightweight:
            state = .off
            detail = "纯轻量模式，不依赖本机模型 / lightweight mode; no local model required"
        case .enhanced:
            // `modelReady` is the authoritative readiness signal (the adapter's
            // bounded probe); the pull card only explains *why* it is not ready.
            let pull = model.pull.state.rawValue
            if model.mode.modelReady {
                state = .ok
                detail = "本机模型已就绪 / local model ready (pull: \(pull))"
            } else {
                switch model.pull.state {
                case .pulling, .verifying:
                    state = .degraded
                    detail = "模型拉取或校验中 / pull in progress (state: \(pull))"
                case .failed, .refused:
                    state = .unavailable
                    detail = "模型拉取失败或被拒绝 / pull failed or refused (state: \(pull))"
                case .idle, .cancelled, .ready:
                    state = .degraded
                    detail = "模型尚未验证 / model not verified (state: \(pull))"
                }
            }
        }
        return DependencyHealthRow(name: "ollama", kind: "local", enabled: model.mode.mode == .enhanced, state: state, detail: detail)
    }

    private static func bridgeRow(_ bridge: BridgeStatus) -> DependencyHealthRow {
        let state: DependencyState
        let detail: String
        switch bridge.daemon {
        case .running, .degraded:
            if bridge.websocketConnected {
                state = bridge.daemon == .degraded ? .degraded : .ok
                detail = "控制通道已连接 / control channel connected (daemon: \(bridge.daemon.rawValue), outbox: \(max(0, bridge.outboxDepth)))"
            } else {
                state = .degraded
                detail = "控制通道未连接 / control channel not connected (daemon: \(bridge.daemon.rawValue), outbox: \(max(0, bridge.outboxDepth)))"
            }
        case .starting:
            state = .degraded
            detail = "守护进程启动中 / daemon starting"
        case .stopped:
            state = .off
            detail = "守护进程未运行 / daemon not running"
        case .missingBinary:
            state = .unavailable
            detail = "找不到守护进程二进制 / daemon binary missing"
        }
        let enabled = bridge.daemon.isLive || bridge.daemon == .starting || bridge.daemon == .missingBinary
        return DependencyHealthRow(name: "smp-relay", kind: "network", enabled: enabled, state: state, detail: detail)
    }

    private static func privacyRow(_ privacy: PrivacyBridgeSnapshot) -> DependencyHealthRow {
        let bridges = privacy.bridges
        let enabled = bridges.allowCalendarAccess || bridges.allowWorkspaceRead || bridges.allowWorkspaceWrite
        guard enabled else {
            return DependencyHealthRow(
                name: "privacy-bridges", kind: "local", enabled: false, state: .off,
                detail: "隐私桥接未开启 / privacy bridges are off"
            )
        }
        let state: DependencyState
        let detail: String
        if bridges.allowWorkspaceRead || bridges.allowWorkspaceWrite {
            let reachable = Set(privacy.reachableDirectories).count
            let authorized = Set(privacy.directories).count
            if authorized == 0 {
                state = .degraded
                detail = "已开启但未授权目录 / enabled with no authorized directory"
            } else if reachable < authorized {
                state = .degraded
                detail = "\(reachable)/\(authorized) 个目录可达 / directories reachable"
            } else {
                state = .ok
                detail = "\(reachable)/\(authorized) 个目录可达 / directories reachable"
            }
        } else {
            state = .ok
            detail = "仅日历桥接 / calendar bridge only (authorization: \(privacy.eventAuthorization))"
        }
        return DependencyHealthRow(name: "privacy-bridges", kind: "local", enabled: true, state: state, detail: detail)
    }

    private static func godsEyeRow(_ godsEye: GodsEyeViewSnapshot) -> DependencyHealthRow {
        guard godsEye.enabled else {
            return DependencyHealthRow(
                name: "gods-eye", kind: "network", enabled: false, state: .off,
                detail: "全球情报地图未开启 / Gods Eye View is off"
            )
        }
        let state: DependencyState
        let detail: String
        if !godsEye.usable {
            state = .unavailable
            detail = "已开启但不可用 / enabled but not usable (installed: \(godsEye.installedVersion.isEmpty ? "no" : "yes"))"
        } else if godsEye.running {
            if let status = godsEye.healthStatus, status != 200 {
                state = .degraded
                detail = "桥接运行中但健康检查异常 / bridge running with unhealthy status \(status)"
            } else {
                state = .ok
                detail = "桥接运行中 / bridge running (port \(max(0, godsEye.port)))"
            }
        } else {
            state = .degraded
            detail = "已开启但桥接未运行 / enabled; bridge not running"
        }
        return DependencyHealthRow(name: "gods-eye", kind: "network", enabled: true, state: state, detail: detail)
    }

    private static func updateRow(_ update: UpdateSnapshot) -> DependencyHealthRow {
        guard update.enabled else {
            return DependencyHealthRow(
                name: "updates", kind: "network", enabled: false, state: .off,
                detail: "更新检查未开启 / update checks are off"
            )
        }
        let host = host(of: update.manifestHost)
        let hostNote = host.isEmpty ? "" : " (host: \(host))"
        let state: DependencyState
        let detail: String
        if !update.usable {
            state = .degraded
            detail = "已开启但配置不完整 / enabled but not usable\(hostNote)"
        } else if update.lastCheckAt == nil {
            state = .degraded
            detail = "尚未检查过 / no check has run yet\(hostNote)"
        } else {
            state = .ok
            detail = "上次检查已完成 / last check completed\(hostNote)"
        }
        return DependencyHealthRow(name: "updates", kind: "network", enabled: true, state: state, detail: detail)
    }

    private static func cctvqlRow(_ cctvql: CctvQLSnapshot) -> DependencyHealthRow {
        guard cctvql.enabled else {
            return DependencyHealthRow(
                name: "cctvql", kind: "network", enabled: false, state: .off,
                detail: "视觉连接器未开启 / vision connector is off"
            )
        }
        let endpointHost = host(of: cctvql.endpoint)
        let frigateHost = host(of: cctvql.frigateURL)
        var facts: [String] = ["transport: \(cctvql.transport.isEmpty ? "none" : cctvql.transport)"]
        if !endpointHost.isEmpty { facts.append("endpoint host: \(endpointHost)") }
        if !frigateHost.isEmpty { facts.append("frigate host: \(frigateHost)") }
        let state: DependencyState
        if !cctvql.registered || !cctvql.usable {
            state = .unavailable
        } else {
            state = .ok
        }
        return DependencyHealthRow(
            name: "cctvql", kind: "network", enabled: true, state: state,
            detail: facts.joined(separator: ", ")
        )
    }

    private static func externalIMRow(_ externalIM: ExternalIMSnapshot) -> DependencyHealthRow {
        let enabled = max(0, externalIM.enabledCount) > 0
        guard enabled else {
            return DependencyHealthRow(
                name: "external-im", kind: "network", enabled: false, state: .off,
                detail: "外部 IM 桥接未开启 / external IM bridges are off"
            )
        }
        return DependencyHealthRow(
            name: "external-im", kind: "network", enabled: true, state: .ok,
            detail: "\(max(0, externalIM.enabledCount)) 个平台已启用，\(max(0, externalIM.pendingCount)) 条待审批 / platforms enabled, pending approvals"
        )
    }

    private static func delistdRow(_ delistd: DelistdSnapshot) -> DependencyHealthRow {
        guard delistd.enabled else {
            return DependencyHealthRow(
                name: "delistd", kind: "network", enabled: false, state: .off,
                detail: "DeListd 连接器未开启 / DeListd connector is off"
            )
        }
        let state: DependencyState = delistd.usable ? .ok : .unavailable
        let detail = delistd.usable
            ? "连接器可用 / connector usable"
            : "已开启但没有可用二进制 / enabled without a usable binary (installed: \(delistd.installed ? "yes" : "no"))"
        return DependencyHealthRow(name: "delistd", kind: "network", enabled: true, state: state, detail: detail)
    }
}

public struct NodeHealthReport: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var generatedAt: Date
    public var overall: NodeHealthState
    public var console: ConsoleHealthSection
    public var resources: ResourceHealthSection
    public var scheduler: SchedulerMetrics
    /// P1-07/P1-03: the production `EngineScheduler` queues (compute and the
    /// command gateway), when the composition root can reach them. Additive
    /// field: absent from older reports, ignored by older readers.
    public var schedulerQueues: [SchedulerMetrics]
    public var engines: [EngineHealthRow]
    public var dependencies: [DependencyHealthRow]
    /// The policy this report was built under, carried so a reader (or an
    /// export) cannot mistake it for a live-probe document.
    public var redaction: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt, overall, console, resources, scheduler
        case schedulerQueues = "scheduler_queues"
        case engines, dependencies, redaction
    }

    public init(
        schemaVersion: Int,
        generatedAt: Date,
        overall: NodeHealthState,
        console: ConsoleHealthSection,
        resources: ResourceHealthSection,
        scheduler: SchedulerMetrics,
        schedulerQueues: [SchedulerMetrics] = [],
        engines: [EngineHealthRow],
        dependencies: [DependencyHealthRow],
        redaction: String
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.overall = overall
        self.console = console
        self.resources = resources
        self.scheduler = scheduler
        self.schedulerQueues = schedulerQueues
        self.engines = engines
        self.dependencies = dependencies
        self.redaction = redaction
    }
}

public enum NodeHealthMonitor {
    public static let schemaVersion = 1
    public static let redactionPolicy =
        "本地投影，非实时探测：仅聚合数值、枚举与 URL 主机名；不含 Token、密钥、URL 路径、查询串或本地路径 / local projection, not a live probe: aggregates, enums and URL hosts only; no tokens, keys, URL paths, query strings or local paths"

    /// Folds one snapshot into the report. Console listening is critical when
    /// false; enabled-but-broken dependencies degrade; the compute scheduler's
    /// queue is reported but does not by itself change `overall` (a queued job
    /// is normal work, not an incident).
    public static func assess(
        snapshot: ConsoleSnapshot,
        runtime: NodeHealthRuntime,
        disk: ResourceMonitor.DiskSample? = nil,
        schedulers: [SchedulerMetrics] = [],
        at date: Date = Date()
    ) -> NodeHealthReport {
        let console = ConsoleHealthSection(runtime: runtime)
        let resources = ResourceMonitor.assess(
            load: snapshot.load,
            hardware: snapshot.hardware,
            minimumFreeDiskGB: snapshot.settings.mesh.minFreeDiskGB,
            disk: disk
        )
        let scheduler = SchedulerMetrics.compute(from: snapshot.compute)
        let engines = EngineHealthMonitor.rows(from: snapshot.engines)
        let dependencies = DependencyHealthMonitor.rows(from: snapshot)

        var overall = NodeHealthState.worst(console.state, resources.state)
        for dependency in dependencies where dependency.enabled && dependency.state.isTrouble {
            overall = NodeHealthState.worst(overall, .degraded)
        }

        return NodeHealthReport(
            schemaVersion: schemaVersion,
            generatedAt: date,
            overall: overall,
            console: console,
            resources: resources,
            scheduler: scheduler,
            schedulerQueues: schedulers,
            engines: engines,
            dependencies: dependencies,
            redaction: redactionPolicy
        )
    }
}

