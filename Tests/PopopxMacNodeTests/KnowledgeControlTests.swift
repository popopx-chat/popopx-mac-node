import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-04: the verb surface the facade and the console share. Every report
/// carries the fresh ledger state, a refused call is `ok:false` with the
/// node's own sentence, and a read-only ledger says so on every verb.
final class KnowledgeControlTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-kbctl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeHandler(url: URL? = nil) -> KnowledgeControlHandler {
        let ledger = (url ?? root.appendingPathComponent("documents.json"))
        return KnowledgeControlHandler(store: KnowledgeStore(url: ledger))
    }

    private func request(_ verb: String, collectionID: String? = nil, documentID: String? = nil,
                         name: String? = nil, summary: String? = nil, title: String? = nil,
                         text: String? = nil, path: String? = nil, query: String? = nil,
                         limit: Int? = nil) -> KnowledgeControlRequest {
        KnowledgeControlRequest(
            verb: verb, collectionID: collectionID, documentID: documentID,
            name: name, summary: summary, title: title, text: text, path: path,
            query: query, limit: limit)
    }

    func testListOnAnEmptyStoreIsAnHonestSuccess() async {
        let report = await makeHandler().control(request("list"))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.verb, "list")
        XCTAssertTrue(report.collections.isEmpty)
        XCTAssertTrue(report.documents.isEmpty)
        XCTAssertFalse(report.readOnly)
    }

    func testCreateImportSearchRemoveEraseRoundtrip() async throws {
        let handler = makeHandler()
        let created = await handler.control(request(
            "createCollection", collectionID: "manuals", name: "Manuals", summary: "手册"))
        XCTAssertTrue(created.ok, created.detail)
        XCTAssertEqual(created.collections.map(\.id), ["manuals"])

        let imported = await handler.control(request(
            "import", collectionID: "manuals", title: "startup", text: "本地知识库的导入与检索。"))
        XCTAssertTrue(imported.ok, imported.detail)
        XCTAssertEqual(imported.documents.count, 1)
        XCTAssertEqual(imported.imported?.title, "startup")

        let hits = await handler.control(request(
            "search", collectionID: "manuals", query: "检索"))
        XCTAssertTrue(hits.ok, hits.detail)
        XCTAssertFalse(hits.hits.isEmpty)
        XCTAssertEqual(hits.hits.first?.trust, "untrusted")

        let documentID = try XCTUnwrap(imported.imported?.id)
        let removed = await handler.control(request("remove", documentID: documentID))
        XCTAssertTrue(removed.ok)
        XCTAssertEqual(removed.removed, 1)
        XCTAssertTrue(removed.documents.isEmpty)

        let erased = await handler.control(request("erase", collectionID: "manuals"))
        XCTAssertTrue(erased.ok)
        XCTAssertTrue(erased.collections.isEmpty)
    }

    func testRemoveOfAMissingDocumentIsOkFalse() async {
        let report = await makeHandler().control(request("remove", documentID: "nope"))
        XCTAssertFalse(report.ok, "a remove that removes nothing must not claim success")
        XCTAssertEqual(report.removed, 0)
    }

    func testDuplicateImportIsRefusedWithTheNodesSentence() async {
        let handler = makeHandler()
        _ = await handler.control(request("createCollection", collectionID: "kb", name: "KB"))
        _ = await handler.control(request("import", collectionID: "kb", text: "same bytes"))
        let second = await handler.control(request("import", collectionID: "kb", text: "same bytes"))
        XCTAssertFalse(second.ok)
        XCTAssertTrue(second.detail.contains("相同内容已存在"), second.detail)
        XCTAssertEqual(second.documents.count, 1, "a refused import still reports the real list")
    }

    func testMissingRequiredFieldsFailPerVerb() async {
        let handler = makeHandler()
        let cases: [KnowledgeControlRequest] = [
            request("createCollection"),
            request("import", collectionID: "kb"),
            request("importFolder", collectionID: "kb"),
            request("search", collectionID: "kb"),
            request("remove")
        ]
        for item in cases {
            let report = await handler.control(item)
            XCTAssertFalse(report.ok, "verb \(item.verb) with no fields must fail")
            XCTAssertFalse(report.detail.isEmpty)
        }
    }

    func testUnknownVerbIsExplicit() async {
        let report = await makeHandler().control(request("reindex"))
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.detail.contains("未知知识库指令"), report.detail)
    }

    func testUploadTextAndUnsupportedExtension() async {
        let handler = makeHandler()
        _ = await handler.control(request("createCollection", collectionID: "kb", name: "KB"))
        let good = await handler.upload(collectionID: "kb", filename: "note.txt",
                                        data: Data("uploaded fixture".utf8))
        XCTAssertTrue(good.ok, good.detail)
        XCTAssertEqual(good.imported?.title, "note.txt")
        XCTAssertEqual(good.imported?.source, "file")

        let bad = await handler.upload(collectionID: "kb", filename: "tool.exe",
                                       data: Data("MZ".utf8))
        XCTAssertFalse(bad.ok)
        XCTAssertTrue(bad.detail.contains("不支持的文件类型"), bad.detail)
    }

    func testReadOnlyLedgerSaysSoOnMutationAndOnRead() async throws {
        let ledger = root.appendingPathComponent("documents.json")
        let envelope = """
        {"schema_version": 2, "saved_at": "2030-01-01T00:00:00Z", "payload": {"collections": [], "documents": []}}
        """
        try Data(envelope.utf8).write(to: ledger)
        let handler = makeHandler(url: ledger)
        let refused = await handler.control(request("createCollection", collectionID: "kb", name: "KB"))
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.readOnly)
        XCTAssertTrue(refused.detail.contains("只读"), refused.detail)
        let listed = await handler.control(request("list"))
        XCTAssertTrue(listed.ok)
        XCTAssertTrue(listed.readOnly, "a list on a read-only ledger must carry the flag")
    }
}
