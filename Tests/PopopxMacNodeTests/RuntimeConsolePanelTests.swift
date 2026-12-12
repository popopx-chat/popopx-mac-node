import XCTest
@testable import PopopxMacNode

/// The unified runtime's console card (阶段三 P1): the page must keep the
/// panel anchors, the two route bindings and the delegation handlers the CSP
/// seam admits. String scanning, not a browser — the DTOs and the routes have
/// their own suites; what this file protects is the page that shows them.
final class RuntimeConsolePanelTests: XCTestCase {
    private let page = WEBConsoleHTML.document

    func testThePanelCarriesEveryAnchorItsRendererPaints() {
        for anchor in ["rtTitle", "rtDesc", "rtRefresh", "rtTasksTitle", "rtRecentTitle", "rtNote",
                       "rtApprovalHelp", "rtStateHelp", "rtPhaseHelp"] {
            XCTAssertTrue(page.contains("data-i18n=\"\(anchor)\""),
                          "the runtime card lost its \(anchor) anchor")
        }
        for id in ["rt-badge", "rt-stats", "rt-warning", "rt-active-count", "rt-tasks", "rt-recent"] {
            XCTAssertTrue(page.contains("id=\"\(id)\""),
                          "the runtime renderer paints into #\(id), which is gone")
        }
    }

    func testTheCardReadsTheDedicatedRuntimeSurface() {
        XCTAssertTrue(page.contains("runtimeStatus: \"/api/runtime/status\""),
                      "the card must read the runtime's own status route")
        XCTAssertTrue(page.contains("runtimeCancel: \"/api/runtime/cancel\""),
                      "cancel must ride the runtime cancel route")
        XCTAssertTrue(page.contains("function renderRuntime()"),
                      "the runtime renderer is missing")
        XCTAssertTrue(page.contains("renderRuntime();"),
                      "the runtime renderer must be invoked")
    }

    func testCancelRidesTheDelegationSeamAndCarriesTheTaskID() {
        // The CSP forbids inline handlers: the row button goes through the
        // delegated `data-ppx-click` grammar, with the task id as an attribute
        // the handler reads back.
        XCTAssertTrue(page.contains("onclick: \"PPX.rtCancel(this)\""),
                      "the per-row cancel button must ride the delegated click grammar")
        XCTAssertTrue(page.contains("cancel.setAttribute(\"data-task\", taskID);"),
                      "the cancel handler needs the row's task id")
        XCTAssertTrue(page.contains("PPX.rtRefresh()"),
                      "the manual refresh button must stay wired")
        XCTAssertTrue(page.contains("rtStartPoll()"),
                      "the card polls only while its step is visible; the starter is gone")
        XCTAssertTrue(page.contains("rtStopPoll()"),
                      "leaving the step must stop the poll")
        XCTAssertTrue(page.contains("engineMayKeepRunning"),
                      "the honest non-interruptible inference flag must reach the card")
    }

    func testEveryCatalogKeyTheRendererAsksForExistsInTheBaseTable() throws {
        // `t()` answers "" for a missing key, so a typo paints a hole instead
        // of failing. Every rt* key the runtime functions ask for — through
        // `t("…")` or a `data-i18n` anchor — must sit in the base { zh, en }
        // table the three catalogs are pinned to.
        let text = page as NSString
        let fullRange = NSRange(location: 0, length: text.length)
        let callPattern = try NSRegularExpression(pattern: "t\\(\"(rt[A-Za-z0-9]*)\"\\)")
        let anchorPattern = try NSRegularExpression(pattern: "data-i18n=\"(rt[A-Za-z0-9]*)\"")
        let keys = (callPattern.matches(in: page, range: fullRange)
                    + anchorPattern.matches(in: page, range: fullRange)).compactMap {
            Range($0.range(at: 1), in: page).map { String(page[$0]) }
        }
        XCTAssertGreaterThanOrEqual(keys.count, 30, "the runtime card stopped asking the catalog")
        for key in Set(keys) {
            XCTAssertTrue(page.contains("  \(key): { zh: \""),
                          "t(\"\(key)\") has no base row; the card would paint an empty cell")
        }
    }
}
