import XCTest
import Darwin
@testable import PopopxMacNode

/// P0-01/P0-02: the lease ledger is a security ledger, so these tests attack
/// the disk side — a write that fails, a file that is garbage, a second writer
/// that never saw the revocation, a symlink planted over the path — and the
/// lifecycle side: freeze, resume, renew, audit, versions.
final class AgentLeasePersistenceTests: XCTestCase {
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
            .appendingPathComponent("ppx-lease-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // 2027-01-15T08:00:00Z — inside every TTL used below.
        clock = LeaseClock(Date(timeIntervalSince1970: 1_800_000_000))
    }

    override func tearDownWithError() throws {
        if let base {
            let ledgerDir = base.appendingPathComponent("ledger").path
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: ledgerDir)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
            try? FileManager.default.removeItem(at: base)
        }
    }

    private var ledgerURL: URL { base.appendingPathComponent("ledger/agent-leases.json") }

    private func makeManager(at url: URL? = nil) -> AgentLeaseManager {
        let clock = self.clock!
        return AgentLeaseManager(
            ledgerURL: url ?? ledgerURL,
            now: { clock.now }
        )
    }

    private func assertPersistenceFailure(
        _ body: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("the operation should have thrown a persistence failure", file: file, line: line)
        } catch let error as AgentLeaseError {
            guard case .persistenceFailed = error else {
                return XCTFail("unexpected error \(error)", file: file, line: line)
            }
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: Revocation durability

    func testRevokeIsPersistedBeforeItReportsSuccessAndSurvivesARestart() async throws {
        let manager = makeManager()
        let issued = try await manager.issue(
            label: "OpenClaw", ttlSeconds: 86_400, allowedEngines: ["edge_compute_mesh"]
        )
        let revoked = try await manager.revoke(id: issued.lease.id)
        XCTAssertEqual(revoked?.state, "revoked")

        // A fresh manager is a restart: the revocation must be on disk.
        let reopened = makeManager()
        do {
            _ = try await reopened.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("a revoked lease must not come back to life after a restart")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }
        let snapshot = await reopened.snapshot()
        XCTAssertEqual(snapshot.leases.first?.state, "revoked")
        XCTAssertEqual(snapshot.activeCount, 0)
    }

    // MARK: Write failures

    func testIssueFailsWhenTheLedgerDirectoryCannotBeCreated() async throws {
        let blocker = base.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blocker)
        let manager = makeManager(at: blocker.appendingPathComponent("agent-leases.json"))

        await assertPersistenceFailure {
            _ = try await manager.issue(label: "Nope", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        }
        // The token was never handed out and no lease exists anywhere.
        let snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.leases.count, 0)
        XCTAssertFalse(snapshot.persistenceHealthy)
        XCTAssertNotNil(snapshot.ledgerWarning)

        let control = await manager.control(AgentLeaseControlRequest(
            verb: "issue", label: "Nope", ttlSeconds: 3_600, engines: ["shadow_cos"]
        ))
        XCTAssertFalse(control.ok)
        XCTAssertNil(control.token)
    }

    func testIssueFailsWhenTheLedgerFileCannotBeWritten() async throws {
        try XCTSkipIf(geteuid() == 0, "immutability flags do not bind root")
        let manager = makeManager()
        _ = try await manager.issue(label: "First", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])

        // UF_IMMUTABLE on the directory is a genuine kernel-level refusal:
        // neither the lock file, the temp file nor the chmod can succeed.
        let directory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: directory.path) }

        await assertPersistenceFailure {
            _ = try await manager.issue(label: "Second", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        }
        let snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.leases.count, 1, "a failed write must not mint a lease in memory either")
        XCTAssertFalse(snapshot.persistenceHealthy)
    }

    func testRevokeThatCannotBePersistedThrowsButStaysRevokedInProcessAndFlushesLater() async throws {
        try XCTSkipIf(geteuid() == 0, "immutability flags do not bind root")
        let manager = makeManager()
        let issued = try await manager.issue(label: "Flaky", ttlSeconds: 86_400, allowedEngines: ["edge_compute_mesh"])

        let directory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: directory.path)

        await assertPersistenceFailure {
            _ = try await manager.revoke(id: issued.lease.id)
        }
        // Fail closed: the restriction is live inside this process.
        do {
            _ = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("the in-process revocation must be effective immediately")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }
        let degraded = await manager.snapshot()
        XCTAssertFalse(degraded.persistenceHealthy)
        XCTAssertNotNil(degraded.ledgerWarning)

        // The operator fixes the disk; the next successful mutation carries
        // the revocation to the ledger.
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: directory.path)
        _ = try await manager.issue(label: "After repair", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])

        let reopened = makeManager()
        do {
            _ = try await reopened.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("the flushed revocation must survive a restart")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }
        let healed = await reopened.snapshot()
        XCTAssertTrue(healed.persistenceHealthy)
    }

    func testInjectedStoreFailureIsReportedNotSwallowed() async throws {
        let store = InMemoryAgentLeaseLedger()
        let clock = self.clock!
        let manager = AgentLeaseManager(ledger: store, now: { clock.now })

        store.saveError = .permissionFailed("injected permission failure")
        await assertPersistenceFailure {
            _ = try await manager.issue(label: "Nope", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        }
        var snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.leases.count, 0)
        XCTAssertFalse(snapshot.persistenceHealthy)
        XCTAssertTrue(snapshot.ledgerWarning?.contains("injected") ?? false)

        store.saveError = nil
        let issued = try await manager.issue(label: "OK", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        snapshot = await manager.snapshot()
        XCTAssertTrue(snapshot.persistenceHealthy)
        XCTAssertEqual(snapshot.leases.count, 1)

        store.saveError = .writeFailed("injected write failure")
        await assertPersistenceFailure {
            _ = try await manager.revoke(id: issued.lease.id)
        }
        snapshot = await manager.snapshot()
        XCTAssertEqual(snapshot.leases.first?.state, "revoked", "in-memory revocation applies even when the write fails")
    }

    // MARK: Corruption and schema

    func testCorruptLedgerIsQuarantinedNotDeleted() async throws {
        let directory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let garbage = Data("{ this is not a lease ledger".utf8)
        try garbage.write(to: ledgerURL)

        let manager = makeManager()
        let snapshot = await manager.snapshot()
        XCTAssertNotNil(snapshot.ledgerWarning)
        XCTAssertTrue(snapshot.persistenceHealthy, "a quarantined ledger is recoverable, not read-only")

        let quarantined = try FileManager.default
            .contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains(".corrupt-") }
        XCTAssertEqual(quarantined.count, 1, "the unreadable bytes must be preserved")
        let preserved = try Data(contentsOf: directory.appendingPathComponent(quarantined[0]))
        XCTAssertEqual(preserved, garbage)

        // The store is usable again: a fresh issue lands on a new ledger.
        let issued = try await manager.issue(label: "Fresh", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        XCTAssertTrue(try String(contentsOf: ledgerURL, encoding: .utf8).contains("schema_version"))
        XCTAssertEqual(issued.lease.state, "active")
    }

    func testLegacyBareArrayLedgerStillLoads() async throws {
        let directory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let token = "ppxlease-legacy-fixture-token"
        let hash = Digest.sha256Hex(Data(token.utf8))
        let legacy = """
        [
          {
            "id": "lease-legacy1",
            "label": "Legacy host",
            "engines": ["edge_compute_mesh"],
            "createdAt": "2027-01-01T00:00:00Z",
            "expiresAt": "2027-02-01T00:00:00Z",
            "useCount": 3,
            "tokenFingerprint": "001122334455",
            "tokenHash": "\(hash)"
          }
        ]
        """
        try Data(legacy.utf8).write(to: ledgerURL)

        let manager = makeManager()
        let row = try await manager.authorize(token: token, engine: .edgeComputeMesh)
        XCTAssertEqual(row.id, "lease-legacy1")
        XCTAssertEqual(row.useCount, 4)
        XCTAssertEqual(row.version, 1, "a legacy record starts at version 1")
        XCTAssertEqual(row.source, "legacy")

        let reopened = makeManager()
        let snapshot = await reopened.snapshot()
        XCTAssertEqual(snapshot.leases.first?.id, "lease-legacy1")
        XCTAssertEqual(snapshot.leases.first?.useCount, 4, "the migrated usage count is durable")
        XCTAssertNil(snapshot.ledgerWarning)
    }

    func testNewerSchemaIsNeverOverwritten() async throws {
        let directory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let future = Data(#"{"schema_version": 3, "records": []}"#.utf8)
        try future.write(to: ledgerURL)

        let manager = makeManager()
        let snapshot = await manager.snapshot()
        XCTAssertFalse(snapshot.persistenceHealthy)
        XCTAssertTrue(snapshot.ledgerWarning?.contains("schema") ?? false)

        await assertPersistenceFailure {
            _ = try await manager.issue(label: "Nope", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        }
        XCTAssertEqual(try Data(contentsOf: ledgerURL), future, "a newer binary's data must never be clobbered")
    }

    func testSymlinkedLedgerPathIsRefused() async throws {
        let target = base.appendingPathComponent("elsewhere.json")
        try Data("real data".utf8).write(to: target)
        let directory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: ledgerURL, withDestinationURL: target)

        let manager = makeManager()
        let snapshot = await manager.snapshot()
        XCTAssertFalse(snapshot.persistenceHealthy)
        XCTAssertNotNil(snapshot.ledgerWarning)

        await assertPersistenceFailure {
            _ = try await manager.issue(label: "Nope", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("real data".utf8), "the link target must never be written through")
    }

    // MARK: Concurrency

    func testAStaleSecondWriterCannotClobberARevocation() async throws {
        let first = makeManager()
        let stale = makeManager() // loaded before anything was issued

        let issued = try await first.issue(label: "One", ttlSeconds: 86_400, allowedEngines: ["edge_compute_mesh"])
        try await first.revoke(id: issued.lease.id)

        // The stale writer never saw the revocation; its write merges the disk
        // state first, so the revocation must survive.
        _ = try await stale.issue(label: "Two", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])

        let reopened = makeManager()
        let snapshot = await reopened.snapshot()
        XCTAssertEqual(snapshot.leases.count, 2, "both writers' records exist")
        let victim = snapshot.leases.first { $0.id == issued.lease.id }
        XCTAssertEqual(victim?.state, "revoked")
        do {
            _ = try await reopened.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("a merged write must not resurrect a revoked lease")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    // MARK: Strict permissions

    func testLedgerFileAndDirectoryPermissionsAreStrict() async throws {
        let manager = makeManager()
        _ = try await manager.issue(label: "Perms", ttlSeconds: 3_600, allowedEngines: ["shadow_cos"])

        let fileAttributes = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)
        let fileMode = (fileAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(fileMode & 0o777, 0o600, "the ledger holds token hashes; 0600 only")

        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: ledgerURL.deletingLastPathComponent().path
        )
        let directoryMode = (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(directoryMode & 0o777, 0o700, "the ledger directory is owner-only")
    }

    // MARK: Lifecycle — freeze / resume / renew / audit

    func testFreezeRefusesCallsAndResumeRestoresThem() async throws {
        let manager = makeManager()
        let issued = try await manager.issue(label: "Freezer", ttlSeconds: 86_400, allowedEngines: ["edge_compute_mesh"])

        let frozen = try await manager.freeze(id: issued.lease.id)
        XCTAssertEqual(frozen?.state, "frozen")
        do {
            _ = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
            XCTFail("a frozen lease must refuse calls")
        } catch let error as AgentLeaseError {
            guard case .frozen = error else { return XCTFail("unexpected error \(error)") }
        }

        let resumed = try await manager.resume(id: issued.lease.id)
        XCTAssertEqual(resumed?.state, "active")
        let row = try await manager.authorize(token: issued.token, engine: .edgeComputeMesh)
        XCTAssertEqual(row.state, "active")

        // Freeze survives a restart; a resumed lease keeps working.
        try await manager.freeze(id: issued.lease.id)
        let reopened = makeManager()
        let snapshot = await reopened.snapshot()
        XCTAssertEqual(snapshot.leases.first?.state, "frozen")
    }

    func testRenewExtendsExpiryAndBumpsTheRecordVersion() async throws {
        let manager = makeManager()
        let issued = try await manager.issue(label: "Renewer", ttlSeconds: 3_600, allowedEngines: ["edge_compute_mesh"])
        XCTAssertEqual(issued.lease.version, 1)

        clock.advance(3_000)
        let renewed = try await manager.renew(id: issued.lease.id, ttlSeconds: 7_200)
        XCTAssertEqual(renewed?.version, 2)
        XCTAssertEqual(
            renewed?.expiresAt,
            clock.now.addingTimeInterval(7_200),
            "renewal measures the new TTL from now"
        )
        XCTAssertNotNil(renewed?.renewedAt)

        try await manager.revoke(id: issued.lease.id)
        do {
            _ = try await manager.renew(id: issued.lease.id, ttlSeconds: 3_600)
            XCTFail("a revoked lease must not be renewable")
        } catch let error as AgentLeaseError {
            guard case .revoked = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    func testLifecycleAuditIsPersistedAndSurvivesRestart() async throws {
        let manager = makeManager()
        let issued = try await manager.issue(
            label: "Audited", ttlSeconds: 86_400, allowedEngines: ["shadow_cos"], source: "phone"
        )
        try await manager.freeze(id: issued.lease.id)
        try await manager.resume(id: issued.lease.id)
        try await manager.revoke(id: issued.lease.id)

        // A refused call is audited in memory (never a disk write per attempt).
        do {
            _ = try await manager.authorize(token: issued.token, engine: .shadowCos)
        } catch {}

        let reopened = makeManager()
        let snapshot = await reopened.snapshot()
        let verbs = snapshot.audit.map(\.verb)
        XCTAssertTrue(verbs.contains("issue"))
        XCTAssertTrue(verbs.contains("freeze"))
        XCTAssertTrue(verbs.contains("resume"))
        XCTAssertTrue(verbs.contains("revoke"))
        let issueEvent = snapshot.audit.first { $0.verb == "issue" }
        XCTAssertEqual(issueEvent?.source, "phone")
        XCTAssertEqual(snapshot.leases.first?.source, "phone", "the issuing surface is recorded as audit metadata")
        XCTAssertFalse(
            snapshot.audit.contains { $0.detail.contains(issued.token) },
            "audit detail must never carry the plaintext token"
        )
    }
}
