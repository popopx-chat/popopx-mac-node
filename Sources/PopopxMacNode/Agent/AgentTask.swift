//
//  AgentTask.swift
//  PopopxMacNode — P2-04: the agent task lifecycle.
//
//  Ten states with one explicit transition graph. `AgentTaskStore` is the only
//  writer of states and refuses illegal transitions with a typed error, so a
//  result can never arrive for a task that never started, and a cancelled task
//  can never turn into a success.
//
//        created ──→ pending ──→ queued ──→ running ──→ succeeded
//           │           │           │          │  │
//           │           ├──→ waitingApproval    │  ├──→ paused ──→ running
//           │           │        │  │           │  │
//           └───────────┴────────┴──┴──→ cancelled / failed / timedOut
//
//  Identity: the task ID is minted here (`task-<uuid>`), globally unique within
//  the node. The caller-supplied request ID and the scheduler execution ID are
//  recorded alongside so every later answer (cancel, timeout, receipt) can be
//  traced back to the task.
//
//  Persistence reuses the hardened agent ledger; a store that cannot write
//  refuses the transition instead of holding state only in memory, because a
//  restart would otherwise lose the record of a running side effect.
//

import Foundation

public enum AgentTaskState: String, Codable, Sendable, CaseIterable {
    case created
    case pending
    case queued
    case running
    case waitingApproval
    case paused
    case succeeded
    case failed
    case cancelled
    case timedOut

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled, .timedOut: return true
        default: return false
        }
    }

    /// The one transition graph. `mayTransition` is consulted by the store on
    /// every mutation; adding a state without adding its edges is a bug the
    /// lifecycle tests catch.
    public func mayTransition(to next: AgentTaskState) -> Bool {
        switch self {
        case .created:
            return [.pending, .queued, .cancelled, .failed].contains(next)
        case .pending:
            return [.queued, .waitingApproval, .cancelled, .failed].contains(next)
        case .waitingApproval:
            return [.queued, .cancelled, .failed, .timedOut].contains(next)
        case .queued:
            return [.running, .cancelled, .failed, .timedOut].contains(next)
        case .running:
            return [.succeeded, .failed, .cancelled, .timedOut, .paused].contains(next)
        case .paused:
            return [.running, .cancelled, .failed].contains(next)
        case .succeeded, .failed, .cancelled, .timedOut:
            return false
        }
    }

    public static func allowedNext(after state: AgentTaskState) -> [AgentTaskState] {
        AgentTaskState.allCases.filter { state.mayTransition(to: $0) }
    }
}

public struct AgentTaskProgressEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var state: AgentTaskState
    public var note: String
}

public struct AgentTaskRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var requestID: String
    public var agentID: String
    public var toolID: String
    public var engine: String?
    public var leaseID: String
    public var state: AgentTaskState
    public var createdAt: Date
    public var updatedAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var failureReason: String?
    public var progress: [AgentTaskProgressEvent]
    public var approvalRequestID: String?
    public var idempotencyKey: String?
    public var executionID: String?
    public var timeoutSeconds: Int
}

public enum AgentTaskTransitionError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case unknownTask(String)
    case illegalTransition(taskID: String, from: AgentTaskState, to: AgentTaskState)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownTask:
            return .userInput
        case .illegalTransition:
            return .nonRetryable
        case .ledgerReadOnly:
            return .permission
        }
    }
}

