import XCTest
@testable import PopopxMacNode

/// Phase 1(a): rule precedence and the severity fallback. An exact rule always
/// decides; a `"*"` entry in a caller-supplied table is inert, so rule order can
/// never reroute a decision and unknown kinds always reach the severity table —
/// critical blocks, warning/notice alert, info logs. `phantom_sentinel` stays a
/// separate executor: the collector treats its event kinds like any other.
final class SentinelRulePrecedenceTests: XCTestCase {
    private func event(_ kind: String, _ severity: SentinelSeverity) -> SentinelEvent {
        SentinelEvent(at: Date(), kind: kind, severity: severity, subject: "subj", detail: "d")
    }

    private func decide(_ collector: SentinelEventCollector, _ event: SentinelEvent) async throws -> SentinelDecision {
        try await collector.record(event)
    }

    // MARK: Severity fallback for unknown kinds

    func testUnknownCriticalBlocks() async throws {
        let collector = SentinelEventCollector()
        let decision = try await decide(collector, event("novel_attack", .critical))
        XCTAssertEqual(decision.action, .blockOperation)
        XCTAssertEqual(decision.rule, "severity:critical")
    }

    func testUnknownWarningAlerts() async throws {
        let collector = SentinelEventCollector()
        let decision = try await decide(collector, event("novel_warning", .warning))
        XCTAssertEqual(decision.action, .alert)
        XCTAssertEqual(decision.rule, "severity:warning")
    }

    func testUnknownNoticeAlerts() async throws {
        let collector = SentinelEventCollector()
        let decision = try await decide(collector, event("novel_notice", .notice))
        XCTAssertEqual(decision.action, .alert)
        XCTAssertEqual(decision.rule, "severity:notice")
    }

    func testUnknownInfoLogsOnly() async throws {
        let collector = SentinelEventCollector()
        let decision = try await decide(collector, event("novel_info", .info))
        XCTAssertEqual(decision.action, .logOnly)
        XCTAssertEqual(decision.rule, "severity:info")
    }

    // MARK: Exact rules beat severity and order

    func testExactRuleOverridesSeverity() async throws {
        let collector = SentinelEventCollector()
        let decision = try await decide(collector, event("integrity_violation", .info))
        XCTAssertEqual(decision.action, .blockOperation)
        XCTAssertEqual(decision.rule, "integrity_violation")
    }

    func testWildcardRuleNeverPreemptsAnExactRule() async throws {
        let rules = [
            SentinelRule(kind: "*", action: .logOnly, reason: "catch-all first"),
            SentinelRule(kind: "integrity_violation", action: .blockOperation, reason: "exact second")
        ]
        let collector = SentinelEventCollector(rules: rules)
        let decision = try await decide(collector, event("integrity_violation", .critical))
        XCTAssertEqual(decision.action, .blockOperation)
        XCTAssertEqual(decision.rule, "integrity_violation")
    }

    func testWildcardRuleDoesNotCatchUnknownKinds() async throws {
        let rules = [SentinelRule(kind: "*", action: .logOnly, reason: "catch-all")]
        let collector = SentinelEventCollector(rules: rules)
        let decision = try await decide(collector, event("unheard_of", .critical))
        XCTAssertEqual(decision.action, .blockOperation, "unknown critical must still block")
        XCTAssertEqual(decision.rule, "severity:critical")
    }

    func testDuplicateConflictingRulesResolveToTheFirstExactEntry() async throws {
        let rules = [
            SentinelRule(kind: "step_failed", action: .pauseTask, reason: "first"),
            SentinelRule(kind: "step_failed", action: .logOnly, reason: "second")
        ]
        let collector = SentinelEventCollector(rules: rules)
        let decision = try await decide(collector, event("step_failed", .warning))
        XCTAssertEqual(decision.action, .pauseTask)
        XCTAssertEqual(decision.reason, "first")
    }

    // MARK: Standard table health

    func testStandardTableContainsNoWildcardRule() {
        XCTAssertTrue(
            SentinelRule.standard.allSatisfy { $0.kind != "*" },
            "a wildcard in the standard table would shadow the severity fallback"
        )
    }

    // MARK: phantom_sentinel / collector isolation

    func testCollectorDoesNotSpecialCaseEngineLockdownKinds() async throws {
        // The deterministic lockdown executor is `phantom_sentinel`; the
        // collector must treat its event kinds as plain unknown kinds, so the
        // decision comes from the severity table — no engine semantics leak in.
        let collector = SentinelEventCollector()
        let decision = try await decide(collector, event("deterministic_lockdown", .notice))
        XCTAssertEqual(decision.action, .alert)
        XCTAssertEqual(decision.rule, "severity:notice")
    }
}
