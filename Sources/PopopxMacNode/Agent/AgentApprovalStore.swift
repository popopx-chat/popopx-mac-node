//
//  AgentApprovalStore.swift
//  PopopxMacNode — ROUND_P4_1/R3: the durable approval ledger.
//
//  The approval gate's decisions were process-scoped: an approval could not
//  survive a restart (the conservative direction), but neither could its
//  *history* — no record survived to say a request was ever proposed, decided
//  or invalidated. This store fixes the other half without weakening the
//  first:
//
//  * **SQLite, local, no network.** `ledger/agent-approvals.sqlite3`, opened
//    with `SQLITE_OPEN_FULLMUTEX` and no extension loading. Directory 0700,
//    file 0600, symlinks refused before open.
//  * **Boot invalidation is mandatory.** `bootInvalidation(at:)` runs once per
//    process start, inside one transaction: every request still `pending` from
//    a previous process becomes `invalidated`, and every receipt that was not
//    consumed becomes `invalidated`. A stale one-time receipt can therefore
//    never be redeemed after a restart — the gate has no memory of it, and the
//    ledger itself records that it must not be trusted.
//  * **ID reuse is refused across restarts.** The gate asks
//    `requestExists(id:)` before admitting a proposal, so a fresh execution
//    with a fresh request id gets a fresh record and a fresh receipt; a reused
//    id dies with `duplicateRequest`.
//  * **Bounded.** Newest 512 request rows and newest 1024 audit rows survive;
//    an audit log that grows forever is a disk leak with a nice name.
//  * **Schema-forward safe.** A database with a `user_version` newer than this
//    build keeps serving reads and refuses every write (`isWritable == false`),
//    exactly like `AssistantAuditStore`.
//

import Foundation
import SQLite3

// MARK: - Row models

public enum ApprovalRecordState: String, Codable, Sendable, CaseIterable {
    case pending
    case approved
    case denied
    case expired
    case invalidated
}

public struct AgentApprovalRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var taskID: String?
    public var agentID: String
    public var deviceFingerprint: String
    public var leaseID: String
    public var toolID: String
    public var engine: String?
    public var parameterDigest: String
    public var capabilityVersion: Int
    public var risk: String
    public var sideEffect: String
    public var requestedAt: Date
    public var expiresAt: Date
    public var reason: String
    public var state: ApprovalRecordState
    public var decidedBy: String?
    public var decidedAt: Date?
    public var invalidatedAt: Date?
    public var invalidationReason: String?
}

public struct AgentApprovalReceiptRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var requestID: String
    public var bindingDigest: String
    public var issuedAt: Date
    public var expiresAt: Date
    public var decidedBy: String
    public var consumedAt: Date?
    public var invalidatedAt: Date?
}

public struct ApprovalBootInvalidationReport: Sendable, Equatable {
    /// Requests that were still `pending` when this process started.
    public var pendingInvalidated: Int
    /// Receipts that had never been consumed when this process started.
    public var receiptsInvalidated: Int
}

// MARK: - Store

