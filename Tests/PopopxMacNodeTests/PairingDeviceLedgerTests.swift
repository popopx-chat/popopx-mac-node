import XCTest
@testable import PopopxMacNode

/// P1-05 (Device Pairing): `pairing/devices.json` now follows the same
/// transactional rules the agent-lease ledger adopted in P0-01 — versioned
/// schema, idempotent read of the legacy format, quarantine instead of
/// overwrite, revocation monotonic under merge, and refusal to touch a path
/// that is a symlink or owned by another user.
final class PairingDeviceLedgerTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("pairing-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private var ledgerURL: URL {
        base.appendingPathComponent("pairing/devices.json")
    }

    private func makeDevice(
        _ key: String,
        contact: String = "contact",
        label: String = "iPhone",
        revoked: Bool = false,
        lastSeen: Date? = nil,
        pairedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> SBPairedDevice {
        SBPairedDevice(
            publicKey: key,
            contactId: contact,
            label: label,
            deviceModel: "iPhone17,1",
            pairedAt: pairedAt,
            lastSeenAt: lastSeen,
            revoked: revoked,
            pairedWithOffer: "offer-\(key)"
        )
    }

    private func writeLegacy(_ devices: [SBPairedDevice]) throws {
        try FileManager.default.createDirectory(
            at: ledgerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let document = SBDeviceDocument(revision: 7, updatedAt: Date(), devices: devices)
        let data = try XCTUnwrap(NodeJSON.encodePretty(document))
        try data.write(to: ledgerURL)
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

    func testLegacyDocumentIsReadAsSchemaOneWithoutTouchingIt() throws {
        let device = makeDevice("PPXKEY-a")
        try writeLegacy([device])
        let before = try Data(contentsOf: ledgerURL)

        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        let loaded = try ledger.load()

        XCTAssertEqual(loaded.state.schemaVersion, 1)
        XCTAssertEqual(loaded.state.devices, [device])
        XCTAssertNil(loaded.warning)
        XCTAssertFalse(loaded.readOnly)
        XCTAssertEqual(try Data(contentsOf: ledgerURL), before, "a read must not rewrite the legacy file")
    }

    func testVersionedRoundTripWritesModesAndSchema() throws {
        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        let state = PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a"), makeDevice("PPXKEY-b", revoked: true)])
        let merged = try ledger.save(state)
        XCTAssertEqual(merged.schemaVersion, PairingDeviceLedgerState.currentSchemaVersion)

        let loaded = try ledger.load()
        XCTAssertEqual(loaded.state.schemaVersion, 2)
        XCTAssertEqual(loaded.state.devices, state.devices)
        XCTAssertNil(loaded.warning)

        XCTAssertEqual(try modes(of: ledgerURL), 0o600)
        XCTAssertEqual(try modes(of: ledgerURL.deletingLastPathComponent()), 0o700)
    }

    // MARK: Corruption

    func testCorruptLedgerIsQuarantinedAndBytesPreserved() throws {
        try FileManager.default.createDirectory(
            at: ledgerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let garbage = Data("this is not device json".utf8)
        try garbage.write(to: ledgerURL)

        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        let loaded = try ledger.load()

        XCTAssertEqual(loaded.state.devices, [])
        XCTAssertFalse(loaded.readOnly)
        XCTAssertTrue(loaded.warning?.contains("损坏") ?? false, "warning should name the corruption: \(loaded.warning ?? "nil")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path), "the corrupt file must be moved, not left in place")

        let quarantined = try XCTUnwrap(quarantinedFiles().first)
        XCTAssertEqual(try Data(contentsOf: quarantined), garbage, "quarantine must keep the original bytes")

        let saved = try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-new")]))
        XCTAssertEqual(saved.devices.map(\.publicKey), ["PPXKEY-new"])
        XCTAssertEqual(quarantinedFiles().count, 1, "the quarantine is retained after a successful save")
    }

    func testCorruptLedgerIsQuarantinedBySaveAsWell() throws {
        try FileManager.default.createDirectory(
            at: ledgerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{oops".utf8).write(to: ledgerURL)

        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        let merged = try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a")]))
        XCTAssertEqual(merged.devices.map(\.publicKey), ["PPXKEY-a"])
        XCTAssertEqual(quarantinedFiles().count, 1)
        XCTAssertEqual(try ledger.load().state.devices.map(\.publicKey), ["PPXKEY-a"])
    }

    func testFutureSchemaIsReadOnlyAndNeverOverwritten() throws {
        try FileManager.default.createDirectory(
            at: ledgerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let future = Data(#"{"schema_version":3,"revision":9,"updated_at":"2026-12-07T00:00:00Z","devices":[]}"#.utf8)
        try future.write(to: ledgerURL)

        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        let loaded = try ledger.load()
        XCTAssertTrue(loaded.readOnly)
        XCTAssertTrue(loaded.warning?.contains("schema") ?? false)

        XCTAssertThrowsError(try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a")]))) { error in
            guard case PairingDeviceLedgerError.incompatibleSchema(found: 3, supported: 2) = error else {
                return XCTFail("expected incompatibleSchema, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: ledgerURL), future, "a newer schema must survive byte-for-byte")
        XCTAssertEqual(quarantinedFiles().count, 0)
    }

    // MARK: Merge semantics

    func testRevocationIsMonotonicAcrossMerge() throws {
        let revoked = makeDevice("PPXKEY-a", revoked: true)
        let disk = PairingDeviceLedgerState(schemaVersion: 2, devices: [revoked])
        var candidateDevice = revoked
        candidateDevice.revoked = false
        let candidate = PairingDeviceLedgerState(devices: [candidateDevice])

        let merged = FilePairingDeviceLedger.merge(current: disk, candidate: candidate)
        XCTAssertEqual(merged.devices.count, 1)
        XCTAssertTrue(merged.devices[0].revoked, "a stale un-revoke must never win")
    }

    func testSaveMergesDiskStateAndKeepsRevocation() throws {
        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        _ = try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a", revoked: true)]))

        var stale = makeDevice("PPXKEY-a", label: "renamed")
        stale.revoked = false
        let merged = try ledger.save(PairingDeviceLedgerState(devices: [stale, makeDevice("PPXKEY-c")]))

        let byKey = Dictionary(uniqueKeysWithValues: merged.devices.map { ($0.publicKey, $0) })
        XCTAssertTrue(byKey["PPXKEY-a"]?.revoked ?? false)
        XCTAssertEqual(byKey["PPXKEY-a"]?.label, "renamed", "non-security fields follow the candidate")
        XCTAssertEqual(byKey["PPXKEY-c"]?.revoked, false)
        XCTAssertEqual(try ledger.load().state.devices.count, 2)
    }

    func testMergeUnionsRowsOnlyDiskKnows() throws {
        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        _ = try ledger.save(PairingDeviceLedgerState(devices: [
            makeDevice("PPXKEY-a"),
            makeDevice("PPXKEY-b", contact: "other")
        ]))

        let merged = try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a", label: "updated")]))
        XCTAssertEqual(merged.devices.map(\.publicKey).sorted(), ["PPXKEY-a", "PPXKEY-b"], "a stale writer must not drop the other pairing")
    }

    func testMergeKeepsNewestLastSeen() {
        let older = Date(timeIntervalSince1970: 1_700_000_100)
        let newer = Date(timeIntervalSince1970: 1_700_000_200)
        let disk = PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a", lastSeen: older)])
        let candidate = PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a", lastSeen: newer)])

        XCTAssertEqual(FilePairingDeviceLedger.merge(current: disk, candidate: candidate).devices[0].lastSeenAt, newer)

        let noSeen = makeDevice("PPXKEY-a", lastSeen: nil)
        let merged = FilePairingDeviceLedger.merge(
            current: PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a", lastSeen: older)]),
            candidate: PairingDeviceLedgerState(devices: [noSeen])
        )
        XCTAssertEqual(merged.devices[0].lastSeenAt, older)
    }

    // MARK: Path safety

    func testSymlinkLedgerIsRefusedByLoadAndSave() throws {
        let real = base.appendingPathComponent("real.json")
        try Data("[]".utf8).write(to: real)
        let parent = ledgerURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: ledgerURL, withDestinationURL: real)

        let ledger = FilePairingDeviceLedger(url: ledgerURL)
        XCTAssertThrowsError(try ledger.load()) { error in
            guard case PairingDeviceLedgerError.unsafePath = error else {
                return XCTFail("expected unsafePath, got \(error)")
            }
        }
        XCTAssertThrowsError(try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a")])))
        XCTAssertEqual(try Data(contentsOf: real), Data("[]".utf8), "the symlink target must be untouched")
    }

    func testBlockedParentFailsWrite() throws {
        let blocked = base.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blocked)

        let ledger = FilePairingDeviceLedger(url: blocked.appendingPathComponent("devices.json"))
        XCTAssertThrowsError(try ledger.save(PairingDeviceLedgerState(devices: [makeDevice("PPXKEY-a")])))
    }
}
