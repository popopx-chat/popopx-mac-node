import XCTest
@testable import PopopxMacNode

/// P1-05 (Task History): `ledger/compute.json` now carries a schema version,
/// reads the legacy bare receipt array unchanged, never overwrites a newer
/// schema, quarantines corruption with its bytes intact, and merges a stale
/// writer's view instead of dropping receipts it never saw.
final class ComputeReceiptLedgerTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("compute-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private var ledgerURL: URL { base.appendingPathComponent("ledger/compute.json") }

    private func receipt(_ task: String, at offset: TimeInterval = 0) -> ComputeErasureReceipt {
        ComputeErasureReceipt(
            taskID: task,
            mode: .zeroRetention,
            files: 1,
            bytes: 10,
            digest: "digest-\(task)",
            removed: true,
            issuedAt: Date(timeIntervalSince1970: 1_700_000_000 + offset),
            receipt: "receipt-\(task)",
            detail: "test receipt"
        )
    }

    private func quarantinedFiles() -> [URL] {
        let directory = ledgerURL.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.contains(".corrupt-") }.map { directory.appendingPathComponent($0) }
    }

    private func modes(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    // MARK: Legacy format

    func testLegacyArrayLoadsAsSchemaOneWithoutRewriting() throws {
        let legacy = [receipt("a"), receipt("b", at: 1)]
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try XCTUnwrap(NodeJSON.encodePretty(legacy))
        try data.write(to: ledgerURL)

        let ledger = FileComputeReceiptLedger(url: ledgerURL)
        let loaded = try ledger.load()

        XCTAssertEqual(loaded.state.schemaVersion, 1)
        XCTAssertEqual(loaded.state.receipts, legacy)
        XCTAssertNil(loaded.warning)
        XCTAssertFalse(loaded.readOnly)
        XCTAssertEqual(try Data(contentsOf: ledgerURL), data, "a read must not rewrite the legacy array")
    }

    func testSaveWritesVersionedEnvelopeAndModes() throws {
        let receipts = [receipt("a"), receipt("b", at: 1)]
        let ledger = FileComputeReceiptLedger(url: ledgerURL)
        let merged = try ledger.save(receipts, limit: 64)
        XCTAssertEqual(merged, receipts)

        let data = try Data(contentsOf: ledgerURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["schema_version"] as? Int, ComputeReceiptLedgerState.currentSchemaVersion)

        let loaded = try ledger.load()
        XCTAssertEqual(loaded.state.schemaVersion, 2)
        XCTAssertEqual(loaded.state.receipts, receipts)
        XCTAssertEqual(try modes(of: ledgerURL), 0o600)
        XCTAssertEqual(try modes(of: ledgerURL.deletingLastPathComponent()), 0o700)
    }

    // MARK: Corruption and newer schema

    func testCorruptLedgerIsQuarantinedAndBytesPreserved() throws {
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("this is not a receipt ledger".utf8)
        try garbage.write(to: ledgerURL)

        let ledger = FileComputeReceiptLedger(url: ledgerURL)
        let loaded = try ledger.load()
        XCTAssertEqual(loaded.state.receipts, [])
        XCTAssertFalse(loaded.readOnly)
        XCTAssertTrue(loaded.warning?.contains("损坏") ?? false, "warning should name the corruption: \(loaded.warning ?? "nil")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))

        let quarantined = try XCTUnwrap(quarantinedFiles().first)
        XCTAssertEqual(try Data(contentsOf: quarantined), garbage)

        let merged = try ledger.save([receipt("new")], limit: 64)
        XCTAssertEqual(merged.map(\.taskID), ["new"])
        XCTAssertEqual(quarantinedFiles().count, 1)
    }

    func testFutureSchemaIsReadOnlyAndNeverOverwritten() throws {
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let future = Data(#"{"schema_version":3,"updated_at":"2026-12-07T00:00:00Z","receipts":[]}"#.utf8)
        try future.write(to: ledgerURL)

        let ledger = FileComputeReceiptLedger(url: ledgerURL)
        let loaded = try ledger.load()
        XCTAssertTrue(loaded.readOnly)
        XCTAssertTrue(loaded.warning?.contains("schema") ?? false)

        XCTAssertThrowsError(try ledger.save([receipt("a")], limit: 64)) { error in
            guard case ComputeReceiptLedgerError.incompatibleSchema(found: 3, supported: 2) = error else {
                return XCTFail("expected incompatibleSchema, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: ledgerURL), future)
        XCTAssertEqual(quarantinedFiles().count, 0)
    }

    // MARK: Merge

    func testSaveUnionsDiskOnlyReceiptsForAStaleWriter() throws {
        let ledger = FileComputeReceiptLedger(url: ledgerURL)
        _ = try ledger.save([receipt("a")], limit: 64)

        let merged = try ledger.save([receipt("b", at: 1)], limit: 64)
        XCTAssertEqual(merged.map(\.taskID).sorted(), ["a", "b"], "a stale writer must not drop the other receipt")
        XCTAssertEqual(try ledger.load().state.receipts.count, 2)
    }

    func testMergeDeduplicatesByIdentityAndCapsTheHistory() {
        let first = receipt("a")
        let second = receipt("b", at: 1)
        let third = receipt("c", at: 2)

        let deduped = FileComputeReceiptLedger.merge(current: [first], candidate: [first, second], limit: 64)
        XCTAssertEqual(deduped.map(\.taskID), ["a", "b"])

        let capped = FileComputeReceiptLedger.merge(current: [first, second], candidate: [third], limit: 2)
        XCTAssertEqual(capped.map(\.taskID), ["b", "c"], "the newest receipts win the retention window")
    }

    // MARK: Path safety

    func testSymlinkLedgerIsRefusedByLoadAndSave() throws {
        let real = base.appendingPathComponent("real.json")
        try Data("[]".utf8).write(to: real)
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: ledgerURL, withDestinationURL: real)

        let ledger = FileComputeReceiptLedger(url: ledgerURL)
        XCTAssertThrowsError(try ledger.load()) { error in
            guard case ComputeReceiptLedgerError.unsafePath = error else {
                return XCTFail("expected unsafePath, got \(error)")
            }
        }
        XCTAssertThrowsError(try ledger.save([receipt("a")], limit: 64))
        XCTAssertEqual(try Data(contentsOf: real), Data("[]".utf8), "the symlink target must be untouched")
    }

    func testBlockedParentFailsWrite() throws {
        let blocked = base.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blocked)

        let ledger = FileComputeReceiptLedger(url: blocked.appendingPathComponent("compute.json"))
        XCTAssertThrowsError(try ledger.save([receipt("a")], limit: 64))
    }
}
