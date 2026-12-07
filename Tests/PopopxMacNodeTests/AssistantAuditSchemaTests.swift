import XCTest
import SQLite3
@testable import PopopxMacNode

/// P1-05 (Security Audit): `ledger/assistant.sqlite3` carries its schema version
/// in SQLite's `user_version` header. A legacy v0 database migrates in one
/// transaction without touching rows, a failed migration rolls back and retries
/// on the next launch, and a database written by a newer build is read-only.
final class AssistantAuditSchemaTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private var databaseURL: URL { base.appendingPathComponent("ledger/assistant.sqlite3") }

    // MARK: Raw SQLite helpers

    @discardableResult
    private func rawSQL(_ sql: String) -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            return "open failed"
        }
        defer { sqlite3_close(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &error)
        if let error { sqlite3_free(error) }
        return result == SQLITE_OK ? nil : String(cString: sqlite3_errmsg(handle))
    }

    private func rawUserVersion() -> Int32 {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            return -1
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK else {
            return -1
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
        return sqlite3_column_int(statement, 0)
    }

    private func tableExists(_ name: String) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            return false
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?;"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else { return false }
        return sqlite3_column_int(statement, 0) > 0
    }

    private func seedLegacyDatabase() throws {
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let error = rawSQL("""
        CREATE TABLE assistant_audit (
            id TEXT PRIMARY KEY, at REAL NOT NULL, channel TEXT NOT NULL,
            event TEXT NOT NULL, detail TEXT NOT NULL, outcome TEXT NOT NULL
        );
        CREATE INDEX idx_assistant_audit_at ON assistant_audit(at DESC);
        CREATE TABLE assistant_state (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated REAL NOT NULL);
        INSERT INTO assistant_audit VALUES ('legacy-row', 1700000000.0, 'assistant', 'briefing', 'legacy detail', 'ok');
        INSERT INTO assistant_state VALUES ('scheduler.briefing.last', '1700000000.0', 1700000000.0);
        """)
        XCTAssertNil(error, "legacy seed failed: \(error ?? "")")
    }

    // MARK: Fresh and legacy databases

    func testFreshDatabaseIsStampedAndReopenDoesNotRemigrate() async throws {
        let store = AssistantAuditStore(url: databaseURL)
        let found = await store.schemaVersionFound
        let log = await store.schemaMigrationLog
        let readOnly = await store.isReadOnlyForSchema
        let healthy = await store.healthy
        XCTAssertEqual(found, AssistantAuditStore.schemaVersion)
        XCTAssertTrue(log.contains("0 → v1"), "migration should be logged: \(log)")
        XCTAssertFalse(readOnly)
        XCTAssertTrue(healthy)
        XCTAssertEqual(rawUserVersion(), 1)

        await store.record(channel: "assistant", event: "probe", detail: "written after migration")
        await store.close()

        let reopened = AssistantAuditStore(url: databaseURL)
        let reopenedFound = await reopened.schemaVersionFound
        let reopenedLog = await reopened.schemaMigrationLog
        XCTAssertEqual(reopenedFound, AssistantAuditStore.schemaVersion)
        XCTAssertEqual(reopenedLog, "", "an up-to-date database must not migrate again")
        let rows = await reopened.recent(limit: 10)
        XCTAssertEqual(rows.map(\.event), ["probe"])
        await reopened.close()
    }

    func testLegacyRowsSurviveMigrationUnchanged() async throws {
        try seedLegacyDatabase()

        let store = AssistantAuditStore(url: databaseURL)
        let found = await store.schemaVersionFound
        let log = await store.schemaMigrationLog
        let readOnly = await store.isReadOnlyForSchema
        XCTAssertEqual(found, AssistantAuditStore.schemaVersion)
        XCTAssertTrue(log.contains("0 → v1"))
        XCTAssertFalse(readOnly)
        XCTAssertEqual(rawUserVersion(), 1)

        let rows = await store.recent(limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.id, "legacy-row")
        XCTAssertEqual(rows.first?.detail, "legacy detail")
        let state = await store.state("scheduler.briefing.last")
        XCTAssertEqual(state, "1700000000.0")
        await store.close()

        let reopened = AssistantAuditStore(url: databaseURL)
        let reopenedLog = await reopened.schemaMigrationLog
        let reopenedRows = await reopened.recent(limit: 10)
        XCTAssertEqual(reopenedLog, "")
        XCTAssertEqual(reopenedRows.first?.id, "legacy-row", "reopening must not drop the legacy row")
        await reopened.close()
    }

    // MARK: Newer schema

    func testNewerSchemaIsReadOnlyAndWritesAreRefused() async throws {
        try seedLegacyDatabase()
        XCTAssertNil(rawSQL("PRAGMA user_version = 2;"))

        let store = AssistantAuditStore(url: databaseURL)
        let healthy = await store.healthy
        let readOnly = await store.isReadOnlyForSchema
        let found = await store.schemaVersionFound
        let error = await store.persistenceError
        XCTAssertTrue(healthy)
        XCTAssertTrue(readOnly)
        XCTAssertEqual(found, 2)
        XCTAssertTrue(error.contains("newer"))

        await store.record(channel: "assistant", event: "must-not-land")
        await store.setState("scheduler.patrol.last", value: "123")
        let rows = await store.recent(limit: 10)
        let patrol = await store.state("scheduler.patrol.last")
        XCTAssertEqual(rows.map(\.id), ["legacy-row"], "a read-only store must not accept writes")
        XCTAssertNil(patrol)
        await store.close()

        XCTAssertEqual(rawUserVersion(), 2, "the version header must be untouched")
    }

    // MARK: Failure and recovery

    func testFailedMigrationRollsBackAndRetriesOnNextLaunch() async throws {
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A table with the index's name makes CREATE INDEX fail inside the
        // migration transaction (SQLite raises a parse error for the collision),
        // after CREATE TABLE assistant_audit already ran — so the rollback is
        // observable as "the table did not survive".
        XCTAssertNil(rawSQL("CREATE TABLE idx_assistant_audit_at (x);"))
        XCTAssertEqual(rawUserVersion(), 0)

        let failing = AssistantAuditStore(url: databaseURL)
        let healthy = await failing.healthy
        let readOnly = await failing.isReadOnlyForSchema
        let found = await failing.schemaVersionFound
        let error = await failing.persistenceError
        XCTAssertTrue(healthy)
        XCTAssertTrue(readOnly)
        XCTAssertEqual(found, 0)
        XCTAssertTrue(error.contains("migration"))
        XCTAssertEqual(rawUserVersion(), 0, "a failed migration must not stamp the header")
        XCTAssertFalse(tableExists("assistant_audit"), "the failed transaction must roll its DDL back")
        await failing.record(channel: "assistant", event: "refused")
        let rows = await failing.recent(limit: 10)
        XCTAssertEqual(rows, [], "a read-only store must not accept writes")
        await failing.close()

        // Operator fixes the conflict; the next launch runs the same migration.
        XCTAssertNil(rawSQL("DROP TABLE idx_assistant_audit_at;"))

        let recovered = AssistantAuditStore(url: databaseURL)
        let recoveredReadOnly = await recovered.isReadOnlyForSchema
        let recoveredFound = await recovered.schemaVersionFound
        let recoveredLog = await recovered.schemaMigrationLog
        XCTAssertFalse(recoveredReadOnly)
        XCTAssertEqual(recoveredFound, AssistantAuditStore.schemaVersion)
        XCTAssertTrue(recoveredLog.contains("0 → v1"))
        XCTAssertEqual(rawUserVersion(), 1)
        await recovered.record(channel: "assistant", event: "after-recovery")
        let recoveredRows = await recovered.recent(limit: 10)
        XCTAssertEqual(recoveredRows.map(\.event), ["after-recovery"])
        await recovered.close()
    }

    func testUnreadableDatabaseStaysUnhealthyAndBytesUntouched() async throws {
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("this is not an audit database".utf8)
        try garbage.write(to: databaseURL)

        let store = AssistantAuditStore(url: databaseURL)
        let healthy = await store.healthy
        let reason = await store.failureReason
        XCTAssertFalse(healthy)
        XCTAssertFalse(reason.isEmpty)
        await store.record(channel: "assistant", event: "must-not-land")
        let rows = await store.recent(limit: 10)
        XCTAssertEqual(rows, [])
        await store.close()

        XCTAssertEqual(try Data(contentsOf: databaseURL), garbage, "unrecognized bytes must never be deleted or rewritten")
    }
}
