import XCTest
@testable import PopopxMacNode

/// The signed auto-update card in step 5: the page must keep the panel
/// anchors, the four route bindings and the delegated handlers the CSP seam
/// admits, and the honest-boundary sentence must stay on the page. String
/// scanning, not a browser — the DTOs, the drain guard and the routes have
/// their own suites; what this file protects is the page that shows them.
final class SparkleConsolePanelTests: XCTestCase {
    private let page = WEBConsoleHTML.document

    func testThePanelCarriesEveryAnchorItsRendererPaints() {
        for anchor in [
            "suTitle", "suDesc", "suCheck", "suForce", "suPolicyManual",
            "suPolicySecurity", "suPolicyAuto", "suPolicyNote", "suAuditIdle", "suBoundary",
        ] {
            XCTAssertTrue(page.contains("data-i18n=\"\(anchor)\""),
                          "the signed-update card lost its \(anchor) anchor")
        }
        for id in [
            "su-badge", "su-stats", "su-status", "su-check", "su-force", "su-policy",
            "su-policy-manual", "su-policy-security_only", "su-policy-auto", "su-audit",
        ] {
            XCTAssertTrue(page.contains("id=\"\(id)\""),
                          "the signed-update renderer paints into #\(id), which is gone")
        }
    }

    func testTheCardReadsTheDedicatedSparkleRoutes() {
        XCTAssertTrue(page.contains("sparkleStatus: \"/api/update/sparkle/status\""),
                      "the card must read the sparkle status route")
        XCTAssertTrue(page.contains("sparkleCheck: \"/api/update/sparkle/check\""),
                      "check must ride the sparkle check route")
        XCTAssertTrue(page.contains("sparklePolicy: \"/api/update/sparkle/policy\""),
                      "policy changes must ride the sparkle policy route")
        XCTAssertTrue(page.contains("sparkleForce: \"/api/update/sparkle/force\""),
                      "force install must ride the sparkle force route")
        XCTAssertTrue(page.contains("function renderSparklePanel()"),
                      "the signed-update renderer is missing")
        XCTAssertTrue(page.contains("renderSparklePanel();"),
                      "the signed-update renderer must be invoked")
        XCTAssertTrue(page.contains("suStartPoll()"),
                      "the card polls only while its step is visible; the starter is gone")
        XCTAssertTrue(page.contains("suStopPoll()"),
                      "leaving the step must stop the poll")
    }

    func testTheButtonsRideTheDelegationSeamAndThePolicyCarriesItsValue() {
        // The CSP forbids inline handlers: every button goes through the
        // delegated `data-ppx-click` grammar and the PPX export object.
        XCTAssertTrue(page.contains("onclick: \"PPX.suCheck(this)\"")
                      || page.contains("data-ppx-click=\"PPX.suCheck()\""),
                      "the check button must ride the delegated click grammar")
        XCTAssertTrue(page.contains("data-ppx-click=\"PPX.suForce()\""),
                      "the force-install button must ride the delegated click grammar")
        for policy in ["manual", "security_only", "auto"] {
            XCTAssertTrue(page.contains("data-ppx-click=\"PPX.suPolicy('\(policy)')\""),
                          "the \(policy) policy button must carry its value through the seam")
        }
        for export in ["suCheck: suCheck,", "suPolicy: suPolicy,", "suForce: suForce,"] {
            XCTAssertTrue(page.contains(export),
                          "the PPX export object is missing `\(export)`")
        }
        XCTAssertTrue(page.contains("json: { policy: String(policy) }"),
                      "the policy POST must send the selected value")
    }

    func testTheHonestBoundaryStaysOnThePage() {
        XCTAssertTrue(page.contains("a real signed and notarized online release has not been verified"),
                      "the English boundary sentence was reworded into a stronger claim")
        XCTAssertTrue(page.contains("真实签名公证发布包的线上更新尚未验证"),
                      "the Chinese boundary sentence was reworded into a stronger claim")
        XCTAssertTrue(page.contains("suBoundary"),
                      "the boundary row must stay rendered")
    }

    func testEveryCatalogKeyTheRendererAsksForExistsInTheBaseTable() throws {
        // `t()` answers "" for a missing key, so a typo paints a hole instead
        // of failing. Every su* key the signed-update functions ask for must
        // sit in the base { zh, en } table the three catalogs are pinned to.
        let pattern = try NSRegularExpression(pattern: "t\\(\"(su[A-Za-z0-9]*)\"\\)")
        let text = page as NSString
        let keys = pattern.matches(in: page, range: NSRange(location: 0, length: text.length)).compactMap {
            Range($0.range(at: 1), in: page).map { String(page[$0]) }
        }
        XCTAssertGreaterThanOrEqual(keys.count, 20, "the signed-update card stopped asking the catalog")
        for key in Set(keys) {
            XCTAssertTrue(page.contains("  \(key): { zh: \""),
                          "t(\"\(key)\") has no base row; the card would paint an empty cell")
        }
        // The stat cards take the key as an argument, so the literal call
        // sites are the census for those rows.
        for key in ["suVersion", "suPolicy", "suTasks", "suLastCheck"] {
            XCTAssertTrue(page.contains("statCard(\"\(key)\""),
                          "the stats grid lost its \(key) cell")
            XCTAssertTrue(page.contains("  \(key): { zh: \""),
                          "statCard(\"\(key)\") has no base row")
        }
        // fail() carries its own keys through the same table.
        for key in ["suCheckFailed", "suPolicyFailed", "suForceFailed"] {
            XCTAssertTrue(page.contains("fail(\"\(key)\""),
                          "the failure toast key \(key) is no longer asked for")
            XCTAssertTrue(page.contains("  \(key): { zh: \""),
                          "fail(\"\(key)\") has no base row")
        }
    }
}
