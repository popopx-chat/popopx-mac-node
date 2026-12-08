import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-04: the knowledge panel's contract with the node. No DOM runs here —
/// these pins keep the shipped page honest: every button has a handler, every
/// label has a catalog row in all four languages, every painted state comes
/// from the report, and the trust tag is repeated from the wire, not invented
/// by the page.
final class KnowledgePanelTests: XCTestCase {
    private let page = WEBConsoleHTML.document

    private func knowledgeSlice() throws -> String {
        let start = try XCTUnwrap(page.range(of: "<h3 data-i18n=\"knTitle\">"))
        let end = try XCTUnwrap(page.range(of: "</section>",
                                           range: start.upperBound..<page.endIndex))
        return String(page[start.lowerBound..<end.upperBound])
    }

    func testStepThreeLoadsTheKnowledgePanelAndBothRouteLiterals() throws {
        XCTAssertTrue(page.contains("fetchWorkflows(true); fetchKnowledge(true);"),
                      "opening step 3 must fetch the knowledge list like its sibling panels")
        XCTAssertTrue(page.contains("knowledgeControl: \"/api/knowledge/control\","))
        XCTAssertTrue(page.contains("knowledgeUpload: \"/api/knowledge/upload\","))
        XCTAssertTrue(page.contains("api(ROUTE.knowledgeControl"),
                      "the panel must speak the route table, not a literal path")
        XCTAssertTrue(page.contains("api(ROUTE.knowledgeUpload"),
                      "the upload must go through the route table too")
    }

    func testEveryKnowledgeButtonHasAHandler() throws {
        let slice = try knowledgeSlice()
        let expression = try NSRegularExpression(pattern: "PPX\\.(knowledge[A-Za-z]+)\\(")
        let full = NSRange(slice.startIndex..., in: slice)
        var names: Set<String> = []
        expression.enumerateMatches(in: slice, options: [], range: full) { match, _, _ in
            guard let match, let range = Range(match.range(at: 1), in: slice) else { return }
            names.insert(String(slice[range]))
        }
        XCTAssertGreaterThanOrEqual(names.count, 8, "the panel declares \(names.count) inline handlers")
        for name in names {
            let table = try XCTUnwrap(page.range(of: "var PPX = {"), "PPX table missing")
            let tableTail = page[table.lowerBound...]
            XCTAssertNotNil(tableTail.range(of: "\(name):"),
                            "button handler \(name) is not registered on PPX — a dead button")
        }
    }

    func testEveryKnowledgeLabelExistsInAllFourCatalogs() throws {
        let slice = try knowledgeSlice()
        let expression = try NSRegularExpression(pattern: "data-i18n=\"([A-Za-z][A-Za-z0-9_]*)\"")
        let full = NSRange(slice.startIndex..., in: slice)
        var keys: Set<String> = []
        expression.enumerateMatches(in: slice, options: [], range: full) { match, _, _ in
            guard let match, let range = Range(match.range(at: 1), in: slice) else { return }
            keys.insert(String(slice[range]))
        }
        XCTAssertGreaterThanOrEqual(keys.count, 20, "the panel labels \(keys.count) keys")

        let baseExpression = try NSRegularExpression(
            pattern: "[ \\t]*([A-Za-z][A-Za-z0-9_]*): \\{ zh: \"([^\"]*)\", en: \"([^\"]*)\" \\}")
        let pageFull = NSRange(page.startIndex..., in: page)
        var base: Set<String> = []
        baseExpression.enumerateMatches(in: page, options: [], range: pageFull) { match, _, _ in
            guard let match, let range = Range(match.range(at: 1), in: page) else { return }
            base.insert(String(page[range]))
        }
        for key in keys {
            XCTAssertTrue(base.contains(key), "data-i18n=\"\(key)\" has no base catalog row")
        }
        XCTAssertTrue(keys.contains("knTitle"))
        // These three are painted from the wire, not typed into the markup:
        // the trust tag and the ledger/availability flags live in the JS.
        XCTAssertTrue(page.contains("t(\"knTrust\")"), "the trust label must come from the catalog")
        XCTAssertTrue(page.contains("t(\"knReadOnly\")"), "the read-only note must come from the catalog")
        XCTAssertTrue(page.contains("t(\"knUnavailable\")"), "the unavailable fallback must come from the catalog")
    }

    func testThePanelPaintsOnlyReportStateAndRepeatsTheTrustTag() throws {
        XCTAssertTrue(page.contains("var report = S.knReport;"),
                      "documents and collections come from the last node report")
        XCTAssertTrue(page.contains("String(hit.trust)"),
                      "the trust tag must be read off the hit, never hardcoded")
        XCTAssertTrue(page.contains("text: String(hit.trust) === \"untrusted\" ? t(\"knTrust\")"),
                      "an untrusted hit must be labelled from its wire field")
        XCTAssertTrue(page.contains("report.readOnly"),
                      "a read-only ledger must be rendered from the report flag")
        XCTAssertTrue(page.contains("String(report.detail || t(\"knUnavailable\"))"),
                      "an unavailable facade's own sentence is the fallback")
        XCTAssertTrue(page.contains("emptyState(\"knEmptyCollections\")"))
        XCTAssertTrue(page.contains("emptyState(\"knEmptyDocs\")"))
        XCTAssertTrue(page.contains("emptyState(\"knEmptyHits\")"))
        XCTAssertTrue(page.contains("skeleton(\"kn-docs\", 2, 18)"),
                      "the loading state must be a skeleton, not a blank panel")
    }

    func testUploadSendsRawBytesWithQueryNamesAfterTheSizePrecheck() {
        XCTAssertTrue(page.contains("var KN_UPLOAD_LIMIT = 8 * 1024 * 1024;"))
        XCTAssertTrue(page.contains("if (Number(file.size) > KN_UPLOAD_LIMIT) { toast(\"warn\", t(\"knFileTooLarge\")); return; }"),
                      "the page must precheck the 8 MiB cap before reading the file")
        XCTAssertTrue(page.contains("reader.readAsArrayBuffer(file);"))
        XCTAssertTrue(page.contains("query: { collection: collection, filename: String(file.name || \"upload.txt\") }"),
                      "the upload names its target in the query")
        XCTAssertTrue(page.contains("init.headers[\"Content-Type\"] = \"application/octet-stream\";"),
                      "the raw body must declare octet-stream, not be JSON-wrapped")
    }

    func testDestructiveVerbsAreTwoStep() {
        XCTAssertTrue(page.contains("function knowledgeArmRemove(id)"),
                      "remove must be armed before it fires")
        XCTAssertTrue(page.contains("knowledgeSend(\"remove\", { documentID: id }, \"knRemoved\")"))
        XCTAssertTrue(page.contains("function knowledgeArmErase(id)"))
        XCTAssertTrue(page.contains("knowledgeSend(\"erase\", {}, \"knErased\")"),
                      "erase-all is the nil-collection erase verb")
        XCTAssertTrue(page.contains("toast(\"warn\", t(\"knConfirmEraseAll\"))"),
                      "the erase-all first click must warn, not fire")
    }

    func testEveryRefusalRepeatsTheNodesSentence() {
        XCTAssertTrue(page.contains("function knowledgeAck(report, fallbackKey)"),
                      "one ack path keeps every verb's toast honest")
        XCTAssertTrue(page.contains("toast(report && report.ok ? \"ok\" : \"warn\", detail);"),
                      "the toast kind follows the report, the text is the node's detail")
        XCTAssertTrue(page.contains("fail(\"knError\", error)"),
                      "a wire-level failure must surface, not swallow")
    }
}
