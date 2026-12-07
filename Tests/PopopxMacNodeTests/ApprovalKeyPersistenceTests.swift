import XCTest
@testable import PopopxMacNode

/// P1-04 follow-through: the three HMAC approval keys and the proposal ledger
/// no longer hide persistence failures. An unreadable key file is never
/// overwritten, a key that could not be written with 0600 is not left behind,
/// and a ledger write failure is counted.
final class ApprovalKeyPersistenceTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("approval-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private struct Loader {
        let name: String
        let load: (URL) -> (key: Data, persisted: Bool)
    }

    private var loaders: [Loader] {
        [
            Loader(name: "privacy") {
                let signer = PrivacyApprovalSigner.loadOrCreate(at: $0)
                return (signer.key, signer.persisted)
            },
            Loader(name: "oneshot") {
                let signer = OneShotApprovalSigner.loadOrCreate(at: $0)
                return (signer.key, signer.persisted)
            },
            Loader(name: "assistant") {
                let signer = AssistantApprovalSigner.loadOrCreate(at: $0)
                return (signer.key, signer.persisted)
            }
        ]
    }

    private func modes(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    func testHealthyKeyIsPersistedOwnerOnlyAndStableAcrossRestart() throws {
        for loader in loaders {
            let url = base.appendingPathComponent("\(loader.name)/approval.key")
            let first = loader.load(url)
            XCTAssertEqual(first.key.count, 32, loader.name)
            XCTAssertTrue(first.persisted, loader.name)
            XCTAssertEqual(try modes(of: url) & 0o777, 0o600, "\(loader.name): the approval key must be owner-only")

            let second = loader.load(url)
            XCTAssertEqual(second.key, first.key, "\(loader.name): a restart must keep the approval key")
            XCTAssertTrue(second.persisted, loader.name)
        }
    }

    func testBlockedParentYieldsMemoryOnlyKey() throws {
        let blocked = base.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blocked)

        for loader in loaders {
            let loaded = loader.load(blocked.appendingPathComponent("approval.key"))
            XCTAssertEqual(loaded.key.count, 32, loader.name)
            XCTAssertFalse(loaded.persisted, "\(loader.name): a key that could not be written must say so")
        }
    }

    func testUnreadableKeyIsNeverOverwritten() throws {
        for loader in loaders {
            let url = base.appendingPathComponent("\(loader.name)-unreadable/approval.key")
            let original = loader.load(url)
            XCTAssertTrue(original.persisted, loader.name)

            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            let second = loader.load(url)
            XCTAssertFalse(second.persisted, "\(loader.name): an unreadable key is not an absent key")

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            XCTAssertEqual(
                try Data(contentsOf: url),
                original.key,
                "\(loader.name): the unreadable key file must survive byte-for-byte"
            )
        }
    }

    // MARK: Proposal ledger

    private struct NullExecutor: ProposalExecutor {
        func execute(_ proposal: PrivacyProposal) async -> PrivacyExecution {
            .succeeded("evt-\(proposal.id)", "written")
        }
    }

    func testProposalLedgerCountsPersistFailures() async throws {
        let blocked = base.appendingPathComponent("ledger-blocked")
        try Data("not a directory".utf8).write(to: blocked)

        let ledger = PrivacyProposalLedger(
            signer: PrivacyApprovalSigner(key: Data("test-signing-key-0123456789".utf8)),
            executor: NullExecutor(),
            fileURL: blocked.appendingPathComponent("privacy.json"),
            loadFromDisk: false
        )
        _ = await ledger.propose(PrivacyProposal(id: "ppx-persist-fail", domain: .calendar, action: .create))
        await ledger.expire()

        let failures = await ledger.persistFailures
        let message = await ledger.lastPersistError
        XCTAssertGreaterThanOrEqual(failures, 1, "a ledger write failure must not be silent")
        XCTAssertFalse(message.isEmpty)
    }

    func testProposalLedgerRefusesToOverwriteCorruptState() async throws {
        let url = base.appendingPathComponent("ledger-corrupt/privacy.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("{not a proposal ledger".utf8)
        try garbage.write(to: url)

        let ledger = PrivacyProposalLedger(
            signer: PrivacyApprovalSigner(key: Data("test-signing-key-0123456789".utf8)),
            executor: NullExecutor(),
            fileURL: url
        )
        let loadError = await ledger.loadError
        XCTAssertFalse(loadError.isEmpty, "a corrupt ledger must be reported at load")

        await ledger.expire()
        let failures = await ledger.persistFailures
        XCTAssertGreaterThanOrEqual(failures, 1)
        XCTAssertEqual(try Data(contentsOf: url), garbage, "corrupt bytes must survive untouched")
    }

    func testProposalLedgerRefusesToOverwriteUnreadableState() async throws {
        let url = base.appendingPathComponent("ledger-unreadable/privacy.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("{\"bookings\":[],\"audit\":[],\"schemaRevision\":1}".utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let ledger = PrivacyProposalLedger(
            signer: PrivacyApprovalSigner(key: Data("test-signing-key-0123456789".utf8)),
            executor: NullExecutor(),
            fileURL: url
        )
        let loadError = await ledger.loadError
        XCTAssertFalse(loadError.isEmpty, "an unreadable ledger must be reported at load")

        await ledger.expire()
        let failures = await ledger.persistFailures
        XCTAssertGreaterThanOrEqual(failures, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original, "unreadable bytes must survive untouched")
    }
}
