//
//  MeshTaskLedger.swift
//  PopopxMacNode — P3-07: the dispatch ledger for remote tasks.
//
//  The ledger is written before the transport call and updated after the
//  answer, so a crash never leaves a dispatch unaccounted for. A dispatch
//  whose outcome could not be learned (transport failure, timeout, restart,
//  or an untrusted answer) is `.indeterminate` — never `.failed`: the target
//  may have run it. Only a keyed retry may re-send an indeterminate task, and
//  it reuses the original idempotency key and payload digest so the target's
//  dedup store can collapse the duplicate.
//

import Foundation

public enum MeshDispatchState: String, Codable, Sendable, CaseIterable {
    case queued
    case dispatched
    case succeeded
    case failed
    case rejected
    case cancelled
    /// The source could not learn whether the target ran the task. Not a
    /// failure: a non-idempotent task in this state must not be blind-retried.
    case indeterminate

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .rejected, .cancelled: return true
        case .queued, .dispatched, .indeterminate: return false
        }
    }
}

/// The remote-cancellation sub-state of a dispatch. This is deliberately
/// separate from `MeshDispatchState`: a request can be `dispatched` while its
/// cancel is `requested`, and only the target's signed confirmation may move
/// the dispatch itself to `cancelled`.
public enum MeshCancelState: String, Codable, Sendable, CaseIterable {
    /// Sent; the target has not answered yet.
    case requested
    /// The target signed that it stopped the local execution.
    case confirmed
    /// The target signed a definitive refusal.
    case refused
    /// The target answered that it cannot confirm either way.
    case unknown
}

public struct MeshDispatchRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { requestID }
    public var requestID: String
    public var taskID: String
    public var sourceNodeID: String
    public var targetNodeID: String
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var capabilityVersion: Int
    public var toolID: String
    public var engineID: String
    public var idempotencyKey: String?
    /// Digest of the payload as it was sent — the only payload fact persisted.
    public var inputDigest: String
    public var timeoutSeconds: Int
    public var maxOutputBytes: Int
    public var deadlineAt: Date
    public var state: MeshDispatchState
    public var attempts: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var lastAttemptAt: Date?
    public var resultDigest: String?
    public var errorCode: String?
    public var detail: String
    /// Remote-cancellation sub-state; nil until a cancel round-trip starts.
    /// Optional fields decode as absent from pre-cancellation ledgers.
    public var cancelState: MeshCancelState? = nil
    public var cancelID: String? = nil
    public var cancelRequestedAt: Date? = nil
    public var cancelSettledAt: Date? = nil
}

public enum MeshLedgerError: Error, Equatable, Sendable, NodeStructuredError {
    case unknownRequest(String)
    case duplicateRequest(String)
    case invalidTransition(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownRequest, .invalidTransition: return .userInput
        case .duplicateRequest: return .nonRetryable
        case .ledgerReadOnly: return .permission
        }
    }
}

