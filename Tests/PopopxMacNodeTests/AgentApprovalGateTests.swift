import XCTest
@testable import PopopxMacNode

/// P2-03: the approval gate binds one canonical request and re-checks live
/// state at redemption. Every refusal below is produced by the real gate.
final class AgentApprovalGateTests: XCTestCase {
    private func makeGate(clock: TestClock? = nil) -> (AgentApprovalGate, TestClock) {
        let clock = clock ?? TestClock(Date())
        let gate = AgentApprovalGate(now: { clock.now })
        return (gate, clock)
    }

    private func makeRequest(
        id: String = "req-1",
        expiresIn: TimeInterval = 300,
        now: Date = Date()
    ) -> AgentApprovalRequest {
        AgentApprovalRequest(
            id: id,
            agentID: "agent.alpha",
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            toolID: "engine.mail.send",
            engine: EngineKind.shadowCos.rawValue,
            parameterDigest: "digest-params",
            capabilityVersion: 3,
            risk: .sensitive,
            sideEffect: .email,
            requestedAt: now,
            expiresAt: now.addingTimeInterval(expiresIn),
            reason: "sending mail"
        )
    }

    private func matchingContext(
        parameterDigest: String = "digest-params",
        capabilityVersion: Int = 3,
        agentActive: Bool = true,
        leaseActive: Bool = true
    ) -> AgentApprovalContext {
        AgentApprovalContext(
            agentID: "agent.alpha",
            agentActive: agentActive,
            deviceFingerprint: "device-aaa",
            leaseID: "lease-1",
            leaseActive: leaseActive,
            toolID: "engine.mail.send",
            engine: EngineKind.shadowCos.rawValue,
            parameterDigest: parameterDigest,
            capabilityVersion: capabilityVersion,
            risk: .sensitive,
            externalSideEffect: .email
        )
    }

    // MARK: - Policy

    func testPolicyResolvesFromServerFacts() {
        let resolver = AgentApprovalPolicyResolver(denyListedTools: ["engine.tool.denied"])
        let base = matchingContext()

        var readOnly = base
        readOnly.risk = .readOnly
        readOnly.externalSideEffect = .none
        XCTAssertEqual(resolver.resolve(readOnly), .autoAllow)

        let sensitive = base
        XCTAssertEqual(resolver.resolve(sensitive), .userApproval, "sensitive risk asks the owner")

        var sideEffect = base
        sideEffect.risk = .readOnly
        sideEffect.externalSideEffect = .webhook
        XCTAssertEqual(resolver.resolve(sideEffect), .userApproval, "unsafe side effects ask the owner even at low risk")

        var inactiveLease = base
        inactiveLease.leaseActive = false
        XCTAssertEqual(resolver.resolve(inactiveLease), .explicitDeny)

        var inactiveAgent = base
        inactiveAgent.agentActive = false
        XCTAssertEqual(resolver.resolve(inactiveAgent), .explicitDeny)

        var denyListed = base
        denyListed.toolID = "engine.tool.denied"
        XCTAssertEqual(resolver.resolve(denyListed), .explicitDeny)
    }

    // MARK: - Lifecycle

