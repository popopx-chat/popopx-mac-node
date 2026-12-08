import XCTest
@testable import PopopxMacNode

/// P4-05a: the Engines step now renders the read-only execution history P4-03
/// records. The console is one inline script, so the honest gate is the served
/// document plus the parser test in `MacNodeContractTests`: the panel exists,
/// it POSTs the real route, and every state the honesty rules demand
/// (loading, empty, unwired, error, read-only/warning) is rendered from the
/// server's own fields rather than assumed.
final class ConsoleReceiptsPanelTests: XCTestCase {
    private let page = WEBConsoleHTML.document

    func testPanelIsWiredToTheRealRoute() {
        XCTAssertTrue(page.contains("id=\"eh-history\""), "the receipts panel lost its mount point")
        XCTAssertTrue(page.contains("data-i18n=\"ehTitle\""))
        XCTAssertTrue(page.contains("PPX.engineHistory(true)"))
        XCTAssertTrue(page.contains("engineHistory: function (force) { fetchEngineHistory(force === true); }"))
        XCTAssertTrue(page.contains("api(ROUTE.engineHistory, { method: \"POST\", json: { limit: 20 } })"),
                      "the panel must read the P4-03 route with the documented limit")
    }

    func testStepEntryRefreshesReceipts() {
        XCTAssertTrue(page.contains("if (number === 3) { fetchEngineHistory(true); fetchWorkflows(true); fetchKnowledge(true); fetchMetrics(true); }"),
                      "entering the engines step must refresh the receipts, the workflows, the knowledge panel and the P4-09 metrics panel")
        XCTAssertTrue(page.contains("renderEngineHistory();"),
                      "step three must repaint receipts so a language switch translates them")
    }

    func testHonestyStatesAreRendered() {
        XCTAssertTrue(page.contains("emptyState(report.ok ? \"ehEmpty\" : \"ehUnavailable\")"),
                      "an unwired engine layer must not look like a clean history")
        XCTAssertTrue(page.contains("text: t(\"ehError\") + \" · \" + String(S.ehError)"),
                      "a failed read must say so instead of showing an empty table")
        XCTAssertTrue(page.contains("warning.textContent = String(report.warning);"),
                      "the server warning must be shown verbatim")
        XCTAssertTrue(page.contains("warning.textContent = t(\"ehReadOnly\");"),
                      "a read-only ledger must be labelled, not silently partial")
        XCTAssertTrue(page.contains("skeleton(\"eh-history\", 3, 20)"))
    }

    func testSourceLabelsCoverEveryRecordedOrigin() {
        for origin in ["console", "phone", "agent", "scheduler"] {
            XCTAssertTrue(page.contains("\(origin): \"ehSrc"), "origin \(origin) has no label mapping")
        }
        for key in ["ehSrcConsole", "ehSrcPhone", "ehSrcAgent", "ehSrcScheduler"] {
            XCTAssertTrue(page.contains("\(key): { zh: "), "\(key) missing from the base catalog")
        }
    }

    func testWorkflowPanelIsWiredToTheControlRoute() {
        XCTAssertTrue(page.contains("id=\"wf-defs\""), "the workflow panel lost its definitions mount")
        XCTAssertTrue(page.contains("id=\"wf-runs\""), "the workflow panel lost its runs mount")
        XCTAssertTrue(page.contains("api(ROUTE.workflowControl, { method: \"POST\", json: { verb: \"list\", limit: 20 } })"),
                      "the panel must list through the P4-02 control verb")
        XCTAssertTrue(page.contains("workflowVerb(\"run\", { workflowId: String("))
        XCTAssertTrue(page.contains("workflowVerb(\"resume\", { runId: String("))
        XCTAssertTrue(page.contains("workflowVerb(\"cancel\", { runId: String("))
    }

    func testWorkflowStatesRenderFromTheServerReport() {
        for state in ["awaitingIdentity", "running", "waitingApproval", "interrupted", "succeeded", "failed", "cancelled"] {
            XCTAssertTrue(page.contains("\(state): \"wfState"), "state \(state) has no label mapping")
        }
        XCTAssertTrue(page.contains("text: workflowStateLabel(run.state)"),
                      "the state chip must come from the run record, not a UI-side guess")
        XCTAssertTrue(page.contains("var label = WF_STATE_KEYS[state] ? workflowStateLabel(state) : state;"),
                      "the toast must repeat the state the node reported")
        XCTAssertTrue(page.contains("warning.textContent = String(report.detail || t(\"wfUnavailable\"));"),
                      "an unwired coordinator must surface its own detail")
    }
}
