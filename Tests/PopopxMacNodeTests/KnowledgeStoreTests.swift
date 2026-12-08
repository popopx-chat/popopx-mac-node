import Foundation
import XCTest
@testable import PopopxMacNode
#if canImport(AppKit)
import AppKit
import CoreText
#endif

/// P4-04: the knowledge store's own gates — validation, caps, dedup, chunking,
/// ranking, persistence across a restart, and the two hostile-file outcomes
/// the ledger already guarantees (corrupt quarantine, future-schema read-only).
final class KnowledgeStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-kb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var ledgerURL: URL { root.appendingPathComponent("documents.json") }

    private func makeStore(now: @escaping @Sendable () -> Date = { Date() }) -> KnowledgeStore {
        KnowledgeStore(url: ledgerURL, now: now)
    }

    /// Collections and documents survive a process restart: the second store
    /// reads the same ledger the first one wrote, and search still answers.
    func testCollectionsAndDocumentsSurviveARestart() async throws {
        let first = makeStore()
        _ = try await first.createCollection(id: "manuals", name: "Manuals", summary: "产品手册")
        _ = try await first.importText(
            collectionID: "manuals", title: "Getting started", text: "本地知识库会在本机保存全部内容。",
            source: "text", origin: "console")

        let second = makeStore()
        let collections = await second.allCollections()
        XCTAssertEqual(collections.map(\.id), ["manuals"])
        XCTAssertEqual(collections.first?.name, "Manuals")
        let summaries = await second.documentSummaries(limit: 10)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.title, "Getting started")
        let hits = try await second.search(query: "知识库", collectionID: "manuals", limit: 10)
        XCTAssertFalse(hits.isEmpty, "the persisted chunks must still be searchable after a restart")
    }

    func testCollectionIDValidationRefusesAnythingButTheLowercaseAlphabet() async throws {
        let store = makeStore()
        for bad in ["", "with space", "slash/inside", String(repeating: "a", count: 65)] {
            do {
                _ = try await store.createCollection(id: bad, name: "x", summary: "")
                XCTFail("collection id '\(bad.prefix(20))' must be refused")
            } catch let error as KnowledgeError {
                guard case .invalidRequest = error else {
                    return XCTFail("unexpected error for '\(bad.prefix(20))': \(error)")
                }
            }
        }
        // Case is normalised, not refused: the identifier alphabet is lowercase
        // by contract, and the store folds before it validates.
        let folded = try await store.createCollection(id: " Upper ", name: "U", summary: "")
        XCTAssertEqual(folded.id, "upper")
        let created = try await store.createCollection(id: "kb.v2", name: "KB", summary: "")
        XCTAssertEqual(created.id, "kb.v2")
    }

    func testCreateCollectionIsAnUpsertThatKeepsCreatedAt() async throws {
        let clock = KnowledgeTestClock()
        let store = makeStore(now: { clock.now })
        let first = try await store.createCollection(id: "kb", name: "Before", summary: "")
        clock.now = first.createdAt.addingTimeInterval(60)
        let second = try await store.createCollection(id: "kb", name: "After", summary: "s")
        XCTAssertEqual(second.createdAt, first.createdAt, "an upsert must not rewrite the creation stamp")
        XCTAssertEqual(second.updatedAt, clock.now)
        let collections = await store.allCollections()
        XCTAssertEqual(collections.count, 1)
        XCTAssertEqual(collections.first?.name, "After")
    }

    func testCollectionCapIsEnforced() async throws {
        let store = makeStore()
        for index in 0..<KnowledgeLimits.maximumCollections {
            _ = try await store.createCollection(id: "c\(index)", name: "C\(index)", summary: "")
        }
        do {
            _ = try await store.createCollection(id: "one-too-many", name: "X", summary: "")
            XCTFail("collection \(KnowledgeLimits.maximumCollections + 1) must be refused")
        } catch let error as KnowledgeError {
            guard case .limitExceeded = error else { return XCTFail("unexpected: \(error)") }
        }
    }

    func testImportRefusesEmptyTextUnknownCollectionAndEmptyOrigin() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        do {
            _ = try await store.importText(collectionID: "kb", title: "t", text: "   \n ",
                                           source: "text", origin: "t")
            XCTFail("whitespace-only text must be refused")
        } catch let error as KnowledgeError {
            guard case .invalidRequest = error else { return XCTFail("unexpected: \(error)") }
        }
        do {
            _ = try await store.importText(collectionID: "nope", title: "t", text: "hello",
                                           source: "text", origin: "t")
            XCTFail("an unknown collection must be refused")
        } catch let error as KnowledgeError {
            guard case .unknownCollection = error else { return XCTFail("unexpected: \(error)") }
        }
        do {
            _ = try await store.importText(collectionID: "kb", title: "t", text: "hello",
                                           source: "text", origin: "  ")
            XCTFail("an empty origin must be refused")
        } catch let error as KnowledgeError {
            guard case .invalidRequest = error else { return XCTFail("unexpected: \(error)") }
        }
    }

    func testDocumentCharacterCapIsCheckedBeforeAnythingIsStored() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        let oversized = String(repeating: "字", count: KnowledgeLimits.maximumDocumentCharacters + 1)
        do {
            _ = try await store.importText(collectionID: "kb", title: "big", text: oversized,
                                           source: "text", origin: "big")
            XCTFail("a document over the character cap must be refused")
        } catch let error as KnowledgeError {
            guard case .limitExceeded = error else { return XCTFail("unexpected: \(error)") }
        }
        let documents = await store.documentSummaries(limit: 10)
        XCTAssertTrue(documents.isEmpty, "a refused import must not reach the ledger")
    }

    func testIdenticalContentIsADuplicateWithinACollectionOnly() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "a", name: "A", summary: "")
        _ = try await store.createCollection(id: "b", name: "B", summary: "")
        let document = try await store.importText(
            collectionID: "a", title: "one", text: "相同的文本内容。", source: "text", origin: "one")
        do {
            _ = try await store.importText(
                collectionID: "a", title: "two", text: "相同的文本内容。", source: "text", origin: "two")
            XCTFail("the same bytes in the same collection must be refused")
        } catch let error as KnowledgeError {
            guard case .duplicate(let detail) = error else { return XCTFail("unexpected: \(error)") }
            XCTAssertTrue(detail.contains(document.id), "the refusal must name the existing document")
        }
        _ = try await store.importText(
            collectionID: "b", title: "two", text: "相同的文本内容。", source: "text", origin: "two")
        let inB = await store.documentSummaries(limit: 10).filter { $0.collectionID == "b" }
        XCTAssertEqual(inB.count, 1, "another collection is a different dedup scope")
    }

    func testChunkingPacksParagraphsAndSlicesOversizedOnes() {
        let packed = KnowledgeIndex.chunk("alpha\n\nbeta")
        XCTAssertEqual(packed.count, 1)
        XCTAssertEqual(packed.first?.text, "alpha\n\nbeta")

        let long = String(repeating: "x", count: KnowledgeLimits.chunkCharacters + 300)
        let sliced = KnowledgeIndex.chunk(long)
        XCTAssertEqual(sliced.count, 2)
        XCTAssertEqual(sliced[0].text.count, KnowledgeLimits.chunkCharacters)
        XCTAssertEqual(sliced[1].text.count, 300)
        XCTAssertEqual(sliced.map(\.index), [0, 1])

        let twoBig = String(repeating: "a", count: 700) + "\n\n" + String(repeating: "b", count: 700)
        XCTAssertEqual(KnowledgeIndex.chunk(twoBig).count, 2,
                       "two paragraphs that cannot share a chunk must split")
    }

    func testSearchRanksByTermFrequencyAndScopesToTheCollection() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        _ = try await store.createCollection(id: "other", name: "Other", summary: "")
        _ = try await store.importText(
            collectionID: "kb", title: "dense",
            text: "swift swift swift concurrency primitives", source: "text", origin: "dense")
        _ = try await store.importText(
            collectionID: "kb", title: "sparse",
            text: "swift concurrency notes and apples", source: "text", origin: "sparse")
        _ = try await store.importText(
            collectionID: "other", title: "elsewhere",
            text: "swift swift swift swift outside the scope", source: "text", origin: "elsewhere")

        let hits = try await store.search(query: "swift", collectionID: "kb", limit: 10)
        XCTAssertEqual(hits.count, 2, "only the scoped collection's chunks may match")
        XCTAssertEqual(hits.first?.title, "dense", "higher term frequency must rank first")
        XCTAssertEqual(hits.map(\.trust), ["untrusted", "untrusted"])
        XCTAssertTrue(hits.allSatisfy { $0.score > 0 })

        let apples = try await store.search(query: "apples", collectionID: "kb", limit: 10)
        XCTAssertEqual(apples.map(\.title), ["sparse"])
    }

    func testCJKQueriesMatchThroughUnigramsAndBigrams() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        _ = try await store.importText(
            collectionID: "kb", title: "手册",
            text: "本地知识库支持中文检索。", source: "text", origin: "手册")
        for query in ["知识", "识库", "知"] {
            let hits = try await store.search(query: query, collectionID: "kb", limit: 10)
            XCTAssertFalse(hits.isEmpty, "query '\(query)' must match through CJK tokens")
        }
        let miss = try await store.search(query: "云端", collectionID: "kb", limit: 10)
        XCTAssertTrue(miss.isEmpty)
    }

    func testLatinSingleCharactersAreNotTokens() {
        XCTAssertEqual(KnowledgeIndex.tokens(in: "a ab abc"), ["ab", "abc"])
        XCTAssertEqual(KnowledgeIndex.tokens(in: "X1 42"), ["x1", "42"])
    }

    func testSnippetIsBoundedAndAnchoredToTheMatch() {
        let filler = String(repeating: "f", count: 400)
        let text = filler + " needle " + filler
        let snippet = KnowledgeIndex.snippet(of: text, matching: ["needle"], limit: 280)
        XCTAssertTrue(snippet.contains("needle"), "the window must include the match")
        XCTAssertTrue(snippet.hasPrefix("…") && snippet.hasSuffix("…"))
        XCTAssertLessThanOrEqual(snippet.count, 282)
        XCTAssertEqual(KnowledgeIndex.snippet(of: "short text", matching: ["short"]), "short text")
    }

    func testSearchValidationAndLimitClamp() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        do {
            _ = try await store.search(query: "  ", collectionID: "kb", limit: 5)
            XCTFail("an empty query must be refused")
        } catch let error as KnowledgeError {
            guard case .invalidRequest = error else { return XCTFail("unexpected: \(error)") }
        }
        do {
            _ = try await store.search(query: String(repeating: "q", count: 201),
                                       collectionID: "kb", limit: 5)
            XCTFail("an over-long query must be refused")
        } catch let error as KnowledgeError {
            guard case .invalidRequest = error else { return XCTFail("unexpected: \(error)") }
        }
        do {
            _ = try await store.search(query: "q", collectionID: "missing", limit: 5)
            XCTFail("an unknown collection scope must be refused")
        } catch let error as KnowledgeError {
            guard case .unknownCollection = error else { return XCTFail("unexpected: \(error)") }
        }
        for index in 0..<60 {
            _ = try await store.importText(
                collectionID: "kb", title: "d\(index)",
                text: "clamp word number \(index)", source: "text", origin: "d\(index)")
        }
        let clamped = try await store.search(query: "clamp word", collectionID: "kb", limit: 10_000)
        XCTAssertLessThanOrEqual(clamped.count, KnowledgeLimits.maximumSearchLimit)
    }

    func testRemoveAndEraseReportAccurately() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        _ = try await store.createCollection(id: "keep", name: "Keep", summary: "")
        let document = try await store.importText(
            collectionID: "kb", title: "gone", text: "removable text", source: "text", origin: "gone")
        _ = try await store.importText(
            collectionID: "keep", title: "kept", text: "stays", source: "text", origin: "kept")

        let removed = try await store.remove(documentID: document.id)
        XCTAssertTrue(removed)
        let again = try await store.remove(documentID: document.id)
        XCTAssertFalse(again, "a second remove must report `false`, not pretend success")

        _ = try await store.importText(
            collectionID: "kb", title: "more", text: "more text", source: "text", origin: "more")
        let erased = try await store.erase(collectionID: "kb")
        XCTAssertEqual(erased, 1)
        let collections = await store.allCollections()
        XCTAssertEqual(collections.map(\.id), ["keep"])

        let erasedAll = try await store.erase(collectionID: nil)
        XCTAssertEqual(erasedAll, 1)
        let afterAll = await store.allCollections()
        XCTAssertTrue(afterAll.isEmpty)
    }

    func testImportFileDispatchesTextAndRefusesUnsupportedAndNonUTF8() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        let textDoc = try await store.importFile(
            collectionID: "kb", filename: "note.md", data: Data("markdown fixture".utf8))
        XCTAssertEqual(textDoc.source, "file")
        XCTAssertEqual(textDoc.title, "note.md")

        do {
            _ = try await store.importFile(collectionID: "kb", filename: "tool.exe",
                                           data: Data("MZ".utf8))
            XCTFail("an unsupported extension must be refused")
        } catch let error as KnowledgeError {
            guard case .unsupportedFile = error else { return XCTFail("unexpected: \(error)") }
        }
        do {
            _ = try await store.importFile(collectionID: "kb", filename: "bad.txt",
                                           data: Data([0xFF, 0xFE, 0x00]))
            XCTFail("non-UTF-8 bytes must be refused")
        } catch let error as KnowledgeError {
            guard case .unsupportedFile = error else { return XCTFail("unexpected: \(error)") }
        }
    }

    #if canImport(AppKit)
    func testPDFTextIsExtractedAndGarbageIsRefused() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        let pdf = try Self.makePDFData("Popopx knowledge pdf fixture")
        let document = try await store.importFile(collectionID: "kb", filename: "fixture.pdf", data: pdf)
        XCTAssertEqual(document.source, "pdf")
        XCTAssertEqual(document.title, "fixture.pdf")
        XCTAssertTrue(document.characterCount > 0, "the drawn text must have been extracted")

        do {
            _ = try await store.importFile(collectionID: "kb", filename: "broken.pdf",
                                           data: Data("not a pdf".utf8))
            XCTFail("garbage bytes with a .pdf name must be refused")
        } catch let error as KnowledgeError {
            guard case .unsupportedFile = error else { return XCTFail("unexpected: \(error)") }
        }
    }

    private static func makePDFData(_ text: String) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else {
            throw XCTSkip("CGDataConsumer unavailable")
        }
        var mediaBox = CGRect(x: 0, y: 0, width: 400, height: 300)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("CGContext unavailable")
        }
        context.beginPDFPage(nil)
        let attributed = NSAttributedString(
            string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: CGRect(x: 20, y: 20, width: 360, height: 260), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, context)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
    #endif

    func testFolderImportTakesOnlyWhitelistedRegularFilesAtDepthOne() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        let folder = root.appendingPathComponent("inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("top level text".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("markdown too".utf8).write(to: folder.appendingPathComponent("b.md"))
        try Data("MZ".utf8).write(to: folder.appendingPathComponent("skip.exe"))
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: sub.appendingPathComponent("inner.txt"))
        let outside = root.appendingPathComponent("outside.txt")
        try Data("outside target".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.txt"), withDestinationURL: outside)
        try Data("top level text".utf8).write(to: folder.appendingPathComponent("dup.txt"))

        let outcome = try await store.importFolder(collectionID: "kb", path: folder.path)
        XCTAssertEqual(outcome.imported, 2, "a.txt and b.md only — no symlink, no nested, no .exe")
        XCTAssertGreaterThanOrEqual(outcome.skipped, 3)
        XCTAssertTrue(outcome.warnings.isEmpty)

        let documents = await store.documentSummaries(limit: 10)
        XCTAssertEqual(Set(documents.map(\.title)), ["a.txt", "b.md"])
        XCTAssertFalse(documents.contains { $0.origin.contains("/") },
                       "origin must be a basename, never a path")
    }

    func testFolderImportRefusesAFileOrAMissingPath() async throws {
        let store = makeStore()
        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        let file = root.appendingPathComponent("plain.txt")
        try Data("x".utf8).write(to: file)
        do {
            _ = try await store.importFolder(collectionID: "kb", path: file.path)
            XCTFail("a regular file is not a folder")
        } catch let error as KnowledgeError {
            guard case .folderRefused = error else { return XCTFail("unexpected: \(error)") }
        }
        do {
            _ = try await store.importFolder(
                collectionID: "kb", path: root.appendingPathComponent("missing").path)
            XCTFail("a missing path must be refused")
        } catch let error as KnowledgeError {
            guard case .folderRefused = error else { return XCTFail("unexpected: \(error)") }
        }
    }

    func testCorruptLedgerIsQuarantinedAndTheStoreStaysWritable() async throws {
        try Data("{ this is not the ledger".utf8).write(to: ledgerURL)
        let store = makeStore()
        let warning = await store.warning()
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning?.contains("已损坏") ?? false, "warning: \(warning ?? "nil")")
        let readOnly = await store.isReadOnly()
        XCTAssertFalse(readOnly, "a quarantined file does not block the new ledger")
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("documents.json.corrupt-") }
        XCTAssertEqual(quarantined.count, 1, "the corrupt original must be moved aside, not deleted")

        _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
        let collections = await store.allCollections()
        XCTAssertEqual(collections.count, 1)
    }

    func testFutureSchemaIsReadOnlyAndRefusesEveryWrite() async throws {
        let envelope = """
        {"schema_version": 2, "saved_at": "2030-01-01T00:00:00Z", "payload": {"collections": [], "documents": []}}
        """
        try Data(envelope.utf8).write(to: ledgerURL)
        let store = makeStore()
        let readOnly = await store.isReadOnly()
        XCTAssertTrue(readOnly, "a newer schema must never be overwritten")
        let warning = await store.warning()
        XCTAssertNotNil(warning)
        do {
            _ = try await store.createCollection(id: "kb", name: "KB", summary: "")
            XCTFail("a read-only store must refuse writes")
        } catch let error as KnowledgeError {
            guard case .ledgerReadOnly = error else { return XCTFail("unexpected: \(error)") }
        }
        let untouched = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertTrue(untouched.contains("\"schema_version\": 2") || untouched.contains("\"schema_version\":2"),
                      "the future-schema file must remain byte-identical")
    }
}

/// A clock the test can advance without sleeping; the store's closure is
/// read-only, so the mutable face lives behind the checked box.
final class KnowledgeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        _now = start
    }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return _now }
        set { lock.lock(); defer { lock.unlock() }; _now = newValue }
    }
}
