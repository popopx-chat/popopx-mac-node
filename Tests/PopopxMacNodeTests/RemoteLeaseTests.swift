import XCTest
@testable import PopopxMacNode

/// P3-04: the remote lease is the existing bearer lease plus a node scope the
/// target re-checks locally. These tests attack the scope from both ends:
/// local leases presented remotely, wrong pairs, out-of-scope tools, clock
/// skew, and node revocation cascades.
final class RemoteLeaseTests: XCTestCase {
    private var base: URL!
    private var clock: LeaseTestClock!

    private final class LeaseTestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
        func rewind(_ seconds: TimeInterval) { now = now.addingTimeInterval(-seconds) }
    }

    private let sourceNode = "source-node-01"
    private let targetNode = "target-node-02"

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-remote-leases-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        clock = LeaseTestClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeManager(file: String = "leases.json") -> AgentLeaseManager {
        let clock = self.clock!
        return AgentLeaseManager(
            ledgerURL: base.appendingPathComponent(file),
            now: { clock.now }
        )
    }

    private func issueRemote(
        _ manager: AgentLeaseManager,
        ttlSeconds: Int = 3_600,
        tools: [String] = ["terminal"],
        skew: Int = 30
    ) async throws -> AgentLeaseIssue {
        try await manager.issueRemote(
            label: "mesh dispatch",
            ttlSeconds: ttlSeconds,
            allowedEngines: ["edge_compute_mesh"],
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            toolIDs: tools,
            capabilityVersion: 3,
            skewToleranceSeconds: skew
        )
    }

    func testIssueRemotePersistsTheScopeAndNeverTheToken() async throws {
        let ledgerURL = base.appendingPathComponent("leases.json")
        let manager = makeManager()
        let issued = try await issueRemote(manager)

        XCTAssertEqual(issued.lease.remoteScope?.sourceNodeID, sourceNode)
        XCTAssertEqual(issued.lease.remoteScope?.targetNodeID, targetNode)
        XCTAssertEqual(issued.lease.remoteScope?.toolIDs, ["terminal"])
        XCTAssertEqual(issued.lease.remoteScope?.capabilityVersion, 3)
        XCTAssertEqual(issued.lease.remoteScope?.skewToleranceSeconds, 30)

        let raw = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertFalse(raw.contains(issued.token), "the plaintext token must never reach the disk")
        XCTAssertTrue(raw.contains(sourceNode))
        XCTAssertTrue(raw.contains(targetNode))

        let reopened = makeManager()
        let snapshot = await reopened.snapshot()
        let row = try XCTUnwrap(snapshot.leases.first { $0.id == issued.lease.id })
        XCTAssertEqual(row.remoteScope?.toolIDs, ["terminal"], "the scope survives restart")
    }

    func testAuthorizeRemoteAcceptsExactlyTheNamedPairEngineAndTool() async throws {
        let manager = makeManager()
        let issued = try await issueRemote(manager)

        let row = try await manager.authorizeRemote(
            token: issued.token,
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            toolID: "terminal",
            engine: .edgeComputeMesh
        )
        XCTAssertEqual(row.id, issued.lease.id)
        XCTAssertEqual(row.useCount, 1)
    }

    func testLocalLeaseCannotAuthorizeRemoteExecution() async throws {
        let manager = makeManager()
        let local = try await manager.issue(
            label: "console lease",
            ttlSeconds: 3_600,
            allowedEngines: ["edge_compute_mesh"]
        )
        do {
            _ = try await manager.authorizeRemote(
                token: local.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("a lease without a remote scope is not a remote credential")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .remoteScopeRequired(local.lease.id))
        }
        // The same token still works locally: the extension did not widen or
        // narrow the existing authorization path.
        _ = try await manager.authorize(token: local.token, engine: .edgeComputeMesh)
    }

    func testScopeMismatchesAndOutOfScopeToolsAreRefused() async throws {
        let manager = makeManager()
        let issued = try await issueRemote(manager)

        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: "attacker-node-09",
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("another source node must not spend this lease")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .remoteScopeMismatch(field: "sourceNodeID"))
        }

        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: sourceNode,
                targetNodeID: "other-node-07",
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("the lease is bound to its target node")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .remoteScopeMismatch(field: "targetNodeID"))
        }

        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "shell",
                engine: .edgeComputeMesh
            )
            XCTFail("a tool outside the scope must be refused")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .toolNotAllowed(tool: "shell", leaseID: issued.lease.id))
        }

        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .shadowCos
            )
            XCTFail("an engine outside the allow-list must be refused")
        } catch let error as AgentLeaseError {
            XCTAssertEqual(error, .engineNotAllowed(engine: EngineKind.shadowCos.rawValue, leaseID: issued.lease.id))
        }
    }

    func testClockSkewIsToleratedAroundExpiryButBounded() async throws {
        let manager = makeManager()
        let issued = try await issueRemote(manager, ttlSeconds: 300, skew: 30)

        // 10 s past expiry is inside the 30 s grace window.
        clock.advance(310)
        _ = try await manager.authorizeRemote(
            token: issued.token,
            sourceNodeID: sourceNode,
            targetNodeID: targetNode,
            toolID: "terminal",
            engine: .edgeComputeMesh
        )

        // Past expiry + skew the grace ends.
        clock.advance(21)
        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("expiry plus the declared skew bound must refuse")
        } catch let error as AgentLeaseError {
            guard case .expired = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testNotYetValidUnderSkewIsRefusedAndRevocationHasNoGrace() async throws {
        let manager = makeManager()
        let issued = try await issueRemote(manager, ttlSeconds: 3_600, skew: 30)

        // The target's clock runs 60 s behind the issuer's: beyond the bound.
        clock.rewind(60)
        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("a lease that is not yet valid beyond the skew bound must refuse")
        } catch let error as AgentLeaseError {
            guard case .notYetValid = error else { return XCTFail("unexpected error \(error)") }
        }
        clock.advance(60)

        // Revocation refuses immediately — no skew grace applies to it.
        _ = try await manager.revoke(id: issued.lease.id)
        do {
            _ = try await manager.authorizeRemote(
                token: issued.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("a revoked lease must never pass, even inside the skew window")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testRevokeForNodeCascadesToEveryLeaseThatNamesIt() async throws {
        let manager = makeManager()
        let viaTarget = try await issueRemote(manager)
        let viaSource = try await manager.issueRemote(
            label: "reverse dispatch",
            ttlSeconds: 3_600,
            allowedEngines: ["edge_compute_mesh"],
            sourceNodeID: "peer-node-03",
            targetNodeID: sourceNode,
            toolIDs: ["terminal"],
            capabilityVersion: 1
        )
        let local = try await manager.issue(label: "local", ttlSeconds: 3_600, allowedEngines: ["edge_compute_mesh"])

        let revoked = try await manager.revokeForNode(targetNode)
        XCTAssertEqual(revoked, 1, "only the lease naming the revoked node is cascaded")

        let revokedSource = try await manager.revokeForNode("peer-node-03")
        XCTAssertEqual(revokedSource, 1)

        do {
            _ = try await manager.authorizeRemote(
                token: viaTarget.token,
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolID: "terminal",
                engine: .edgeComputeMesh
            )
            XCTFail("a cascaded revocation must refuse the remote token")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }

        // The local lease is untouched by a node cascade.
        _ = try await manager.authorize(token: local.token, engine: .edgeComputeMesh)
    }

    func testIssueRemoteValidatesItsScope() async throws {
        let manager = makeManager()

        do {
            _ = try await manager.issueRemote(
                label: "self pair",
                ttlSeconds: 3_600,
                allowedEngines: ["edge_compute_mesh"],
                sourceNodeID: sourceNode,
                targetNodeID: sourceNode,
                toolIDs: ["terminal"],
                capabilityVersion: 1
            )
            XCTFail("a node cannot issue a remote lease to itself")
        } catch let error as AgentLeaseError {
            guard case .invalidRequest = error else { return XCTFail("unexpected error \(error)") }
        }

        do {
            _ = try await manager.issueRemote(
                label: "bad ids",
                ttlSeconds: 3_600,
                allowedEngines: ["edge_compute_mesh"],
                sourceNodeID: "UPPER NODE",
                targetNodeID: targetNode,
                toolIDs: ["terminal"],
                capabilityVersion: 1
            )
            XCTFail("non-lowercase node ids must be refused")
        } catch let error as AgentLeaseError {
            guard case .invalidRequest = error else { return XCTFail("unexpected error \(error)") }
        }

        do {
            _ = try await manager.issueRemote(
                label: "no tools",
                ttlSeconds: 3_600,
                allowedEngines: ["edge_compute_mesh"],
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolIDs: [],
                capabilityVersion: 1
            )
            XCTFail("a remote lease must allow at least one tool")
        } catch let error as AgentLeaseError {
            guard case .invalidRequest = error else { return XCTFail("unexpected error \(error)") }
        }

        do {
            _ = try await manager.issueRemote(
                label: "excess skew",
                ttlSeconds: 3_600,
                allowedEngines: ["edge_compute_mesh"],
                sourceNodeID: sourceNode,
                targetNodeID: targetNode,
                toolIDs: ["terminal"],
                capabilityVersion: 1,
                skewToleranceSeconds: RemoteLeaseScope.maximumSkewSeconds + 1
            )
            XCTFail("an unbounded skew window must be refused")
        } catch let error as AgentLeaseError {
            guard case .invalidRequest = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testLegacyLedgerWithoutScopeFieldsStillLoads() async throws {
        let ledgerURL = base.appendingPathComponent("leases.json")
        let manager = makeManager()
        _ = try await manager.issue(label: "legacy", ttlSeconds: 3_600, allowedEngines: ["edge_compute_mesh"])

        // A pre-P3 ledger simply has no `remoteScope` key; decoding must keep
        // working, which is what an added optional field with decodeIfPresent
        // guarantees.
        let raw = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("remoteScope"), "local leases persist without the new key")

        let reopened = makeManager()
        let snapshot = await reopened.snapshot()
        XCTAssertEqual(snapshot.leases.count, 1)
        XCTAssertNil(snapshot.leases.first?.remoteScope)
    }
}