public actor MeshTaskLedger {
    private struct LedgerState: Codable, Sendable {
        var records: [MeshDispatchRecord]
    }

    private var records: [MeshDispatchRecord] = []
    private let ledger: AgentJSONLedger<LedgerState>
    private let clock: @Sendable () -> Date
    private var writesBlocked: Bool
    private var warning: String?

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<LedgerState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { LedgerState(records: []) }
        )
        let loaded = ledger.load()
        let stamp = now()

        // A restart is the one moment the source knows nothing about what the
        // target did while it was gone. Every non-terminal record becomes
        // indeterminate; the operator retries with a key or re-dispatches a
        // fresh task deliberately.
        var recoveredCount = 0
        var recoveredRecords: [MeshDispatchRecord] = []
        for record in loaded.state.records {
            guard !record.state.isTerminal else {
                recoveredRecords.append(record)
                continue
            }
            var updated = record
            updated.state = .indeterminate
            updated.updatedAt = stamp
            updated.detail = "node restarted before the outcome was known (\(record.state.rawValue))"
            recoveredRecords.append(updated)
            recoveredCount += 1
        }

        var blocked = loaded.readOnly
        var warningText = loaded.warning
        if recoveredCount > 0, !blocked {
            do {
                try ledger.save(LedgerState(records: recoveredRecords.sorted { $0.createdAt < $1.createdAt }))
            } catch {
                blocked = true
                warningText = "recovery write failed: \(error)"
            }
        }

        self.ledger = ledger
        self.clock = now
        self.records = recoveredRecords
        self.writesBlocked = blocked
        self.warning = warningText
    }

    public func ledgerWarning() -> String? { warning }

    public func record(requestID: String) -> MeshDispatchRecord? {
        records.first { $0.requestID == requestID }
    }

    public func allRecords() -> [MeshDispatchRecord] {
        records.sorted { $0.createdAt < $1.createdAt }
    }

    public func records(in state: MeshDispatchState) -> [MeshDispatchRecord] {
        allRecords().filter { $0.state == state }
    }

    public func indeterminateRecords() -> [MeshDispatchRecord] {
        records(in: .indeterminate)
    }

    // MARK: Mutations

    /// Write-ahead: called before the transport sees the request, so a crash
    /// between persistence and sending still leaves a record to recover.
    @discardableResult
    public func begin(
        requestID: String,
        taskID: String,
        sourceNodeID: String,
        targetNodeID: String,
        agentID: String,
        deviceFingerprint: String,
        leaseID: String,
        capabilityVersion: Int,
        toolID: String,
        engineID: String,
        idempotencyKey: String?,
        inputDigest: String,
        timeoutSeconds: Int,
        maxOutputBytes: Int,
        deadlineAt: Date
    ) throws -> MeshDispatchRecord {
        try requireWritable()
        guard record(requestID: requestID) == nil else {
            throw MeshLedgerError.duplicateRequest(requestID)
        }
        let now = clock()
        let record = MeshDispatchRecord(
            requestID: requestID,
            taskID: taskID,
            sourceNodeID: sourceNodeID,
            targetNodeID: targetNodeID,
            agentID: agentID,
            deviceFingerprint: deviceFingerprint,
            leaseID: leaseID,
            capabilityVersion: capabilityVersion,
            toolID: toolID,
            engineID: engineID,
            idempotencyKey: idempotencyKey,
            inputDigest: inputDigest,
            timeoutSeconds: timeoutSeconds,
            maxOutputBytes: maxOutputBytes,
            deadlineAt: deadlineAt,
            state: .queued,
            attempts: 0,
            createdAt: now,
            updatedAt: now,
            lastAttemptAt: nil,
            resultDigest: nil,
            errorCode: nil,
            detail: ""
        )
        records.append(record)
        try persist()
        return record
    }

    @discardableResult
    public func markDispatched(requestID: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            guard record.state == .queued else {
                throw MeshLedgerError.invalidTransition("\(record.state.rawValue) → dispatched")
            }
            record.state = .dispatched
            record.attempts += 1
            record.lastAttemptAt = clock()
        }
    }

    /// Re-sends an indeterminate task. Only the scheduler decides eligibility
    /// (keyed and digest-identical); the ledger only records the new attempt.
    @discardableResult
    public func beginRetryAttempt(requestID: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            guard record.state == .indeterminate else {
                throw MeshLedgerError.invalidTransition("\(record.state.rawValue) → retry")
            }
            record.state = .dispatched
            record.attempts += 1
            record.lastAttemptAt = clock()
        }
    }

    /// Settles a dispatch. Two transitions beyond the happy path are allowed
    /// because they only ever *raise* knowledge: an indeterminate record may
    /// settle when a trustworthy answer arrives late (keyed retry, or a remote
    /// cancel round-trip outracing the dispatch answer), and re-completing to
    /// the same terminal state is idempotent. A different terminal state can
    /// never overwrite one that was already proven.
    @discardableResult
    public func complete(
        requestID: String,
        state: MeshDispatchState,
        resultDigest: String?,
        errorCode: String?,
        detail: String
    ) throws -> MeshDispatchRecord {
        guard state.isTerminal else {
            throw MeshLedgerError.invalidTransition("completion must name a terminal state, got \(state.rawValue)")
        }
        return try mutate(requestID) { record in
            guard record.state == .dispatched || record.state == .indeterminate || record.state == state else {
                throw MeshLedgerError.invalidTransition("\(record.state.rawValue) → \(state.rawValue)")
            }
            record.state = state
            record.resultDigest = resultDigest
            record.errorCode = errorCode
            record.detail = detail
        }
    }

    @discardableResult
    public func markIndeterminate(requestID: String, detail: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            guard record.state == .queued || record.state == .dispatched else {
                throw MeshLedgerError.invalidTransition("\(record.state.rawValue) → indeterminate")
            }
            record.state = .indeterminate
            record.detail = detail
        }
    }

    /// Cancels what can honestly be cancelled. A queued dispatch never left
    /// this node; a dispatched one may already be running on the target, so it
    /// degrades to indeterminate instead of claiming a stop we cannot prove.
    /// This is the local-only path; a dispatched record should go through the
    /// signed remote-cancel round-trip instead.
    @discardableResult
    public func cancel(requestID: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            switch record.state {
            case .queued:
                record.state = .cancelled
                record.cancelState = .confirmed
                record.cancelSettledAt = self.clock()
                record.detail = "cancelled before dispatch"
            case .dispatched:
                record.state = .indeterminate
                record.detail = "cancel requested while the target may still be running"
            case .succeeded, .failed, .rejected, .cancelled, .indeterminate:
                break
            }
        }
    }

    // MARK: Remote cancellation

    /// Records that a signed cancel went out. The dispatch state is untouched:
    /// only the target's answer can settle it. A previously refused/unknown
    /// cancel may be re-requested; a confirmed one may not.
    @discardableResult
    public func markCancelRequested(requestID: String, cancelID: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            switch record.cancelState {
            case nil, .refused, .unknown:
                break
            case .requested:
                guard record.cancelID == cancelID else {
                    throw MeshLedgerError.invalidTransition("cancel \(record.cancelID ?? "?") is already in flight")
                }
                return
            case .confirmed:
                throw MeshLedgerError.invalidTransition("cancel already confirmed")
            }
            record.cancelState = .requested
            record.cancelID = cancelID
            record.cancelRequestedAt = self.clock()
        }
    }

    /// The target signed TaskStopped: the local dispatch becomes cancelled even
    /// from indeterminate, because the stop is now proven by the target.
    @discardableResult
    public func markCancelConfirmed(requestID: String, detail: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            guard record.cancelState == .requested else {
                throw MeshLedgerError.invalidTransition("confirm without a pending cancel")
            }
            switch record.state {
            case .queued, .dispatched, .indeterminate:
                record.state = .cancelled
                record.cancelState = .confirmed
                record.cancelSettledAt = self.clock()
                record.detail = detail
            case .succeeded, .failed, .rejected, .cancelled:
                // The task already settled the other way; the confirmation is
                // still recorded but must not rewrite the terminal outcome.
                record.cancelState = .confirmed
                record.cancelSettledAt = self.clock()
            }
        }
    }

    @discardableResult
    public func markCancelRefused(requestID: String, detail: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            guard record.cancelState == .requested else {
                throw MeshLedgerError.invalidTransition("refusal without a pending cancel")
            }
            record.cancelState = .refused
            record.cancelSettledAt = self.clock()
            record.detail = detail
        }
    }

    /// The target answered "cannot confirm either way". A dispatched task
    /// degrades to indeterminate — never to cancelled.
    @discardableResult
    public func markCancelUnknown(requestID: String, detail: String) throws -> MeshDispatchRecord {
        try mutate(requestID) { record in
            guard record.cancelState == .requested else {
                throw MeshLedgerError.invalidTransition("unknown without a pending cancel")
            }
            if record.state == .dispatched {
                record.state = .indeterminate
            }
            record.cancelState = .unknown
            record.cancelSettledAt = self.clock()
            record.detail = detail
        }
    }

    // MARK: Internals

    private func mutate(
        _ requestID: String,
        _ change: (inout MeshDispatchRecord) throws -> Void
    ) throws -> MeshDispatchRecord {
        try requireWritable()
        guard let index = records.firstIndex(where: { $0.requestID == requestID }) else {
            throw MeshLedgerError.unknownRequest(requestID)
        }
        var record = records[index]
        try change(&record)
        record.updatedAt = clock()
        records[index] = record
        try persist()
        return record
    }

    private func requireWritable() throws {
        if writesBlocked {
            throw MeshLedgerError.ledgerReadOnly(warning ?? "the ledger is read-only")
        }
    }

    private func persist() throws {
        try ledger.save(LedgerState(records: records.sorted { $0.createdAt < $1.createdAt }))
    }
}
