import Foundation

/// One unit of work handed to `EngineScheduler`.
///
/// `operation` is the only place user work runs. The scheduler enforces its
/// timeout by marking the record `timedOut` and cancelling the task: an
/// operation that never checks cancellation keeps running detached, which is the
/// honest limit of in-process scheduling (the same limit `ComputeManager`
/// avoids for child processes by killing them).
public struct SchedulerJob: Sendable {
    public let id: String
    public let idempotencyKey: String?
    public let priority: SchedulerPriority
    /// Budget units this job consumes while running. Clamped to at least 1.
    public let cost: Int
    /// Seconds before the job is marked `timedOut`; nil uses the scheduler default.
    public let timeoutSeconds: TimeInterval?
    public let retry: SchedulerRetryPolicy
    public let requiresApproval: Bool
    public let operation: @Sendable () async throws -> Void

    public init(
        id: String,
        idempotencyKey: String? = nil,
        priority: SchedulerPriority = .normal,
        cost: Int = 1,
        timeoutSeconds: TimeInterval? = nil,
        retry: SchedulerRetryPolicy = .none,
        requiresApproval: Bool = false,
        operation: @escaping @Sendable () async throws -> Void
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.priority = priority
        self.cost = cost
        self.timeoutSeconds = timeoutSeconds
        self.retry = retry
        self.requiresApproval = requiresApproval
        self.operation = operation
    }
}

/// Outcome of one `submit` call.
public enum SchedulerSubmission: Sendable, Equatable {
    case accepted(id: String)
    /// A job with this id is already known.
    case duplicate(id: String)
    /// An existing job already covers this idempotency key; nothing ran.
    case deduplicated(id: String)
    /// The job was not accepted. Carries the structured taxonomy error so a
    /// caller can branch on `category` (retryable / userInput / …) instead of
    /// matching display strings.
    case rejected(SchedulerError)
}

/// Immutable snapshot of one job, safe to hand to console/diagnostics code.
public struct SchedulerRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let idempotencyKey: String?
    public let priority: SchedulerPriority
    public let state: SchedulerTaskState
    public let attempts: Int
    public let maximumAttempts: Int
    public let cost: Int
    public let submittedAt: Date
    public let startedAt: Date?
    public let finishedAt: Date?
    public let lastError: String?
}

public struct SchedulerSnapshot: Sendable, Equatable {
    public let acceptingJobs: Bool
    public let maximumConcurrency: Int
    public let maximumCost: Int
    public let runningCount: Int
    public let runningCost: Int
    public let queueDepth: Int
    public let counts: [SchedulerTaskState: Int]
}

public enum SchedulerShutdownMode: Sendable {
    /// Stop accepting; cancel everything that has not started; let running jobs finish.
    case cancelQueued
    /// Stop accepting; cancel every job, running included (cooperative cancellation).
    case cancelAll
    /// Stop accepting; wait until everything already submitted is terminal.
    case drain
}

