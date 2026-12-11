//
//  ExecutionTaskRuntime.swift
//  PopopxMacNode — the node-level unified task state machine.
//
//  One record per execution, with the twelve states the brief fixes:
//
//    created → queued → awaitingIdentity → awaitingAuthorization
//            → awaitingApproval → ready → running → completed
//                                        └→ cancelling → cancelled
//    every waiting state → expired; any non-terminal → failed
//
//  The runtime owns three guarantees the engine layer does not:
//
//  * cancellation propagation: the operation runs in a child `Task`, so
//    `cancel(id:)` reaches every structured-concurrency sleep and subprocess
//    step the operation awaits;
//  * deadlines: `tick(now:)` expires tasks that never reached `running` and
//    initiates cancellation for a run that overran its deadline. A forced
//    hard-cancel after `cancelGraceSeconds` keeps a runaway operation from
//    pinning the record forever;
//  * admission: a `ready` task takes an `ENGRenderGate` reservation before it
//    becomes `running`, so heavy work queues at one choke point.
//
//  Records persist through `AgentJSONLedger` when a ledger URL is supplied. On
//  open, non-terminal records from a previous process are closed as `failed`
//  with the reason spelled out — an execution cannot resume after a restart.
//

import Foundation

// MARK: - State machine

public enum ExecutionTaskState: String, Codable, Sendable, CaseIterable {
    case created
    case queued
    case awaitingIdentity
    case awaitingAuthorization
    case awaitingApproval
    case ready
    case running
    case completed
    case failed
    case cancelling
    case cancelled
    case expired

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .expired: return true
        default: return false
        }
    }

    /// The one transition graph. Every mutation goes through it, so a state
    /// added without its edges fails the lifecycle tests instead of shipping
    /// a reachable dead end.
    public func mayTransition(to next: ExecutionTaskState) -> Bool {
        switch self {
        case .created:
            return [.queued, .cancelled, .failed].contains(next)
        case .queued:
            return [.awaitingIdentity, .awaitingAuthorization, .awaitingApproval,
                    .ready, .cancelling, .failed, .expired].contains(next)
        case .awaitingIdentity:
            return [.awaitingAuthorization, .awaitingApproval, .ready,
                    .cancelling, .failed, .expired].contains(next)
        case .awaitingAuthorization:
            return [.awaitingApproval, .ready, .cancelling, .failed, .expired].contains(next)
        case .awaitingApproval:
            return [.ready, .cancelling, .failed, .expired].contains(next)
        case .ready:
            return [.running, .cancelling, .failed, .expired].contains(next)
        case .running:
            return [.completed, .failed, .cancelling].contains(next)
        case .cancelling:
            return [.cancelled, .failed].contains(next)
        case .completed, .failed, .cancelled, .expired:
            return false
        }
    }

    public static func allowedNext(after state: ExecutionTaskState) -> [ExecutionTaskState] {
        ExecutionTaskState.allCases.filter { state.mayTransition(to: $0) }
    }

    /// True while the task has not reached a settled state.
    public var isActive: Bool { !isTerminal }
}

/// The progressive admission gates. A task declares the gates it needs, in
/// this canonical order; each `satisfy` moves it one step closer to `ready`.
public enum ExecutionGate: String, Codable, Sendable, CaseIterable {
    case identity
    case authorization
    case approval

    public var waitingState: ExecutionTaskState {
        switch self {
        case .identity: return .awaitingIdentity
        case .authorization: return .awaitingAuthorization
        case .approval: return .awaitingApproval
        }
    }
}

public struct ExecutionTaskProgress: Codable, Sendable, Equatable {
    public var at: Date
    public var state: ExecutionTaskState
    public var note: String
}

public struct ExecutionTaskRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var subject: String
    public var state: ExecutionTaskState
    /// Canonical order, fixed at submit.
    public var gates: [ExecutionGate]
    public var satisfied: [ExecutionGate]
    public var createdAt: Date
    public var updatedAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var deadline: Date
    public var failureReason: String?
    public var cancelReason: String?
    public var progress: [ExecutionTaskProgress]
}

/// What the operation reported before the runtime applied the state graph.
public enum ExecutionTaskOutcome: Sendable, Equatable {
    case completed(note: String)
    case failed(reason: String)
}