public actor AgentApprovalStore {
    public static let schemaVersion: Int32 = 1
    public static let maximumRequestRows = 512
    public static let maximumAuditRows = 1_024
    public static let fileMode: mode_t = 0o600
    public static let directoryMode: mode_t = 0o700

    private var database: OpaquePointer?
    private var lastError = ""
    private var schemaReadOnly = false
    private let path: String
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(path: String) {
        self.path = path
        try? Self.hardenDirectory(for: path)
        var status = stat()
        if lstat(path, &status) == 0, (status.st_mode & S_IFMT) == S_IFLNK {
            lastError = "database path is a symbolic link"
            return
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            lastError = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if handle != nil { sqlite3_close(handle) }
            return
        }
        database = handle
        sqlite3_busy_timeout(handle, 1_000)
        chmod(path, Self.fileMode)

        guard let found = Self.userVersion(on: handle) else {
            lastError = "cannot read schema user_version: \(String(cString: sqlite3_errmsg(handle)))"
            sqlite3_close(handle)
            database = nil
            return
        }
        guard found <= Self.schemaVersion else {
            schemaReadOnly = true
            lastError = "approval schema v\(found) is newer than supported v\(Self.schemaVersion); refusing writes"
            return
        }
        if found < Self.schemaVersion {
            if let message = Self.migrate(from: found, on: handle) {
                lastError = "approval schema migration v\(found)→v\(Self.schemaVersion) failed: \(message)"
                schemaReadOnly = true
                return
            }
        }
    }

    public init(url: URL) {
        self.init(path: url.path)
    }

    public var healthy: Bool { database != nil }
    /// Persistence is only trusted when the database opened and its schema is
    /// not newer than this build. The gate refuses to propose/decide otherwise.
    public var isWritable: Bool { database != nil && !schemaReadOnly }
    public var failureReason: String { database != nil && !schemaReadOnly ? "" : lastError }
    public var filePath: String { path }

    public func close() {
        if let database { sqlite3_close(database) }
        database = nil
    }

    // MARK: Boot invalidation

    /// Marks every leftover `pending` request and every unconsumed receipt from
    /// a previous process `invalidated`, in one transaction, and appends an
    /// audit row saying so. Call exactly once per process start.
    public func bootInvalidation(at now: Date = Date()) async -> ApprovalBootInvalidationReport {
        guard let database, !schemaReadOnly else {
            return ApprovalBootInvalidationReport(pendingInvalidated: 0, receiptsInvalidated: 0)
        }
        if let message = Self.execute("BEGIN IMMEDIATE;", on: database) {
            lastError = message
            return ApprovalBootInvalidationReport(pendingInvalidated: 0, receiptsInvalidated: 0)
        }
        func abort(_ message: String) -> ApprovalBootInvalidationReport {
            lastError = message
            _ = Self.execute("ROLLBACK;", on: database)
            return ApprovalBootInvalidationReport(pendingInvalidated: 0, receiptsInvalidated: 0)
        }
        let stamp = now.timeIntervalSince1970
        let pendingSQL = """
        UPDATE approval_requests SET state = 'invalidated', invalidated_at = \(stamp),
        invalidation_reason = 'process restart' WHERE state = 'pending';
        """
        if let message = Self.execute(pendingSQL, on: database) { return abort(message) }
        let pending = Int(sqlite3_changes(database))
        let receiptsSQL = """
        UPDATE approval_receipts SET invalidated_at = \(stamp)
        WHERE consumed_at = 0 AND invalidated_at = 0;
        """
        if let message = Self.execute(receiptsSQL, on: database) { return abort(message) }
        let receipts = Int(sqlite3_changes(database))
        if let message = insertAudit(
            on: database,
            event: AgentApprovalAuditEvent(
                at: now, verb: "bootInvalidate", requestID: "-", agentID: "-", toolID: "-",
                outcome: "invalidated",
                detail: "pending=\(pending) receipts=\(receipts)")
        ) {
            return abort(message)
        }
        if let message = Self.execute("COMMIT;", on: database) { return abort(message) }
        return ApprovalBootInvalidationReport(pendingInvalidated: pending, receiptsInvalidated: receipts)
    }

    // MARK: Writes

    public func requestExists(id: String) async -> Bool {
        guard let database else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT 1 FROM approval_requests WHERE id = ? LIMIT 1;", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, transient)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// Returns nil on success or a failure reason. A duplicate id fails here
    /// only on a same-id race; the gate checks `requestExists` first.
    public func insertRequest(_ request: AgentApprovalRequest) async -> String? {
        guard let database, !schemaReadOnly else { return lastError.isEmpty ? "store not writable" : lastError }
        let sql = """
        INSERT INTO approval_requests
        (id, task_id, agent_id, device_fingerprint, lease_id, tool_id, engine, parameter_digest,
         capability_version, risk, side_effect, requested_at, expires_at, reason, state)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending');
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, request.id, -1, transient)
        sqlite3_bind_text(statement, 2, request.taskID ?? "", -1, transient)
        sqlite3_bind_text(statement, 3, request.agentID, -1, transient)
        sqlite3_bind_text(statement, 4, request.deviceFingerprint, -1, transient)
        sqlite3_bind_text(statement, 5, request.leaseID, -1, transient)
        sqlite3_bind_text(statement, 6, request.toolID, -1, transient)
        sqlite3_bind_text(statement, 7, request.engine ?? "", -1, transient)
        sqlite3_bind_text(statement, 8, request.parameterDigest, -1, transient)
        sqlite3_bind_int(statement, 9, Int32(request.capabilityVersion))
        sqlite3_bind_text(statement, 10, request.risk.rawValue, -1, transient)
        sqlite3_bind_text(statement, 11, request.sideEffect.rawValue, -1, transient)
        sqlite3_bind_double(statement, 12, request.requestedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 13, request.expiresAt.timeIntervalSince1970)
        sqlite3_bind_text(statement, 14, request.reason, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        pruneRequests(on: database)
        return nil
    }

    public func markDecided(requestID: String, state: ApprovalRecordState, by: String, at: Date) async -> String? {
        guard let database, !schemaReadOnly else { return lastError.isEmpty ? "store not writable" : lastError }
        let sql = "UPDATE approval_requests SET state = ?, decided_by = ?, decided_at = ? WHERE id = ?;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, state.rawValue, -1, transient)
        sqlite3_bind_text(statement, 2, by, -1, transient)
        sqlite3_bind_double(statement, 3, at.timeIntervalSince1970)
        sqlite3_bind_text(statement, 4, requestID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        return nil
    }

    public func markExpired(requestIDs: [String], at: Date) async {
        guard let database, !schemaReadOnly, !requestIDs.isEmpty else { return }
        for id in requestIDs {
            let sql = "UPDATE approval_requests SET state = 'expired' WHERE id = ? AND state = 'pending';"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { continue }
            sqlite3_bind_text(statement, 1, id, -1, transient)
            _ = sqlite3_step(statement)
            sqlite3_finalize(statement)
        }
    }

    public func insertReceipt(_ receipt: AgentApprovalReceipt) async -> String? {
        guard let database, !schemaReadOnly else { return lastError.isEmpty ? "store not writable" : lastError }
        let sql = """
        INSERT INTO approval_receipts
        (id, request_id, binding_digest, issued_at, expires_at, decided_by, signature)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, receipt.id, -1, transient)
        sqlite3_bind_text(statement, 2, receipt.requestID, -1, transient)
        sqlite3_bind_text(statement, 3, receipt.bindingDigest, -1, transient)
        sqlite3_bind_double(statement, 4, receipt.issuedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 5, receipt.expiresAt.timeIntervalSince1970)
        sqlite3_bind_text(statement, 6, receipt.decidedBy, -1, transient)
        sqlite3_bind_text(statement, 7, receipt.signature, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        return nil
    }

    /// Rollback helper: removes a receipt row when the matching request-state
    /// update failed, so an approved decision is never half-recorded.
    public func deleteReceipt(id: String) async {
        guard let database, !schemaReadOnly else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "DELETE FROM approval_receipts WHERE id = ?;", -1, &statement, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(statement, 1, id, -1, transient)
        _ = sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    public func markConsumed(receiptID: String, at: Date) async -> String? {
        guard let database, !schemaReadOnly else { return lastError.isEmpty ? "store not writable" : lastError }
        let sql = "UPDATE approval_receipts SET consumed_at = ? WHERE id = ? AND consumed_at = 0;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, at.timeIntervalSince1970)
        sqlite3_bind_text(statement, 2, receiptID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            lastError = String(cString: sqlite3_errmsg(database))
            return lastError
        }
        return nil
    }

    @discardableResult
    public func appendAudit(_ event: AgentApprovalAuditEvent) async -> String? {
        guard let database, !schemaReadOnly else { return lastError.isEmpty ? "store not writable" : lastError }
        if let message = insertAudit(on: database, event: event) {
            lastError = message
            return message
        }
        pruneAudit(on: database)
        return nil
    }

    // MARK: Reads

    public func recentRequests(limit: Int = 50) async -> [AgentApprovalRecord] {
        guard let database else { return [] }
        let sql = """
        SELECT id, task_id, agent_id, device_fingerprint, lease_id, tool_id, engine, parameter_digest,
               capability_version, risk, side_effect, requested_at, expires_at, reason, state,
               decided_by, decided_at, invalidated_at, invalidation_reason
        FROM approval_requests ORDER BY requested_at DESC LIMIT ?;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(min(max(limit, 1), Self.maximumRequestRows)))
        var rows: [AgentApprovalRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(AgentApprovalRecord(
                id: text(statement, 0),
                taskID: optionalText(statement, 1),
                agentID: text(statement, 2),
                deviceFingerprint: text(statement, 3),
                leaseID: text(statement, 4),
                toolID: text(statement, 5),
                engine: optionalText(statement, 6),
                parameterDigest: text(statement, 7),
                capabilityVersion: Int(sqlite3_column_int(statement, 8)),
                risk: text(statement, 9),
                sideEffect: text(statement, 10),
                requestedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 11)),
                expiresAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 12)),
                reason: text(statement, 13),
                state: ApprovalRecordState(rawValue: text(statement, 14)) ?? .pending,
                decidedBy: optionalText(statement, 15),
                decidedAt: optionalDate(statement, 16),
                invalidatedAt: optionalDate(statement, 17),
                invalidationReason: optionalText(statement, 18)
            ))
        }
        return rows
    }

    public func receiptRow(id: String) async -> AgentApprovalReceiptRecord? {
        guard let database else { return nil }
        let sql = """
        SELECT id, request_id, binding_digest, issued_at, expires_at, decided_by, consumed_at, invalidated_at
        FROM approval_receipts WHERE id = ? LIMIT 1;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return AgentApprovalReceiptRecord(
            id: text(statement, 0),
            requestID: text(statement, 1),
            bindingDigest: text(statement, 2),
            issuedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
            expiresAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
            decidedBy: text(statement, 5),
            consumedAt: optionalDate(statement, 6),
            invalidatedAt: optionalDate(statement, 7)
        )
    }

    public func auditRows(limit: Int = 50) async -> [AgentApprovalAuditEvent] {
        guard let database else { return [] }
        let sql = """
        SELECT at, verb, request_id, agent_id, tool_id, outcome, detail
        FROM approval_audit ORDER BY seq DESC LIMIT ?;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(min(max(limit, 1), Self.maximumAuditRows)))
        var events: [AgentApprovalAuditEvent] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            events.append(AgentApprovalAuditEvent(
                at: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                verb: text(statement, 1),
                requestID: text(statement, 2),
                agentID: text(statement, 3),
                toolID: text(statement, 4),
                outcome: text(statement, 5),
                detail: text(statement, 6)
            ))
        }
        return events
    }

    // MARK: Schema

    private static let schemaStatements = [
        """
        CREATE TABLE IF NOT EXISTS approval_requests (
            id TEXT PRIMARY KEY,
            task_id TEXT NOT NULL DEFAULT '',
            agent_id TEXT NOT NULL,
            device_fingerprint TEXT NOT NULL,
            lease_id TEXT NOT NULL,
            tool_id TEXT NOT NULL,
            engine TEXT NOT NULL DEFAULT '',
            parameter_digest TEXT NOT NULL,
            capability_version INTEGER NOT NULL,
            risk TEXT NOT NULL,
            side_effect TEXT NOT NULL,
            requested_at REAL NOT NULL,
            expires_at REAL NOT NULL,
            reason TEXT NOT NULL DEFAULT '',
            state TEXT NOT NULL,
            decided_by TEXT NOT NULL DEFAULT '',
            decided_at REAL NOT NULL DEFAULT 0,
            invalidated_at REAL NOT NULL DEFAULT 0,
            invalidation_reason TEXT NOT NULL DEFAULT ''
        );
        """,
        "CREATE INDEX IF NOT EXISTS idx_approval_requests_at ON approval_requests(requested_at DESC);",
        """
        CREATE TABLE IF NOT EXISTS approval_receipts (
            id TEXT PRIMARY KEY,
            request_id TEXT NOT NULL,
            binding_digest TEXT NOT NULL,
            issued_at REAL NOT NULL,
            expires_at REAL NOT NULL,
            decided_by TEXT NOT NULL,
            signature TEXT NOT NULL,
            consumed_at REAL NOT NULL DEFAULT 0,
            invalidated_at REAL NOT NULL DEFAULT 0
        );
        """,
        "CREATE INDEX IF NOT EXISTS idx_approval_receipts_request ON approval_receipts(request_id);",
        """
        CREATE TABLE IF NOT EXISTS approval_audit (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            at REAL NOT NULL,
            verb TEXT NOT NULL,
            request_id TEXT NOT NULL,
            agent_id TEXT NOT NULL,
            tool_id TEXT NOT NULL,
            outcome TEXT NOT NULL,
            detail TEXT NOT NULL
        );
        """
    ]

    private static func hardenDirectory(for path: String) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var status = stat()
        guard lstat(directory.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else {
            throw AgentApprovalStoreError.unsafePath("\(directory.lastPathComponent) is not a directory")
        }
        guard status.st_uid == getuid() else {
            throw AgentApprovalStoreError.unsafePath("\(directory.lastPathComponent) is owned by uid \(status.st_uid)")
        }
        chmod(directory.path, directoryMode)
    }

    private static func userVersion(on handle: OpaquePointer) -> Int32? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(statement, 0)
    }

    private static func migrate(from found: Int32, on handle: OpaquePointer) -> String? {
        guard found == 0 else { return "no migration path from v\(found) to v\(schemaVersion)" }
        if let message = execute("BEGIN IMMEDIATE;", on: handle) { return message }
        func abort(_ message: String) -> String {
            _ = execute("ROLLBACK;", on: handle)
            return message
        }
        for statement in schemaStatements {
            if let message = execute(statement, on: handle) { return abort(message) }
        }
        if let message = execute("PRAGMA user_version = \(schemaVersion);", on: handle) { return abort(message) }
        if let message = execute("COMMIT;", on: handle) { return abort(message) }
        return nil
    }

    private func pruneRequests(on database: OpaquePointer) {
        _ = Self.execute("""
        DELETE FROM approval_requests WHERE id NOT IN
        (SELECT id FROM approval_requests ORDER BY requested_at DESC LIMIT \(Self.maximumRequestRows));
        """, on: database)
    }

    private func pruneAudit(on database: OpaquePointer) {
        _ = Self.execute("""
        DELETE FROM approval_audit WHERE seq NOT IN
        (SELECT seq FROM approval_audit ORDER BY seq DESC LIMIT \(Self.maximumAuditRows));
        """, on: database)
    }

    private func insertAudit(on database: OpaquePointer, event: AgentApprovalAuditEvent) -> String? {
        let sql = "INSERT INTO approval_audit (at, verb, request_id, agent_id, tool_id, outcome, detail) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            return String(cString: sqlite3_errmsg(database))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, event.at.timeIntervalSince1970)
        sqlite3_bind_text(statement, 2, event.verb, -1, transient)
        sqlite3_bind_text(statement, 3, event.requestID, -1, transient)
        sqlite3_bind_text(statement, 4, event.agentID, -1, transient)
        sqlite3_bind_text(statement, 5, event.toolID, -1, transient)
        sqlite3_bind_text(statement, 6, event.outcome, -1, transient)
        sqlite3_bind_text(statement, 7, event.detail, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            return String(cString: sqlite3_errmsg(database))
        }
        return nil
    }

    // MARK: SQLite plumbing

    private static func execute(_ sql: String, on database: OpaquePointer) -> String? {
        var error: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &error)
        if let error { sqlite3_free(error) }
        return result == SQLITE_OK ? nil : String(cString: sqlite3_errmsg(database))
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: pointer)
    }

    private func optionalText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        let value = String(cString: pointer)
        return value.isEmpty ? nil : value
    }

    private func optionalDate(_ statement: OpaquePointer?, _ column: Int32) -> Date? {
        let seconds = sqlite3_column_double(statement, column)
        return seconds == 0 ? nil : Date(timeIntervalSince1970: seconds)
    }
}

public enum AgentApprovalStoreError: Error, CustomStringConvertible {
    case unsafePath(String)

    public var description: String {
        switch self {
        case let .unsafePath(reason): return "approval store path: \(reason)"
        }
    }
}
