import XCTest
import Darwin
@testable import PopopxMacNode

/// The compute subsystem is a policy boundary, so these tests attack it the way
/// a worker or a phone would: wrong tokens, escaped paths, planted symlinks,
/// ceilings, cancellation and the cleanup receipt. The manager tests use only
/// the deterministic file worker and a fake model transport, never a network.
final class ComputeWorkspaceTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-compute-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: Helpers

    private func workspace(
        taskID: String = "task-1",
        retention: ComputeRetentionMode = .zeroRetention,
        permissions: ComputePermissions = .readWrite,
        limits: ComputeResourceLimits = ComputeResourceLimits(profile: .personalNode),
        token: String = "token-secret",
        now: Date = Date()
    ) throws -> ExecutionWorkspace {
        try ExecutionWorkspace(
            taskID: taskID,
            root: base.appendingPathComponent("ws-\(UUID().uuidString)", isDirectory: true),
            retention: retention,
            permissions: permissions,
            limits: limits,
            token: token,
            now: now
        )
    }

    private func manager(
        enabled: Bool = true,
        profile: ComputeProfile = .personalNode,
        retention: ComputeRetentionMode = .zeroRetention,
        allowLocalModel: Bool = true,
        model: (any ComputeModelGenerating)? = nil,
        automation: (any ComputeAutomationExecuting)? = nil,
        onReceipt: @escaping @Sendable (ComputeErasureReceipt) async -> Void = { _ in }
    ) -> ComputeManager {
        ComputeManager(
            dependencies: ComputeDependencies(
                workspacesDirectory: base.appendingPathComponent("workspaces", isDirectory: true),
                ledgerURL: base.appendingPathComponent("ledger/compute.json"),
                signer: ComputeReceiptSigner(key: Data("test-key-0123456789".utf8)),
                model: model,
                automation: automation,
                onReceipt: onReceipt
            ),
            config: ComputeConfig(
                enabled: enabled,
                profile: profile,
                defaultRetention: retention,
                allowLocalModel: allowLocalModel
            )
        )
    }

    private func waitForSnapshot(
        _ manager: ComputeManager,
        timeout: TimeInterval = 5,
        _ predicate: (ComputeSnapshot) -> Bool
    ) async -> ComputeSnapshot? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snap = await manager.snapshot(load: ComputeDependencies.neutralLoad)
            if predicate(snap) { return snap }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return nil
    }

    private func workspaceChildren() -> [String] {
        let dir = base.appendingPathComponent("workspaces", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    private func error<T>(
        _ operation: @autoclosure () async throws -> T
    ) async -> ComputeError? {
        do {
            _ = try await operation()
            return nil
        } catch let error as ComputeError {
            return error
        } catch {
            return nil
        }
    }

    // MARK: Workspace isolation

    func testWorkspaceRefusesUnsafeTaskID() async throws {
        XCTAssertThrowsError(try workspace(taskID: "../escape")) { error in
            XCTAssertEqual(error as? ComputeError, .invalidTaskID)
        }
        let good = try workspace(taskID: "task.ok-1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: good.root.path))
        let permissions = try FileManager.default.attributesOfItem(atPath: good.root.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o700)
    }

    func testSeedAndReadRoundTrip() async throws {
        let ws = try workspace()
        try await ws.seed([ComputeSeedFile(name: "input.txt", text: "hello")], token: "token-secret")
        let text = try await ws.read("input.txt", token: "token-secret")
        XCTAssertEqual(text, "hello")
        let listing = try await ws.list(token: "token-secret")
        XCTAssertEqual(listing["input.txt"], 5)
        let usage = await ws.usage()
        XCTAssertEqual(usage.files, 1)
        XCTAssertEqual(usage.bytes, 5)
        XCTAssertFalse(usage.revoked)
    }

    func testWrongTokenIsRefused() async throws {
        let ws = try workspace()
        try await ws.seed([ComputeSeedFile(name: "a.txt", text: "x")], token: "token-secret")
        let failure = await error(try await ws.read("a.txt", token: "not-the-token"))
        XCTAssertEqual(failure, .tokenInvalid)
    }

    func testExpiredTokenIsRefused() async throws {
        let limits = ComputeResourceLimits(profile: .personalNode)
        let ws = try workspace(
            limits: limits,
            token: "old-token",
            now: Date().addingTimeInterval(-TimeInterval(limits.tokenLifetimeSeconds) - 60)
        )
        let failure = await error(try await ws.read("a.txt", token: "old-token"))
        XCTAssertEqual(failure, .tokenExpired)
    }

    func testRevokedTokenIsRefusedImmediately() async throws {
        let ws = try workspace()
        await ws.revoke()
        let revoked = await ws.isRevoked()
        XCTAssertTrue(revoked)
        let failure = await error(try await ws.read("a.txt", token: "token-secret"))
        XCTAssertEqual(failure, .tokenRevoked)
    }

    func testReadOnlyTokenSeedsButCannotWrite() async throws {
        let ws = try workspace(permissions: .readOnly)
        try await ws.seed([ComputeSeedFile(name: "in.txt", text: "input")], token: "token-secret")
        let seeded = try await ws.read("in.txt", token: "token-secret")
        XCTAssertEqual(seeded, "input")
        let failure = await error(try await ws.write("out.txt", text: "no", token: "token-secret"))
        XCTAssertEqual(failure, .permissionDenied("files.write"))
    }

    func testPathJailRefusesEscapesAndControlCharacters() async throws {
        let ws = try workspace()
        for path in ["/etc/passwd", "../escape.txt", "a/../../b.txt", "a\\b.txt", "", "a//b.txt", "a/\u{01}b.txt"] {
            let failure = await error(try await ws.write(path, text: "x", token: "token-secret"))
            XCTAssertEqual(failure, .pathOutsideWorkspace, "path \(path) must be refused")
        }
    }

    func testSeedRefusesPathShapedFileNames() async throws {
        let ws = try workspace()
        let failure = await error(
            try await ws.seed([ComputeSeedFile(name: "a/b.txt", text: "x")], token: "token-secret")
        )
        XCTAssertEqual(failure, .unsafeFileName("a/b.txt"))
    }

    func testSymlinkComponentIsRefusedAndTargetIsUntouched() async throws {
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secret = outside.appendingPathComponent("secret.txt")
        try "private".write(to: secret, atomically: true, encoding: .utf8)

        let ws = try workspace()
        let link = ws.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let failure = await error(try await ws.write("link/secret.txt", text: "overwritten", token: "token-secret"))
        XCTAssertEqual(failure, .symlinkRefused)
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "private")
    }

    func testFileCountCeilingIsEnforced() async throws {
        var limits = ComputeResourceLimits(profile: .personalNode)
        limits.workspaceFileLimit = 2
        let ws = try workspace(limits: limits)
        try await ws.seed(
            [ComputeSeedFile(name: "a.txt", text: "a"), ComputeSeedFile(name: "b.txt", text: "b")],
            token: "token-secret"
        )
        let failure = await error(try await ws.write("c.txt", text: "c", token: "token-secret"))
        XCTAssertEqual(failure, .fileLimitExceeded)
    }

    func testWorkspaceByteCeilingIsEnforced() async throws {
        var limits = ComputeResourceLimits(profile: .personalNode)
        limits.workspaceByteLimit = 8
        let ws = try workspace(limits: limits)
        try await ws.seed([ComputeSeedFile(name: "a.txt", text: "1234")], token: "token-secret")
        let failure = await error(try await ws.write("b.txt", text: "56789", token: "token-secret"))
        XCTAssertEqual(failure, .workspaceLimitExceeded)
    }

    func testPerFileCeilingIsEnforced() async throws {
        var limits = ComputeResourceLimits(profile: .personalNode)
        limits.fileByteLimit = 4
        let ws = try workspace(limits: limits)
        let failure = await error(try await ws.write("a.txt", text: "12345", token: "token-secret"))
        XCTAssertEqual(failure, .fileTooLarge)
    }

    // MARK: Secure cleanup

    func testZeroRetentionEraseOverwritesAndVerifiesAbsence() throws {
        let root = base.appendingPathComponent("erase", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try "alpha".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "beta!".write(to: root.appendingPathComponent("nested/b.txt"), atomically: true, encoding: .utf8)
        let digestBefore = SecureCleanup.manifestDigest(of: root)
        XCTAssertEqual(digestBefore.count, 64)

        let outcome = SecureCleanup.eraseDirectory(at: root)
        XCTAssertTrue(outcome.removed)
        XCTAssertEqual(outcome.files, 2)
        XCTAssertEqual(outcome.bytes, 10)
        XCTAssertEqual(outcome.mode, .zeroRetention)
        XCTAssertEqual(outcome.digest, digestBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testSessionRemovalKeepsItsOwnMode() throws {
        let root = base.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "x".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let outcome = SecureCleanup.removeDirectory(at: root)
        XCTAssertTrue(outcome.removed)
        XCTAssertEqual(outcome.mode, .session)
        XCTAssertEqual(outcome.files, 1)
    }

    func testAnUnwritableFileIsCountedAsAnOverwriteFailure() throws {
        try XCTSkipIf(geteuid() == 0, "root can write a mode-0400 file")
        let root = base.appendingPathComponent("overwrite-failure", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let secret = root.appendingPathComponent("secret.txt")
        try "secret".write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: secret.path)

        let outcome = SecureCleanup.eraseDirectory(at: root)
        // The unlink only needs the parent directory, so the tree still goes —
        // but the receipt must not pretend the overwrite pass succeeded.
        XCTAssertTrue(outcome.removed)
        XCTAssertEqual(outcome.overwriteFailures, 1, "a refused overwrite must be counted, not swallowed")
        XCTAssertEqual(outcome.removalFailures, 0)
    }

    func testAnUnremovableEntryIsCountedAndRemovedStaysFalse() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores directory write permissions")
        let root = base.appendingPathComponent("removal-failure", isDirectory: true)
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let secret = locked.appendingPathComponent("secret.txt")
        try "secret".write(to: secret, atomically: true, encoding: .utf8)
        // Unlinking the file needs write on `locked`; removing `locked` needs it
        // to be empty. Both fail, so the root cannot disappear.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }

        let outcome = SecureCleanup.eraseDirectory(at: root)
        XCTAssertFalse(outcome.removed, "a surviving file must flip the receipt")
        XCTAssertGreaterThanOrEqual(outcome.removalFailures, 1, "the surviving entry and root are counted")
        XCTAssertEqual(outcome.overwriteFailures, 0, "the overwrite itself still succeeds")
        XCTAssertTrue(SecureCleanup.pathExists(root))
    }

    func testAnUnlistableSubtreeIsDisclosedInTheOutcome() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores directory read permissions")
        let root = base.appendingPathComponent("listing-failure", isDirectory: true)
        let hidden = root.appendingPathComponent("hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try "secret".write(to: hidden.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: hidden.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hidden.path)
            try? FileManager.default.removeItem(at: root)
        }

        let outcome = SecureCleanup.eraseDirectory(at: root)
        XCTAssertEqual(outcome.listingFailures, 1, "an unreadable subtree must be disclosed, not presented as empty")
        XCTAssertEqual(outcome.files, 0, "the walk cannot count what it could not list; the counter says so")
        XCTAssertFalse(outcome.removed, "the unlistable directory cannot be emptied, so the root survives")
        XCTAssertTrue(SecureCleanup.pathExists(root))
    }

    // MARK: Symlink defence

    func testEraseNeverFollowsALinkInsideTheCell() throws {
        // A worker can plant a link in its own workspace; the erase pass must
        // unlink the entry itself and never overwrite or delete its target.
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let hostSecret = outside.appendingPathComponent("host-secret.txt")
        try "host secret".write(to: hostSecret, atomically: true, encoding: .utf8)
        let nested = outside.appendingPathComponent("nested.txt")
        try "nested".write(to: nested, atomically: true, encoding: .utf8)

        let cell = base.appendingPathComponent("cell", isDirectory: true)
        try FileManager.default.createDirectory(at: cell, withIntermediateDirectories: true)
        try "payload".write(to: cell.appendingPathComponent("own.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: cell.appendingPathComponent("leak.txt"), withDestinationURL: hostSecret)
        try FileManager.default.createSymbolicLink(at: cell.appendingPathComponent("leak-dir"), withDestinationURL: outside)

        let outcome = SecureCleanup.eraseDirectory(at: cell)
        XCTAssertTrue(outcome.removed)
        XCTAssertEqual(outcome.files, 1, "a link is never counted or overwritten as a file")
        XCTAssertEqual(outcome.bytes, 7)
        XCTAssertEqual(try Data(contentsOf: hostSecret), Data("host secret".utf8), "the overwrite must not reach through the link")
        XCTAssertEqual(try Data(contentsOf: nested), Data("nested".utf8), "the walk must not descend through the link")
        XCTAssertFalse(SecureCleanup.pathExists(cell))
    }

    func testEraseOfALinkRootRemovesOnlyTheLink() throws {
        let target = base.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try "keep".write(to: target.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
        let link = base.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let outcome = SecureCleanup.eraseDirectory(at: link)
        XCTAssertTrue(outcome.removed)
        XCTAssertEqual(outcome.files, 0, "a linked root is a leaf, not a tree to walk")
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("keep.txt")), Data("keep".utf8))
        XCTAssertFalse(SecureCleanup.pathExists(link))
    }

    func testPathExistsSeesADanglingLink() throws {
        let dangling = base.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(
            at: dangling, withDestinationURL: base.appendingPathComponent("never-created")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: dangling.path), "fileExists follows the link")
        XCTAssertTrue(SecureCleanup.pathExists(dangling), "absence must mean the entry itself is gone")
        try FileManager.default.removeItem(at: dangling)
        XCTAssertFalse(SecureCleanup.pathExists(dangling))
    }

    func testReadRegularFileRefusesLinksAndOversize() throws {
        let target = base.appendingPathComponent("read-target.txt")
        try "hello".write(to: target, atomically: true, encoding: .utf8)
        let link = base.appendingPathComponent("read-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertEqual(SecureCleanup.readRegularFile(at: target, maxBytes: 16), Data("hello".utf8))
        XCTAssertNil(SecureCleanup.readRegularFile(at: link, maxBytes: 16), "a link is refused at open")
        XCTAssertNil(SecureCleanup.readRegularFile(at: target, maxBytes: 2), "a file over the cap is refused")
        XCTAssertNil(SecureCleanup.readRegularFile(at: base.appendingPathComponent("missing.txt"), maxBytes: 16))
    }

    func testManifestDigestIsOrderIndependent() throws {
        let first = base.appendingPathComponent("m1", isDirectory: true)
        let second = base.appendingPathComponent("m2", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try "one".write(to: first.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "two".write(to: first.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "two".write(to: second.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "one".write(to: second.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(SecureCleanup.manifestDigest(of: first), SecureCleanup.manifestDigest(of: second))
        try "three".write(to: second.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        XCTAssertNotEqual(SecureCleanup.manifestDigest(of: first), SecureCleanup.manifestDigest(of: second))
    }

    func testReceiptSignerRejectsATamperedReceipt() {
        let signer = ComputeReceiptSigner(key: Data("key".utf8))
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let receipt = signer.receipt(
            taskID: "task-1", mode: .zeroRetention, digest: String(repeating: "a", count: 64),
            removed: true, issuedAt: at
        )
        XCTAssertEqual(receipt.count, ComputeReceiptSigner.receiptLength)
        XCTAssertTrue(signer.validate(
            receipt, taskID: "task-1", mode: .zeroRetention,
            digest: String(repeating: "a", count: 64), removed: true, issuedAt: at
        ))
        XCTAssertFalse(signer.validate(
            receipt, taskID: "task-2", mode: .zeroRetention,
            digest: String(repeating: "a", count: 64), removed: true, issuedAt: at
        ))
        XCTAssertFalse(signer.validate(
            receipt, taskID: "task-1", mode: .zeroRetention,
            digest: String(repeating: "a", count: 64), removed: false, issuedAt: at
        ))
    }

    // MARK: Manager admission

    func testManagerRefusesEverythingWhileDisabled() async throws {
        let manager = manager(enabled: false)
        let report = await manager.submit(ComputeJobRequest(
            taskID: "off-1",
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "x", files: [ComputeSeedFile(name: "a.txt", text: "a")])
        ))
        XCTAssertFalse(report.ok)
        XCTAssertEqual(report.outcome, "refused")
        XCTAssertTrue(workspaceChildren().isEmpty)
        let probe = await manager.probe()
        XCTAssertFalse(probe.ok)
        let snap = await manager.snapshot(load: ComputeDependencies.neutralLoad)
        XCTAssertFalse(snap.enabled)
        XCTAssertEqual(snap.workers.count, ComputeWorkerKind.allCases.count)
    }

    func testSubmissionRejectsBadRequestsBeforeCreatingADirectory() async throws {
        let manager = manager()
        let duplicate = await manager.submit(ComputeJobRequest(
            taskID: "../escape",
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "x")
        ))
        XCTAssertFalse(duplicate.ok)
        XCTAssertTrue(workspaceChildren().isEmpty)

        let noPermissions = await manager.submit(ComputeJobRequest(
            taskID: "noperm",
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: ComputePermissions(read: false, write: false),
            payload: ComputeJobPayload(prompt: "x")
        ))
        XCTAssertFalse(noPermissions.ok)

        let hugePrompt = String(repeating: "p", count: 8_001)
        let tooLong = await manager.submit(ComputeJobRequest(
            taskID: "toolong",
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: hugePrompt)
        ))
        XCTAssertFalse(tooLong.ok)
        XCTAssertTrue(workspaceChildren().isEmpty)
    }

    // MARK: Manager execution and cleanup

    func testFileJobCompletesAndZeroRetentionErasesTheWorkspace() async throws {
        let receipts = ReceiptBox()
        let manager = manager(onReceipt: { receipt in await receipts.append(receipt) })
        let report = await manager.submit(ComputeJobRequest(
            taskID: "job-1",
            worker: .fileTask,
            retention: .zeroRetention,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "answer", files: [ComputeSeedFile(name: "input.txt", text: "hello")])
        ))
        XCTAssertTrue(report.ok)

        let snap = await waitForSnapshot(manager) { snapshot in
            snapshot.jobs.contains { $0.taskID == "job-1" && $0.status == .completed }
        }
        let card = snap?.jobs.first { $0.taskID == "job-1" }
        XCTAssertEqual(card?.status, ComputeJobStatus.completed)
        XCTAssertEqual(card?.outputs.sorted(), ["answer.txt", "manifest.txt"])
        XCTAssertTrue(workspaceChildren().isEmpty, "the zero-retention workspace must be gone")

        let receipt = snap?.erasures.first { $0.taskID == "job-1" }
        XCTAssertEqual(receipt?.removed, true)
        XCTAssertEqual(receipt?.mode, ComputeRetentionMode.zeroRetention)
        XCTAssertEqual(receipt?.files, 3)
        let signer = ComputeReceiptSigner(key: Data("test-key-0123456789".utf8))
        if let receipt {
            XCTAssertTrue(signer.validate(
                receipt.receipt, taskID: receipt.taskID, mode: receipt.mode,
                digest: receipt.digest, removed: receipt.removed, issuedAt: receipt.issuedAt
            ))
        }
        let delivered = await receipts.count
        XCTAssertEqual(delivered, 1)

        let ledger = base.appendingPathComponent("ledger/compute.json")
        let data = try Data(contentsOf: ledger)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["schema_version"] as? Int, ComputeReceiptLedgerState.currentSchemaVersion)
        let stored = try FileComputeReceiptLedger(url: ledger).load().state.receipts
        XCTAssertEqual(stored.last?.taskID, "job-1")
    }

    func testRetainedJobKeepsAMarkerAndPurgeErasesIt() async throws {
        let manager = manager()
        let report = await manager.submit(ComputeJobRequest(
            taskID: "keep-1",
            worker: .fileTask,
            retention: .retained,
            permissions: .readWrite,
            payload: ComputeJobPayload(prompt: "keep", files: [ComputeSeedFile(name: "in.txt", text: "data")])
        ))
        XCTAssertTrue(report.ok)
        let snap = await waitForSnapshot(manager) { $0.retainedCount == 1 && $0.activeWorkspaces == 0 }
        XCTAssertNotNil(snap)
        XCTAssertEqual(workspaceChildren().count, 1)
        let kept = base.appendingPathComponent("workspaces").appendingPathComponent(workspaceChildren()[0])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: kept.appendingPathComponent(ComputeManager.retainedMarkerName).path
        ))

        let purged = await manager.purge()
        XCTAssertTrue(purged.ok)
        XCTAssertTrue(workspaceChildren().isEmpty)
        let receipt = purged.compute.erasures.first { $0.taskID == "keep-1" && $0.mode == .zeroRetention }
        XCTAssertEqual(receipt?.removed, true)
    }

    func testBootPurgeErasesOrphansButSparesRetainedMarkers() async throws {
        let workspaces = base.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaces, withIntermediateDirectories: true)
        let orphan = workspaces.appendingPathComponent("orphan-1", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try "leftover".write(to: orphan.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let kept = workspaces.appendingPathComponent("kept-1", isDirectory: true)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try "task".write(
            to: kept.appendingPathComponent(ComputeManager.retainedMarkerName),
            atomically: true, encoding: .utf8
        )

        let manager = manager()
        let minted = await manager.start()
        XCTAssertEqual(minted.count, 1)
        XCTAssertEqual(minted.first?.taskID.hasPrefix("orphan-"), true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testTerminateErasesAQueuedWorkspaceImmediately() async throws {
        let manager = manager(model: SlowModel(delay: 1.5))
        for id in ["busy-1", "busy-2", "queued-3"] {
            let report = await manager.submit(ComputeJobRequest(
                taskID: id,
                worker: .localModel,
                retention: .zeroRetention,
                permissions: .readWrite,
                payload: ComputeJobPayload(prompt: "slow")
            ))
            XCTAssertTrue(report.ok)
        }
        let busy = await waitForSnapshot(manager, timeout: 3) {
            $0.activeWorkspaces == 2 && $0.queuedJobs == 1
        }
        XCTAssertNotNil(busy, "two model jobs must occupy both slots and the third must queue")
        XCTAssertEqual(workspaceChildren().count, 3)

        let terminated = await manager.terminate(taskID: "queued-3")
        XCTAssertTrue(terminated.ok)
        XCTAssertEqual(terminated.outcome, ComputeJobStatus.cancelled.rawValue)
        XCTAssertEqual(workspaceChildren().count, 2)

        _ = await manager.terminate(taskID: "busy-1")
        _ = await manager.terminate(taskID: "busy-2")
        let drained = await waitForSnapshot(manager, timeout: 5) { $0.activeWorkspaces == 0 && $0.queuedJobs == 0 }
        XCTAssertNotNil(drained)
        XCTAssertTrue(workspaceChildren().isEmpty)
    }

    func testProbeRunsARealCreateDigestEraseRoundTrip() async throws {
        let manager = manager()
        let report = await manager.probe()
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.outcome, "verified")
        let probe = report.compute.lastProbe
        XCTAssertEqual(probe?.ok, true)
        XCTAssertEqual(probe?.digest.count, 64)
        // 26 B seed + 96 B manifest + 6 B answer, measured at cleanup.
        XCTAssertEqual(probe?.bytes, 128)
        XCTAssertTrue(workspaceChildren().isEmpty)
        XCTAssertEqual(report.compute.erasures.count, 1)
        XCTAssertEqual(report.compute.erasures.first?.removed, true)
    }

    // MARK: Automation worker

    func testAutomationRefusesWriteToolsWithoutInvokingThem() async throws {
        let executor = RecordingAutomation(readOnly: false)
        let worker = AutomationComputeWorker(executor: executor)
        let ws = try workspace()
        let failure = await error(try await worker.run(
            payload: ComputeJobPayload(automationServer: "home", automationTool: "light.turn_on"),
            workspace: ws,
            token: "token-secret"
        ))
        XCTAssertEqual(failure, .automationWriteRefused)
        let calls = await executor.executed
        XCTAssertEqual(calls, 0)
        let listed = try await ws.list(token: "token-secret")
        XCTAssertTrue(listed.isEmpty)
    }

    func testAutomationWritesAReadOnlyResult() async throws {
        let executor = RecordingAutomation(readOnly: true)
        let worker = AutomationComputeWorker(executor: executor)
        let ws = try workspace()
        let outcome = try await worker.run(
            payload: ComputeJobPayload(automationServer: "home", automationTool: "light.status"),
            workspace: ws,
            token: "token-secret"
        )
        XCTAssertEqual(outcome.outputs, ["automation.txt"])
        let recorded = try await ws.read("automation.txt", token: "token-secret")
        XCTAssertEqual(recorded, "tool-result\n")
        let calls = await executor.executed
        XCTAssertEqual(calls, 1)
    }

    func testAutomationRequiresANamedTool() async throws {
        let worker = AutomationComputeWorker(executor: RecordingAutomation(readOnly: true))
        let ws = try workspace()
        let failure = await error(try await worker.run(
            payload: ComputeJobPayload(),
            workspace: ws,
            token: "token-secret"
        ))
        XCTAssertEqual(failure, .automationToolMissing)
    }

    func testSnapshotNamesTheBoundaryAndEveryWorker() async throws {
        let manager = manager(automation: RecordingAutomation(readOnly: true))
        let snap = await manager.snapshot(load: ComputeDependencies.neutralLoad)
        XCTAssertTrue(snap.boundary.contains("127.0.0.1"))
        XCTAssertTrue(snap.boundary.contains("shell"))
        XCTAssertEqual(Set(snap.workers.map(\.kind)), Set(ComputeWorkerKind.allCases))
        XCTAssertEqual(snap.profile, .personalNode)
        XCTAssertEqual(snap.defaultRetention, .zeroRetention)
        XCTAssertEqual(snap.concurrencyLimit, ComputeProfile.personalNode.maximumConcurrentWorkspaces)
    }
}

// MARK: - Fakes

private struct SlowModel: ComputeModelGenerating {
    let delay: TimeInterval

    func generate(model: String, prompt: String, timeout: TimeInterval) async throws -> String {
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        return "slow answer"
    }
}

private actor RecordingAutomation: ComputeAutomationExecuting {
    let readOnly: Bool
    private(set) var executed = 0

    init(readOnly: Bool) {
        self.readOnly = readOnly
    }

    func isReadOnly(server: String, tool: String) async -> Bool { readOnly }

    func execute(server: String, tool: String, arguments: [String: JSONValue]) async throws -> String {
        executed += 1
        return "tool-result"
    }
}

private actor ReceiptBox {
    private(set) var all: [ComputeErasureReceipt] = []
    var count: Int { all.count }
    func append(_ receipt: ComputeErasureReceipt) { all.append(receipt) }
}
