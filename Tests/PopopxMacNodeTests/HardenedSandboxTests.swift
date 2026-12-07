import XCTest
@testable import PopopxMacNode

/// The hardened cell is the boundary between a task's plaintext and the disk.
/// These tests attack it the way the brief does: a second task must not see the
/// first one's directory, the host environment must lose every credential-shaped
/// name, and the terminal path must leave an empty tree and a zeroized key behind
/// a proof that verifies — and stops verifying when a field moves.
final class HardenedSandboxTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ppx-sandbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func sandbox(totalMemoryBytes: Int64 = 64 * 1_073_741_824) -> HardenedSandbox {
        HardenedSandbox(
            root: base.appendingPathComponent("cells", isDirectory: true),
            signer: ZeroResidueProofSigner(key: Data("sandbox-test-key-0123456789abc".utf8)),
            totalMemoryBytes: totalMemoryBytes
        )
    }

    func testEachTaskGetsItsOwn0700CellAndSanitisedEnvironment() async throws {
        let sandbox = sandbox()
        let host = [
            "PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "HOME": "/Users/someone",
            "SSH_AUTH_SOCK": "/tmp/agent.sock",
            "AWS_SECRET_ACCESS_KEY": "secret",
            "OPENAI_API_KEY": "sk-secret",
            "PPX_CONSOLE_TOKEN": "console-secret",
            "POPOPX_OWNER": "owner",
        ]
        let first = try await sandbox.open(taskID: "task-a", profile: .personalNode, hostEnvironment: host)
        _ = try await sandbox.open(taskID: "task-b", profile: .personalNode, hostEnvironment: host)

        XCTAssertEqual(first.environment["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(first.environment["LANG"], "en_US.UTF-8")
        for stripped in ["HOME", "SSH_AUTH_SOCK", "AWS_SECRET_ACCESS_KEY", "OPENAI_API_KEY", "PPX_CONSOLE_TOKEN", "POPOPX_OWNER"] {
            XCTAssertNil(first.environment[stripped], "\(stripped) must never cross into a task")
        }
        XCTAssertEqual(first.keyBits, 256)
        XCTAssertEqual(first.algorithm, EphemeralSealedEnvelope.algorithm)
        XCTAssertEqual(first.keyFingerprint.count, 16)

        let firstLocation = await sandbox.directory(taskID: "task-a")
        let secondLocation = await sandbox.directory(taskID: "task-b")
        let firstDir = try XCTUnwrap(firstLocation)
        let secondDir = try XCTUnwrap(secondLocation)
        XCTAssertNotEqual(firstDir.path, secondDir.path, "each task owns an independent directory")
        for directory in [firstDir, secondDir] {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
            XCTAssertTrue(isDirectory.boolValue)
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(permissions & 0o777, 0o700, "the task cell must be owner-only")
        }

        let envelope = try await sandbox.sealOutput(taskID: "task-a", text: "terminal result")
        XCTAssertEqual(envelope.algorithmName, "AES.GCM.256")
        XCTAssertEqual(envelope.plaintextBytes, "terminal result".utf8.count)
        XCTAssertGreaterThan(envelope.sealedBytes, envelope.plaintextBytes)
        XCTAssertEqual(envelope.digest.count, 64)

        // A task with no cell cannot seal at all.
        do {
            _ = try await sandbox.sealOutput(taskID: "task-missing", text: "x")
            XCTFail("sealing without a cell must throw")
        } catch let error as HardenedSandboxError {
            XCTAssertEqual(error, .unknownTask)
        }
    }

    func testCloseEmptiesTheCellZeroizesTheKeyAndSignsAVerifiableProof() async throws {
        let signer = ZeroResidueProofSigner(key: Data("sandbox-test-key-0123456789abc".utf8))
        let sandbox = HardenedSandbox(
            root: base.appendingPathComponent("cells", isDirectory: true),
            signer: signer,
            totalMemoryBytes: 64 * 1_073_741_824
        )
        let descriptor = try await sandbox.open(taskID: "task-close", profile: .personalNode, hostEnvironment: [:])
        let closeLocation = await sandbox.directory(taskID: "task-close")
        let directory = try XCTUnwrap(closeLocation)
        try Data("payload bytes".utf8).write(to: directory.appendingPathComponent("out.txt"))
        try Data("second".utf8).write(to: directory.appendingPathComponent("second.txt"))

        let closed = await sandbox.close(taskID: "task-close")
        let proof = try XCTUnwrap(closed)
        XCTAssertEqual(proof.schema, ZeroResidueProof.schema)
        XCTAssertEqual(proof.taskID, "task-close")
        XCTAssertEqual(proof.files, 2)
        XCTAssertGreaterThan(proof.bytes, 0)
        XCTAssertEqual(proof.manifestDigest.count, 64)
        XCTAssertEqual(proof.keyFingerprint, descriptor.keyFingerprint)
        XCTAssertTrue(proof.keyZeroized)
        XCTAssertTrue(proof.directoryRemoved)
        XCTAssertTrue(proof.verify(with: signer), "the proof must verify against the signer's key")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "the tree is gone, not merely empty")
        let reopenedDirectory = await sandbox.directory(taskID: "task-close")
        XCTAssertNil(reopenedDirectory)

        // A seal after close is an unknown task, never plaintext on disk.
        do {
            _ = try await sandbox.sealOutput(taskID: "task-close", text: "late")
            XCTFail("a closed cell must not seal")
        } catch let error as HardenedSandboxError {
            XCTAssertEqual(error, .unknownTask)
        }

        // Moving one measured field must break the signature.
        var tampered = proof
        tampered.bytes += 1
        XCTAssertFalse(tampered.verify(with: signer))
        tampered = proof
        tampered.keyZeroized = false
        XCTAssertFalse(tampered.verify(with: signer))
    }

    func testMemoryCircuitBreakerRefusesWhatDoesNotFit() async throws {
        // 4 GiB total: floor 0.4 GiB, so 3.6 GiB is admitted to a task.
        let sandbox = sandbox(totalMemoryBytes: 4 * 1_073_741_824)
        _ = try await sandbox.open(taskID: "task-small", profile: .personalNode, hostEnvironment: [:])

        do {
            _ = try await sandbox.open(taskID: "task-big", profile: .dedicatedWorker, hostEnvironment: [:])
            XCTFail("an 8 GiB cell cannot fit a 4 GiB machine")
        } catch let error as HardenedSandboxError {
            guard case let .memoryCeilingExceeded(required, available) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(required, 8 * 1_073_741_824)
            XCTAssertEqual(available, 4 * 1_073_741_824 - Int64(Double(4 * 1_073_741_824) * 0.10))
        }

        // The same machine with the load filled refuses even the 2 GiB cell.
        do {
            _ = try await sandbox.open(
                taskID: "task-loaded",
                profile: .personalNode,
                hostEnvironment: [:],
                memoryUsedBytes: 4 * 1_073_741_824
            )
            XCTFail("no headroom must refuse the cell")
        } catch HardenedSandboxError.memoryCeilingExceeded {
            // expected
        }
    }

    func testPurgeOrphansErasesLeftoversAndSaysTheKeyIsGone() async throws {
        let sandbox = sandbox()
        let root = base.appendingPathComponent("cells", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let orphan = root.appendingPathComponent("leftover-abc123", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false)
        try Data("stale".utf8).write(to: orphan.appendingPathComponent("stale.bin"))

        let live = try await sandbox.open(taskID: "task-live", profile: .personalNode, hostEnvironment: [:])
        let liveLocation = await sandbox.directory(taskID: "task-live")
        let liveDir = try XCTUnwrap(liveLocation)

        let proofs = await sandbox.purgeOrphans()
        XCTAssertEqual(proofs.count, 1)
        let proof = try XCTUnwrap(proofs.first)
        XCTAssertEqual(proof.keyFingerprint, "", "a key from a dead process cannot be named")
        XCTAssertTrue(proof.keyZeroized)
        XCTAssertTrue(proof.directoryRemoved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveDir.path), "a live cell is never purged")
        let liveDescriptor = await sandbox.descriptor(taskID: "task-live")
        XCTAssertNotNil(liveDescriptor)
        XCTAssertEqual(live.keyFingerprint.count, 16)
    }

    func testPurgeReportsAFailedListingInsteadOfAnEmptySweep() async throws {
        let sandbox = sandbox()
        let root = base.appendingPathComponent("cells", isDirectory: true)

        // No root yet: nothing to purge, and that is not a failure.
        let none = await sandbox.purgeOrphans()
        XCTAssertTrue(none.isEmpty)
        let freshFailure = await sandbox.lastPurgeListingFailure
        XCTAssertNil(freshFailure, "a missing root reads as no orphans, not as a skipped sweep")

        // A root that is a regular file cannot be listed: the boot wipe must
        // say so instead of returning an empty list that reads as clean.
        try Data("not a directory".utf8).write(to: root)
        let failed = await sandbox.purgeOrphans()
        XCTAssertTrue(failed.isEmpty)
        let reported = await sandbox.lastPurgeListingFailure
        XCTAssertNotNil(reported, "an unlistable root must not read as a clean sweep")

        // Once the root is a directory again, the next sweep clears the report.
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recovered = await sandbox.purgeOrphans()
        XCTAssertTrue(recovered.isEmpty)
        let cleared = await sandbox.lastPurgeListingFailure
        XCTAssertNil(cleared, "a successful listing clears the failure")
    }

    func testEnvironmentSanitiserStripsCredentialShapes() {
        let host = [
            "PATH": "/usr/bin",
            "TZ": "Asia/Shanghai",
            "HOME": "/Users/x",
            "KUBECONFIG": "/tmp/kube",
            "GITHUB_TOKEN": "ghp_x",
            "TELEGRAM_BOT_TOKEN": "1:x",
            "DATABASE_URL": "postgres://",
            "HF_TOKEN": "hf_x",
        ]
        let clean = HostEnvironmentSanitiser.sanitised(host)
        XCTAssertEqual(Set(clean.keys), ["PATH", "TZ"])
        let stripped = HostEnvironmentSanitiser.strippedKeys(in: host)
        XCTAssertEqual(stripped, ["DATABASE_URL", "GITHUB_TOKEN", "HF_TOKEN", "HOME", "KUBECONFIG", "TELEGRAM_BOT_TOKEN"])
    }

    func testEphemeralKeyRejectsWrongMaterialAndZeroizesIdempotently() throws {
        XCTAssertThrowsError(try EphemeralTaskKey(random: Data(repeating: 1, count: 16))) { error in
            guard case HardenedSandboxError.invalidKeyMaterial = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        let key = try EphemeralTaskKey()
        XCTAssertFalse(key.isZeroized)
        let sealed = try key.seal(Data("hello".utf8))
        XCTAssertEqual(try key.open(sealed), Data("hello".utf8))
        var tampered = sealed
        tampered.combined[tampered.combined.startIndex] ^= 0xFF
        XCTAssertThrowsError(try key.open(tampered))
        XCTAssertTrue(key.zeroize())
        XCTAssertTrue(key.isZeroized)
        XCTAssertTrue(key.zeroize(), "zeroize is idempotent and reports success both times")
        XCTAssertEqual(key.fingerprint, "", "a zeroized key has nothing left to fingerprint")
        XCTAssertThrowsError(try key.seal(Data("late".utf8)))
    }

    func testCloseErasesASymlinkInsideTheCellWithoutTouchingItsTarget() async throws {
        let signer = ZeroResidueProofSigner(key: Data("sandbox-test-key-0123456789abc".utf8))
        let sandbox = HardenedSandbox(
            root: base.appendingPathComponent("cells", isDirectory: true),
            signer: signer,
            totalMemoryBytes: 64 * 1_073_741_824
        )
        let hostFile = base.appendingPathComponent("host-secret.txt")
        try "do not erase me".write(to: hostFile, atomically: true, encoding: .utf8)
        let hostDirectory = base.appendingPathComponent("host-data", isDirectory: true)
        try FileManager.default.createDirectory(at: hostDirectory, withIntermediateDirectories: true)
        try "keep".write(to: hostDirectory.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)

        _ = try await sandbox.open(taskID: "task-link", profile: .personalNode, hostEnvironment: [:])
        let location = await sandbox.directory(taskID: "task-link")
        let directory = try XCTUnwrap(location)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("escape.txt"), withDestinationURL: hostFile
        )
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("escape-dir"), withDestinationURL: hostDirectory
        )

        let closed = await sandbox.close(taskID: "task-link")
        let proof = try XCTUnwrap(closed)
        XCTAssertTrue(proof.directoryRemoved)
        XCTAssertTrue(proof.verify(with: signer))
        XCTAssertEqual(try Data(contentsOf: hostFile), Data("do not erase me".utf8))
        XCTAssertEqual(try Data(contentsOf: hostDirectory.appendingPathComponent("f.txt")), Data("keep".utf8))
        XCTAssertFalse(SecureCleanup.pathExists(directory), "the link entries go with the cell")
    }

    func testFingerprintIsTheDigestOfTheInjectedMaterial() throws {
        let material = Data(repeating: 0x5a, count: 32)
        let key = try EphemeralTaskKey(random: material)
        XCTAssertEqual(key.fingerprint, String(Digest.sha256Hex(material).prefix(16)))
    }

    func testAProofFromOneTaskDoesNotVerifyUnderAnother() async throws {
        let signer = ZeroResidueProofSigner(key: Data("sandbox-test-key-0123456789abc".utf8))
        let sandbox = HardenedSandbox(
            root: base.appendingPathComponent("cells", isDirectory: true),
            signer: signer,
            totalMemoryBytes: 64 * 1_073_741_824
        )
        _ = try await sandbox.open(taskID: "task-bind", profile: .personalNode, hostEnvironment: [:])
        let location = await sandbox.directory(taskID: "task-bind")
        let directory = try XCTUnwrap(location)
        try Data("bind".utf8).write(to: directory.appendingPathComponent("out.bin"))
        let closed = await sandbox.close(taskID: "task-bind")
        let proof = try XCTUnwrap(closed)
        XCTAssertTrue(proof.verify(with: signer))

        // A replayed proof is bound to the task it was issued for; swapping the
        // task, the timestamp, or the manifest into another proof breaks it.
        var replayed = proof
        replayed.taskID = "task-other"
        XCTAssertFalse(replayed.verify(with: signer), "the task id is inside the signed payload")
        replayed = proof
        replayed.issuedAt = proof.issuedAt.addingTimeInterval(1)
        XCTAssertFalse(replayed.verify(with: signer), "the timestamp is inside the signed payload")
        replayed = proof
        replayed.manifestDigest = String(repeating: "0", count: 64)
        XCTAssertFalse(replayed.verify(with: signer), "the manifest is inside the signed payload")
    }
}
