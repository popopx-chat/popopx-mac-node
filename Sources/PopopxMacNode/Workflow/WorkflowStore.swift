//
//  WorkflowStore.swift
//  PopopxMacNode — P4-02: persistence for workflow definitions and run
//  checkpoints.
//
//  Two hardened single-document ledgers (the same `AgentJSONLedger` the task
//  and capability stores use): `definitions.json` for the authored documents
//  plus the scheduler bookmark, `runs.json` for the run history. Every step
//  terminal state is written through — a restart must be able to tell which
//  steps already have receipts, and which never started.
//
//  The lease token is not part of either document. Runs record the agent and
//  fingerprint they were started with; the token lives only in the control
//  call that starts or resumes a run.
//

import Foundation

public enum WorkflowStoreError: Error, Equatable, Sendable, NodeStructuredError {
    case invalidRequest(String)
    case unknownWorkflow(String)
    case unknownRun(String)
    case limitExceeded(String)
    case ledgerReadOnly(String)
    case persistence(String)

    public var category: NodeErrorCategory {
        switch self {
        case .invalidRequest, .unknownWorkflow, .unknownRun:
            return .userInput
        case .limitExceeded:
            return .resourceExhausted
        case .ledgerReadOnly:
            return .permission
        case .persistence:
            return .nonRetryable
        }
    }
}

public actor WorkflowStore {
    struct DefinitionsDocument: Codable {
        var definitions: [WorkflowDefinition]
    }

    struct RunsDocument: Codable {
        var runs: [WorkflowRunRecord]
    }

    private let definitionsLedger: AgentJSONLedger<DefinitionsDocument>
    private let runsLedger: AgentJSONLedger<RunsDocument>
    private let clock: @Sendable () -> Date
    private var definitions: [WorkflowDefinition]
    private var runs: [WorkflowRunRecord]
    private var writesBlocked: Bool
    private let ledgerWarning: String?

    public init(
        definitionsURL: URL,
        runsURL: URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let definitionsLedger = AgentJSONLedger<DefinitionsDocument>(
            url: definitionsURL,
            schemaVersion: 1,
            makeEmpty: { DefinitionsDocument(definitions: []) }
        )
        let runsLedger = AgentJSONLedger<RunsDocument>(
            url: runsURL,
            schemaVersion: 1,
            makeEmpty: { RunsDocument(runs: []) }
        )
        self.definitionsLedger = definitionsLedger
        self.runsLedger = runsLedger
        self.clock = now
        let loadedDefinitions = definitionsLedger.load()
        let loadedRuns = runsLedger.load()
        self.definitions = loadedDefinitions.state.definitions
        self.runs = loadedRuns.state.runs
        self.writesBlocked = loadedDefinitions.readOnly || loadedRuns.readOnly
        self.ledgerWarning = [loadedDefinitions.warning, loadedRuns.warning]
            .compactMap { $0 }
            .joined(separator: " · ")
            .nilIfEmpty
    }

    public func warning() -> String? { ledgerWarning }

    // MARK: Definitions

    public func allDefinitions() -> [WorkflowDefinition] { definitions }

    public func definition(_ id: String) -> WorkflowDefinition? {
        definitions.first { $0.id == id }
    }

    /// Upsert. Server-managed fields survive a client save: `createdAt`,
    /// `lastFiredDay` and `lastTriggeredAt` are scheduler bookkeeping, and a
    /// page that round-trips an old document must not reset them.
    @discardableResult
    public func save(_ definition: WorkflowDefinition) throws -> WorkflowDefinition {
        try refuseIfBlocked()
        let now = clock()
        var stored = definition
        stored.name = stored.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = definitions.firstIndex(where: { $0.id == stored.id }) {
            let existing = definitions[index]
            stored.createdAt = existing.createdAt
            stored.lastFiredDay = existing.lastFiredDay
            stored.lastTriggeredAt = existing.lastTriggeredAt
            stored.updatedAt = now
            definitions[index] = stored
        } else {
            guard definitions.count < WorkflowValidation.maximumWorkflows else {
                throw WorkflowStoreError.limitExceeded(
                    "最多 \(WorkflowValidation.maximumWorkflows) 个工作流 / at most \(WorkflowValidation.maximumWorkflows) workflows"
                )
            }
            stored.createdAt = now
            stored.updatedAt = now
            stored.lastFiredDay = nil
            stored.lastTriggeredAt = nil
            definitions.append(stored)
        }
        try persistDefinitions()
        return stored
    }

    public func delete(id: String) throws {
        try refuseIfBlocked()
        guard definitions.contains(where: { $0.id == id }) else {
            throw WorkflowStoreError.unknownWorkflow(id)
        }
        definitions.removeAll { $0.id == id }
        try persistDefinitions()
    }

    /// The coordinator's scheduler bookmark. Also the single writer of the
    /// bookmark: a client save never moves it.
    public func markFired(id: String, day: String, at: Date) throws {
        try refuseIfBlocked()
        guard let index = definitions.firstIndex(where: { $0.id == id }) else {
            throw WorkflowStoreError.unknownWorkflow(id)
        }
        definitions[index].lastFiredDay = day
        definitions[index].lastTriggeredAt = at
        definitions[index].updatedAt = at
        try persistDefinitions()
    }

    // MARK: Runs

    public func allRuns() -> [WorkflowRunRecord] { runs }

    public func run(_ id: String) -> WorkflowRunRecord? {
        runs.first { $0.id == id }
    }

    public func recentRuns(limit: Int = 20) -> [WorkflowRunRecord] {
        Array(runs.suffix(max(0, limit)))
    }

    /// Checkpoint write. Trims the oldest *settled* run when the cap is
    /// reached; unresolved runs (`awaitingIdentity`, `interrupted`,
    /// `waitingApproval`) are never silently dropped.
    @discardableResult
    public func upsert(_ run: WorkflowRunRecord) throws -> WorkflowRunRecord {
        try refuseIfBlocked()
        var stored = run
        stored.updatedAt = clock()
        if let index = runs.firstIndex(where: { $0.id == stored.id }) {
            runs[index] = stored
        } else {
            while runs.count >= WorkflowCoordinator.runLimit {
                guard let removable = runs.firstIndex(where: { $0.state.isSettled }) else {
                    throw WorkflowStoreError.limitExceeded(
                        "运行记录已满且没有可裁剪的已结算项 / run history is full of unresolved runs"
                    )
                }
                runs.remove(at: removable)
            }
            runs.append(stored)
        }
        try persistRuns()
        return stored
    }

    // MARK: Persistence

    private func refuseIfBlocked() throws {
        if writesBlocked {
            throw WorkflowStoreError.ledgerReadOnly(ledgerWarning ?? "workflow ledger is read-only")
        }
    }

    private func persistDefinitions() throws {
        do {
            try definitionsLedger.save(DefinitionsDocument(definitions: definitions))
        } catch {
            throw WorkflowStoreError.persistence("\(error)")
        }
    }

    private func persistRuns() throws {
        do {
            try runsLedger.save(RunsDocument(runs: runs))
        } catch {
            throw WorkflowStoreError.persistence("\(error)")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
