//
//  AssistantAuditStore.swift
//  PopopxMacNode — the private assistant's durable ledger.
//
//  A schedule that fired, a proposal that expired, a mail that was sent: each is a
//  row here. The store is deliberately narrow:
//
//  * **SQLite, local, no network.** `ledger/assistant.sqlite3` under the node root,
//    opened with `SQLITE_OPEN_FULLMUTEX` and no extension loading.
//  * **No credentials, no mail bodies.** Callers pass short facts; `record` also
//    scrubs credential-shaped substrings and collapses newlines as a second line
//    of defence, because an error description is exactly where a secret leaks.
//  * **Bounded.** The table keeps the newest 500 rows; the console reads the newest
//    20. An audit log that grows forever is a disk leak with a nice name.
//

import Foundation
import SQLite3

// MARK: - Sink protocol

/// Anything the gate, scheduler, bridge or sentinel can write an audit row to.
/// `AssistantAuditStore` is the production sink; tests use a recording fake or
/// `NoopAssistantAudit`.
public protocol AssistantAuditWriting: Sendable {
    func record(_ row: AssistantAuditRow) async
}

public struct NoopAssistantAudit: AssistantAuditWriting {
    public init() {}
    public func record(_ row: AssistantAuditRow) async {}
}

// MARK: - Redaction

public enum AssistantRedaction {
    /// Removes the two shapes that actually appear in a credential-bearing error:
    /// `password: …` / `token=…` and an `Authorization: Bearer …` header. The
    /// replacement keeps the label so a reader can still see *that* a secret was
    /// involved without seeing the value.
    public static func scrub(_ text: String) -> String {
        var value = text.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        // Bearer first: the label pass below would otherwise consume the word
        // "Bearer" as the value of `authorization:` and leave the token in place.
        value = replacing(
            in: value,
            pattern: "(?i)bearer\\s+[A-Za-z0-9._~+/=-]+",
            template: "Bearer •"
        )
        // JSON-shaped pairs have a quote between the key and the colon, which the
        // label pass cannot see. Scrub the quoted value before the loose pass.
        value = replacing(
            in: value,
            pattern: "(?i)(\"(?:password|passwd|secret|token|api[_-]?key|authorization)\"\\s*:\\s*)\"[^\"]*\"",
            template: "$1\"•\""
        )
        value = replacing(
            in: value,
            pattern: "(?i)(password|passwd|secret|token|api[_-]?key|authorization)\\s*[:=]\\s*\\S+",
            template: "$1: •"
        )
        return String(value.prefix(AssistantAuditStore.maximumDetail))
    }

    private static func replacing(in text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}

// MARK: - Store

public actor AssistantAuditStore: AssistantAuditWriting {
    public static let maximumDetail = 320
    public static let snapshotEntries = 20
    public static let maximumStoredEntries = 500
    public static let stateKeyBriefing = "scheduler.briefing.last"
    public static let stateKeyPatrol = "scheduler.patrol.last"
    /// Schema version recorded in SQLite's `user_version` header. v0 (unset) is
    /// every database written before 2026-12-07; the v0→v1 migration only
    /// creates the tables that were already created eagerly and stamps the
    /// version, so existing rows are never touched.
    public static let schemaVersion = 1

    private var database: OpaquePointer?
    private var lastError = ""
    private var migrationLog = ""
    private var schemaReadOnly = false
    private var foundSchemaVersion = 0
    private let path: String
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Opens (and creates) the database. A failure leaves `healthy == false` and
    /// every write a no-op; the assistant keeps working in memory rather than
    /// refusing to start because its log file is read-only.
    public init(path: String) {
        self.path = path
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            lastError = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if handle != nil { sqlite3_close(handle) }
            return
        }
        database = handle
        sqlite3_busy_timeout(handle, 1_000)

        guard let found = Self.userVersion(on: handle) else {
            lastError = "cannot read schema user_version: \(String(cString: sqlite3_errmsg(handle)))"
            sqlite3_close(handle)
            database = nil
            return
        }
        foundSchemaVersion = Int(found)
        guard found <= Int32(Self.schemaVersion) else {
            // A newer build wrote this database. Rows must stay untouched, so the
            // store keeps serving reads and refuses every write.
            schemaReadOnly = true
            lastError = "audit schema v\(found) is newer than supported v\(Self.schemaVersion); refusing writes"
            return
        }
        if found < Int32(Self.schemaVersion) {
            if let message = Self.migrate(from: found, to: Int32(Self.schemaVersion), on: handle) {
                // Fail closed: an unknown schema state must not accept writes.
                // The migration rolled back, user_version is unchanged, and the
                // next launch retries automatically.
                lastError = "audit schema migration v\(found)→v\(Self.schemaVersion) failed: \(message)"
                schemaReadOnly = true
                return
            }
            foundSchemaVersion = Self.schemaVersion
            migrationLog = "assistant audit schema migrated v\(found) → v\(Self.schemaVersion)"
        }
    }

    public init(url: URL) {
        self.init(path: url.path)
    }

