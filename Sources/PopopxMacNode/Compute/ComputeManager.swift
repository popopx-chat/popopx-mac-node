//
//  ComputeManager.swift
//  PopopxMacNode — the scheduler and the cleanup road for ephemeral workspaces.
//
//  A job is admitted only when the feature is on, the profile has a free slot,
//  the Mac is not under critical memory pressure and the request fits the
//  policy. It then gets its own directory, its own capability token and a
//  runtime deadline. Every terminal path — completion, failure, timeout, user
//  cancel, feature switch-off, process shutdown — runs the same cleanup:
//
//      revoke token → count/digest the tree → overwrite+unlink (or unlink)
//      → verify the directory is gone → sign a receipt → hand it to the phone
//
//  Receipts are persisted to `ledger/compute.json` (last 64). The HMAC covers
//  the task id, the retention mode, the manifest digest, the removal result and
//  the issue time, so a receipt cannot be edited into evidence for a different
//  workspace.
//

import Foundation

public struct ComputeDependencies: Sendable {
    public let workspacesDirectory: URL
    public let ledgerURL: URL
    public let signer: ComputeReceiptSigner
    public let model: (any ComputeModelGenerating)?
    public let automation: (any ComputeAutomationExecuting)?
    public let loadProvider: @Sendable () async -> SystemLoad
    public let clock: @Sendable () -> Date
    public let onReceipt: @Sendable (ComputeErasureReceipt) async -> Void
    /// Optional: turns finished deliverables into an encrypted phone delivery and
    /// emits the `zero_retention` cleanup frame after erasure.
    public let deliverables: (any ComputeDeliverablePublishing)?
    /// Optional: the per-task hardened cell (0700 dir, sanitised env, ephemeral
    /// key, zero-residue proof). A manager without one keeps the pre-v1.2
    /// behaviour, which the console states honestly.
    public let sandbox: HardenedSandbox?

    public init(
        workspacesDirectory: URL,
        ledgerURL: URL,
        signer: ComputeReceiptSigner,
        model: (any ComputeModelGenerating)? = nil,
        automation: (any ComputeAutomationExecuting)? = nil,
        loadProvider: @escaping @Sendable () async -> SystemLoad = { ComputeDependencies.neutralLoad },
        clock: @escaping @Sendable () -> Date = { Date() },
        onReceipt: @escaping @Sendable (ComputeErasureReceipt) async -> Void = { _ in },
        deliverables: (any ComputeDeliverablePublishing)? = nil,
        sandbox: HardenedSandbox? = nil
    ) {
        self.workspacesDirectory = workspacesDirectory
        self.ledgerURL = ledgerURL
        self.signer = signer
        self.model = model
        self.automation = automation
        self.loadProvider = loadProvider
        self.clock = clock
        self.onReceipt = onReceipt
        self.deliverables = deliverables
        self.sandbox = sandbox
    }

    /// For a manager that is never asked to admit a job (tests of cleanup, the
    /// console's disabled card). A real node always injects `loadSample`.
    public static let neutralLoad = SystemLoad(
        cpuLoadPercent: 0,
        memoryUsed: 0,
        memoryPressure: .nominal,
        activeProcessCount: 0
    )
}

/// The plaintext that crosses the cell boundary exactly once: the terminal
/// result summary, sealed under the task key and then only ever stored as the
/// ciphertext on the card.
struct SealedResultManifest: Codable, Sendable, Equatable {
    var taskID: String
    var status: String
    var detail: String
    var outputs: [String]
    var files: Int
    var bytes: Int64
    var sealedAt: Date

    enum CodingKeys: String, CodingKey {
        case status, detail, outputs, files, bytes
        case taskID = "task_id"
        case sealedAt = "sealed_at"
    }
}