public struct ExecutionTaskTickReport: Sendable, Equatable {
    public var expired: Int
    public var cancellationInitiated: Int
    public var forcedCancelled: Int
    public var stillActive: Int

    public init(expired: Int, cancellationInitiated: Int, forcedCancelled: Int, stillActive: Int) {
        self.expired = expired
        self.cancellationInitiated = cancellationInitiated
        self.forcedCancelled = forcedCancelled
        self.stillActive = stillActive
    }
}

public enum ExecutionTaskError: Error, Equatable, Sendable, NodeStructuredError, CustomStringConvertible {
    case invalidRequest(String)
    case unknownTask(String)
    case gateNotExpected(gate: String, state: String)
    case notReady(taskID: String, state: ExecutionTaskState)
    case gateRefused(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest: return .userInput
        case .unknownTask: return .userInput
        case .gateNotExpected, .notReady: return .nonRetryable
        case .gateRefused: return .resourceExhausted
        case .ledgerReadOnly: return .permission
        }
    }

    public var description: String {
        switch self {
        case let .invalidRequest(field): return "invalid request: \(field)"
        case let .unknownTask(id): return "unknown task \(id)"
        case let .gateNotExpected(gate, state): return "gate \(gate) cannot be satisfied in state \(state)"
        case let .notReady(id, state): return "task \(id) is \(state.rawValue), not ready"
        case let .gateRefused(reason): return "admission refused: \(reason)"
        case let .ledgerReadOnly(detail): return "execution ledger is read-only: \(detail)"
        }
    }
}

// MARK: - Runtime