/// Priority scheduler with bounded concurrency, a cost budget, timeouts,
/// cooperative cancellation, retry with exponential backoff, approval gating,
/// idempotency-key dedupe and a bounded execution record ring.
public actor EngineScheduler {
    public private(set) var maximumConcurrency: Int
    public private(set) var maximumCost: Int

    private struct NormalizedJob {
        let id: String
        let idempotencyKey: String?
        let priority: SchedulerPriority
        let cost: Int
        let timeoutSeconds: TimeInterval
        let retry: SchedulerRetryPolicy
        let requiresApproval: Bool
        let operation: @Sendable () async throws -> Void
    }

    private struct Slot {
        let job: NormalizedJob
        var state: SchedulerTaskState
        var attempts = 0
        var submittedAt: Date
        var startedAt: Date?
        var finishedAt: Date?
        var lastError: String?
        var retryNotBefore: Date?
        var runningTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?

        var cost: Int { job.cost }
    }

    private enum Outcome {
        case finished
        case failed(String)
        case timedOut
        case cancelled
    }

    private let defaultTimeoutSeconds: TimeInterval
    private let maximumRecords: Int
    /// Terminal record history on disk (`ledger/scheduler.json`), when a URL was
    /// supplied. nil keeps the scheduler purely in-memory (the default, and what
    /// the existing tests exercise).
    private let history: FileSchedulerRecordLedger?
    private var historyWarning: String?
    private var historyReadOnly = false
    private var historyWriteFailures = 0
    private var slots: [String: Slot] = [:]
    private var order: [String] = []
    private var idempotency: [String: String] = [:]
    private var runningCost = 0
    private var acceptingJobs = true
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        maximumConcurrency: Int = 2,
        maximumCost: Int = 16,
        defaultTimeoutSeconds: TimeInterval = 600,
        maximumRecords: Int = 256,
        historyURL: URL? = nil
    ) {
        self.maximumConcurrency = max(1, maximumConcurrency)
        self.maximumCost = max(1, maximumCost)
        self.defaultTimeoutSeconds = max(0.001, defaultTimeoutSeconds)
        self.maximumRecords = max(16, maximumRecords)
        guard let historyURL else {
            self.history = nil
            return
        }
        let ledger = FileSchedulerRecordLedger(url: historyURL)
        self.history = ledger
        do {
            let load = try ledger.load()
            self.historyWarning = load.warning
            self.historyReadOnly = load.readOnly
            if let adoptionWarning = Self.adopt(
                load.state.records,
                maximumRecords: self.maximumRecords,
                slots: &slots,
                order: &order,
                idempotency: &idempotency
            ) {
                self.historyWarning = [self.historyWarning, adoptionWarning]
                    .compactMap { $0 }
                    .joined(separator: " · ")
            }
        } catch {
            self.historyWarning = "scheduler history 读取失败 / read failed: \(error)"
        }
    }

    /// Adopts persisted terminal records as history. Non-terminal rows are not
    /// adopted: an unfinished job is the in-flight journal's evidence (P1-08),
    /// and reviving it here would invent a running job with no task behind it.
    /// Succeeded rows restore their idempotency key so a restart cannot replay
    /// work the previous process already finished.
    private static func adopt(
        _ records: [SchedulerPersistedRecord],
        maximumRecords: Int,
        slots: inout [String: Slot],
        order: inout [String],
        idempotency: inout [String: String]
    ) -> String? {
        var adopted = 0
        var skipped = 0
        let bounded = records.count > maximumRecords ? Array(records.suffix(maximumRecords)) : records
        for record in bounded {
            guard record.state.isTerminal, slots[record.id] == nil else {
                skipped += record.state.isTerminal ? 0 : 1
                continue
            }
            let job = NormalizedJob(
                id: record.id,
                idempotencyKey: record.idempotencyKey,
                priority: record.priority,
                cost: max(1, record.cost),
                timeoutSeconds: 0.001,
                retry: .none,
                requiresApproval: false,
                operation: {}
            )
            var slot = Slot(job: job, state: record.state, submittedAt: record.submittedAt)
            slot.attempts = record.attempts
            slot.startedAt = record.startedAt
            slot.finishedAt = record.finishedAt
            slot.lastError = record.lastError
            slots[record.id] = slot
            order.append(record.id)
            if record.state == .succeeded, let key = record.idempotencyKey {
                idempotency[key] = record.id
            }
            adopted += 1
        }
        guard skipped > 0 else { return nil }
        return "scheduler history: \(skipped) non-terminal record(s) were not adopted; "
            + "unfinished work stays in the in-flight journal"
    }

    public func historyStatus() -> SchedulerHistoryStatus {
        SchedulerHistoryStatus(
            warning: historyWarning,
            readOnly: historyReadOnly,
            writeFailures: historyWriteFailures,
            persistedRecords: slots.values.filter { $0.state.isTerminal }.count
        )
    }

    /// Adjusts the admission limits without touching records. The compute
    /// manager's profile can change while jobs are running (personal node ↔
    /// dedicated worker), and the scheduler is the layer that enforces the
    /// concurrency ceiling — so the ceiling has to follow the profile instead
    /// of being frozen at construction. Lowering the limit never pre-empts a
    /// running job; it only narrows what `pump` admits from now on.
    public func updateLimits(maximumConcurrency: Int? = nil, maximumCost: Int? = nil) {
        if let maximumConcurrency {
            self.maximumConcurrency = max(1, maximumConcurrency)
        }
        if let maximumCost {
            self.maximumCost = max(1, maximumCost)
        }
        pump()
    }

    /// Mirrors the terminal records onto disk. Write failures are counted and
    /// surfaced in `historyStatus()` instead of failing the job they describe:
    /// history is evidence, not the authority to run (same rule as P1-08).
    /// The file obeys `maximumRecords` even between submits — pruning the
    /// in-memory ring happens on submission, but the on-disk ring must stay
    /// bounded on its own.
    private func persistHistory() {
        guard let history, !historyReadOnly else { return }
        var terminal: [SchedulerPersistedRecord] = order.compactMap { id in
            guard let slot = slots[id], slot.state.isTerminal else { return nil }
            return SchedulerPersistedRecord(record(for: slot))
        }
        if terminal.count > maximumRecords {
            terminal.removeFirst(terminal.count - maximumRecords)
        }
        do {
            try history.save(terminal)
            historyWarning = nil
        } catch {
            historyWriteFailures += 1
            historyWarning = "scheduler history 写入失败 / write failed: \(error)"
        }
    }

    // MARK: Submission

    public func submit(_ job: SchedulerJob) -> SchedulerSubmission {
        guard acceptingJobs else { return .rejected(.shuttingDown) }
        let id = job.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return .rejected(.emptyJobID) }
        guard slots[id] == nil else { return .duplicate(id: id) }

        let key = job.idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = (key?.isEmpty ?? true) ? nil : key
        if let effectiveKey {
            if let existingID = idempotency[effectiveKey], let existing = slots[existingID] {
                if !existing.state.isTerminal || existing.state == .succeeded {
                    return .deduplicated(id: existingID)
                }
                // A failed/cancelled/timed-out attempt may be submitted again.
                idempotency[effectiveKey] = nil
            }
        }

        let normalized = NormalizedJob(
            id: id,
            idempotencyKey: effectiveKey,
            priority: job.priority,
            cost: max(1, job.cost),
            timeoutSeconds: max(0.001, job.timeoutSeconds ?? defaultTimeoutSeconds),
            retry: job.retry,
            requiresApproval: job.requiresApproval,
            operation: job.operation
        )
        slots[id] = Slot(
            job: normalized,
            state: job.requiresApproval ? .waitingApproval : .pending,
            submittedAt: Date()
        )
        order.append(id)
        if let effectiveKey { idempotency[effectiveKey] = id }
        if pruneRecords() { persistHistory() }
        pump()
        return .accepted(id: id)
    }

    /// Releases one job held for approval into the scheduler.
    @discardableResult
    public func approve(_ id: String) -> Bool {
        guard var slot = slots[id], slot.state == .waitingApproval else { return false }
        slot.state = .pending
        slots[id] = slot
        pump()
        return true
    }

    /// Terminal `cancelled` with a `rejected: …` error — the job never ran.
    @discardableResult
    public func reject(_ id: String, reason: String = "") -> Bool {
        guard var slot = slots[id], slot.state == .waitingApproval else { return false }
        slot.state = .cancelled
        slot.finishedAt = Date()
        slot.lastError = reason.isEmpty ? "rejected" : "rejected: \(reason)"
        slots[id] = slot
        persistHistory()
        checkIdle()
        return true
    }

    /// Cancels a job in any non-terminal state. Running work is cancelled
    /// cooperatively; the record turns terminal immediately either way.
    @discardableResult
    public func cancel(_ id: String) -> Bool {
        guard var slot = slots[id], !slot.state.isTerminal else { return false }
        let wasRunning = slot.state == .running
        slot.state = .cancelled
        slot.finishedAt = Date()
        slot.lastError = slot.lastError ?? "cancelled"
        slot.runningTask?.cancel()
        slot.timeoutTask?.cancel()
        slot.runningTask = nil
        slot.timeoutTask = nil
        if wasRunning { runningCost -= slot.cost }
        slots[id] = slot
        persistHistory()
        pump()
        checkIdle()
        return true
    }

    // MARK: Queries

    public func record(_ id: String) -> SchedulerRecord? {
        guard let slot = slots[id] else { return nil }
        return record(for: slot)
    }

    /// Newest last.
    public func records(limit: Int = 50) -> [SchedulerRecord] {
        let capped = max(0, min(limit, 500))
        return order.suffix(capped).compactMap { id in slots[id].map(record(for:)) }
    }

    public func snapshot() -> SchedulerSnapshot {
        var counts: [SchedulerTaskState: Int] = [:]
        for state in SchedulerTaskState.allCases { counts[state] = 0 }
        for slot in slots.values { counts[slot.state, default: 0] += 1 }
        let running = slots.values.filter { $0.state == .running }
        return SchedulerSnapshot(
            acceptingJobs: acceptingJobs,
            maximumConcurrency: maximumConcurrency,
            maximumCost: maximumCost,
            runningCount: running.count,
            runningCost: runningCost,
            queueDepth: slots.values.filter { $0.state == .pending || $0.state == .queued }.count,
            counts: counts
        )
    }

    // MARK: Shutdown

    public func shutdown(_ mode: SchedulerShutdownMode = .cancelQueued) async {
        acceptingJobs = false
        switch mode {
        case .drain:
            checkIdle()
            if slots.values.contains(where: { !$0.state.isTerminal }) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    idleWaiters.append(continuation)
                }
            }
        case .cancelQueued:
            cancelActive(includeRunning: false)
        case .cancelAll:
            cancelActive(includeRunning: true)
        }
        checkIdle()
    }

    // MARK: Scheduling core

    private func runningCount() -> Int {
        slots.values.reduce(0) { $1.state == .running ? $0 + 1 : $0 }
    }

    /// Admits `pending` jobs into `queued` while the cost budget allows, then
    /// starts `queued` jobs while concurrency and budget allow.
    private func pump() {
        let now = Date()
        for id in order {
            guard var slot = slots[id], slot.state == .pending else { continue }
            if let notBefore = slot.retryNotBefore, notBefore > now { continue }
            if slot.retryNotBefore != nil { slot.retryNotBefore = nil }
            if runningCost + slot.cost <= maximumCost {
                slot.state = .queued
                slots[id] = slot
            }
        }
        while runningCount() < maximumConcurrency {
            guard let id = nextQueuedID(), let slot = slots[id] else { break }
            if runningCost + slot.cost > maximumCost { break }
            start(id: id)
        }
    }

    private func nextQueuedID() -> String? {
        var bestID: String?
        var bestPriority: SchedulerPriority?
        for id in order {
            guard let slot = slots[id], slot.state == .queued else { continue }
            if bestPriority == nil || slot.job.priority > bestPriority! {
                bestID = id
                bestPriority = slot.job.priority
            }
        }
        return bestID
    }

    private func start(id: String) {
        guard var slot = slots[id] else { return }
        slot.state = .running
        slot.attempts += 1
        slot.startedAt = slot.startedAt ?? Date()
        slot.retryNotBefore = nil
        runningCost += slot.cost
        let operation = slot.job.operation
        let timeoutSeconds = slot.job.timeoutSeconds
        let task = Task.detached { [weak self] in
            do {
                try await operation()
                await self?.settle(id: id, outcome: .finished)
            } catch is CancellationError {
                await self?.settle(id: id, outcome: .cancelled)
            } catch {
                await self?.settle(id: id, outcome: .failed(String(describing: error)))
            }
        }
        let timeoutTask = Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            await self?.settle(id: id, outcome: .timedOut)
        }
        slot.runningTask = task
        slot.timeoutTask = timeoutTask
        slots[id] = slot
    }

    /// First settle wins: a timeout, a cancellation and the operation's own
    /// completion all race here, and the record leaves `running` exactly once.
    private func settle(id: String, outcome: Outcome) {
        guard var slot = slots[id], slot.state == .running else { return }
        slot.timeoutTask?.cancel()
        slot.timeoutTask = nil
        let runningTask = slot.runningTask
        slot.runningTask = nil
        runningCost -= slot.cost

        switch outcome {
        case .finished:
            slot.state = .succeeded
            slot.finishedAt = Date()
        case .cancelled:
            slot.state = .cancelled
            slot.finishedAt = Date()
            slot.lastError = slot.lastError ?? "cancelled"
        case .timedOut:
            slot.state = .timedOut
            slot.finishedAt = Date()
            slot.lastError = "timed out after \(formatted(seconds: slot.job.timeoutSeconds))"
            runningTask?.cancel()
        case .failed(let message):
            slot.lastError = message
            if slot.attempts < slot.job.retry.maximumAttempts {
                let delay = slot.job.retry.delaySeconds(forAttempt: slot.attempts)
                slot.state = .pending
                slot.retryNotBefore = Date().addingTimeInterval(delay)
                slots[id] = slot
                scheduleRetry(id: id, after: delay)
                pump()
                checkIdle()
                return
            }
            slot.state = .failed
            slot.finishedAt = Date()
        }
        slots[id] = slot
        persistHistory()
        pump()
        checkIdle()
    }

    private func scheduleRetry(id: String, after delay: TimeInterval) {
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.001, delay)))
            await self?.retryReady(id: id)
        }
    }

    private func retryReady(id: String) {
        guard let slot = slots[id], slot.state == .pending else { return }
        pump()
    }

    private func cancelActive(includeRunning: Bool) {
        let now = Date()
        var changed = false
        for id in order {
            guard var slot = slots[id], !slot.state.isTerminal else { continue }
            if slot.state == .running {
                guard includeRunning else { continue }
                slot.runningTask?.cancel()
                slot.timeoutTask?.cancel()
                slot.runningTask = nil
                slot.timeoutTask = nil
                runningCost -= slot.cost
            }
            slot.state = .cancelled
            slot.finishedAt = now
            slot.lastError = slot.lastError ?? "cancelled by shutdown"
            slots[id] = slot
            changed = true
        }
        if changed { persistHistory() }
    }

    private func checkIdle() {
        guard !acceptingJobs, !idleWaiters.isEmpty else { return }
        guard !slots.values.contains(where: { !$0.state.isTerminal }) else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func record(for slot: Slot) -> SchedulerRecord {
        SchedulerRecord(
            id: slot.job.id,
            idempotencyKey: slot.job.idempotencyKey,
            priority: slot.job.priority,
            state: slot.state,
            attempts: slot.attempts,
            maximumAttempts: slot.job.retry.maximumAttempts,
            cost: slot.job.cost,
            submittedAt: slot.submittedAt,
            startedAt: slot.startedAt,
            finishedAt: slot.finishedAt,
            lastError: slot.lastError
        )
    }

    /// Terminal records are capped by `maximumRecords`; active jobs are never
    /// pruned. Dropping a record also drops its idempotency mapping, so a very
    /// old replay key can run again — dedupe is bounded by the record ring.
    /// Returns `true` when anything was dropped (the caller then rewrites the
    /// persisted history, so the file obeys the same cap).
    @discardableResult
    private func pruneRecords() -> Bool {
        let terminalIDs = order.filter { slots[$0]?.state.isTerminal == true }
        let activeCount = order.count - terminalIDs.count
        let allowedTerminal = max(0, maximumRecords - activeCount)
        var remaining = terminalIDs
        var dropped = false
        while remaining.count > allowedTerminal {
            let oldest = remaining.removeFirst()
            slots[oldest] = nil
            order.removeAll { $0 == oldest }
            dropped = true
        }
        if idempotency.isEmpty { return dropped }
        idempotency = idempotency.filter { slots[$0.value] != nil }
        return dropped
    }

    private func formatted(seconds: TimeInterval) -> String {
        String(format: "%.3f s", seconds)
    }
}
