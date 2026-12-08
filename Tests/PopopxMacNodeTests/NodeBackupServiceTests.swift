import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-08: snapshot create/list/verify/restore/erase gates — the fixed catalog,
/// content-free summaries, SHA-256 verification before any write, confirm
/// requirements, name containment, the future-schema refusal and the ring cap.
final class NodeBackupServiceTests: XCTestCase {
    private var root: URL!
    private var directory: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-backup-\(UUID().uuidString)", isDirectory: true)
        directory = root.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: Helpers

    private func member(_ identifier: String, kind: String = "ledger") -> BackupCatalogItem {
        let safe = identifier.replacingOccurrences(of: "/", with: "-")
        return BackupCatalogItem(
            identifier: identifier, kind: kind,
            url: root.appendingPathComponent("targets", isDirectory: true)
                .appendingPathComponent(safe))
    }

    private func writeTarget(_ item: BackupCatalogItem, _ text: String) throws {
        try FileManager.default.createDirectory(
            at: item.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let envelope = """
        {"schema_version":1,"saved_at":"2026-12-08T00:00:00Z","payload":{"text":"\(text)"}}
        """
        try Data(envelope.utf8).write(to: item.url)
    }

    private func ledgerContent(_ item: BackupCatalogItem) -> String {
        (try? String(contentsOf: item.url, encoding: .utf8)) ?? ""
    }

    private func makeService(
        _ catalog: [BackupCatalogItem],
        clock: BackupTestClock? = nil
    ) -> NodeBackupService {
        NodeBackupService(
            directory: directory, catalog: catalog,
            now: { clock?.now ?? Date() })
    }

    private func snapshotFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(NodeBackupLimits.snapshotPrefix) && $0.hasSuffix(".json") }
            .sorted()
    }

    // MARK: - Create and list

    func testCreateSnapshotsPresentMembersAndSkipsMissingOnes() async throws {
        let tasks = member("ledger/agent-tasks.json")
        let settings = member("config/settings.json", kind: "config")
        let absent = member("ledger/metrics.json")
        try writeTarget(tasks, "tasks-v1")
        try writeTarget(settings, "settings-v1")

        let service = makeService([tasks, settings, absent])
        let report = await service.create()
        XCTAssertTrue(report.ok, report.detail)
        XCTAssertEqual(report.snapshot?.itemCount, 2)
        XCTAssertEqual(
            Set(report.identifiers),
            ["ledger/agent-tasks.json", "config/settings.json"],
            "a missing member is normal and must not be faked into the snapshot")
        XCTAssertTrue(report.warnings.isEmpty)

        let listed = await service.control(BackupControlRequest(verb: "list"))
        XCTAssertTrue(listed.ok)
        XCTAssertEqual(listed.snapshots.map(\.name), [try XCTUnwrap(report.snapshot?.name)])
    }

    func testCreateSkipsSymlinksAndNamesTheSkip() async throws {
        let good = member("ledger/agent-tasks.json")
        let linked = member("ledger/agent-capabilities.json")
        try writeTarget(good, "real")
        try FileManager.default.createDirectory(
            at: linked.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: linked.url.path, withDestinationPath: good.url.path)

        let service = makeService([good, linked])
        let report = await service.create()
        XCTAssertTrue(report.ok, report.detail)
        XCTAssertEqual(report.identifiers, ["ledger/agent-tasks.json"])
        XCTAssertTrue(report.warnings.contains { $0.contains("非普通文件") },
                      "a symlinked member must be skipped with a warning: \(report.warnings)")
    }

    func testSnapshotRingIsBoundedToTwenty() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "v1")
        let clock = BackupTestClock()
        let service = makeService([tasks], clock: clock)
        for index in 0..<(NodeBackupLimits.maximumSnapshots + 2) {
            clock.advance(1)
            let report = await service.create()
            XCTAssertTrue(report.ok, "create \(index): \(report.detail)")
        }
        let files = try snapshotFiles()
        XCTAssertEqual(files.count, NodeBackupLimits.maximumSnapshots,
                       "the snapshot ring must cap at \(NodeBackupLimits.maximumSnapshots)")
    }

    // MARK: - Verify

    func testVerifyPassesForAFreshSnapshotAndDetectsTampering() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "original")
        let service = makeService([tasks])
        let created = await service.create()
        let name = try XCTUnwrap(created.snapshot?.name)

        let clean = await service.control(BackupControlRequest(verb: "verify", snapshot: name))
        XCTAssertTrue(clean.ok, clean.detail)
        XCTAssertTrue(clean.warnings.isEmpty)

        // Deterministic tamper: flip the first base64 character of the first
        // item, then write the document back verbatim.
        let url = directory.appendingPathComponent(name)
        let raw = try Data(contentsOf: url)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: raw) as? [String: Any])
        var items = try XCTUnwrap(object["items"] as? [[String: Any]])
        var payload = try XCTUnwrap(items[0]["payload_base64"] as? String)
        let first = payload.first == "A" ? "B" : "A"
        payload = String(first) + payload.dropFirst()
        items[0]["payload_base64"] = payload
        object["items"] = items
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        let tampered = await service.control(BackupControlRequest(verb: "verify", snapshot: name))
        XCTAssertFalse(tampered.ok)
        XCTAssertTrue(tampered.warnings.contains { $0.contains("摘要不符") || $0.contains("SHA-256") },
                      "a flipped byte must be named as a digest mismatch: \(tampered.warnings)")
    }

    func testVerifyCollectsEveryProblemInsteadOfStoppingAtTheFirst() async throws {
        let first = member("ledger/agent-tasks.json")
        let second = member("ledger/notifications.json")
        try writeTarget(first, "first-v1")
        try writeTarget(second, "second-v1")
        let service = makeService([first, second])
        let created = await service.create()
        let name = try XCTUnwrap(created.snapshot?.name)

        let url = directory.appendingPathComponent(name)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? [String: Any])
        var items = try XCTUnwrap(object["items"] as? [[String: Any]])
        for index in items.indices {
            var payload = try XCTUnwrap(items[index]["payload_base64"] as? String)
            payload = (payload.first == "A" ? "B" : "A") + payload.dropFirst()
            items[index]["payload_base64"] = payload
        }
        object["items"] = items
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        let verified = await service.control(BackupControlRequest(verb: "verify", snapshot: name))
        XCTAssertFalse(verified.ok)
        let digests = verified.warnings.filter { $0.contains("摘要不符") || $0.contains("SHA-256") }
        XCTAssertEqual(digests.count, 2, "verify must name every broken member: \(verified.warnings)")
        XCTAssertTrue(digests.contains { $0.contains("ledger/agent-tasks.json") })
        XCTAssertTrue(digests.contains { $0.contains("ledger/notifications.json") })
    }

    func testVerifyRefusesAnUnknownIdentifier() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "v1")
        let service = makeService([tasks])
        let created = await service.create()
        let name = try XCTUnwrap(created.snapshot?.name)

        // A crafted document that names a path the catalog never included.
        let payload = Data("secret-copy".utf8)
        let forged: [String: Any] = [
            "document": NodeBackupLimits.documentName,
            "schema_version": 1,
            "created_at": "2026-12-08T00:00:00Z",
            "items": [[
                "identifier": "vault/privacy-approval.key",
                "kind": "ledger",
                "bytes": payload.count,
                "sha256": Digest.sha256Hex(payload),
                "payload_base64": payload.base64EncodedString(),
            ]],
            "excluded": [],
        ]
        let forgedName = "backup-forged.json"
        try JSONSerialization.data(withJSONObject: forged)
            .write(to: directory.appendingPathComponent(forgedName))

        let verified = await service.control(
            BackupControlRequest(verb: "verify", snapshot: forgedName))
        XCTAssertFalse(verified.ok)
        XCTAssertTrue(verified.warnings.contains { $0.contains("未知备份项") },
                      "an identifier outside the catalog must be refused: \(verified.warnings)")
        _ = name
    }

    // MARK: - Restore

    func testRestoreRequiresConfirmAndWritesBackTheOriginalBytes() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "original-content")
        let service = makeService([tasks])
        let created = await service.create()
        let name = try XCTUnwrap(created.snapshot?.name)

        // Overwrite the live ledger after the snapshot was taken.
        try writeTarget(tasks, "mutated-after-snapshot")

        let unconfirmed = await service.control(
            BackupControlRequest(verb: "restore", snapshot: name))
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertTrue(ledgerContent(tasks).contains("mutated-after-snapshot"),
                      "an unconfirmed restore must not write anything")

        let restored = await service.control(
            BackupControlRequest(verb: "restore", snapshot: name, confirm: true))
        XCTAssertTrue(restored.ok, restored.detail)
        XCTAssertEqual(restored.identifiers, ["ledger/agent-tasks.json"])
        XCTAssertTrue(restored.requiresRestart, "ledgers load at boot; a restore must say so")
        XCTAssertTrue(ledgerContent(tasks).contains("original-content"))
        XCTAssertFalse(ledgerContent(tasks).contains("mutated-after-snapshot"))
    }

    func testRestoreIsAllOrNothingWhenOneMemberFailsVerification() async throws {
        let first = member("ledger/agent-tasks.json")
        let second = member("ledger/notifications.json")
        try writeTarget(first, "first-v1")
        try writeTarget(second, "second-v1")
        let service = makeService([first, second])
        let created = await service.create()
        let name = try XCTUnwrap(created.snapshot?.name)

        let url = directory.appendingPathComponent(name)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? [String: Any])
        var items = try XCTUnwrap(object["items"] as? [[String: Any]])
        let index = try XCTUnwrap(items.firstIndex {
            ($0["identifier"] as? String) == "ledger/notifications.json"
        })
        var payload = try XCTUnwrap(items[index]["payload_base64"] as? String)
        payload = (payload.first == "A" ? "B" : "A") + payload.dropFirst()
        items[index]["payload_base64"] = payload
        object["items"] = items
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        try writeTarget(first, "changed-after-snapshot")
        try writeTarget(second, "changed-after-snapshot")
        let refused = await service.control(
            BackupControlRequest(verb: "restore", snapshot: name, confirm: true))
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(ledgerContent(first).contains("changed-after-snapshot"),
                      "verification happens before the first write")
        XCTAssertTrue(ledgerContent(second).contains("changed-after-snapshot"))
    }

    func testRestoreRefusesNamesOutsideTheBackupsDirectory() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "v1")
        let service = makeService([tasks])
        for name in ["../escape.json", "sub/dir.json", ".hidden.json", "no-extension", ""] {
            let refused = await service.control(
                BackupControlRequest(verb: "restore", snapshot: name, confirm: true))
            XCTAssertFalse(refused.ok, "snapshot name '\(name)' must be refused")
        }
    }

    // MARK: - Erase and schema

    func testEraseRequiresConfirmAndRemovesOnlyThatSnapshot() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "v1")
        let clock = BackupTestClock()
        let service = makeService([tasks], clock: clock)
        let first = await service.create()
        clock.advance(5)
        let second = await service.create()
        let firstName = try XCTUnwrap(first.snapshot?.name)
        let secondName = try XCTUnwrap(second.snapshot?.name)

        let unconfirmed = await service.control(
            BackupControlRequest(verb: "erase", snapshot: firstName))
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertTrue(try snapshotFiles().contains(firstName))

        let erased = await service.control(
            BackupControlRequest(verb: "erase", snapshot: firstName, confirm: true))
        XCTAssertTrue(erased.ok, erased.detail)
        XCTAssertEqual(try snapshotFiles(), [secondName])
        XCTAssertEqual(erased.snapshots.map(\.name), [secondName])
    }

    func testFutureSchemaSnapshotIsRefusedByName() async throws {
        let envelope: [String: Any] = [
            "document": NodeBackupLimits.documentName,
            "schema_version": NodeBackupLimits.schemaVersion + 1,
            "created_at": "2030-01-01T00:00:00Z",
            "items": [],
            "excluded": [],
        ]
        let name = "backup-future.json"
        try JSONSerialization.data(withJSONObject: envelope)
            .write(to: directory.appendingPathComponent(name))

        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "v1")
        let service = makeService([tasks])
        let verified = await service.control(BackupControlRequest(verb: "verify", snapshot: name))
        XCTAssertFalse(verified.ok)
        XCTAssertTrue(verified.detail.contains("只读") || verified.detail.contains("newer"),
                      verified.detail)
        let listed = await service.control(BackupControlRequest(verb: "list"))
        XCTAssertTrue(listed.warnings.contains { $0.contains(name) },
                      "an unreadable snapshot must appear as a warning, not silently vanish")
    }

    func testListSkipsACorruptSnapshotWithAWarningInsteadOfFailing() async throws {
        let tasks = member("ledger/agent-tasks.json")
        try writeTarget(tasks, "v1")
        let service = makeService([tasks])
        let created = await service.create()
        let goodName = try XCTUnwrap(created.snapshot?.name)

        let badName = "backup-garbage.json"
        try Data("this is not a snapshot document".utf8)
            .write(to: directory.appendingPathComponent(badName))

        let listed = await service.control(BackupControlRequest(verb: "list"))
        XCTAssertTrue(listed.ok, "one corrupt file must not take the whole list down")
        XCTAssertEqual(listed.snapshots.map(\.name), [goodName])
        XCTAssertTrue(listed.warnings.contains { $0.contains(badName) },
                      "the skipped file must be named: \(listed.warnings)")
    }

    func testUnknownVerbsAndSnapshotsAreRefused() async throws {
        let service = makeService([])
        let unknown = await service.control(BackupControlRequest(verb: "upload-offsite"))
        XCTAssertFalse(unknown.ok)
        XCTAssertTrue(unknown.detail.contains("upload-offsite"))

        let missing = await service.control(
            BackupControlRequest(verb: "erase", snapshot: "backup-missing.json", confirm: true))
        XCTAssertFalse(missing.ok)
        XCTAssertTrue(missing.detail.contains("backup-missing.json"))
    }
}

final class BackupTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        _now = start
    }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return _now }
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        _now = _now.addingTimeInterval(seconds)
    }
}