    public var healthy: Bool { database != nil }
    public var failureReason: String { database != nil ? "" : lastError }
    public var filePath: String { path }
    /// True when the database carries a schema newer than this build (or a
    /// failed migration): reads keep working, every write is refused.
    public var isReadOnlyForSchema: Bool { schemaReadOnly }
    public var schemaVersionFound: Int { foundSchemaVersion }
    public var schemaMigrationLog: String { migrationLog }
    public var persistenceError: String { lastError }

    public func close() {
        if let database { sqlite3_close(database) }
        database = nil
    }

    // MARK: - Audit

    public func record(_ row: AssistantAuditRow) async {
        let detail = AssistantRedaction.scrub(row.detail)
        guard let database, !schemaReadOnly else { return }
        let sql = "INSERT OR REPLACE INTO assistant_audit (id, at, channel, event, detail, outcome) VALUES (?, ?, ?, ?, ?, ?);"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, row.id, -1, transient)
        sqlite3_bind_double(statement, 2, row.at.timeIntervalSince1970)
        sqlite3_bind_text(statement, 3, row.channel, -1, transient)
        sqlite3_bind_text(statement, 4, row.event, -1, transient)
        sqlite3_bind_text(statement, 5, detail, -1, transient)
        sqlite3_bind_text(statement, 6, row.outcome, -1, transient)
        if sqlite3_step(statement) != SQLITE_DONE {
            lastError = String(cString: sqlite3_errmsg(database))
        }
        if let message = Self.execute("""
            DELETE FROM assistant_audit WHERE id NOT IN
            (SELECT id FROM assistant_audit ORDER BY at DESC LIMIT \(Self.maximumStoredEntries));
            """, on: database) {
            lastError = message
        }
    }

    public func record(
        channel: String,
        event: String,
        detail: String = "",
        outcome: String = "ok",
        at: Date = Date()
    ) async {
        await record(AssistantAuditRow(at: at, channel: channel, event: event, detail: detail, outcome: outcome))
    }

    public func recent(limit: Int = snapshotEntries) async -> [AssistantAuditRow] {
        guard let database else { return [] }
        let capped = min(max(limit, 1), Self.maximumStoredEntries)
        let sql = "SELECT id, at, channel, event, detail, outcome FROM assistant_audit ORDER BY at DESC LIMIT ?;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return []
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(capped))
        var rows: [AssistantAuditRow] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = text(statement, 0)
            let at = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
            let channel = text(statement, 2)
            let event = text(statement, 3)
            let detail = text(statement, 4)
            let outcome = text(statement, 5)
            rows.append(AssistantAuditRow(id: id, at: at, channel: channel, event: event, detail: detail, outcome: outcome))
        }
        return rows
    }

    // MARK: - Scheduler state

    public func state(_ key: String) async -> String? {
        guard let database, !key.isEmpty else { return nil }
        let sql = "SELECT value FROM assistant_state WHERE key = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return text(statement, 0)
    }

    public func setState(_ key: String, value: String, at: Date = Date()) async {
        guard let database, !schemaReadOnly, !key.isEmpty else { return }
        let sql = "INSERT OR REPLACE INTO assistant_state (key, value, updated) VALUES (?, ?, ?);"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(database))
            return
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, transient)
        sqlite3_bind_text(statement, 2, value, -1, transient)
        sqlite3_bind_double(statement, 3, at.timeIntervalSince1970)
        if sqlite3_step(statement) != SQLITE_DONE {
            lastError = String(cString: sqlite3_errmsg(database))
        }
    }

    public func stateDate(_ key: String) async -> Date? {
        guard let raw = await state(key), let seconds = TimeInterval(raw) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public func setStateDate(_ key: String, date: Date) async {
        await setState(key, value: String(date.timeIntervalSince1970), at: date)
    }

    // MARK: - Schema migration

    private static let schemaStatements = [
        """
        CREATE TABLE IF NOT EXISTS assistant_audit (
            id TEXT PRIMARY KEY,
            at REAL NOT NULL,
            channel TEXT NOT NULL,
            event TEXT NOT NULL,
            detail TEXT NOT NULL,
            outcome TEXT NOT NULL
        );
        """,
        "CREATE INDEX IF NOT EXISTS idx_assistant_audit_at ON assistant_audit(at DESC);",
        """
        CREATE TABLE IF NOT EXISTS assistant_state (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated REAL NOT NULL
        );
        """
    ]

    private static func userVersion(on handle: OpaquePointer) -> Int32? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(statement, 0)
    }

    /// v0 (the unversioned legacy shape) → current. One transaction: a failure
    /// rolls the header back to v0 and leaves every row exactly as it was, so
    /// the next launch runs the same migration again.
    private static func migrate(from found: Int32, to target: Int32, on handle: OpaquePointer) -> String? {
        guard found == 0 else { return "no migration path from v\(found) to v\(target)" }
        if let message = execute("BEGIN IMMEDIATE;", on: handle) { return message }
        func abort(_ message: String) -> String {
            _ = execute("ROLLBACK;", on: handle)
            return message
        }
        for statement in schemaStatements {
            if let message = execute(statement, on: handle) { return abort(message) }
        }
        if let message = execute("PRAGMA user_version = \(target);", on: handle) { return abort(message) }
        if let message = execute("COMMIT;", on: handle) { return abort(message) }
        return nil
    }

    // MARK: - SQLite plumbing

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
}