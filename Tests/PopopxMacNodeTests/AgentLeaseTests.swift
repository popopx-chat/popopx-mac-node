import XCTest
@testable import PopopxMacNode

/// A scoped lease is a bearer capability, so these tests attack it from every
/// side a hostile Agent Host would: an expired token, an engine outside the
/// allow-list, a revoked token on the very next call, and a ledger that must
/// never learn the plaintext.
final class AgentLeaseTests: XCTestCase {
    private var base: URL!
    private var clock: LeaseClock!

    private final class LeaseClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-leases-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = LeaseClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func manager(at url: URL? = nil) -> AgentLeaseManager {
        let clock = self.clock!
        return AgentLeaseManager(
            ledgerURL: url ?? base.appendingPathComponent("ledger/agent-leases.json"),
            now: { clock.now }
        )
    }

    func testIssueStoresOnlyTheDigestAndReturnsTheTokenOnce() async throws {
        let ledger = base.appendingPathComponent("ledger/agent-leases.json")
        let manager = manager(at: ledger)
        let issued = try await manager.issue(
            label: "OpenClaw desktop",
            ttlSeconds: 3_600,
            allowedEngines: ["edge_compute_mesh", "shadow_cos"]
        )

        XCTAssertTrue(issued.token.hasPrefix(AgentLeaseManager.tokenPrefix))
        XCTAssertGreaterThan(issued.token.count, 32)
        XCTAssertEqual(issued.lease.state, "active")
        XCTAssertEqual(issued.lease.engines, ["edge_compute_mesh", "shadow_cos"])
        XCTAssertEqual(issued.lease.useCount, 0)
        XCTAssertEqual(issued.lease.expiresInSeconds, 3_600)
        XCTAssertFalse(issued.lease.id.isEmpty)

        // The ledger on disk is the attack surface: it must hold the SHA-256
        // digest and never the token itself.
        let raw = try String(contentsOf: ledger, encoding: .utf8)
        XCTAssertFalse(raw.contains(issued.token), "the plaintext token must never reach the disk")
        let expectedDigest = Digest.sha256Hex(Data(issued.token.utf8))
        XCTAssertTrue(raw.contains(expectedDigest), "the ledger stores SHA-256(token)")

        // The console snapshot carries the digest and fingerprint, never the token.
        let snapshot = await manager.snapshot()
        XCTAssertTrue(snapshot.enabled)
        XCTAssertEqual(snapshot.activeCount, 1)
        let encoded = try XCTUnwrap(NodeJSON.encodePretty(snapshot))
        let encodedText = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(encodedText.contains(issued.token))
        XCTAssertFalse(encodedText.contains("tokenHash"))
    }