public actor ExecutionTaskRuntime {
    public static let taskLimit = 128
    public static let progressLimit = 32
    public static let defaultTimeoutSeconds: TimeInterval = 120

    private struct LedgerState: Codable {
        var tasks: [ExecutionTaskRecord]
    }

    private var ledger: AgentJSONLedger<LedgerState>?
    private let gate: ENGRenderGate?
    private let clock: @Sendable () -> Date
    private let cancelGraceSeconds: TimeInterval
    private let deadlineWatchdogsEnabled: Bool

    private var tasks: [ExecutionTaskRecord] = []
    private var readOnlyWarning: String?
    private var runners: [String: Task<ExecutionTaskOutcome, Never>] = [:]
    private var deadlineTasks: [String: Task<Void, Never>] = [:]
    private let reconciledCount: Int

    public init(
        ledgerURL: URL? = nil,
        gate: ENGRenderGate? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        cancelGraceSeconds: TimeInterval = 60,
        deadlineWatchdogs: Bool = true
    ) {
        self.gate = gate
        self.clock = clock
        self.cancelGraceSeconds = max(1, cancelGraceSeconds)
        self.deadlineWatchdogsEnabled = deadlineWatchdogs
        var reconciled = 0
        if let ledgerURL {
            let ledger = AgentJSONLedger<LedgerState>(
                url: ledgerURL,
                schemaVersion: 1,
                makeEmpty: { LedgerState(tasks: []) }
            )
            self.ledger = ledger
            let loaded = ledger.load()
            var resolved = loaded.state.tasks
            let warning = loaded.warning
            if !loaded.readOnly {
                let now = clock()
                for index in resolved.indices where !resolved[index].state.isTerminal {
                    resolved[index].state = .failed
                    resolved[index].updatedAt = now
                    resolved[index].finishedAt = now
                    resolved[index].failureReason =
                        "进程重启：任务在结算前失去执行进程 / the process restarted before the task settled"
                    resolved[index].progress.append(ExecutionTaskProgress(
                        at: now, state: .failed, note: "reconciled on boot"))
                    if resolved[index].progress.count > Self.progressLimit {
                        resolved[index].progress.removeFirst(
                            resolved[index].progress.count - Self.progressLimit)
                    }
                    reconciled += 1
                }
                if reconciled > 0, (try? ledger.save(LedgerState(tasks: resolved))) == nil {
                    resolved = loaded.state.tasks
                    reconciled = 0
                }
            }
            self.tasks = resolved
            self.readOnlyWarning = loaded.readOnly ? (warning ?? "ledger is read-only") : nil
        }
        self.reconciledCount = reconciled
    }

    public func warning() -> String? { readOnlyWarning }

    public func reconciledOnBootCount() -> Int { reconciledCount }

    // MARK: Reads

    public func record(_ id: String) -> ExecutionTaskRecord? {
        tasks.first { $0.id == id }
    }

    public func allRecords() -> [ExecutionTaskRecord] { tasks }

    public func activeRecords() -> [ExecutionTaskRecord] {
        tasks.filter { !$0.state.isTerminal }
    }

    public func counts() -> [ExecutionTaskState: Int] {
        var out: [ExecutionTaskState: Int] = [:]
        for task in tasks { out[task.state, default: 0] += 1 }
        return out
    }

    // MARK: Submit / gates

    public func submit(
        subject: String,
        gates: [ExecutionGate] = [],
        timeoutSeconds: TimeInterval = ExecutionTaskRuntime.defaultTimeoutSeconds
    ) throws -> ExecutionTaskRecord {
        guard !subject.isEmpty else {
            throw ExecutionTaskError.invalidRequest("subject must be non-empty")
        }
        guard timeoutSeconds > 0 else {
            throw ExecutionTaskError.invalidRequest("timeout must be positive")
        }
        let canonical = ExecutionGate.allCases.filter { gates.contains($0) }
        let now = clock()
        var record = ExecutionTaskRecord(
            id: "exec-\(UUID().uuidString)",
            subject: subject,
            state: .created,
            gates: canonical,
            satisfied: [],
            createdAt: now,
            updatedAt: now,
            startedAt: nil,
            finishedAt: nil,
            deadline: now.addingTimeInterval(timeoutSeconds),
            failureReason: nil,
            cancelReason: nil,
            progress: [ExecutionTaskProgress(at: now, state: .created, note: "created")]
        )
        // Every record walks the graph: created → queued → first waiting
        // state (or ready), so no held state is unreachable by construction.
        let target = canonical.first?.waitingState ?? .ready
        guard ExecutionTaskState.created.mayTransition(to: .queued),
              ExecutionTaskState.queued.mayTransition(to: target) else {
            throw ExecutionTaskError.invalidRequest("gate order is not representable")
        }
        record.state = .queued
        record.progress.append(ExecutionTaskProgress(at: now, state: .queued, note: "queued"))
        record.state = target
        record.updatedAt = now
        record.progress.append(ExecutionTaskProgress(
            at: now, state: target, note: canonical.isEmpty ? "no gates; ready" : "waiting on \(canonical.first!.rawValue)"))

        var next = tasks
        next.append(record)
        if next.count > Self.taskLimit {
            let evictable = next.filter { $0.state.isTerminal }.prefix(max(0, next.count - Self.taskLimit))
            let evictIDs = Set(evictable.map(\.id))
            next.removeAll { evictIDs.contains($0.id) }
        }
        try persist(next)
        scheduleDeadline(for: record)
        return record
    }

    @discardableResult
    public func satisfy(_ gate: ExecutionGate, id: String) throws -> ExecutionTaskRecord {
        guard let record = tasks.first(where: { $0.id == id }) else {
            throw ExecutionTaskError.unknownTask(id)
        }
        guard let expected = Self.expectedGate(for: record.state) else {
            throw ExecutionTaskError.gateNotExpected(gate: gate.rawValue, state: record.state.rawValue)
        }
        guard expected == gate else {
            throw ExecutionTaskError.gateNotExpected(gate: gate.rawValue, state: record.state.rawValue)
        }
        guard let index = record.gates.firstIndex(of: gate) else {
            throw ExecutionTaskError.gateNotExpected(gate: gate.rawValue, state: record.state.rawValue)
        }
        let later = record.gates[(index + 1)...].first
        let nextState = later.map(\.waitingState) ?? .ready
        return try transition(
            id: id,
            to: nextState,
            note: "gate \(gate.rawValue) satisfied",
            mutate: { $0.satisfied.append(gate) }
        )
    }

    private static func expectedGate(for state: ExecutionTaskState) -> ExecutionGate? {
        switch state {
        case .awaitingIdentity: return .identity
        case .awaitingAuthorization: return .authorization
        case .awaitingApproval: return .approval
        default: return nil
        }
    }

    // MARK: Run

    /// Runs `operation` under the record's state graph and returns the final
    /// record. The operation observes cancellation through `Task.isCancelled`;
    /// a cancelled run never reads `completed`, mirroring the engine registry.
    @discardableResult
    public func start(
        id: String,
        weight: ENGRenderGate.Weight = .light,
        memoryGB: Int = 1,
        operation: @escaping @Sendable () async -> ExecutionTaskOutcome
    ) async throws -> ExecutionTaskRecord {
        guard let loaded = record(id) else { throw ExecutionTaskError.unknownTask(id) }
        guard loaded.state == .ready else {
            throw ExecutionTaskError.notReady(taskID: id, state: loaded.state)
        }
        deadlineTasks.removeValue(forKey: id)?.cancel()
        var token: String?
        if let gate {
            token = await gate.reserve(weight: weight, memoryGB: max(1, memoryGB))
            if token == nil {
                if let current = record(id), !current.state.isTerminal {
                    _ = try? transition(
                        id: id,
                        to: .failed,
                        note: "render gate refused the request",
                        reason: "render gate refused: the machine cannot satisfy the memory requirement"
                    )
                }
                throw ExecutionTaskError.gateRefused("memory requirement cannot be satisfied")
            }
        }
        // A cancel may have landed while the gate reservation was pending;
        // release the slot and settle as cancelled instead of starting.
        guard let afterAdmission = record(id) else {
            if let token { await gate?.release(token) }
            throw ExecutionTaskError.unknownTask(id)
        }
        if afterAdmission.state.isTerminal || afterAdmission.state == .cancelling {
            if let token { await gate?.release(token) }
            if afterAdmission.state == .cancelling {
                return try finishCancellation(id: id)
            }
            return afterAdmission
        }
        _ = try transition(id: id, to: .running, note: "admitted")

        let runner = Task { await operation() }
        runners[id] = runner
        let outcome = await runner.value
        runners[id] = nil
        if let token { await gate?.release(token) }

        guard let current = record(id) else {
            throw ExecutionTaskError.unknownTask(id)
        }
        switch current.state {
        case .cancelling:
            return try finishCancellation(id: id)
        case .running:
            switch outcome {
            case let .completed(note):
                return try transition(id: id, to: .completed, note: note)
            case let .failed(reason):
                return try transition(id: id, to: .failed, note: reason, reason: reason)
            }
        default:
            // A forced hard-cancel already settled the record.
            return current
        }
    }

    // MARK: Cancel / timeout

    /// Fails a task that will never reach `running` (a refused gate, a
    /// rejected plan). A terminal record is returned unchanged.
    @discardableResult
    public func fail(id: String, reason: String) throws -> ExecutionTaskRecord {
        guard let record = tasks.first(where: { $0.id == id }) else {
            throw ExecutionTaskError.unknownTask(id)
        }
        if record.state.isTerminal { return record }
        guard record.state.mayTransition(to: .failed) else {
            throw ExecutionTaskError.notReady(taskID: id, state: record.state)
        }
        return try transition(id: id, to: .failed, note: reason, reason: reason)
    }

    @discardableResult
    public func cancel(id: String, reason: String = "cancelled") throws -> ExecutionTaskRecord {
        guard let record = tasks.first(where: { $0.id == id }) else {
            throw ExecutionTaskError.unknownTask(id)
        }
        if record.state.isTerminal { return record }
        var staged = tasks
        if let at = staged.firstIndex(where: { $0.id == id }) {
            staged[at].cancelReason = TextKit.truncate(reason, to: 200)
        }
        tasks = staged
        _ = try transition(id: id, to: .cancelling, note: "cancel requested: \(reason)")
        deadlineTasks.removeValue(forKey: id)?.cancel()
        if let runner = runners.removeValue(forKey: id) {
            runner.cancel()
            // `start` observes the cancellation and settles the record.
            guard let current = self.record(id) else {
                throw ExecutionTaskError.unknownTask(id)
            }
            return current
        }
        return try transition(id: id, to: .cancelled, note: "cancelled before running")
    }

    /// One sweep: expire waits that overran their deadline, start cancellation
    /// for a running task past its deadline, and force-settle a cancellation
    /// that outlived the grace period. Returns what changed so tests and the
    /// console can tell a real transition from a no-op.
    public func tick(now: Date? = nil) -> ExecutionTaskTickReport {
        let moment = now ?? clock()
        var expired = 0
        var cancellationInitiated = 0
        var forcedCancelled = 0
        for id in tasks.filter({ !$0.state.isTerminal }).map(\.id) {
            guard let record = self.record(id) else { continue }
            switch record.state {
            case .cancelling:
                // The grace runs from the moment of the cancel transition,
                // independent of the task's own deadline.
                if moment >= record.updatedAt.addingTimeInterval(cancelGraceSeconds) {
                    if (try? transition(id: id, to: .cancelled, note: "forced after hard-cancel grace")) != nil {
                        forcedCancelled += 1
                    }
                }
            case .running:
                guard moment >= record.deadline else { continue }
                var staged = tasks
                if let at = staged.firstIndex(where: { $0.id == id }) {
                    staged[at].cancelReason = "deadline exceeded"
                }
                tasks = staged
                if (try? transition(id: id, to: .cancelling, note: "deadline exceeded")) != nil {
                    cancellationInitiated += 1
                    if let runner = runners.removeValue(forKey: id) {
                        runner.cancel()
                    } else {
                        _ = try? finishCancellation(id: id)
                    }
                }
            default:
                guard moment >= record.deadline else { continue }
                if (try? transition(id: id, to: .expired, note: "deadline exceeded while waiting")) != nil {
                    expired += 1
                    deadlineTasks.removeValue(forKey: id)?.cancel()
                }
            }
        }
        return ExecutionTaskTickReport(
            expired: expired,
            cancellationInitiated: cancellationInitiated,
            forcedCancelled: forcedCancelled,
            stillActive: tasks.filter { !$0.state.isTerminal }.count
        )
    }

    private func finishCancellation(id: String) throws -> ExecutionTaskRecord {
        guard let record = tasks.first(where: { $0.id == id }) else {
            throw ExecutionTaskError.unknownTask(id)
        }
        if record.state.isTerminal { return record }
        let note = "cancelled (\(record.cancelReason ?? "cancelled"))"
        return try transition(id: id, to: .cancelled, note: note)
    }

    private func scheduleDeadline(for record: ExecutionTaskRecord) {
        guard deadlineWatchdogsEnabled else { return }
        let seconds = record.deadline.timeIntervalSince(clock())
        guard seconds > 0 else { return }
        let id = record.id
        deadlineTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            _ = await self?.tick(now: nil)
        }
    }

    // MARK: Transitions

    private func transition(
        id: String,
        to nextState: ExecutionTaskState,
        note: String,
        reason: String? = nil,
        mutate: ((inout ExecutionTaskRecord) -> Void)? = nil
    ) throws -> ExecutionTaskRecord {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            throw ExecutionTaskError.unknownTask(id)
        }
        let current = tasks[index].state
        guard !current.isTerminal else { return tasks[index] }
        guard current.mayTransition(to: nextState) else {
            throw ExecutionTaskError.notReady(taskID: id, state: current)
        }
        let now = clock()
        var record = tasks[index]
        mutate?(&record)
        record.state = nextState
        record.updatedAt = now
        if nextState == .running, record.startedAt == nil {
            record.startedAt = now
        }
        if nextState.isTerminal {
            record.finishedAt = now
            deadlineTasks.removeValue(forKey: id)?.cancel()
        }
        if let reason {
            record.failureReason = TextKit.truncate(reason, to: 240)
        }
        record.progress.append(ExecutionTaskProgress(
            at: now, state: nextState, note: TextKit.truncate(note, to: 160)))
        if record.progress.count > Self.progressLimit {
            record.progress.removeFirst(record.progress.count - Self.progressLimit)
        }
        var next = tasks
        next[index] = record
        try persist(next)
        return record
    }

    private func persist(_ next: [ExecutionTaskRecord]) throws {
        guard let ledger else {
            tasks = next
            return
        }
        guard readOnlyWarning == nil else {
            throw ExecutionTaskError.ledgerReadOnly(readOnlyWarning ?? "ledger is read-only")
        }
        do {
            try ledger.save(LedgerState(tasks: next))
        } catch let error as PersistenceError {
            throw error
        } catch {
            throw PersistenceError.writeFailed("\(error)")
        }
        tasks = next
    }
}
