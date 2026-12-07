import XCTest
import Darwin
@testable import PopopxMacNode

/// P0-05: the gateway request audit is written on every routed SMP command and
/// is the durable answer to "which command id ran, and did its sender verify".
/// These tests attack the disk side (symlink, immutable file, blocked parent)
/// and the reader side (rotation ceiling, damaged lines) rather than the console
/// surface, because that is where an audit earns its name.
final class RequestAuditLogTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-request-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base {
            let file = base.appendingPathComponent("logs/gateway-requests.jsonl").path
            let dir = base.appendingPathComponent("logs").path
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file)
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: dir)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            try? FileManager.default.removeItem(at: base)
        }
    }

    private var auditURL: URL { base.appendingPathComponent("logs/gateway-requests.jsonl") }

    private func makeRow(_ index: Int, at seconds: TimeInterval = 1_800_000_000) -> RequestAuditLog.Row {
        RequestAuditLog.Row(
            at: Date(timeIntervalSince1970: seconds + TimeInterval(index)),
            commandId: "cmd-\(index)",
            service: index.isMultiple(of: 2) ? "im" : "governance",
            action: index.isMultiple(of: 3) ? "send" : "status",
            authenticated: !index.isMultiple(of: 5),
            payloadHash: String(format: "%08x", index)
        )
    }

    // MARK: Durability

    func testRowsSurviveANewInstanceAndKeepTheirFields() async throws {
        let audit = RequestAuditLog(url: auditURL, maximumBytes: 64 * 1024)
        let first = await audit.append(makeRow(0))
        let second = await audit.append(makeRow(1))
        XCTAssertNil(first)
        XCTAssertNil(second)

        // A fresh instance is a restart: both rows must come back off disk.
        let reopened = RequestAuditLog(url: auditURL, maximumBytes: 64 * 1024)
        let rows = await reopened.recent()
        XCTAssertEqual(rows.map(\.commandId), ["cmd-0", "cmd-1"])
        XCTAssertEqual(rows[0].service, "im")
        XCTAssertEqual(rows[0].action, "send")
        XCTAssertEqual(rows[0].authenticated, false)
        XCTAssertEqual(rows[0].at, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(rows[1].payloadHash, String(format: "%08x", 1))
        let failures = await reopened.failureCount
        let skipped = await reopened.skippedRows
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(skipped, 0)
    }

    func testTheFileAndItsDirectoryAreOwnerOnly() async throws {
        let audit = RequestAuditLog(url: auditURL)
        let written = await audit.append(makeRow(0))
        XCTAssertNil(written)

        let fileMode = try FileManager.default.attributesOfItem(atPath: auditURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(fileMode?.intValue, 0o600, "the audit must not be readable by other users")
        let dirMode = try FileManager.default.attributesOfItem(
            atPath: auditURL.deletingLastPathComponent().path
        )[.posixPermissions] as? NSNumber
        XCTAssertEqual(dirMode?.intValue, 0o700)
    }

    // MARK: Rotation

    func testRotationKeepsTheNewestRowsWithinBothCeilings() async throws {
        let audit = RequestAuditLog(url: auditURL, maximumBytes: 2_048, maximumRows: 16)
        for index in 0..<40 {
            let report = await audit.append(makeRow(index))
            XCTAssertNil(report)
        }

        let rows = await audit.recent(limit: 100)
        XCTAssertEqual(rows.count, 16, "rotation must keep exactly the newest ceiling")
        XCTAssertEqual(rows.first?.commandId, "cmd-24")
        XCTAssertEqual(rows.last?.commandId, "cmd-39")

        // The ceiling is also news to a restart: nothing resumed from a stale tail.
        let reopened = RequestAuditLog(url: auditURL, maximumBytes: 2_048, maximumRows: 16)
        let reread = await reopened.recent(limit: 100)
        XCTAssertEqual(reread.map(\.commandId), rows.map(\.commandId))
        let size = try FileManager.default.attributesOfItem(atPath: auditURL.path)[.size] as? NSNumber
        XCTAssertLessThanOrEqual(size?.intValue ?? .max, 16 * 400, "a rotated file stays bounded")
    }

    // MARK: Failure surfaces

    func testASymlinkedAuditFileIsRefusedAndCounted() async throws {
        let decoy = base.appendingPathComponent("decoy.jsonl")
        let decoyText = "{\"do\":\"not touch\"}\n"
        try Data(decoyText.utf8).write(to: decoy)
        try FileManager.default.createDirectory(
            at: auditURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: auditURL, withDestinationURL: decoy)

        let audit = RequestAuditLog(url: auditURL)
        let report = await audit.append(makeRow(0))
        XCTAssertNotNil(report, "writing through a symlink must be refused")
        let failures = await audit.failureCount
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(try String(contentsOf: decoy, encoding: .utf8), decoyText, "the link target must stay untouched")
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: auditURL.path),
            decoy.path,
            "the link itself must not be replaced"
        )
    }

    func testAnImmutableFileCountsTheFailureInsteadOfSwallowingIt() async throws {
        try XCTSkipIf(geteuid() == 0, "immutability flags do not bind root")
        let audit = RequestAuditLog(url: auditURL)
        let first = await audit.append(makeRow(0))
        XCTAssertNil(first)
        let sizeBefore = try FileManager.default.attributesOfItem(atPath: auditURL.path)[.size] as? NSNumber

        // UF_IMMUTABLE binds even the owner: open-for-write is refused by the
        // kernel, so this is a genuine failure, not a chmod that we undo ourselves.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: auditURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: auditURL.path) }

        let report = await audit.append(makeRow(1))
        XCTAssertNotNil(report)
        let failures = await audit.failureCount
        XCTAssertEqual(failures, 1)
        let lastError = await audit.lastError
        XCTAssertFalse(lastError.isEmpty)
        let sizeAfter = try FileManager.default.attributesOfItem(atPath: auditURL.path)[.size] as? NSNumber
        XCTAssertEqual(sizeAfter, sizeBefore, "a refused write must not have appended anything")

        // Repair the disk; the next append lands and the counter stays honest.
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: auditURL.path)
        let repaired = await audit.append(makeRow(2))
        XCTAssertNil(repaired)
        let reopened = RequestAuditLog(url: auditURL)
        let ids = await reopened.recent()
        XCTAssertEqual(ids.map(\.commandId), ["cmd-0", "cmd-2"])
    }

    func testABlockedParentCountsTheFailure() async throws {
        let blocker = base.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let audit = RequestAuditLog(url: blocker.appendingPathComponent("gateway-requests.jsonl"))

        let report = await audit.append(makeRow(0))
        XCTAssertNotNil(report)
        let failures = await audit.failureCount
        XCTAssertEqual(failures, 1)
        let skipped = await audit.skippedRows
        XCTAssertEqual(skipped, 0)
    }

    // MARK: Damaged content

    func testUndecodableLinesAreSkippedAndCountedNotSortedIn() async throws {
        let audit = RequestAuditLog(url: auditURL)
        let first = await audit.append(makeRow(0))
        XCTAssertNil(first)

        let handle = try FileHandle(forWritingTo: auditURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"cut\":\"off\"\nnot json at all\n".utf8))

        let reopened = RequestAuditLog(url: auditURL)
        let rows = await reopened.recent()
        XCTAssertEqual(rows.map(\.commandId), ["cmd-0"], "garbage must never read back as a request")
        let skipped = await reopened.skippedRows
        XCTAssertEqual(skipped, 2)

        let next = await reopened.append(makeRow(1))
        XCTAssertNil(next)

        // Enough appends to cross the ceiling: rotation rewrites from decodable
        // rows only, so the garbage is not carried forward.
        let rolling = RequestAuditLog(url: auditURL, maximumBytes: 1_024, maximumRows: 16)
        for index in 2..<12 {
            let report = await rolling.append(makeRow(index))
            XCTAssertNil(report)
        }
        let kept = await rolling.recent(limit: 100)
        XCTAssertEqual(kept.map(\.commandId), (0..<12).map { "cmd-\($0)" })
        let skippedAfterRotation = await rolling.skippedRows
        XCTAssertEqual(skippedAfterRotation, 0, "a rotated file holds only decodable rows")
        let text = try String(contentsOf: auditURL, encoding: .utf8)
        XCTAssertFalse(text.contains("not json at all"))
    }

    // MARK: Schema version

    func testRowsCarrySchemaVersionAndLegacyLinesDecodeAsV1() async throws {
        let audit = RequestAuditLog(url: auditURL)
        let appended = await audit.append(makeRow(0))
        XCTAssertNil(appended)
        let text = try String(contentsOf: auditURL, encoding: .utf8)
        XCTAssertTrue(text.contains("\"schema_version\":1"), "new rows must name their schema: \(text)")

        // A row written by a pre-2026-12-07 build has no schema_version key and
        // must keep decoding as v1 — an audit file outlives the build.
        let legacy = #"{"at":"2026-12-07T00:00:00Z","commandId":"legacy","service":"im","action":"send","authenticated":true,"payloadHash":"deadbeef"}"# + "\n"
        let handle = try FileHandle(forWritingTo: auditURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(legacy.utf8))
        try handle.close()

        let reopened = RequestAuditLog(url: auditURL)
        let rows = await reopened.recent(limit: 10)
        XCTAssertEqual(rows.map(\.commandId), ["cmd-0", "legacy"])
        XCTAssertEqual(rows.map(\.schemaVersion), [RequestAuditLog.rowSchemaVersion, RequestAuditLog.rowSchemaVersion])
        let skipped = await reopened.skippedRows
        XCTAssertEqual(skipped, 0, "a missing schema_version is legacy v1, not damage")
    }
}
