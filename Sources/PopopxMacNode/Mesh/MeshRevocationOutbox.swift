//
//  MeshRevocationOutbox.swift
//  PopopxMacNode — P3.1 (R-52): the durable revocation-delivery outbox.
//
//  A revocation notice is not "sent and forgotten": it is enqueued here before
//  the transport sees it, retried until the peer's signed acknowledgement says
//  `applied`, and persisted across restarts. The record keeps the honest
//  distinction the risk register demands —
//
//    pending       the request is out (or will be re-sent); the peer's state
//                  is NOT known to be revoked
//    acknowledged  the peer signed that the effect is persisted locally
//    refused       the peer signed a definitive refusal (e.g. identity
//                  mismatch) — a terminal, visible failure
//
//  so "the revocation request was sent" can never be reported as "the peer
//  already revoked". Store discipline matches the rest of the mesh ledgers:
//  hardened envelope, read-only on newer schema, fail-closed on broken bytes.
//

import Foundation

public enum MeshRevocationDeliveryState: String, Codable, Sendable, CaseIterable {
    case pending
    case acknowledged
    case refused

    public var isTerminal: Bool { self != .pending }
}

public struct MeshRevocationOutboxRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { notice.noticeID }
    /// Current signed form; timestamps/signature are refreshed on re-issue.
    public var notice: MeshRevocationNotice
    public var state: MeshRevocationDeliveryState
    public var attempts: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var lastAttemptAt: Date?
    public var lastError: String?
    /// The peer's signed answer, kept verbatim for the audit trail.
    public var acknowledgement: MeshRevocationAcknowledgement?
}

public enum MeshRevocationOutboxError: Error, Equatable, Sendable, NodeStructuredError {
    case unknownNotice(String)
    case duplicateNotice(String)
    case ledgerReadOnly(String)

    public var category: NodeErrorCategory {
        switch self {
        case .unknownNotice: return .userInput
        case .duplicateNotice: return .nonRetryable
        case .ledgerReadOnly: return .permission
        }
    }
}

public actor MeshRevocationOutbox {
    private struct OutboxState: Codable, Sendable {
        var records: [MeshRevocationOutboxRecord]
    }

    private var records: [MeshRevocationOutboxRecord] = []
    private let ledger: AgentJSONLedger<OutboxState>
    private let clock: @Sendable () -> Date
    private var writesBlocked: Bool
    private let warning: String?

    public init(ledgerURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        let ledger = AgentJSONLedger<OutboxState>(
            url: ledgerURL,
            schemaVersion: 1,
            makeEmpty: { OutboxState(records: []) }
        )
        let loaded = ledger.load()
        self.ledger = ledger
        self.clock = now
        self.records = loaded.state.records.sorted { $0.createdAt < $1.createdAt }
        self.writesBlocked = loaded.readOnly
        self.warning = loaded.warning
    }

    public func loadWarning() -> String? { warning }

    public func allRecords() -> [MeshRevocationOutboxRecord] {
        records.sorted { $0.createdAt < $1.createdAt }
    }

    public func record(noticeID: String) -> MeshRevocationOutboxRecord? {
        records.first { $0.notice.noticeID == noticeID }
    }

    /// Everything the peer has not answered yet — the unit of retry and the
    /// honest "propagation incomplete" count.
    public func pendingRecords() -> [MeshRevocationOutboxRecord] {
        allRecords().filter { $0.state == .pending }
    }

    public func propagationIncompleteCount() -> Int {
        pendingRecords().count
    }

    // MARK: Mutations

    /// Persists the notice before any delivery attempt. The same notice id is
    /// refused twice, so a retry of the runtime verb cannot fork the record.
    @discardableResult
    public func enqueue(notice: MeshRevocationNotice) throws -> MeshRevocationOutboxRecord {
        try requireWritable()
        guard record(noticeID: notice.noticeID) == nil else {
            throw MeshRevocationOutboxError.duplicateNotice(notice.noticeID)
        }
        let now = clock()
        let record = MeshRevocationOutboxRecord(
            notice: notice,
            state: .pending,
            attempts: 0,
            createdAt: now,
            updatedAt: now,
            lastAttemptAt: nil,
            lastError: nil,
            acknowledgement: nil
        )
        records.append(record)
        try persist()
        return record
    }

    /// Replaces the signed form (fresh timestamps/signature) while the record
    /// is still pending. Used when a notice expires before the peer is
    /// reachable; the notice id — the peer's idempotency handle — stays.
    @discardableResult
    public func refreshNotice(_ notice: MeshRevocationNotice) throws -> MeshRevocationOutboxRecord {
        try requireWritable()
        guard let index = records.firstIndex(where: { $0.notice.noticeID == notice.noticeID }) else {
            throw MeshRevocationOutboxError.unknownNotice(notice.noticeID)
        }
        guard records[index].state == .pending else {
            throw MeshRevocationOutboxError.duplicateNotice("\(notice.noticeID) already settled as \(records[index].state.rawValue)")
        }
        records[index].notice = notice
        records[index].updatedAt = clock()
        try persist()
        return records[index]
    }

    @discardableResult
    public func markAttempt(noticeID: String, error: String?) throws -> MeshRevocationOutboxRecord {
        try mutate(noticeID) { record in
            guard record.state == .pending else { return }
            record.attempts += 1
            record.lastAttemptAt = self.clock()
            record.lastError = error
        }
    }

    @discardableResult
    public func markAcknowledged(
        noticeID: String,
        acknowledgement: MeshRevocationAcknowledgement
    ) throws -> MeshRevocationOutboxRecord {
        try mutate(noticeID) { record in
            guard record.state == .pending else { return }
            record.state = .acknowledged
            record.acknowledgement = acknowledgement
            record.lastError = nil
        }
    }

    @discardableResult
    public func markRefused(
        noticeID: String,
        acknowledgement: MeshRevocationAcknowledgement
    ) throws -> MeshRevocationOutboxRecord {
        try mutate(noticeID) { record in
            guard record.state == .pending else { return }
            record.state = .refused
            record.acknowledgement = acknowledgement
        }
    }

    // MARK: Internals

    private func mutate(
        _ noticeID: String,
        _ change: (inout MeshRevocationOutboxRecord) throws -> Void
    ) throws -> MeshRevocationOutboxRecord {
        try requireWritable()
        guard let index = records.firstIndex(where: { $0.notice.noticeID == noticeID }) else {
            throw MeshRevocationOutboxError.unknownNotice(noticeID)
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
            throw MeshRevocationOutboxError.ledgerReadOnly(warning ?? "the revocation outbox is read-only")
        }
    }

    private func persist() throws {
        try ledger.save(OutboxState(records: records.sorted { $0.createdAt < $1.createdAt }))
    }
}
