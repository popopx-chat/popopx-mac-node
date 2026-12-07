import XCTest
@testable import PopopxMacNode

/// P1-05 (Engine Configuration): settings.json carries `schema_version`, a
/// legacy document (no key) loads unchanged, a newer document is never
/// rewritten, and a corrupt or unreadable file is preserved instead of being
/// replaced by defaults on the next save.
final class SettingsStoreMigrationTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("settings-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private var url: URL { base.appendingPathComponent("settings.json") }

    private func document(version: Int?, nodeName: String = "POPOPX Node") throws -> Data {
        var settings = NodeSettings()
        settings.nodeName = nodeName
        let encoded = try XCTUnwrap(NodeJSON.encodePretty(settings))
        guard let version else { return encoded }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["schema_version"] = version
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    private func quarantinedFiles() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        return names.filter { $0.contains(".corrupt-") }.map { base.appendingPathComponent($0) }
    }

    func testLegacyDocumentLoadsAsSchemaOneWithoutRewriting() async throws {
        let settings = NodeSettings()
        var legacy = settings
        legacy.nodeName = "Legacy Node"
        legacy.revision = 7
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try XCTUnwrap(NodeJSON.encodePretty(legacy)).write(to: url)
        let before = try Data(contentsOf: url)

        let store = SettingsStore(fileURL: url)
        let current = await store.current()
        XCTAssertEqual(current.nodeName, "Legacy Node")
        XCTAssertEqual(current.revision, 7)
        let readOnly = await store.readOnly
        let warning = await store.loadWarning
        XCTAssertFalse(readOnly)
        XCTAssertNil(warning)
        XCTAssertEqual(try Data(contentsOf: url), before, "a read must not rewrite the legacy document")
    }

    func testApplyWritesSchemaVersionAndRoundTrips() async throws {
        let store = SettingsStore(fileURL: url)
        var document = NodeSettings()
        document.nodeName = "V1 Node"
        let applied = await store.apply(document)
        XCTAssertEqual(applied.nodeName, "V1 Node")

        let saved = try Data(contentsOf: url)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(object["schema_version"] as? Int, SettingsStore.schemaVersion)
        XCTAssertEqual(object["nodeName"] as? String, "V1 Node")

        let reopened = SettingsStore(fileURL: url)
        let current = await reopened.current()
        XCTAssertEqual(current.nodeName, "V1 Node")
        XCTAssertEqual(current.revision, document.revision + 1)
        let readOnly = await reopened.readOnly
        XCTAssertFalse(readOnly)
    }

    func testFutureSchemaIsReadOnlyAndNeverOverwritten() async throws {
        let future = try document(version: 2, nodeName: "Future Node")
        try future.write(to: url)

        let store = SettingsStore(fileURL: url)
        let current = await store.current()
        XCTAssertNotEqual(current.nodeName, "Future Node", "a newer document must not be half-read")
        let readOnly = await store.readOnly
        let warning = await store.loadWarning
        XCTAssertTrue(readOnly)
        XCTAssertTrue(warning?.contains("schema") ?? false, "warning should name the schema: \(warning ?? "nil")")

        let persisted = await store.persist(current)
        XCTAssertFalse(persisted)
        let error = await store.lastPersistenceError
        XCTAssertTrue(error.contains("read-only"), "unexpected error: \(error)")
        XCTAssertEqual(try Data(contentsOf: url), future, "a newer schema must survive byte-for-byte")
        XCTAssertEqual(quarantinedFiles().count, 0)
    }

    func testCorruptDocumentIsQuarantinedAndPreserved() async throws {
        let garbage = Data("{ not settings".utf8)
        try garbage.write(to: url)

        let store = SettingsStore(fileURL: url)
        let current = await store.current()
        XCTAssertEqual(current.nodeName, NodeSettings().nodeName)
        let readOnly = await store.readOnly
        let warning = await store.loadWarning
        XCTAssertFalse(readOnly)
        XCTAssertTrue(warning?.contains("损坏") ?? false, "warning should name the corruption: \(warning ?? "nil")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the corrupt file must be moved aside")

        let quarantined = try XCTUnwrap(quarantinedFiles().first)
        XCTAssertEqual(try Data(contentsOf: quarantined), garbage, "quarantine must keep the original bytes")

        var replacement = NodeSettings()
        replacement.nodeName = "Recovered Node"
        _ = await store.apply(replacement)
        let reopened = SettingsStore(fileURL: url)
        let reread = await reopened.current()
        XCTAssertEqual(reread.nodeName, "Recovered Node", "saving must work again after the quarantine")
        XCTAssertEqual(quarantinedFiles().count, 1)
    }

    func testUnreadableDocumentIsReadOnlyAndSurvives() async throws {
        let original = try document(version: nil, nodeName: "Locked Node")
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let store = SettingsStore(fileURL: url)
        let current = await store.current()
        XCTAssertNotEqual(current.nodeName, "Locked Node")
        let readOnly = await store.readOnly
        XCTAssertTrue(readOnly)

        let persisted = await store.persist(current)
        XCTAssertFalse(persisted)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original, "unreadable bytes must survive untouched")
    }
}