    func testApproveThenRedeemIsOneShot() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(now: clock.now))
        let receipt = try await gate.decide(requestID: "req-1", verb: "approved")
        XCTAssertNotNil(receipt)
        let stored = await gate.receipt(forRequest: "req-1")
        XCTAssertEqual(stored?.id, receipt?.id)

        try await gate.redeem(requestID: "req-1", context: matchingContext())

        do {
            try await gate.redeem(requestID: "req-1", context: matchingContext())
            XCTFail("a receipt is one-shot")
        } catch let error as AgentApprovalError {
            guard case .alreadyUsed = error else {
                return XCTFail("expected alreadyUsed, got \(error)")
            }
        }
    }

    func testDeniedApprovalCannotBeRedeemed() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(now: clock.now))
        let receipt = try await gate.decide(requestID: "req-1", verb: "denied")
        XCTAssertNil(receipt, "a denial mints no receipt")
        do {
            try await gate.redeem(requestID: "req-1", context: matchingContext())
            XCTFail("a denied request must not execute")
        } catch let error as AgentApprovalError {
            guard case .denied = error else {
                return XCTFail("expected denied, got \(error)")
            }
        }
    }

    func testExpiredApprovalsAreRefusedAtDecisionAndRedemption() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(expiresIn: 60, now: clock.now))
        _ = try await gate.decide(requestID: "req-1", verb: "approved")

        clock.now = clock.now.addingTimeInterval(61)
        do {
            try await gate.redeem(requestID: "req-1", context: matchingContext())
            XCTFail("an expired approval must not execute")
        } catch let error as AgentApprovalError {
            guard case .expired = error else {
                return XCTFail("expected expired, got \(error)")
            }
        }

        try await gate.propose(makeRequest(id: "req-2", expiresIn: 10, now: clock.now))
        clock.now = clock.now.addingTimeInterval(11)
        do {
            _ = try await gate.decide(requestID: "req-2", verb: "approved")
            XCTFail("deciding after expiry must refuse")
        } catch let error as AgentApprovalError {
            guard case .expired = error else {
                return XCTFail("expected expired, got \(error)")
            }
        }
    }

    func testReplayAfterRedemptionIsRefusedAndAudited() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(now: clock.now))
        _ = try await gate.decide(requestID: "req-1", verb: "approved")
        try await gate.redeem(requestID: "req-1", context: matchingContext())
        do {
            try await gate.redeem(requestID: "req-1", context: matchingContext())
            XCTFail("replay must be refused")
        } catch {
            // alreadyUsed asserted in the one-shot test; here only the audit.
        }
        let audit = await gate.auditEvents(limit: 10)
        XCTAssertTrue(audit.contains { $0.verb == "redeem" && $0.outcome == "refused" })
        XCTAssertTrue(audit.contains { $0.verb == "redeem" && $0.outcome == "ok" })
    }

    // MARK: - Binding

    func testParameterSubstitutionIsRefused() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(now: clock.now))
        _ = try await gate.decide(requestID: "req-1", verb: "approved")
        do {
            try await gate.redeem(
                requestID: "req-1",
                context: matchingContext(parameterDigest: "other-params")
            )
            XCTFail("a substituted payload must not execute")
        } catch let error as AgentApprovalError {
            guard case .parameterSubstitution = error else {
                return XCTFail("expected parameterSubstitution, got \(error)")
            }
        }
        // The failed redemption must not have burned the approval.
        try await gate.redeem(requestID: "req-1", context: matchingContext())
    }

    func testBindingFieldMoveIsRefused() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(now: clock.now))
        _ = try await gate.decide(requestID: "req-1", verb: "approved")

        var moved = matchingContext()
        moved.toolID = "engine.shadow_cos.briefing"
        do {
            try await gate.redeem(requestID: "req-1", context: moved)
            XCTFail("a different tool under the same approval must not execute")
        } catch let error as AgentApprovalError {
            guard case .bindingMismatch = error else {
                return XCTFail("expected bindingMismatch, got \(error)")
            }
        }
    }

    func testCapabilityChangeInvalidatesApproval() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(now: clock.now))
        _ = try await gate.decide(requestID: "req-1", verb: "approved")
        do {
            try await gate.redeem(
                requestID: "req-1",
                context: matchingContext(capabilityVersion: 4)
            )
            XCTFail("a capability change must invalidate the approval")
        } catch let error as AgentApprovalError {
            XCTAssertEqual(error, .capabilityChanged(bound: 3, current: 4))
        }
    }

    func testRevokedAgentOrLeaseAtRedemptionIsRefused() async throws {
        let (gate, clock) = makeGate()
        try await gate.propose(makeRequest(id: "req-1", now: clock.now))
        _ = try await gate.decide(requestID: "req-1", verb: "approved")
        do {
            try await gate.redeem(requestID: "req-1", context: matchingContext(agentActive: false))
            XCTFail("a revoked agent must not execute an approved call")
        } catch let error as AgentApprovalError {
            guard case .revokedAgent = error else {
                return XCTFail("expected revokedAgent, got \(error)")
            }
        }

        try await gate.propose(makeRequest(id: "req-2", now: clock.now))
        _ = try await gate.decide(requestID: "req-2", verb: "approved")
        do {
            try await gate.redeem(requestID: "req-2", context: matchingContext(leaseActive: false))
            XCTFail("an inactive lease must not execute an approved call")
        } catch let error as AgentApprovalError {
            guard case .leaseInactive = error else {
                return XCTFail("expected leaseInactive, got \(error)")
            }
        }
    }

    func testQueueIsBoundedAndDuplicatesAreRefused() async throws {
        let (gate, clock) = makeGate()
        for index in 0..<AgentApprovalGate.pendingLimit {
            try await gate.propose(makeRequest(id: "req-\(index)", now: clock.now))
        }
        do {
            try await gate.propose(makeRequest(id: "req-overflow", now: clock.now))
            XCTFail("the pending queue is bounded")
        } catch let error as AgentApprovalError {
            XCTAssertEqual(error, .queueFull)
        }

        let pending = await gate.pending()
        XCTAssertEqual(pending.count, AgentApprovalGate.pendingLimit)
        do {
            try await gate.propose(makeRequest(id: "req-0", now: clock.now))
            XCTFail("a duplicate request id must be refused")
        } catch let error as AgentApprovalError {
            guard case .duplicateRequest = error else {
                return XCTFail("expected duplicateRequest, got \(error)")
            }
        }
    }
}
