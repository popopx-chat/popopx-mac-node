import XCTest
@testable import PopopxMacNode

/// ROUND_P4_1/R2: the workspace ⇄ approval-inbox closeout. The console is one
/// static document, so these tests pin the literal seams that connect the
/// three surfaces of the main chain: a waiting workflow run points at its
/// approval row, a task row points at the inbox, and the inbox row names the
/// task it unblocks. Display-only glue: every decision still goes through
/// `wsDecide` → `agentApprovalControl`, whose gates are tested elsewhere.
final class WorkspaceInteractionTests: XCTestCase {
    private let page = WEBConsoleHTML.document

    func testTheCloseoutJumpMovesToTheWorkspaceAndHighlightsTheRow() {
        XCTAssertTrue(page.contains("function wsFocusApproval(requestID)"),
                      "the jump helper must exist as a named seam")
        XCTAssertTrue(page.contains("PPX.step(4);"),
                      "the jump must land on the workspace step")
        XCTAssertTrue(page.contains("WS_STATE.pendingFocus = id;"),
                      "an unloaded workspace must hand the focus id to its first load, not claim the approval is gone")
        XCTAssertTrue(page.contains("function wsApplyFocus(id)"),
                      "the actual highlight/scroll must run after the pending list exists")
        XCTAssertTrue(page.contains("var known = WS_STATE.pending.some("),
                      "the jump must check the request is still pending before promising it")
        XCTAssertTrue(page.contains("WS_STATE.highlight = id;"))
        XCTAssertTrue(page.contains("\"data-approval-id\": String(row.id || \"\")"))
        XCTAssertTrue(page.contains(".list__row.is-target{outline:2px solid var(--accent-lift)"),
                      "the highlighted row must be visually distinct without a side-specific rule")
        XCTAssertTrue(page.contains("cls: \"list__row\" + (targeted ? \" is-target\" : \"\")"))
        XCTAssertTrue(page.contains("WS_STATE.highlight = null;"),
                      "the highlight must clear itself, not linger as a fake 'still live'")
    }

    func testAMissingApprovalIsReportedNotFaked() {
        XCTAssertTrue(page.contains("toast(\"warn\", t(\"wfApprovalGone\") + \" · \" + id);"),
                      "a decided approval must surface a warning instead of a silent no-op")
    }

    func testTaskRowsCarryAJumpWhenAnApprovalIsLinked() {
        XCTAssertTrue(page.contains("if (row.approvalRequestID) {"),
                      "the task row branch on approvalRequestID must exist")
        XCTAssertTrue(page.contains("jump.addEventListener(\"click\", function () { wsFocusApproval(String(row.approvalRequestID)); });"),
                      "the task jump must reuse the one highlight seam")
        XCTAssertTrue(page.contains("text: t(\"wfGoApprove\")"),
                      "the jump button must be labelled from the catalog")
    }

    func testApprovalRowsNameTheLinkedTask() {
        XCTAssertTrue(page.contains("text: t(\"wsTaskLink\") + \" · \" + String(row.taskID)"),
                      "the inbox must show which task an approval belongs to")
    }

    func testWaitingWorkflowRunsOfferBothTheJumpAndTheFailureTrail() {
        XCTAssertTrue(page.contains("if (!approvalID && step && step.approvalRequestID) { approvalID = String(step.approvalRequestID); }"),
                      "the run row must find the parked step's approval id")
        XCTAssertTrue(page.contains("onclick: \"PPX.wfApprove(this)\""),
                      "the workflow table action must route through the same PPX surface as its siblings")
        XCTAssertTrue(page.contains("wfApprove: function (button) {"),
                      "PPX.wfApprove must read the data-approval attribute")
        XCTAssertTrue(page.contains("text: t(\"wfFailure\") + \" · \" + String(run.failureReason)"),
                      "a failed run must state its own failure reason")
        XCTAssertTrue(page.contains("text: String(step.stepID || \"\") + \" · \" + String(step.failureReason)"),
                      "per-step failure attribution must be shown under the run")
    }

    func testMutationsRefreshLoadedWorkflowsOnly() {
        XCTAssertTrue(page.contains("if (S.wfReport) { fetchWorkflows(true); }"),
                      "a decision can release a parked workflow run; the loaded runs panel must follow")
    }

    func testNewKeysExistInTheBaseTableAndEveryCatalog() {
        XCTAssertTrue(page.contains("wfGoApprove: { zh: \"去审批\", en: \"Go approve\" },"))
        XCTAssertTrue(page.contains("wfApprovalGone: { zh: \"该审批已不在待审批列表中\", en: \"That approval is no longer pending\" },"))
        XCTAssertTrue(page.contains("wfFailure: { zh: \"失败原因\", en: \"Failure\" },"))
        XCTAssertTrue(page.contains("wsTaskLink: { zh: \"关联任务\", en: \"Linked task\" },"))
        XCTAssertTrue(page.contains("wfGoApprove:\"Ir aprovar\""), "pt-BR catalog row missing")
        XCTAssertTrue(page.contains("wfGoApprove:\"승인하러 가기\""), "ko catalog row missing")
        XCTAssertTrue(page.contains("wfGoApprove:\"الانتقال إلى الموافقة\""), "ar catalog row missing")
        XCTAssertTrue(page.contains("wfApprovalGone:\"Essa aprovação não está mais pendente\""))
        XCTAssertTrue(page.contains("wfApprovalGone:\"해당 승인은 더 이상 대기 중이 아닙니다\""))
        XCTAssertTrue(page.contains("wfApprovalGone:\"لم يعد طلب الموافقة هذا بانتظار القرار\""))
        XCTAssertTrue(page.contains("wfFailure:\"Falha\""))
        XCTAssertTrue(page.contains("wfFailure:\"실패 원인\""))
        XCTAssertTrue(page.contains("wfFailure:\"سبب الفشل\""))
        XCTAssertTrue(page.contains("wsTaskLink:\"Tarefa vinculada\""))
        XCTAssertTrue(page.contains("wsTaskLink:\"연결된 작업\""))
        XCTAssertTrue(page.contains("wsTaskLink:\"المهمة المرتبطة\""))
    }
}
