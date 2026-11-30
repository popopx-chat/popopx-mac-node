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
    private var lastProbe: ComputeProbeCard?

    public init(dependencies: ComputeDependencies, config: ComputeConfig = .disabled) {
        self.dependencies = dependencies
        self.config = config.normalised
        self.receipts = Self.loadReceipts(at: dependencies.ledgerURL)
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
    /// residue. Returns the receipts it minted.
    @discardableResult
    public func start() async -> [ComputeErasureReceipt] {
        guard !started else { return [] }
        started = true
        _ = await dependencies.sandbox?.purgeOrphans()
        return purgeOrphans()
    }

    public func apply(config newConfig: ComputeConfig) async {
        let next = newConfig.normalised
        let wasEnabled = config.enabled
        config = next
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

    /// Terminates every active job and erases every retained workspace. Called
    /// from the app's stop path; no phone card is emitted for a shutdown.
    public func shutdown() async {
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
        let activeNow = records.values.filter { $0.status == .running }.count
        if activeNow < config.profile.maximumConcurrentWorkspaces {
            startTask(request.taskID)
        } else {
            queue.append(request.taskID)
        }
        let status = records[request.taskID]?.status.rawValue ?? ComputeJobStatus.queued.rawValue
        return await report(
            ok: true,
            verb: "run",
            outcome: status,
            detail: status == ComputeJobStatus.running.rawValue
                ? "任务已开始 / the job started"
                : "任务已排队 / the job is queued",
            taskID: request.taskID
        )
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
            workers: workerCards(),
            jobs: Array(cards.prefix(24)),
            erasures: Array(receipts.suffix(Self.cardErasureLimit).reversed()),
            lastProbe: lastProbe,
            boundary: ComputeSnapshot.boundary,
            memoryPressure: loadValue.memoryPressure.rawValue,
            hardenedProofs: Array(proofLog.suffix(Self.cardErasureLimit).reversed())
        )
    }

    // MARK: Scheduling

    private func startTask(_ taskID: String) {
        guard var record = records[taskID], record.status == .queued else { return }
        record.status = .running
        record.startedAt = dependencies.clock()
        record.detail = "执行中 / running"
        record.task = Task { [weak self] in
            guard let self else { return }
            await self.execute(taskID)
        }
        records[taskID] = record
    }

    private func execute(_ taskID: String) async {
        guard let record = records[taskID],
              let workspace = record.workspace,
              let worker = workers[record.request.worker] else {
            await finalize(
                taskID,
                outcome: .failed,
                detail: ComputeError.workerUnavailable("workspace").message,
                notify: true
            )
            return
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
    }

    private func pump() {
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
            record.task?.cancel()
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
        try? fileManager.createDirectory(
            at: dependencies.ledgerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = NodeJSON.encodePretty(receipts) {
            try? data.write(to: dependencies.ledgerURL, options: .atomic)
        }
    }

    private static func loadReceipts(at url: URL) -> [ComputeErasureReceipt] {
        guard let data = try? Data(contentsOf: url),
              let list = NodeJSON.decode([ComputeErasureReceipt].self, from: data) else {
            return []
        }
        return Array(list.suffix(ledgerLimit))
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
