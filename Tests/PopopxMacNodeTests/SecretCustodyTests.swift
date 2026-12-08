import Foundation
import XCTest
@testable import PopopxMacNode

/// ROUND_P4_1/R5: custody of the secret surfaces the node mints itself.
/// Stat-only inspection — modes, ownership, symlinks — plus the Keychain
/// backing fact. The tests build real trees on disk and plant a 0344-style
/// defect for every check, so a green custody reading is earned, not assumed.
final class SecretCustodyTests: XCTestCase {
    private var root: URL!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-custody-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? fileManager.removeItem(at: root) }
    }

    // MARK: Fixtures

    private struct StubStore: HubSecretStoring {
        var isPersistent: Bool
        var backingName: String
        func store(_ value: String, for reference: String) -> Bool { true }
        func secret(for reference: String) -> String? { nil }
        func delete(reference: String) -> Bool { true }
    }

    private var keychain: StubStore { StubStore(isPersistent: true, backingName: "test-keychain") }

    @discardableResult
    private func writeFile(_ relative: String, mode: mode_t = 0o600, contents: String = "x") throws -> URL {
        let url = root.appendingPathComponent(relative)
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        XCTAssertTrue(fileManager.createFile(atPath: url.path, contents: Data(contents.utf8)))
        try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    // MARK: Tests

    func testEmptyRootIsHealthyAndEveryClassIsReported() {
        let report = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(report.state, .ok, "an install that has minted nothing yet is not a finding: \(report.violations)")
        XCTAssertTrue(report.violations.isEmpty)
        XCTAssertTrue(report.warnings.isEmpty)
        XCTAssertFalse(report.entries.isEmpty)
        XCTAssertTrue(report.entries.allSatisfy { !$0.exists }, "no class may exist on a fresh root")
    }

    func testOwnerOnlyTreePassesClean() throws {
        try writeFile("pairing/node.key")
        try writeFile("pairing/devices.json")
        try writeFile("console-token")
        try writeFile("vault/privacy-approval.key")
        try fileManager.createDirectory(
            at: root.appendingPathComponent("vault/sealed"), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try writeFile("vault/sealed/secret-A")
        try writeFile("mesh/node-id")
        try writeFile("mesh/keys/seed-1")

        let report = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(report.state, .ok, "violations: \(report.violations)")
        XCTAssertTrue(report.violations.isEmpty)
        XCTAssertTrue(report.warnings.isEmpty)
        let existing = report.entries.filter(\.exists)
        // 9 classes minus the six vault keys this fixture did not mint; the two
        // directories contribute themselves plus one child each = 8.
        XCTAssertEqual(existing.count, 8, existing.map(\.name).description)
        XCTAssertTrue(existing.contains { $0.name == "vault/sealed/secret-A" })
        XCTAssertTrue(existing.contains { $0.name == "mesh/keys/seed-1" })
    }

    func testWorldReadableSecretFailsTheAudit() throws {
        try writeFile("pairing/node.key", mode: 0o644)
        let report = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(report.state, .failed)
        XCTAssertTrue(
            report.violations.contains { $0.contains("pairing node key") && $0.contains("644") },
            "the violation must name the surface and the real mode, saw \(report.violations)")
    }

    func testSymlinkedSecretFailsEvenWhenTheTargetLooksFine() throws {
        let target = try writeFile("elsewhere/real.key")
        let link = root.appendingPathComponent("vault/privacy-approval.key")
        try fileManager.createDirectory(
            at: link.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(try fileManager.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o600)

        let report = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(report.state, .failed)
        XCTAssertTrue(
            report.violations.contains { $0.contains("privacy-approval.key") && $0.lowercased().contains("symlink") },
            "lstat must see the link itself, not the target, saw \(report.violations)")
    }

    func testVolatileKeychainIsAWarningNotAViolation() {
        let report = SecretCustody.inspect(
            root: root, store: StubStore(isPersistent: false, backingName: "volatile-test"))
        XCTAssertEqual(report.state, .warning)
        XCTAssertTrue(report.violations.isEmpty, "a volatile store is a portability fact, not a breach")
        XCTAssertTrue(report.warnings.contains { $0.contains("volatile-test") })
        XCTAssertFalse(report.keychainPersistent)
    }

    func testMeshIdentityWithoutAStoredSeedIsAConsistencyWarning() throws {
        try writeFile("mesh/node-id")
        let broken = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(broken.state, .warning)
        XCTAssertTrue(broken.warnings.contains { $0.contains("seed missing") })

        try writeFile("mesh/keys/seed-1")
        let healed = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(healed.state, .ok, "adding the seed must clear the warning: \(healed.warnings)")
    }

    func testDetailNeverEchoesSecretContent() throws {
        let marker = "PPX-CUSTODY-MARKER-\(UUID().uuidString)"
        try writeFile("vault/privacy-approval.key", contents: marker)
        let report = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertFalse(report.detail.contains(marker), "the report must stay paste-safe: \(report.detail)")
        XCTAssertFalse(report.violations.joined().contains(marker))
        XCTAssertFalse(report.warnings.joined().contains(marker))
    }

    func testNoBackupMasterKeyClassIsInvented() {
        let classes = SecretCustody.fileClasses(root: root)
        XCTAssertFalse(
            classes.contains { $0.url.lastPathComponent == "field.key" },
            "there is no field.key by design — backups exclude secret classes")
        XCTAssertFalse(classes.contains { $0.url.lastPathComponent == "backup.key" })
        let report = SecretCustody.inspect(root: root, store: keychain)
        XCTAssertEqual(report.backupMasterKeyNote, SecretCustody.backupMasterKeyNote)
        XCTAssertTrue(report.detail.contains("备份主密钥"))
    }

    func testDoctorProbeRunsTheSameAudit() async throws {
        try writeFile("pairing/node.key", mode: 0o644)
        let probe = LiveIntegrationDoctor.secretCustodyProbe(root: root, store: keychain)
        XCTAssertEqual(probe.id, "secret_custody")
        let result = await probe.run()
        XCTAssertEqual(result.state, .failed)
        XCTAssertTrue(result.detail.contains("违规 1"), result.detail)
    }
}