public actor ComputeManager {
    public static let maximumQueueDepth = 32
    public static let ledgerLimit = 64
    public static let recordLimit = 64
    public static let cardErasureLimit = 12
    static let retainedMarkerName = ".ppx-retained"

    private struct JobRecord {
        var request: ComputeJobRequest
        var root: URL
        var token: String
        var workspace: ExecutionWorkspace?
        var task: Task<Void, Never>?
        /// The `EngineScheduler` slot this job lives in, when a scheduler was
        /// injected. The slot id is unique per admission (`taskID#tokenID`):
        /// a terminal task id may be resubmitted, and the scheduler forbids
        /// reusing an id it still remembers.
        var schedulerJobID: String?
        var status: ComputeJobStatus
        var createdAt: Date
        var startedAt: Date?
        var finishedAt: Date?
        var tokenExpiresAt: Date
        var tokenID: String
        var detail: String
        var outputs: [String]
        var finalFiles: Int
        var finalBytes: Int64
        var retainedRoot: URL?
        var forceErase: Bool
        var cleanupDone: Bool
        var sandboxDirectory: String
        var sandboxKeyFingerprint: String
        var sealedOutput: EphemeralSealedEnvelope?
        var sandboxProof: ZeroResidueProof?
    }

    private let dependencies: ComputeDependencies
    /// Optional P1-03 scheduler. When present it owns the queued→running
    /// transition: every admitted job becomes one scheduler slot, and the
    /// scheduler's concurrency ceiling replaces this actor's private pump.
    /// Admission (memory/render gate), cancel, timeout and the cleanup road
    /// stay here, unchanged — the scheduler is the queue, not the policy.
    private let scheduler: EngineScheduler?
    private let fileManager = FileManager.default
    private let workers: [ComputeWorkerKind: any ComputeWorker]

    private var config: ComputeConfig
    private var lightweight = false
    private var started = false
    private var records: [String: JobRecord] = [:]
    /// Creation order, oldest first. Snapshot reverses it for a newest-first card.
    private var order: [String] = []
    private var queue: [String] = []
    private var receipts: [ComputeErasureReceipt]
    private let receiptLedger: FileComputeReceiptLedger
    private var receiptsReadOnly = false
    /// P1-08: the in-flight journal. Rows exist only for admitted jobs that have
    /// not reached a terminal state, so a crash leaves evidence instead of
    /// silence. Failures are counted and warned, never swallowed.
    private let journal: FileComputeJobJournal
    private var journalEntries: [ComputeInflightEntry] = []
    private var journalReadOnly = false
    public private(set) var journalWarning = ""
    public private(set) var journalFailureCount = 0
    private var recoveryReport: ComputeRecoveryReport?
    /// Set by `shutdown()`; terminal for this manager instance.
    private var shuttingDown = false
    /// P1-05: the receipt ledger's persistence state. Failures are counted, not
    /// swallowed — a receipt that exists only in memory is not durable evidence.
    public private(set) var ledgerWarning = ""
    public private(set) var ledgerFailureCount = 0
    private var lastProbe: ComputeProbeCard?

    public init(
        dependencies: ComputeDependencies,
        config: ComputeConfig = .disabled,
        scheduler: EngineScheduler? = nil
    ) {
        self.dependencies = dependencies
        self.config = config.normalised
        self.scheduler = scheduler
        let receiptLedger = FileComputeReceiptLedger(url: dependencies.ledgerURL)
        self.receiptLedger = receiptLedger
        var loadedReceipts: [ComputeErasureReceipt] = []
        do {
            let load = try receiptLedger.load()
            loadedReceipts = load.state.receipts
            self.ledgerWarning = load.warning ?? ""
            self.receiptsReadOnly = load.readOnly
        } catch {
            self.ledgerWarning = String(describing: error)
            self.receiptsReadOnly = true
        }
        self.receipts = Array(loadedReceipts.suffix(Self.ledgerLimit))
        let journal = FileComputeJobJournal(
            url: dependencies.ledgerURL.deletingLastPathComponent().appendingPathComponent("inflight.json")
        )
        self.journal = journal
        do {
            let load = try journal.load()
            self.journalEntries = load.state.entries
            if let warning = load.warning { self.journalWarning = warning }
            self.journalReadOnly = load.readOnly
        } catch {
            self.journalWarning = String(describing: error)
            self.journalReadOnly = true
        }
        var built: [ComputeWorkerKind: any ComputeWorker] = [.fileTask: FileTaskComputeWorker()]
        if let model = dependencies.model {
            built[.localModel] = LocalModelComputeWorker(transport: model)
        }
        if let automation = dependencies.automation {
            built[.automation] = AutomationComputeWorker(executor: automation)
        }
        self.workers = built
        try? FileManager.default.createDirectory(
            at: dependencies.workspacesDirectory,
            withIntermediateDirectories: true
        )
    }

    // MARK: Lifecycle

    /// Erases workspaces left by a crash. A directory carrying the retained
    /// marker is left alone: that one is the owner's deliberate exception, not
    /// residue. The in-flight journal is classified first — rows here mean the
    /// previous process did not finish those jobs — then cleared. Returns the
    /// receipts it minted.
    @discardableResult
    public func start() async -> [ComputeErasureReceipt] {
        guard !started else { return [] }
        started = true
        if !journalEntries.isEmpty {
            recoveryReport = ComputeRecoveryReport.classify(
                entries: journalEntries,
                at: dependencies.clock()
            )
            journalEntries = []
            persistJournal()
        }
        _ = await dependencies.sandbox?.purgeOrphans()
        return purgeOrphans()
    }

    public func apply(config newConfig: ComputeConfig) async {
        let next = newConfig.normalised
        let wasEnabled = config.enabled
        config = next
        // The scheduler is the concurrency authority in scheduler mode, and the
        // profile can change at runtime — the ceiling has to follow it.
        await scheduler?.updateLimits(maximumConcurrency: next.profile.maximumConcurrentWorkspaces)
        guard wasEnabled, !next.enabled else {
            if next.enabled { pump() }
            return
        }
        let ids = order
        for id in ids where records[id]?.status.isActive == true {
            _ = await cancel(id, force: true, notify: false)
        }
        for id in ids where records[id]?.retainedRoot != nil {
            await eraseRetained(id, notify: false)
        }
    }

    /// Lightweight mode is a node-wide decision, not a saved preference: it can
    /// be switched without rewriting `settings.json`, so it is pushed in.
    public func setLightweight(_ value: Bool) {
        lightweight = value
    }

    /// Stops accepting new jobs, then terminates every active one and erases
    /// every retained workspace. Policy: a queued job never started, so it is
    /// cancelled immediately; a running job gets its token revoked, its task
    /// cancelled and a short bounded wait to settle on its own before a forced
    /// finalize. Called from the app's stop path; no phone card is emitted for
    /// a shutdown.
    public func shutdown() async {
        shuttingDown = true
        let ids = order
        for id in ids where records[id]?.status.isActive == true {
            _ = await cancel(id, force: true, notify: false)
        }
        for id in ids where records[id]?.retainedRoot != nil {
            await eraseRetained(id, notify: false)
        }
    }

    // MARK: Admission

    public func submit(_ rawRequest: ComputeJobRequest) async -> ComputeControlReport {
        var request = rawRequest
        request.taskID = request.taskID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reason = Self.sanitise(&request) {
            return await refusal("run", reason, taskID: request.taskID)
        }
        guard !shuttingDown else {
            return await refusal("run", "节点正在关闭，不接受新任务 / the node is shutting down; new jobs are refused", taskID: request.taskID)
        }
        guard config.enabled else {
            return await refusal("run", "计算执行器未开启 / compute is off", taskID: request.taskID)
        }
        guard ComputeIdentifiers.isSafeTaskID(request.taskID) else {
            return await refusal("run", ComputeError.invalidTaskID.message, taskID: request.taskID)
        }
        guard workers[request.worker] != nil else {
            return await refusal("run", ComputeError.workerUnavailable(request.worker.rawValue).message, taskID: request.taskID)
        }
        if request.worker == .localModel, !effectiveAllowLocalModel {
            return await refusal("run", ComputeError.localModelDisabled.message, taskID: request.taskID)
        }
        if records[request.taskID]?.status.isActive == true {
            return await refusal("run", "任务 ID 已在执行 / this task id is already active", taskID: request.taskID)
        }
        let load = await dependencies.loadProvider()
        guard load.memoryPressure.isSafeToStartHeavyJob else {
            return await refusal("run", "内存压力过高 / memory pressure is \(load.memoryPressure.rawValue)", taskID: request.taskID)
        }
        let running = records.values.filter { $0.status == .running }.count
        if running >= config.profile.maximumConcurrentWorkspaces, queue.count >= Self.maximumQueueDepth {
            return await refusal("run", "队列已满 / the compute queue is full", taskID: request.taskID)
        }

        let now = dependencies.clock()
        let token = TextKit.randomToken()
        let tokenID = TextKit.fingerprint(token, length: 10)
        var sandboxDescriptor: HardenedTaskSandboxDescriptor?
        if let sandbox = dependencies.sandbox {
            do {
                sandboxDescriptor = try await sandbox.open(
                    taskID: request.taskID,
                    profile: config.profile,
                    memoryUsedBytes: load.memoryUsed.bytes,
                    now: now
                )
            } catch let error as HardenedSandboxError {
                return await refusal("run", error.message, taskID: request.taskID)
            } catch {
                return await refusal("run", String(describing: error), taskID: request.taskID)
            }
        }
        let root = dependencies.workspacesDirectory.appendingPathComponent(
            "\(TextKit.safeFileName(request.taskID))-\(tokenID)-\(Int(now.timeIntervalSince1970))",
            isDirectory: true
        )
        let workspace: ExecutionWorkspace
        do {
            workspace = try ExecutionWorkspace(
                taskID: request.taskID,
                root: root,
                retention: request.retention,
                permissions: request.permissions,
                limits: ComputeResourceLimits(profile: config.profile),
                token: token,
                now: now
            )
        } catch let error as ComputeError {
            _ = await dependencies.sandbox?.close(taskID: request.taskID)
            return await refusal("run", error.message, taskID: request.taskID)
        } catch {
            _ = await dependencies.sandbox?.close(taskID: request.taskID)
            return await refusal("run", String(describing: error), taskID: request.taskID)
        }
        do {
            try await workspace.seed(request.payload.files, token: token)
        } catch {
            await workspace.revoke()
            let cleaned = SecureCleanup.eraseDirectory(at: root)
            _ = await dependencies.sandbox?.close(taskID: request.taskID)
            let receipt = makeReceipt(
                taskID: request.taskID,
                mode: .zeroRetention,
                files: cleaned.files,
                bytes: cleaned.bytes,
                digest: cleaned.digest,
                removed: cleaned.removed,
                detail: "创建失败后的清理 / provisioning failure cleanup",
                at: now
            )
            appendReceipt(receipt)
            let reason = (error as? ComputeError)?.message ?? String(describing: error)
            return await refusal("run", reason, taskID: request.taskID)
        }

        records[request.taskID] = JobRecord(
            request: request,
            root: root,
            token: token,
            workspace: workspace,
            task: nil,
            schedulerJobID: scheduler == nil ? nil : "\(request.taskID)#\(tokenID)",
            status: .queued,
            createdAt: now,
            startedAt: nil,
            finishedAt: nil,
            tokenExpiresAt: workspace.tokenExpiresAt,
            tokenID: tokenID,
            detail: "已受理 / accepted",
            outputs: [],
            finalFiles: 0,
            finalBytes: 0,
            retainedRoot: nil,
            forceErase: false,
            cleanupDone: false,
            sandboxDirectory: sandboxDescriptor?.directoryName ?? "",
            sandboxKeyFingerprint: sandboxDescriptor?.keyFingerprint ?? "",
            sealedOutput: nil,
            sandboxProof: nil
        )
        order.append(request.taskID)
        trimRecords()
        journalUpsert(request.taskID, phase: .queued)
        if scheduler != nil {
            if let refusalDetail = await submitToScheduler(request.taskID) {
                // The scheduler would not take the job (only possible after an
                // external shutdown of the scheduler). The workspace already
                // exists, so erase it through the normal terminal road before
                // answering — a refused job must leave no residue.
                await finalize(request.taskID, outcome: .failed, detail: refusalDetail, notify: false)
                return await refusal("run", refusalDetail, taskID: request.taskID)
            }
        } else {
            let activeNow = records.values.filter { $0.status == .running }.count
            if activeNow < config.profile.maximumConcurrentWorkspaces {
                startTask(request.taskID)
            } else {
                queue.append(request.taskID)
            }
        }
        let currentStatus = records[request.taskID]?.status ?? .queued
        let detailText: String
        switch currentStatus {
        case .running:
            detailText = "任务已开始 / the job started"
        case .queued:
            detailText = "任务已排队 / the job is queued"
        default:
            // Scheduler mode can admit and finish a fast job while this call
            // waits on the scheduler actor; report the truth instead of
            // claiming it is still queued.
            detailText = "任务已结束 / the job already finished; the snapshot carries the result"
        }
        return await report(
            ok: true,
            verb: "run",
            outcome: currentStatus.rawValue,
            detail: detailText,
            taskID: request.taskID
        )
    }

    /// Hands one admitted job to the scheduler, replacing the legacy
    /// `startTask`/`queue` split. Returns a refusal detail when the scheduler
    /// will not take the job; nil when it accepted it.
    ///
    /// The slot timeout is the profile's runtime ceiling plus a minute: the
    /// manager's own deadline road fires first and does the real work (finalize,
    /// cleanup, receipt); the scheduler timeout only backstops a worker that
    /// ignores cancellation. No retry — a compute job's side effects are not
    /// safe to replay.
    private func submitToScheduler(_ taskID: String) async -> String? {
        guard let scheduler, let record = records[taskID], let jobID = record.schedulerJobID else {
            return "compute scheduler is unavailable / 计算调度器不可用"
        }
        let job = SchedulerJob(
            id: jobID,
            priority: .normal,
            cost: 1,
            timeoutSeconds: TimeInterval(config.profile.runtimeLimitSeconds + 60),
            retry: .none
        ) { [weak self] in
            guard let self else { return }
            try await self.runScheduled(taskID)
        }
        switch await scheduler.submit(job) {
        case .accepted:
            // Admitted immediately: mirror the legacy submit contract, whose
            // report says "started" when a free slot existed (`startTask`
            // flipped the record synchronously). The operation may already
            // have marked it running itself; `markRunning` is idempotent.
            if await scheduler.record(jobID)?.state == .running {
                markRunning(taskID)
            }
            return nil
        case .duplicate, .deduplicated:
            return "compute scheduler already holds \(jobID)"
        case .rejected(let error):
            return "compute scheduler refused the job: \(String(describing: error))"
        }
    }

    // MARK: Control

    public func terminate(taskID: String, force: Bool = true) async -> ComputeControlReport {
        guard ComputeIdentifiers.isSafeTaskID(taskID), records[taskID] != nil else {
            return await refusal("terminate", "未知任务 / no such task", taskID: taskID)
        }
        let status = await cancel(taskID, force: force, notify: true)
        guard let record = records[taskID] else {
            return await refusal("terminate", "任务记录已清理 / the record was dropped", taskID: taskID)
        }
        let ok = !record.status.isActive && record.retainedRoot == nil
        return await report(
            ok: ok,
            verb: "terminate",
            outcome: status?.rawValue ?? "unknown",
            detail: record.detail,
            taskID: taskID
        )
    }

    public func purge() async -> ComputeControlReport {
        let ids = order
        var count = 0
        for id in ids {
            guard let record = records[id] else { continue }
            if record.status.isActive {
                _ = await cancel(id, force: true, notify: false)
                count += 1
            } else if records[id]?.retainedRoot != nil {
                await eraseRetained(id, notify: false)
                count += 1
            }
        }
        count += purgeOrphans().count
        return await report(
            ok: true,
            verb: "purge",
            outcome: "purged",
            detail: "已清除 \(count) 个工作区 / \(count) workspaces erased"
        )
    }

    /// Create → digest → erase, using the deterministic file worker. It is a real
    /// round trip through the same ledger and cleanup path as any task, not a
    /// canned "OK".
    public func probe() async -> ComputeControlReport {
        guard config.enabled else {
            return await refusal("probe", "计算执行器未开启 / compute is off")
        }
        pump()
        let running = records.values.filter { $0.status == .running }.count
        guard running < config.profile.maximumConcurrentWorkspaces else {
            lastProbe = ComputeProbeCard(
                ok: false,
                detail: "执行器忙碌 / the executor is busy",
                digest: "",
                bytes: 0,
                at: dependencies.clock()
            )
            return await report(ok: false, verb: "probe", outcome: "busy", detail: "执行器忙碌 / the executor is busy")
        }
        let taskID = "selfcheck-\(TextKit.fingerprint(TextKit.randomToken(), length: 10))"
        let accepted = await submit(ComputeJobRequest(
            taskID: taskID,
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(
                prompt: "probe",
                files: [ComputeSeedFile(name: "probe.txt", text: "POPOPX compute self-check\n")]
            )
        ))
        guard accepted.ok else {
            lastProbe = ComputeProbeCard(
                ok: false,
                detail: TextKit.truncate(accepted.detail, to: 160),
                digest: "",
                bytes: 0,
                at: dependencies.clock()
            )
            return await report(ok: false, verb: "probe", outcome: "refused", detail: accepted.detail, taskID: taskID)
        }
        await waitUntilTerminal(taskID, timeout: 5)
        if records[taskID]?.status.isActive == true {
            _ = await cancel(taskID, force: true, notify: false)
        }
        let receipt = receipts.last { $0.taskID == taskID }
        let status = records[taskID]?.status
        let ok = status == .completed && receipt?.removed == true
        let detail = ok
            ? "创建 → 摘要 → 抹除 自检通过 / create, digest and erase verified"
            : TextKit.truncate(records[taskID]?.detail ?? "自检未完成 / the self-check did not finish", to: 160)
        lastProbe = ComputeProbeCard(
            ok: ok,
            detail: detail,
            digest: receipt?.digest ?? "",
            bytes: receipt?.bytes ?? 0,
            at: dependencies.clock()
        )
        records.removeValue(forKey: taskID)
        order.removeAll { $0 == taskID }
        return await report(ok: ok, verb: "probe", outcome: ok ? "verified" : "failed", detail: detail, taskID: taskID)
    }

    // MARK: Snapshot

    public func snapshot(load: SystemLoad? = nil) async -> ComputeSnapshot {
        let moment = dependencies.clock()
        let loadValue: SystemLoad
        if let load {
            loadValue = load
        } else {
            loadValue = await dependencies.loadProvider()
        }
        var cards: [ComputeJobCard] = []
        for id in order.reversed() {
            guard let record = records[id] else { continue }
            var usage: ComputeWorkspaceUsage?
            if let workspace = record.workspace {
                usage = await workspace.usage()
            }
            cards.append(ComputeJobCard(
                taskID: id,
                worker: record.request.worker,
                retention: record.request.retention,
                permissions: record.request.permissions.label,
                status: record.status,
                createdAt: record.createdAt,
                ageSeconds: max(0, Int(moment.timeIntervalSince(record.createdAt))),
                files: usage?.files ?? record.finalFiles,
                bytes: usage?.bytes ?? record.finalBytes,
                outputs: record.outputs,
                tokenID: record.tokenID,
                tokenExpiresInSeconds: max(0, Int(record.tokenExpiresAt.timeIntervalSince(moment))),
                canTerminate: record.status.isActive || record.retainedRoot != nil,
                detail: record.detail,
                sandboxDirectory: record.sandboxDirectory,
                sandboxKeyFingerprint: record.sandboxKeyFingerprint,
                sealedOutput: record.sealedOutput,
                proof: record.sandboxProof
            ))
        }
        let proofLog = await dependencies.sandbox?.proofLog ?? []
        let completedCount = records.values.filter { $0.status == .completed }.count
        let failedCount = records.values.filter { $0.status == .failed }.count
        let cancelledCount = records.values.filter { $0.status == .cancelled }.count
        let durations = records.values.compactMap { record -> TimeInterval? in
            guard let started = record.startedAt, let finished = record.finishedAt,
                  finished >= started else { return nil }
            return finished.timeIntervalSince(started)
        }
        let averageDuration = durations.isEmpty
            ? nil
            : durations.reduce(0, +) / Double(durations.count)
        return ComputeSnapshot(
            enabled: config.enabled,
            profile: config.profile,
            defaultRetention: config.defaultRetention,
            allowLocalModel: effectiveAllowLocalModel,
            concurrencyLimit: config.profile.maximumConcurrentWorkspaces,
            workspaceByteLimit: config.profile.workspaceByteLimit,
            workspaceFileLimit: config.profile.fileLimit,
            runtimeLimitSeconds: config.profile.runtimeLimitSeconds,
            activeWorkspaces: records.values.filter { $0.status == .running }.count,
            queuedJobs: records.values.filter { $0.status == .queued }.count,
            totalJobs: records.count,
            zeroRetentionCount: records.values.filter { $0.request.retention == .zeroRetention }.count,
            retainedCount: records.values.filter { $0.retainedRoot != nil }.count,
            completedJobs: completedCount,
            failedJobs: failedCount,
            cancelledJobs: cancelledCount,
            averageDurationSeconds: averageDuration,
            workers: workerCards(),
            jobs: Array(cards.prefix(24)),
            erasures: Array(receipts.suffix(Self.cardErasureLimit).reversed()),
            lastProbe: lastProbe,
            boundary: ComputeSnapshot.boundary,
            memoryPressure: loadValue.memoryPressure.rawValue,
            hardenedProofs: Array(proofLog.suffix(Self.cardErasureLimit).reversed()),
            shuttingDown: shuttingDown,
            recovery: recoveryReport
        )
    }

    // MARK: Scheduling

    /// Flips a queued record into `running`. Shared by the legacy task spawn
    /// and the scheduler operation so both roads journal the phase identically.
    private func markRunning(_ taskID: String) {
        guard var record = records[taskID], record.status == .queued else { return }
        record.status = .running
        record.startedAt = dependencies.clock()
        record.detail = "执行中 / running"
        records[taskID] = record
        journalUpsert(taskID, phase: .running)
    }

    private func startTask(_ taskID: String) {
        markRunning(taskID)
        guard var record = records[taskID], record.status == .running, record.task == nil else { return }
        record.task = Task { [weak self] in
            guard let self else { return }
            _ = await self.execute(taskID)
        }
        records[taskID] = record
    }

    /// The scheduler's operation for one job: the same road `startTask` drives,
    /// run inline in the scheduler's task so a slot cancel reaches the worker.
    /// The final status is rethrown so the scheduler's record cannot claim
    /// success for a job whose cleanup road ended failed or cancelled.
    private func runScheduled(_ taskID: String) async throws {
        markRunning(taskID)
        guard records[taskID]?.status == .running else { return }
        let outcome = await execute(taskID)
        switch outcome {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        default:
            throw ComputeError.runtimeFailure(records[taskID]?.detail ?? "compute job failed")
        }
    }

    @discardableResult
    private func execute(_ taskID: String) async -> ComputeJobStatus {
        guard let record = records[taskID],
              let workspace = record.workspace,
              let worker = workers[record.request.worker] else {
            await finalize(
                taskID,
                outcome: .failed,
                detail: ComputeError.workerUnavailable("workspace").message,
                notify: true
            )
            return records[taskID]?.status ?? .failed
        }
        do {
            let runtimeSeconds = await effectiveRuntimeSeconds(taskID: taskID, workspace: workspace)
            let outcome = try await withDeadline(seconds: runtimeSeconds) {
                try await worker.run(
                    payload: record.request.payload,
                    workspace: workspace,
                    token: record.token
                )
            }
            await finalize(taskID, outcome: .completed, detail: outcome.headline, outputs: outcome.outputs, notify: true)
        } catch is CancellationError {
            await finalize(taskID, outcome: .cancelled, detail: ComputeError.cancelled.message, notify: true)
        } catch let error as ComputeError {
            await finalize(taskID, outcome: .failed, detail: error.message, notify: true)
        } catch {
            await finalize(
                taskID,
                outcome: .failed,
                detail: ComputeError.runtimeFailure(String(describing: error)).message,
                notify: true
            )
        }
        return records[taskID]?.status ?? .failed
    }

    private func pump() {
        // In scheduler mode the scheduler owns the queued→running transition;
        // this actor's private pump must not start jobs behind its back.
        guard scheduler == nil else { return }
        guard !shuttingDown else { return }
        var slots = config.profile.maximumConcurrentWorkspaces
            - records.values.filter { $0.status == .running }.count
        while slots > 0, !queue.isEmpty {
            let next = queue.removeFirst()
            guard records[next]?.status == .queued else { continue }
            startTask(next)
            slots -= 1
        }
    }

    /// One cancel road for the button, the policy switch and shutdown. Returns the
    /// terminal status, or `nil` when no record exists.
    @discardableResult
    private func cancel(_ taskID: String, force: Bool, notify: Bool) async -> ComputeJobStatus? {
        guard var record = records[taskID] else { return nil }
        switch record.status {
        case .queued:
            queue.removeAll { $0 == taskID }
            record.forceErase = force
            records[taskID] = record
            if let jobID = record.schedulerJobID, let scheduler {
                _ = await scheduler.cancel(jobID)
            }
            await finalize(
                taskID,
                outcome: .cancelled,
                detail: "排队中取消 / cancelled while queued",
                notify: notify
            )
        case .running:
            record.forceErase = force
            records[taskID] = record
            await record.workspace?.revoke()
            if let jobID = record.schedulerJobID, let scheduler {
                // The scheduler's slot task is what runs the worker; cancelling
                // the slot is what reaches it.
                _ = await scheduler.cancel(jobID)
            } else {
                record.task?.cancel()
            }
            await waitUntilTerminal(taskID, timeout: 3)
            if records[taskID]?.status.isActive == true {
                await finalize(
                    taskID,
                    outcome: .cancelled,
                    detail: "强制终止 / force-terminated",
                    notify: notify
                )
            }
        case .completed, .failed, .cancelled:
            if force, records[taskID]?.retainedRoot != nil {
                await eraseRetained(taskID, notify: notify)
            }
        }
        return records[taskID]?.status
    }

    /// Polls the actor's own state in short slices so the task it just cancelled
    /// can re-enter and finish. A continuation wait would deadlock against the
    /// child's own `await finalize`.
    private func waitUntilTerminal(_ taskID: String, timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let record = records[taskID], record.status.isActive else { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Settles a job exactly once, then runs the cleanup road.
    private func finalize(
        _ taskID: String,
        outcome: ComputeJobStatus,
        detail: String,
        outputs: [String] = [],
        notify: Bool
    ) async {
        guard var record = records[taskID], !record.cleanupDone else { return }
        let now = dependencies.clock()
        if record.status.isActive {
            record.status = outcome
            record.finishedAt = now
        }
        record.detail = TextKit.truncate(detail, to: 240)
        if !outputs.isEmpty { record.outputs = outputs }
        if let workspace = record.workspace {
            await workspace.revoke()
            let usage = await workspace.usage()
            record.finalFiles = usage.files
            record.finalBytes = usage.bytes
        }
        record.workspace = nil
        record.task = nil
        record.cleanupDone = true
        records[taskID] = record
        journalRemove(taskID)

        // Seal the result under the task's ephemeral key before the workspace
        // disappears. The envelope is the only form of the output that survives;
        // the key itself is zeroized below.
        if let sandbox = dependencies.sandbox, !record.sandboxDirectory.isEmpty {
            let manifest = SealedResultManifest(
                taskID: taskID,
                status: outcome.rawValue,
                detail: record.detail,
                outputs: record.outputs,
                files: record.finalFiles,
                bytes: record.finalBytes,
                sealedAt: now
            )
            if let data = NodeJSON.encodeLine(manifest) {
                do {
                    record.sealedOutput = try await sandbox.seal(taskID: taskID, plaintext: data)
                } catch {
                    record.detail = TextKit.truncate(record.detail + " · 结果封装失败 / sealing failed", to: 240)
                }
            }
            records[taskID] = record
        }

        // Deliverable sealing must happen while the plaintext still exists; the
        // sink is awaited so a `zero_retention` erase below cannot race a sender
        // that has not read the sealed bytes yet.
        let handoff = notify ? await dependencies.deliverables?.stageDeliverables(
            taskID: taskID,
            root: record.root,
            retention: record.request.retention,
            outcome: outcome,
            summary: record.detail
        ) : nil

        let keep = record.request.retention == .retained && !record.forceErase
        let receipt: ComputeErasureReceipt
        if keep {
            let digest = SecureCleanup.manifestDigest(of: record.root)
            retainMarker(at: record.root, taskID: taskID)
            receipt = makeReceipt(
                taskID: taskID,
                mode: .retained,
                files: record.finalFiles,
                bytes: record.finalBytes,
                digest: digest,
                removed: false,
                detail: "工作区按留存模式保留 / kept by the retention policy",
                at: now
            )
            record.retainedRoot = record.root
        } else {
            let erase = record.request.retention == .zeroRetention || record.forceErase
            let cleaned = erase
                ? SecureCleanup.eraseDirectory(at: record.root)
                : SecureCleanup.removeDirectory(at: record.root)
            receipt = makeReceipt(
                taskID: taskID,
                mode: erase ? .zeroRetention : .session,
                files: cleaned.files,
                bytes: cleaned.bytes,
                digest: cleaned.digest,
                removed: cleaned.removed,
                detail: erase
                    ? "随机覆盖并复核不存在 / overwritten and verified absent"
                    : "已删除 / removed",
                at: now
            )
            if cleaned.removed { record.retainedRoot = nil }
        }
        records[taskID] = record
        appendReceipt(receipt)
        if notify { await dependencies.onReceipt(receipt) }
        if notify, let deliverables = dependencies.deliverables {
            await deliverables.publishCleanup(handoff: handoff, receipt: receipt)
        }
        if let sandbox = dependencies.sandbox, !record.sandboxDirectory.isEmpty {
            record.sandboxProof = await sandbox.close(taskID: taskID)
            records[taskID] = record
        }
        pump()
    }

    /// Erases a workspace the owner chose to keep earlier. The receipt names the
    /// operation that actually ran (`zero_retention`), not the policy that kept it.
    private func eraseRetained(_ taskID: String, notify: Bool) async {
        guard var record = records[taskID], let root = record.retainedRoot else { return }
        let cleaned = SecureCleanup.eraseDirectory(at: root)
        let receipt = makeReceipt(
            taskID: taskID,
            mode: .zeroRetention,
            files: cleaned.files,
            bytes: cleaned.bytes,
            digest: cleaned.digest,
            removed: cleaned.removed,
            detail: "手动清除留存工作区 / retained workspace erased by the owner",
            at: dependencies.clock()
        )
        appendReceipt(receipt)
        if cleaned.removed {
            record.retainedRoot = nil
            record.detail = "留存工作区已清除 / retained workspace erased"
            records[taskID] = record
        }
        if notify { await dependencies.onReceipt(receipt) }
    }

    // MARK: Cleanup helpers

    private func purgeOrphans() -> [ComputeErasureReceipt] {
        guard let children = try? fileManager.contentsOfDirectory(
            at: dependencies.workspacesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var made: [ComputeErasureReceipt] = []
        for child in children {
            let marker = child.appendingPathComponent(Self.retainedMarkerName)
            if fileManager.fileExists(atPath: marker.path) { continue }
            let cleaned = SecureCleanup.eraseDirectory(at: child)
            let taskID = "orphan-\(TextKit.fingerprint(child.lastPathComponent, length: 8))"
            let receipt = makeReceipt(
                taskID: taskID,
                mode: .zeroRetention,
                files: cleaned.files,
                bytes: cleaned.bytes,
                digest: cleaned.digest,
                removed: cleaned.removed,
                detail: "启动清剿残留工作区 / boot purge of a leftover workspace",
                at: dependencies.clock()
            )
            appendReceipt(receipt)
            made.append(receipt)
        }
        return made
    }

    private func retainMarker(at root: URL, taskID: String) {
        try? Data(taskID.utf8).write(
            to: root.appendingPathComponent(Self.retainedMarkerName),
            options: .atomic
        )
    }

    private func trimRecords() {
        let terminal = order.filter { records[$0]?.status.isActive == false }
        let excess = terminal.count - Self.recordLimit
        guard excess > 0 else { return }
        for id in terminal.prefix(excess) {
            if let root = records[id]?.retainedRoot {
                _ = SecureCleanup.eraseDirectory(at: root)
            }
            records.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
    }

    private func makeReceipt(
        taskID: String,
        mode: ComputeRetentionMode,
        files: Int,
        bytes: Int64,
        digest: String,
        removed: Bool,
        detail: String,
        at: Date
    ) -> ComputeErasureReceipt {
        ComputeErasureReceipt(
            taskID: taskID,
            mode: mode,
            files: files,
            bytes: bytes,
            digest: digest,
            removed: removed,
            issuedAt: at,
            receipt: dependencies.signer.receipt(
                taskID: taskID,
                mode: mode,
                digest: digest,
                removed: removed,
                issuedAt: at
            ),
            detail: detail
        )
    }

    private func appendReceipt(_ receipt: ComputeErasureReceipt) {
        receipts.append(receipt)
        if receipts.count > Self.ledgerLimit {
            receipts.removeFirst(receipts.count - Self.ledgerLimit)
        }
        guard !receiptsReadOnly else {
            ledgerFailureCount += 1
            ledgerWarning = "compute ledger 为只读，回执仅保存在内存 / compute ledger is read-only; receipt kept in memory only"
            return
        }
        do {
            receipts = try receiptLedger.save(receipts, limit: Self.ledgerLimit)
        } catch {
            ledgerFailureCount += 1
            ledgerWarning = String(describing: error)
        }
    }

    /// The receipt ledger's persistence state, for diagnostics. Never contains
    /// receipt secrets — only the failure reason and counters.
    public func ledgerStatus() -> (warning: String, failures: Int, readOnly: Bool) {
        (ledgerWarning, ledgerFailureCount, receiptsReadOnly)
    }

    /// The in-flight journal's persistence state, for diagnostics.
    public func journalStatus() -> (warning: String, failures: Int, readOnly: Bool) {
        (journalWarning, journalFailureCount, journalReadOnly)
    }

    /// What the boot journal check found; nil when the previous stop was clean.
    public func lastRecovery() -> ComputeRecoveryReport? {
        recoveryReport
    }

    /// Writes the row for an admitted job. A journal failure is evidence loss,
    /// not a reason to refuse the job, so it is counted and warned instead.
    private func journalUpsert(_ taskID: String, phase: ComputeInflightEntry.Phase) {
        guard let record = records[taskID] else { return }
        let now = dependencies.clock()
        if let index = journalEntries.firstIndex(where: { $0.taskID == taskID }) {
            journalEntries[index].phase = phase
            journalEntries[index].worker = record.request.worker.rawValue
            journalEntries[index].retention = record.request.retention.rawValue
            journalEntries[index].updatedAt = now
        } else {
            journalEntries.append(ComputeInflightEntry(
                taskID: taskID,
                worker: record.request.worker.rawValue,
                retention: record.request.retention.rawValue,
                phase: phase,
                createdAt: record.createdAt,
                updatedAt: now
            ))
        }
        persistJournal()
    }

    private func journalRemove(_ taskID: String) {
        guard let index = journalEntries.firstIndex(where: { $0.taskID == taskID }) else { return }
        journalEntries.remove(at: index)
        persistJournal()
    }

    private func persistJournal() {
        guard !journalReadOnly else {
            journalFailureCount += 1
            journalWarning = "compute 任务日志为只读，崩溃恢复证据仅保存在内存 / the compute journal is read-only; crash evidence kept in memory only"
            return
        }
        do {
            try journal.save(journalEntries)
        } catch {
            journalFailureCount += 1
            journalWarning = String(describing: error)
        }
    }

    // MARK: Presentation helpers

    private var effectiveAllowLocalModel: Bool {
        config.allowLocalModel && !lightweight
    }

    private func workerCards() -> [ComputeWorkerCard] {
        ComputeWorkerKind.allCases.map { kind in
            guard workers[kind] != nil else {
                return ComputeWorkerCard(kind: kind, state: "unavailable")
            }
            if kind == .localModel, !effectiveAllowLocalModel {
                return ComputeWorkerCard(kind: kind, state: "lightweight")
            }
            return ComputeWorkerCard(kind: kind, state: config.enabled ? "ready" : "off")
        }
    }

    private func report(
        ok: Bool,
        verb: String,
        outcome: String,
        detail: String,
        taskID: String? = nil
    ) async -> ComputeControlReport {
        ComputeControlReport(
            ok: ok,
            verb: verb,
            outcome: outcome,
            detail: detail,
            taskID: taskID,
            compute: await snapshot(load: nil)
        )
    }

    private func refusal(_ verb: String, _ detail: String, taskID: String? = nil) async -> ComputeControlReport {
        await report(ok: false, verb: verb, outcome: "refused", detail: detail, taskID: taskID)
    }

    // MARK: Deadline

    /// The task runs under the smaller of the workspace ceiling and the cell's
    /// own ceiling. Both come from the same profile today; taking the minimum
    /// means a future profile bump cannot silently widen a running cell.
    private func effectiveRuntimeSeconds(taskID: String, workspace: ExecutionWorkspace) async -> Int {
        let workspaceSeconds = workspace.limits.runtimeLimitSeconds
        guard let sandbox = dependencies.sandbox,
              let descriptor = await sandbox.descriptor(taskID: taskID) else {
            return workspaceSeconds
        }
        return min(workspaceSeconds, descriptor.runtimeLimitSeconds)
    }

    private func withDeadline<T: Sendable>(
        seconds: Int,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(1, seconds)) * 1_000_000_000)
                throw ComputeError.runtimeFailure("超过运行时限 / the runtime ceiling was exceeded")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw ComputeError.runtimeFailure("没有结果 / the job produced no result")
            }
            return first
        }
    }

    // MARK: Request validation

    /// Returns a refusal text, or `nil` when the request fits. The workspace
    /// enforces the same ceilings again at write time; this pass exists so a
    /// malformed phone payload never creates a directory.
    private static func sanitise(_ request: inout ComputeJobRequest) -> String? {
        guard ComputeIdentifiers.isSafeTaskID(request.taskID) else {
            return ComputeError.invalidTaskID.message
        }
        guard request.permissions.read || request.permissions.write else {
            return "没有文件权限 / the request grants no file permission"
        }
        guard request.payload.prompt.count <= 8_000 else {
            return "提示词超过 8000 字符 / the prompt exceeds 8000 characters"
        }
        guard request.payload.model.utf8.count <= 120 else {
            return "模型引用过长 / the model reference is too long"
        }
        guard request.payload.files.count <= 32 else {
            return "种子文件超过 32 个 / more than 32 seed files"
        }
        var names = Set<String>()
        var total = 0
        for file in request.payload.files {
            guard ComputeIdentifiers.isSafeFlatFileName(file.name) else {
                return ComputeError.unsafeFileName(file.name).message
            }
            guard names.insert(file.name).inserted else {
                return "种子文件名重复 / duplicate seed file name: \(file.name)"
            }
            let size = file.text.utf8.count
            guard size <= 65_536 else {
                return "种子文件超过 64 KiB / seed file \(file.name) exceeds 64 KiB"
            }
            total += size
        }
        guard total <= 256 * 1_048_576 else {
            return "种子文件总量过大 / the seed files are too large"
        }
        guard request.payload.automationServer.utf8.count <= 120,
              request.payload.automationTool.utf8.count <= 120 else {
            return "自动化目标过长 / the automation target is too long"
        }
        guard request.payload.automationArguments.count <= MCPBridge.maximumArguments else {
            return "自动化参数过多 / too many automation arguments"
        }
        if request.worker == .automation {
            guard !request.payload.automationServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !request.payload.automationTool.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ComputeError.automationToolMissing.message
            }
        }
        return nil
    }
}