    func testAuthorizeAcceptsOnlyTheAllowListedEngineAndBumpsUse() async throws {
        let manager = manager()
        let issued = try await manager.issue(
            label: "Linger",
            ttlSeconds: 3_600,
            allowedEngines: ["edge_compute_mesh"]
        )

        let row = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
        XCTAssertEqual(row.useCount, 1)
        XCTAssertNotNil(row.lastUsedAt)

        do {
            _ = try await manager.authorize(token: issued.token, engine: .morningTv)
            XCTFail("an out-of-scope engine must be refused")
        } catch let error as AgentLeaseError {
            guard case let .engineNotAllowed(engine, leaseID) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(engine, "morning_tv")
            XCTAssertEqual(leaseID, issued.lease.id)
        }

        do {
            _ = try await manager.authorize(token: "ppxlease-not-a-real-token", engine: .edgeComputeMesh)
            XCTFail("an unknown token must be refused")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .unknownToken)
        }
        do {
            _ = try await manager.authorize(token: "wrong-prefix-\(issued.token)", engine: .edgeComputeMesh)
            XCTFail("a token without the lease prefix must be refused")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .unknownToken)
        }
    }

    func testExpiryIsMeasuredAgainstTheClock() async throws {
        let manager = manager()
        let issued = try await manager.issue(label: "Short", ttlSeconds: 300, allowedEngines: ["edge_compute_mesh"])
        clock.advance(299)
        let live = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
        XCTAssertEqual(live.state, "active")
        clock.advance(2)
        do {
            _ = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("an expired lease must be refused")
        } catch let error as AgentLeaseError {
            guard case let .expired(at) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertEqual(at, clock.now.addingTimeInterval(-1))
        }
        let snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.leases.first?.state, "expired")
        XCTAssertEqual(snapshot.activeCount, 0)
    }

    func testRevokeIsImmediateAndRevokeAllCountsLiveLeases() async throws {
        let manager = manager()
        let first = try await manager.issue(label: "One", ttlSeconds: 3_600, allowedEngines: ["edge_compute_mesh"])
        _ = try await manager.issue(label: "Two", ttlSeconds: 86_400, allowedEngines: ["shadow_cos"])

        let revoked = try await manager.revoke(id: first.lease.id)
        XCTAssertEqual(revoked?.state, "revoked")
        do {
            _ = try await manager.authorize(token: first.token, engine: .edgeComputeMesh)
            XCTFail("a revoked lease must be dead on the next call")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }

        let count = try await manager.revokeAll()
        XCTAssertEqual(count, 1, "the second lease was the only live one")
        let secondWave = try await manager.revokeAll()
        XCTAssertEqual(secondWave, 0)
        let snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.activeCount, 0)
        XCTAssertEqual(snapshot.leases.filter { $0.state == "revoked" }.count, 2)
    }

    func testIssueRejectsWeakRequests() async throws {
        let manager = manager()
        let cases: [(String, Int, [String])] = [
            ("", 3_600, ["edge_compute_mesh"]),
            (String(repeating: "a", count: 61), 3_600, ["edge_compute_mesh"]),
            ("ok", 299, ["edge_compute_mesh"]),
            ("ok", AgentLeaseManager.maximumTTLSeconds + 1, ["edge_compute_mesh"]),
            ("ok", 3_600, []),
            ("ok", 3_600, ["not_an_engine"]),
        ]
        for (label, ttl, engines) in cases {
            do {
                _ = try await manager.issue(label: label, ttlSeconds: ttl, allowedEngines: engines)
                XCTFail("lease request should have been refused: \(label), \(ttl), \(engines)")
            } catch let error as AgentLeaseError {
                guard case .invalidRequest = error else { return XCTFail("unexpected error \(error)") }
            }
        }
    }

    func testControlReportsTheTokenOnlyOnIssue() async throws {
        let manager = manager()
        let issued = await manager.control(AgentLeaseControlRequest(
            verb: "issue", label: "Console", ttlSeconds: 3_600, engines: ["edge_compute_mesh"]
        ))
        XCTAssertTrue(issued.ok)
        XCTAssertEqual(issued.outcome, "issued")
        XCTAssertNotNil(issued.token)

        let revoked = await manager.control(AgentLeaseControlRequest(verb: "revokeAll"))
        XCTAssertTrue(revoked.ok)
        XCTAssertEqual(revoked.outcome, "revoked")
        XCTAssertNil(revoked.token, "only issue may answer with a plaintext token")

        let unknown = await manager.control(AgentLeaseControlRequest(verb: "frobnicate"))
        XCTAssertFalse(unknown.ok)
        XCTAssertEqual(unknown.outcome, "refused")
    }

    func testTheLedgerSurvivesARestart() async throws {
        let ledger = base.appendingPathComponent("ledger/agent-leases.json")
        let first = try await manager(at: ledger).issue(
            label: "Persisted", ttlSeconds: 86_400, allowedEngines: ["edge_compute_mesh"]
        )
        // A second manager reads the same file: the token still authorizes
        // because the digest — not the token — is what the ledger holds.
        let reopened = manager(at: ledger)
        let row = try await reopened.authorize(token: first.token, engine: .edgeComputeMesh)
        XCTAssertEqual(row.id, first.lease.id)
        XCTAssertEqual(row.useCount, 1)
    }

    // MARK: In-flight revocation

    func testTrackerCancelsOnlyTheRevokedLeasesInvocation() async throws {
        let tracker = AgentLeaseInvocationTracker()
        let flagOne = CancelFlag()
        let flagTwo = CancelFlag()
        let other = CancelFlag()
        await tracker.register(leaseID: "lease-1") { flagOne.flip() }
        await tracker.register(leaseID: "lease-1") { flagTwo.flip() }
        await tracker.register(leaseID: "lease-2") { other.flip() }

        let firstCount = await tracker.inFlightCount(for: "lease-1")
        XCTAssertEqual(firstCount, 2)
        let total = await tracker.totalInFlight
        XCTAssertEqual(total, 3)

        let cancelled = await tracker.cancelAll(for: "lease-1")
        XCTAssertEqual(cancelled, 2, "a revoke signals every in-flight call of that lease")
        XCTAssertTrue(flagOne.cancelled)
        XCTAssertTrue(flagTwo.cancelled)
        XCTAssertFalse(other.cancelled, "another lease's call must survive")

        // Finishing a ticket removes it without signalling anything.
        let spare = CancelFlag()
        let spareTicket = await tracker.register(leaseID: "lease-3") { spare.flip() }
        await tracker.finish(leaseID: "lease-3", ticket: spareTicket)
        let spareCount = await tracker.inFlightCount(for: "lease-3")
        XCTAssertEqual(spareCount, 0)
        XCTAssertFalse(spare.cancelled, "finishing is not cancelling")

        let drained = await tracker.cancelEverything()
        XCTAssertEqual(drained, 1, "only lease-2's call was still live")
        XCTAssertTrue(other.cancelled)
        let emptied = await tracker.totalInFlight
        XCTAssertEqual(emptied, 0)
    }

    func testTrackerCancellationStopsAnActualTask() async throws {
        let tracker = AgentLeaseInvocationTracker()
        let sleeper = Task { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        await tracker.register(leaseID: "lease-live") { sleeper.cancel() }
        let cancelled = await tracker.cancelAll(for: "lease-live")
        XCTAssertEqual(cancelled, 1)
        _ = await sleeper.value
        XCTAssertTrue(sleeper.isCancelled, "the registered closure must reach the running task")
    }

    func testRevokingAfterAuthorizeStopsTheNextDispatch() async throws {
        // The scoped-dispatch contract: authorization is re-read at the seam, so
        // a revoke that lands between admission and dispatch refuses the call.
        let manager = manager()
        let issued = try await manager.issue(
            label: "Race", ttlSeconds: 3_600, allowedEngines: ["edge_compute_mesh"]
        )
        let admitted = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
        XCTAssertEqual(admitted.state, "active")
        _ = try await manager.revoke(id: issued.lease.id)
        do {
            _ = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("the re-check at dispatch must refuse a revoked lease")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else {
                return XCTFail("expected .revoked, got \(error)")
            }
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var cancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func flip() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }
}
