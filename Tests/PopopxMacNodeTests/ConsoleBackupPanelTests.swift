import XCTest
@testable import PopopxMacNode

/// P4-05f: the Backup & diagnostics panel. Both buttons drive the existing
/// config routes — the export is a POST download of the served bytes, the
/// import posts the picked file's text verbatim and lets the node's own
/// report decide what the card says. Nothing here touches a fake endpoint.
final class ConsoleBackupPanelTests: XCTestCase {
    private let page = WEBConsoleHTML.document

    func testBackupButtonsDriveTheRealRoutes() {
        XCTAssertTrue(page.contains("configExport: \"/api/config/export\""))
        XCTAssertTrue(page.contains("configImport: \"/api/config/import\""))
        XCTAssertTrue(page.contains("api(ROUTE.configExport, { method: \"POST\", raw: true })"),
                      "the export route is POST-only; a navigation could never reach it")
        XCTAssertTrue(page.contains("api(ROUTE.configImport, { method: \"POST\", text: String(reader.result || \"\") })"))
        XCTAssertTrue(page.contains("id=\"bk-export\"") && page.contains("id=\"bk-import\"")
            && page.contains("id=\"bk-file\""))
    }

    func testImportPostsThePickedFileTextVerbatim() {
        XCTAssertTrue(page.contains("reader.readAsText(file)"))
        XCTAssertTrue(page.contains("if (opts.text !== undefined)"),
                      "api() must carry a document body that was not authored as a JSON object")
        XCTAssertTrue(page.contains("init.body = String(opts.text);"))
    }

    func testOutcomeComesFromTheServerReport() {
        XCTAssertTrue(page.contains("t(report && report.ok ? \"bkImported\" : \"bkImportRefused\")"),
                      "a refused document must not toast as restored")
        XCTAssertTrue(page.contains("t(\"bkKeptSecrets\")"), "preserved local secrets are surfaced")
        XCTAssertTrue(page.contains("t(\"bkWarnings\")"), "import warnings are surfaced")
        XCTAssertTrue(page.contains("setText(badge, \"rev \" + String(report.revision))"),
                      "the badge repeats the revision the node reported")
    }

    func testSizeCapRefusesBeforeUpload() {
        XCTAssertTrue(page.contains("if (file.size > 8 * 1024 * 1024)"),
                      "the page must refuse over-cap files before they reach the wire")
        XCTAssertTrue(page.contains("fail(\"bkImportFailed\", { message: t(\"bkTooLarge\") })"))
    }

    func testExportDownloadsTheServedBytes() {
        XCTAssertTrue(page.contains("new Blob([text], { type: \"application/json\" })"))
        XCTAssertTrue(page.contains("anchor.download = \"popopx-node-config.json\""))
    }

    func testBackupKeysAreCatalogued() {
        for key in ["bkTitle", "bkDesc", "bkExport", "bkImport", "bkExported", "bkExportFailed",
                    "bkImported", "bkImportRefused", "bkImportFailed", "bkKeptSecrets",
                    "bkWarnings", "bkTooLarge", "bkReadFailed", "bkGateNote"] {
            XCTAssertTrue(page.contains("\(key): { zh: "), "\(key) missing from the base catalog")
        }
        for anchor in ["bkTitle", "bkDesc", "bkExport", "bkImport", "bkGateNote"] {
            XCTAssertTrue(page.contains("data-i18n=\"\(anchor)\""), "\(anchor) has no markup anchor")
        }
    }
}