public actor AgentTaskStore {
    public static let taskLimit = 256
    public static let progressLimit = 64

    struct LedgerState: Codable {
        var tasks: [AgentTaskRecord]
    }

    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var tasks: [AgentTaskRecord]
    private var writesBlocked: Bool
    private let ledgerWarning: String?

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(tasks: []) }
        )
        self.ledger = ledger
        self.clock = now
        let loaded = ledger.load()
        self.tasks = loaded.state.tasks
        self.writesBlocked = loaded.readOnly
        self.ledgerWarning = loaded.warning
    }

    public func warning() -> String? { ledgerWarning }

    // MARK: Reads

    public func task(_ id: String) -> AgentTaskRecord? {
        tasks.first { $0.id == id }
    }

    public func task(requestID: String) -> AgentTaskRecord? {
        tasks.last { $0.requestID == requestID }
    }

    public func allTasks() -> [AgentTaskRecord] { tasks }

    public func activeTasks() -> [AgentTaskRecord] {
        tasks.filter { !$0.state.isTerminal }
    }

    public func recent(limit: Int = 50) -> [AgentTaskRecord] {
        Array(tasks.suffix(max(0, limit)))
    }

    // MARK: Creation and transitions

    public func create(
        requestID: String,
        agentID: String,
        toolID: String,
        engine: String?,
        leaseID: String,
        idempotencyKey: String? = nil,
        timeoutSeconds: Int = 120,
        initialState: AgentTaskState = .created,
        note: String = "created"
    ) throws -> AgentTaskRecord {
        let now = clock()
        guard !requestID.isEmpty, !agentID.isEmpty, !toolID.isEmpty, !leaseID.isEmpty else {
            throw AgentTaskTransitionError.invalidRequest("request/agent/tool/lease identifiers must be non-empty")
        }
        guard initialState == .created || AgentTaskState.created.mayTransition(to: initialState) else {
            throw AgentTaskTransitionError.illegalTransition(
                taskID: "-", from: .created, to: initialState
            )
        }
        let record = AgentTaskRecord(
            id: "task-\(UUID().uuidString)",
            requestID: requestID,
            agentID: agentID,
            toolID: toolID,
            engine: engine,
            leaseID: leaseID,
            state: initialState,
            createdAt: now,
            updatedAt: now,
            startedAt: nil,
            finishedAt: nil,
            failureReason: nil,
            progress: [AgentTaskProgressEvent(at: now, state: initialState, note: TextKit.truncate(note, to: 160))],
            approvalRequestID: nil,
            idempotencyKey: idempotencyKey,
            executionID: nil,
            timeoutSeconds: max(1, timeoutSeconds)
        )
        var next = tasks
        next.append(record)
        if next.count > Self.taskLimit {
            let evictable = next.filter { $0.state.isTerminal }.prefix(max(0, next.count - Self.taskLimit))
            let evictIDs = Set(evictable.map(\.id))
            next.removeAll { evictIDs.contains($0.id) }
        }
        try persist(next)
        return record
    }

    @discardableResult
    public func transition(
        id: String,
        to nextState: AgentTaskState,
        note: String = "",
        reason: String? = nil
    ) throws -> AgentTaskRecord {
        let now = clock()
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            throw AgentTaskTransitionError.unknownTask(id)
        }
        let current = tasks[index].state
        guard current.mayTransition(to: nextState) else {
            throw AgentTaskTransitionError.illegalTransition(taskID: id, from: current, to: nextState)
        }
        var record = tasks[index]
        record.state = nextState
        record.updatedAt = now
        if nextState == .running, record.startedAt == nil {
            record.startedAt = now
        }
        if nextState.isTerminal {
            record.finishedAt = now
        }
        if nextState == .failed || nextState == .timedOut {
            record.failureReason = reason.map { TextKit.truncate($0, to: 240) } ?? record.failureReason
        }
        record.progress.append(AgentTaskProgressEvent(
            at: now,
            state: nextState,
            note: TextKit.truncate(note, to: 160)
        ))
        if record.progress.count > Self.progressLimit {
            record.progress.removeFirst(record.progress.count - Self.progressLimit)
        }
        var next = tasks
        next[index] = record
        try persist(next)
        return record
    }

    @discardableResult
    public func attachApprovalRequest(id: String, approvalRequestID: String) throws -> AgentTaskRecord {
        try update(id: id) { $0.approvalRequestID = approvalRequestID }
    }

    @discardableResult
    public func attachExecution(id: String, executionID: String) throws -> AgentTaskRecord {
        try update(id: id) { $0.executionID = executionID }
    }

    /// Cancels a non-terminal task. A terminal task answers with its record
    /// unchanged — cancelling a finished run is a late packet, not an error —
    /// but the transition itself is still validated for non-terminal states.
    @discardableResult
    public func cancel(id: String, reason: String = "cancelled") throws -> AgentTaskRecord {
        guard let task = task(id) else {
            throw AgentTaskTransitionError.unknownTask(id)
        }
        if task.state.isTerminal {
            return task
        }
        guard task.state.mayTransition(to: .cancelled) else {
            throw AgentTaskTransitionError.illegalTransition(taskID: id, from: task.state, to: .cancelled)
        }
        return try transition(id: id, to: .cancelled, note: reason)
    }

    @discardableResult
    public func timeOut(id: String, reason: String = "deadline exceeded") throws -> AgentTaskRecord {
        guard let task = task(id) else {
            throw AgentTaskTransitionError.unknownTask(id)
        }
        if task.state.isTerminal {
            return task
        }
        guard task.state.mayTransition(to: .timedOut) else {
            throw AgentTaskTransitionError.illegalTransition(taskID: id, from: task.state, to: .timedOut)
        }
        return try transition(id: id, to: .timedOut, note: reason, reason: reason)
    }

    // MARK: Persistence

    private func update(id: String, _ mutate: (inout AgentTaskRecord) -> Void) throws -> AgentTaskRecord {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            throw AgentTaskTransitionError.unknownTask(id)
        }
        var next = tasks
        mutate(&next[index])
        next[index].updatedAt = clock()
        try persist(next)
        return next[index]
    }

    private func persist(_ next: [AgentTaskRecord]) throws {
        guard !writesBlocked else {
            throw AgentTaskTransitionError.ledgerReadOnly(ledgerWarning ?? "ledger is read-only")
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
