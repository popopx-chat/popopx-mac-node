import Darwin
import Foundation
import XCTest
@testable import PopopxMacNode

/// The zero-terminal first run: Keychain custody for the node identity, the
/// port-with-fallback selector, the hardware tier matrix, the strict pairing
/// URI and its QR, the persisted onboarding state, and the two readable routes
/// the web card polls. Everything here runs against temp directories and fake
/// stores — no test touches the real Keychain or the real layout.
final class OutOfTheBoxOnboardingTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-onboarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var legacyKeyFile: URL { root.appendingPathComponent("node.key") }
    private var onboardingFile: URL { root.appendingPathComponent("onboarding.json") }

    /// A path whose parent is a regular file, so directory creation fails and
    /// `SBStore.writeRaw` honestly answers false. (`writeRaw` creates missing
    /// parent directories, so "missing directory" is not an unwritable target.)
    private func blockedFile() throws -> URL {
        let blocker = root.appendingPathComponent("blocker-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: blocker)
        return blocker.appendingPathComponent("onboarding.json")
    }

    // MARK: - Fakes

    /// A seed store that can claim persistence, refuse writes, or return
    /// garbage for a stored seed — the three behaviours the resolver branches on.
    private final class FakeSeedStore: NodeIdentitySeedStoring, @unchecked Sendable {
        enum Behavior { case normal, refuseWrites, unreadableStoredSeed }

        private let persistent: Bool
        private let behavior: Behavior
        private var seed: Data?
        private let lock = NSLock()

        init(persistent: Bool = true, behavior: Behavior = .normal, seed: Data? = nil) {
            self.persistent = persistent
            self.behavior = behavior
            self.seed = seed
        }

        var backingName: String { persistent ? "fake-keychain" : "volatile" }
        var isPersistent: Bool { persistent }

        func hasSeed() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return seed != nil
        }

        func loadSeed() -> Data? {
            if behavior == .unreadableStoredSeed { return Data([0x01, 0x02, 0x03]) }
            lock.lock(); defer { lock.unlock() }
            return seed
        }

        @discardableResult
        func saveSeed(_ seed: Data) -> Bool {
            guard behavior != .refuseWrites else { return false }
            lock.lock(); defer { lock.unlock() }
            self.seed = seed
            return true
        }

        @discardableResult
        func deleteSeed() -> Bool {
            lock.lock(); defer { lock.unlock() }
            seed = nil
            return true
        }
    }

    /// The `HubSecretStoring` face of the same fake, for the production
    /// `SecretBackedNodeIdentitySeedStore` wrapper.
    private final class FakeSecrets: HubSecretStoring, @unchecked Sendable {
        let isPersistent: Bool
        var backingName: String { isPersistent ? "fake-keychain" : "volatile" }
        private var values: [String: String] = [:]
        private let lock = NSLock()

        init(isPersistent: Bool = true) {
            self.isPersistent = isPersistent
        }

        @discardableResult
        func store(_ value: String, for reference: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            values[reference] = value
            return true
        }

        func secret(for reference: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            return values[reference]
        }

        @discardableResult
        func delete(reference: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return values.removeValue(forKey: reference) != nil
        }
    }

    private func writeSeedFile(_ seed: Data) throws {
        try Data(TextKit.base64URL(seed).utf8).write(to: legacyKeyFile)
    }

    private func seed(of length: Int = 32) -> Data {
        Data((0..<length).map { UInt8($0 % 251) })
    }

    // MARK: - Hardware tier matrix

    func testMemoryTierMatrixAcrossCapacities() {
        let cases: [(gb: Int, tier: OnboardingComputeTier, quant: String, model: String)] = [
            (8, .lightweight, "4-bit", "3B"),
            (16, .lightweight, "4-bit", "3B"),
            (17, .balanced, "4-bit", "7–8B"),
            (24, .balanced, "4-bit", "7–8B"),
            (31, .balanced, "4-bit", "7–8B"),
            (32, .highPerformance, "6/8-bit", "13–14B"),
            (64, .highPerformance, "6/8-bit", "13–14B"),
            (128, .highPerformance, "6/8-bit", "13–14B"),
        ]
        for item in cases {
            let advice = OnboardingComputeAdvice.advice(memoryGB: item.gb)
            XCTAssertEqual(advice.tier, item.tier, "\(item.gb) GB")
            XCTAssertEqual(advice.memoryGB, item.gb)
            XCTAssertEqual(advice.quantization, item.quant, "\(item.gb) GB")
            XCTAssertEqual(advice.recommendedModel, item.model, "\(item.gb) GB")
            XCTAssertFalse(advice.titleZh.isEmpty)
            XCTAssertFalse(advice.titleEn.isEmpty)
            XCTAssertFalse(advice.recommendationZh.isEmpty)
            XCTAssertFalse(advice.recommendationEn.isEmpty)
        }
        // The tier titles differ per tier, so the card cannot paint one label
        // for three verdicts.
        let titles = Set(OnboardingComputeTier.allCases.map(\.titleEn))
        XCTAssertEqual(titles.count, 3)
    }

    func testAdviceCarriesBothLanguagesOfTheSameVerdict() {
        let low = OnboardingComputeAdvice.advice(memoryGB: 8)
        XCTAssertTrue(low.recommendationZh.contains("16 GB"))
        XCTAssertTrue(low.recommendationEn.contains("16 GB"))
        let high = OnboardingComputeAdvice.advice(memoryGB: 64)
        XCTAssertTrue(high.recommendationZh.contains("32 GB"))
        XCTAssertTrue(high.recommendationEn.contains("32 GB"))
    }

    // MARK: - Pairing URI

    func testPairingURIRoundtripsThroughStrictParsing() throws {
        let uri = try XCTUnwrap(NodePairingURI(nodeID: "A1B2C3D4E5F6A7B8", fingerprint: "aabbccddeeff0011"))
        XCTAssertEqual(uri.string, "popopx://node/A1B2C3D4E5F6A7B8?fp=aabbccddeeff0011")
        let parsed = try XCTUnwrap(NodePairingURI(parsing: uri.string))
        XCTAssertEqual(parsed, uri)
    }

    func testPairingURILowercasesTheFingerprintAndUppercasesTheId() throws {
        let uri = try XCTUnwrap(NodePairingURI(nodeID: "abc123", fingerprint: "AABBCCDDEEFF0011"))
        XCTAssertEqual(uri.nodeID, "ABC123")
        XCTAssertEqual(uri.fingerprint, "aabbccddeeff0011")
    }

    func testPairingURIRejectsAmbiguousOrCredentialBearingForms() {
        XCTAssertNil(NodePairingURI(nodeID: "", fingerprint: "aabbccdd"))
        XCTAssertNil(NodePairingURI(nodeID: "A B", fingerprint: "aabbccdd"))
        XCTAssertNil(NodePairingURI(nodeID: "abc/def", fingerprint: "aabbccdd"))
        XCTAssertNil(NodePairingURI(nodeID: "ABC", fingerprint: "short"))
        XCTAssertNil(NodePairingURI(nodeID: "ABC", fingerprint: "zzzzzzzz"))

        let invalid: [String] = [
            "https://node/ABC?fp=aabbccdd",
            "popopx://device/ABC?fp=aabbccdd",
            "popopx://user:pass@node/ABC?fp=aabbccdd",
            "popopx://node:443/ABC?fp=aabbccdd",
            "popopx://node/ABC/extra?fp=aabbccdd",
            "popopx://node/ABC?fp=aabbccdd&x=1",
            "popopx://node/ABC?fp=aabbccdd#frag",
            "popopx://node/?fp=aabbccdd",
            "popopx://node/ABC",
        ]
        for text in invalid {
            XCTAssertNil(NodePairingURI(parsing: text), "should refuse \(text)")
        }
    }

    // MARK: - QR payloads

    func testPairingQRRendersAPNGAndAnSVG() throws {
        let uri = "popopx://node/A1B2C3D4?fp=aabbccddeeff0011"
        let asset = try XCTUnwrap(OnboardingQRCode.render(uri: uri, pixelSize: 256))
        XCTAssertEqual(asset.pixelSize, 256)
        XCTAssertGreaterThan(asset.png.count, 100)
        XCTAssertEqual(Array(asset.png.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG magic")
        let svg = try XCTUnwrap(OnboardingQRCode.svg(uri: uri))
        XCTAssertTrue(svg.contains("<svg"))
    }

    func testFingerprintUsesTheRawPublicKeyBytes() throws {
        let identity = try XCTUnwrap(SBSigning.generate())
        let raw = try XCTUnwrap(TextKit.base64URLDecode(identity.publicKeyBase64URL))
        XCTAssertEqual(raw.count, 32)
        let fingerprint = OnboardingStatusPayload.fingerprint(publicKeyBase64URL: identity.publicKeyBase64URL)
        XCTAssertEqual(fingerprint, Digest.short(raw, length: 8))
        XCTAssertEqual(fingerprint.count, 8, "Digest.short's length counts hex characters")
        XCTAssertTrue((8...64).contains(fingerprint.count), "the URI's fingerprint window")
        XCTAssertTrue(fingerprint.allSatisfy(\.isHexDigit))
        XCTAssertEqual(fingerprint, fingerprint.lowercased())

        // Deterministic across calls: the QR keeps naming the same node.
        XCTAssertEqual(
            fingerprint,
            OnboardingStatusPayload.fingerprint(publicKeyBase64URL: identity.publicKeyBase64URL)
        )
    }

    // MARK: - Console port fallback

    /// Records each probe from a `@Sendable` closure without mutating a capture.
    private final class ProbeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(String, UInt16)] = []

        func record(_ host: String, _ port: UInt16) {
            lock.lock(); defer { lock.unlock() }
            entries.append((host, port))
        }

        var ports: [UInt16] {
            lock.lock(); defer { lock.unlock() }
            return entries.map(\.1)
        }

        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return entries.count
        }
    }

    func testPortSelectionTakesThePreferredPortWhenFree() {
        let recorder = ProbeRecorder()
        let chosen = ConsolePortSelector.choose(preferred: 18_000, span: 5, probe: { host, port in
            recorder.record(host, port)
            return true
        })
        XCTAssertEqual(chosen, 18_000)
        XCTAssertEqual(recorder.ports, [18_000], "the walk stops at the first bindable port")
    }

    func testPortSelectionWalksTheSpanOnConflict() {
        let chosen = ConsolePortSelector.choose(preferred: 18_100, span: 5, probe: { _, port in
            port == 18_103
        })
        XCTAssertEqual(chosen, 18_103)
    }

    func testPortSelectionIsHonestWhenEveryCandidateIsTaken() {
        let recorder = ProbeRecorder()
        let chosen = ConsolePortSelector.choose(preferred: 18_200, span: 7, probe: { host, port in
            recorder.record(host, port)
            return false
        })
        XCTAssertNil(chosen)
        XCTAssertEqual(recorder.count, 7)
    }

    func testPortSelectionClampsTheSpanAndRejectsZero() {
        XCTAssertNil(ConsolePortSelector.choose(preferred: 0, probe: { _, _ in true }))
        let recorder = ProbeRecorder()
        _ = ConsolePortSelector.choose(preferred: 18_300, span: 10_000, probe: { host, port in
            recorder.record(host, port)
            return false
        })
        XCTAssertEqual(recorder.count, 200, "the span is capped so a hostile probe cannot spin forever")
    }

    /// The production probe is a real loopback bind, not a version check: bind
    /// an ephemeral port ourselves, listen on it, and the probe must see it as
    /// taken; after release the same port must read as free again.
    func testRealLoopbackProbeSeesAHeldPort() throws {
        let host = "127.0.0.1"
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "socket errno=\(errno)")
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        XCTAssertEqual(inet_pton(AF_INET, host, &address.sin_addr), 1)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0, "bind errno=\(errno)")
        XCTAssertEqual(Darwin.listen(fd, 1), 0, "listen errno=\(errno)")
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        XCTAssertEqual(named, 0, "getsockname errno=\(errno)")
        let held = UInt16(bigEndian: actual.sin_port)
        XCTAssertGreaterThan(held, 0)
        XCTAssertFalse(ConsolePortSelector.loopbackBindable(host: host, port: held),
                       "a listening port must read as taken")
        Darwin.close(fd)
        XCTAssertTrue(ConsolePortSelector.loopbackBindable(host: host, port: held),
                      "releasing the port must make it bindable again")
    }

    // MARK: - Identity custody

    func testFirstRunGeneratesAKeychainSeedAndLaterLaunchesReuseIt() throws {
        let store = FakeSeedStore()
        let first = NodeIdentityResolver.resolve(store: store, legacyFile: legacyKeyFile)
        guard case let .success(generated) = first else {
            return XCTFail("expected a generated identity, got \(first)")
        }
        XCTAssertEqual(generated.source, .generatedKeychain)
        XCTAssertTrue(generated.createdNew)
        XCTAssertEqual(generated.seed.count, 32)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyKeyFile.path),
                       "a fresh Keychain install must not mint a seed file")

        let second = NodeIdentityResolver.resolve(store: store, legacyFile: legacyKeyFile)
        guard case let .success(reused) = second else {
            return XCTFail("expected the stored identity, got \(second)")
        }
        XCTAssertEqual(reused.source, .keychain)
        XCTAssertFalse(reused.createdNew)
        XCTAssertEqual(reused.seed, generated.seed, "the node id must survive the relaunch")
    }

    func testLegacySeedFileIsAdoptedIntoTheKeychainAndKept() throws {
        let store = FakeSeedStore()
        let legacy = seed()
        try writeSeedFile(legacy)

        let result = NodeIdentityResolver.resolve(store: store, legacyFile: legacyKeyFile)
        guard case let .success(migrated) = result else {
            return XCTFail("expected legacy adoption, got \(result)")
        }
        XCTAssertEqual(migrated.source, .keychainMigrated)
        XCTAssertEqual(migrated.seed, legacy)
        XCTAssertFalse(migrated.createdNew)
        XCTAssertEqual(store.loadSeed(), legacy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyKeyFile.path),
                      "the legacy file stays in place for rollback")

        let again = NodeIdentityResolver.resolve(store: store, legacyFile: legacyKeyFile)
        guard case let .success(second) = again else { return XCTFail("\(again)") }
        XCTAssertEqual(second.source, .keychain)
        XCTAssertEqual(second.seed, legacy)
    }

    func testRawThirtyTwoByteLegacyFileIsAlsoAValidSeed() throws {
        let legacy = seed()
        try legacy.write(to: legacyKeyFile)
        let result = NodeIdentityResolver.resolve(store: nil, legacyFile: legacyKeyFile)
        guard case let .success(resolved) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(resolved.source, .file)
        XCTAssertEqual(resolved.seed, legacy)
    }

    func testUnreadableStoredSeedFailsClosedInsteadOfReplacingTheIdentity() {
        let store = FakeSeedStore(behavior: .unreadableStoredSeed, seed: seed())
        let result = NodeIdentityResolver.resolve(store: store, legacyFile: legacyKeyFile)
        guard case let .failure(error) = result else {
            return XCTFail("an unreadable Keychain seed must not be replaced")
        }
        guard case let .unreadableSeed(detail) = error else {
            return XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(detail.contains("Keychain"))
    }

    func testUnreadableLegacyFileFailsClosed() throws {
        // A directory at the key path reads as "present but unreadable".
        try FileManager.default.createDirectory(at: legacyKeyFile, withIntermediateDirectories: true)
        let result = NodeIdentityResolver.resolve(store: FakeSeedStore(), legacyFile: legacyKeyFile)
        guard case let .failure(error) = result else {
            return XCTFail("an unreadable key file must refuse, not regenerate")
        }
        guard case .unreadableSeed = error else { return XCTFail("unexpected \(error)") }
    }

    func testInvalidLegacyFileIsQuarantinedThenRegenerated() throws {
        let garbage = Data("definitely not an ed25519 seed".utf8)
        try garbage.write(to: legacyKeyFile)
        let result = NodeIdentityResolver.resolve(store: nil, legacyFile: legacyKeyFile)
        guard case let .success(resolved) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(resolved.source, .generatedFile)
        XCTAssertTrue(resolved.createdNew)
        XCTAssertNotNil(resolved.warning)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(siblings.contains { $0.hasPrefix("node.key.unreadable-") },
                      "the unparsable file must be preserved, not overwritten: \(siblings)")
        let regenerated = try Data(contentsOf: legacyKeyFile)
        XCTAssertNotEqual(regenerated, garbage)
        let decoded = try XCTUnwrap(
            TextKit.base64URLDecode(String(decoding: regenerated, as: UTF8.self)))
        XCTAssertEqual(decoded.count, 32)
    }

    func testKeychainWriteFailureFallsBackToTheLegacyFileWithAWarning() throws {
        let legacy = seed()
        try writeSeedFile(legacy)
        let store = FakeSeedStore(behavior: .refuseWrites)
        let result = NodeIdentityResolver.resolve(store: store, legacyFile: legacyKeyFile)
        guard case let .success(resolved) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(resolved.source, .file)
        XCTAssertEqual(resolved.seed, legacy)
        XCTAssertEqual(resolved.warning?.contains("node.key"), true)
    }

    func testVolatileStoreBehavesLikeTheFileOnlyPath() {
        let volatile = FakeSeedStore(persistent: false)
        let result = NodeIdentityResolver.resolve(store: volatile, legacyFile: legacyKeyFile)
        guard case let .success(resolved) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(resolved.source, .generatedFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyKeyFile.path))
    }

    func testSecretBackedStoreSpeaksBase64URLAndRejectsShortSeeds() throws {
        let secrets = FakeSecrets()
        let store = SecretBackedNodeIdentitySeedStore(secrets: secrets)
        XCTAssertEqual(store.backingName, "fake-keychain")
        XCTAssertTrue(store.isPersistent)
        XCTAssertFalse(store.hasSeed())

        XCTAssertFalse(store.saveSeed(Data([0x01, 0x02])), "a 2-byte seed is not an Ed25519 seed")
        let seed = seed()
        XCTAssertTrue(store.saveSeed(seed))
        XCTAssertTrue(store.hasSeed())
        XCTAssertEqual(store.loadSeed(), seed)
        let stored = try XCTUnwrap(secrets.secret(for: SecretBackedNodeIdentitySeedStore.reference))
        XCTAssertFalse(stored.contains("+"), "the Keychain value is base64url, not plain base64")
        XCTAssertTrue(store.deleteSeed())
        XCTAssertFalse(store.hasSeed())
    }

    // MARK: - Onboarding state persistence

    func testOnboardingStateRoundtripsAndUpdateMerges() throws {
        let store = OnboardingStore(fileURL: onboardingFile)
        XCTAssertNil(store.load())
        let stamp = Date(timeIntervalSince1970: 1_900_000)
        let initial = OnboardingState(nodeName: "书房 Mac", consolePort: 19_080, createdAt: stamp)
        XCTAssertTrue(store.save(initial))
        XCTAssertEqual(store.load(), initial)

        let updated = try XCTUnwrap(store.update { state in
            state.completed = true
            state.completedAt = stamp
            state.localOnly = true
        })
        XCTAssertTrue(updated.completed)
        XCTAssertEqual(updated.nodeName, "书房 Mac", "an update must not resurrect a stale name")
        XCTAssertEqual(updated.consolePort, 19_080)
        XCTAssertEqual(store.load()?.completed, true)
        XCTAssertEqual(store.load()?.completedAt, stamp)
    }

    func testCorruptAndNewerStateDocumentsReadAsAbsent() throws {
        let store = OnboardingStore(fileURL: onboardingFile)
        try Data("not json".utf8).write(to: onboardingFile)
        XCTAssertNil(store.load(), "a corrupt document must read as a fresh first run")
        XCTAssertNil(store.update { $0.completed = true })

        var future = OnboardingState(nodeName: "future", createdAt: Date(timeIntervalSince1970: 1_900_000))
        future.schemaVersion = OnboardingState.schemaVersion + 1
        XCTAssertTrue(SBStore.write(future, to: onboardingFile, fileProtection: false))
        XCTAssertNil(store.load(), "a newer schema must not be interpreted by an older build")
    }

    func testStateWriteToAnUnwritableLocationFailsHonestly() throws {
        let store = OnboardingStore(fileURL: try blockedFile())
        XCTAssertFalse(store.save(OnboardingState(nodeName: "x")))
        XCTAssertNil(store.update { $0.completed = true })
    }

    // MARK: - First-run bootstrap

    func testBootstrapGeneratesIdentityAndPersistsSafeDefaults() throws {
        let seedStore = FakeSeedStore()
        let store = OnboardingStore(fileURL: onboardingFile)
        let outcome = FirstRunBootstrap.prepare(
            store: store,
            identityStore: seedStore,
            legacyKeyFile: legacyKeyFile,
            preferredPort: 19_100,
            defaultNodeName: "书房 Mac",
            ensureLayout: {},
            portProbe: { _, port in port == 19_100 }
        )
        XCTAssertEqual(outcome.consolePort, 19_100)
        XCTAssertTrue(outcome.identityCreated)
        XCTAssertTrue(outcome.identityInKeychain)
        XCTAssertTrue(outcome.warnings.isEmpty, "\(outcome.warnings)")
        XCTAssertEqual(outcome.state.nodeName, "书房 Mac")
        XCTAssertEqual(outcome.state.consolePort, 19_100)
        XCTAssertTrue(outcome.state.localOnly)
        XCTAssertEqual(outcome.state.identitySource, NodeIdentitySource.generatedKeychain.rawValue)
        XCTAssertFalse(outcome.state.completed)

        let persisted = try XCTUnwrap(store.load())
        XCTAssertEqual(persisted.nodeName, "书房 Mac")
        XCTAssertEqual(persisted.consolePort, 19_100)
        XCTAssertEqual(persisted.consoleHost, NodeWire.consoleHost)
        XCTAssertEqual(persisted.identitySource, NodeIdentitySource.generatedKeychain.rawValue)
        XCTAssertFalse(persisted.completed)
        XCTAssertFalse(persisted.skipped)
    }

    func testBootstrapFallsBackToTheNextFreePort() {
        let outcome = FirstRunBootstrap.prepare(
            store: OnboardingStore(fileURL: onboardingFile),
            identityStore: FakeSeedStore(),
            legacyKeyFile: legacyKeyFile,
            preferredPort: 19_120,
            defaultNodeName: "Mac",
            ensureLayout: {},
            portProbe: { _, port in port == 19_123 }
        )
        XCTAssertEqual(outcome.consolePort, 19_123)
        XCTAssertTrue(outcome.warnings.isEmpty, "\(outcome.warnings)")
        XCTAssertEqual(outcome.state.consolePort, 19_123)
    }

    func testBootstrapReportsExhaustedPortsInsteadOfPretending() {
        let outcome = FirstRunBootstrap.prepare(
            store: OnboardingStore(fileURL: onboardingFile),
            identityStore: FakeSeedStore(),
            legacyKeyFile: legacyKeyFile,
            preferredPort: 19_140,
            defaultNodeName: "Mac",
            ensureLayout: {},
            portProbe: { _, _ in false }
        )
        XCTAssertNil(outcome.consolePort)
        XCTAssertTrue(outcome.warnings.contains { $0.contains("19") && $0.contains("占用") },
                      "\(outcome.warnings)")
        XCTAssertEqual(outcome.state.consolePort, Int(NodeWire.consolePort),
                       "the kept state falls back to the default port, not an invented one")
    }

    func testBootstrapSecondRunKeepsTheSameIdentityAndState() throws {
        let seedStore = FakeSeedStore()
        let store = OnboardingStore(fileURL: onboardingFile)
        let first = FirstRunBootstrap.prepare(
            store: store, identityStore: seedStore, legacyKeyFile: legacyKeyFile,
            preferredPort: 19_160, defaultNodeName: "Mac", ensureLayout: {},
            portProbe: { _, port in port == 19_160 }
        )
        XCTAssertTrue(first.identityCreated)
        let firstSeed = try XCTUnwrap(seedStore.loadSeed())
        let persisted = try XCTUnwrap(store.load())

        let second = FirstRunBootstrap.prepare(
            store: store, identityStore: seedStore, legacyKeyFile: legacyKeyFile,
            preferredPort: 19_160, defaultNodeName: "Mac", ensureLayout: {},
            portProbe: { _, port in port == 19_161 }
        )
        XCTAssertFalse(second.identityCreated)
        XCTAssertEqual(seedStore.loadSeed(), firstSeed)
        XCTAssertEqual(second.state.identitySource, NodeIdentitySource.keychain.rawValue)
        XCTAssertEqual(second.consolePort, 19_161, "the port is re-resolved every launch")
        XCTAssertEqual(second.state.createdAt, persisted.createdAt,
                       "a relaunch reuses the document, not a fresh first-run stamp")
    }

    func testBootstrapReportsAnUnwritableStateFileInItsWarnings() throws {
        let store = OnboardingStore(fileURL: try blockedFile())
        let outcome = FirstRunBootstrap.prepare(
            store: store, identityStore: FakeSeedStore(), legacyKeyFile: legacyKeyFile,
            preferredPort: 19_180, defaultNodeName: "Mac", ensureLayout: {},
            portProbe: { _, port in port == 19_180 }
        )
        XCTAssertEqual(outcome.consolePort, 19_180)
        XCTAssertTrue(outcome.warnings.contains { $0.contains("无法写入") }, "\(outcome.warnings)")
    }

    func testDefaultNodeNameIsNeverEmpty() {
        XCTAssertFalse(FirstRunBootstrap.defaultNodeName().trimmingCharacters(in: .whitespaces).isEmpty)
    }

    // MARK: - Status payload

    private func hardware(memoryGB: Int = 36) -> NodeHardwareReading {
        NodeHardwareReading(
            chipName: "Apple M3 Pro",
            modelIdentifier: "Mac15,7",
            cpuArchitecture: "arm64",
            memoryGB: memoryGB,
            freeDiskGB: 420
        )
    }

    func testStatusPayloadMergesStateHardwareAndCapabilities() throws {
        let store = OnboardingStore(fileURL: onboardingFile)
        XCTAssertTrue(store.save(OnboardingState(nodeName: "书房 Mac", consolePort: 19_200)))
        let context = OnboardingContext(
            store: store,
            hardware: hardware(memoryGB: 36),
            identityStore: FakeSeedStore()
        )
        let payload = context.payload(
            nodeID: "AABBCCDDEEFF0011",
            fingerprint: "aabbccddeeff0011",
            pairingURI: "popopx://node/AABBCCDDEEFF0011?fp=aabbccddeeff0011",
            consolePort: 19_205
        )
        XCTAssertTrue(payload.available)
        XCTAssertFalse(payload.completed)
        XCTAssertEqual(payload.nodeName, "书房 Mac")
        XCTAssertEqual(payload.consolePort, 19_205, "the live bound port outranks the recorded one")
        XCTAssertEqual(payload.consoleHost, NodeWire.consoleHost)
        XCTAssertEqual(payload.tier, OnboardingComputeTier.highPerformance.rawValue)
        XCTAssertEqual(payload.memoryGB, 36)
        XCTAssertTrue(payload.isAppleSilicon)
        XCTAssertEqual(payload.readyCapabilities.map(\.id), OnboardingCapability.zeroDownload.map(\.id))
        XCTAssertEqual(payload.optionalPacks.map(\.id), OnboardingCapability.optionalPacks.map(\.id))
        XCTAssertEqual(payload.readyCapabilities.count, 5)
        XCTAssertEqual(payload.optionalPacks.count, 3)
        XCTAssertTrue(payload.identityInKeychain)
        XCTAssertTrue(payload.warnings.isEmpty)

        let withoutURI = context.payload(
            nodeID: "AABBCCDDEEFF0011", fingerprint: "aabbccddeeff0011",
            pairingURI: nil, consolePort: nil
        )
        XCTAssertNil(withoutURI.pairingURI)
        XCTAssertEqual(withoutURI.consolePort, 19_200, "the recorded port fills a nil bound port")
    }

    func testStatusPayloadWithoutALivePortUsesTheRecordedOneAndWarnsOnVolatileStores() throws {
        let store = OnboardingStore(fileURL: onboardingFile)
        XCTAssertTrue(store.save(OnboardingState(nodeName: "Mac", consolePort: 19_220)))
        let context = OnboardingContext(
            store: store,
            hardware: hardware(memoryGB: 8),
            identityStore: FakeSeedStore(persistent: false)
        )
        let payload = context.payload(
            nodeID: "AABBCCDDEEFF0011", fingerprint: "aabbccddeeff0011",
            pairingURI: nil, consolePort: nil
        )
        XCTAssertEqual(payload.consolePort, 19_220)
        XCTAssertEqual(payload.tier, OnboardingComputeTier.lightweight.rawValue)
        XCTAssertFalse(payload.identityInKeychain)
        XCTAssertTrue(payload.warnings.contains { $0.contains("钥匙串不可用") }, "\(payload.warnings)")
    }

    func testUnavailablePayloadSaysSoInsteadOfInventingASnapshot() {
        let payload = OnboardingStatusPayload.unavailable
        XCTAssertFalse(payload.available)
        XCTAssertEqual(payload.nodeID, "")
        XCTAssertTrue(payload.readyCapabilities.isEmpty)
        XCTAssertNil(payload.pairingURI)
        XCTAssertEqual(payload.tier, "")
    }

    // MARK: - Routes over the real listener

    private let routePort: UInt16 = 19_321

    private func withServer(
        _ facade: OnboardingStubFacade,
        _ body: (_ token: String) async throws -> Void
    ) async throws {
        let server = LocalWebConsoleServer(facade: facade, port: routePort)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        try await body(token)
    }

    func testOnboardingRoutesRequireTheConsoleToken() async throws {
        let facade = OnboardingStubFacade()
        try await withServer(facade) { _ in
            for path in [ConsoleRoute.onboardingStatus, ConsoleRoute.onboardingQR] {
                let reply = try OnboardingProbe.get(port: routePort, path: path, token: nil)
                XCTAssertEqual(reply.status, 401, "GET \(path) without a token")
            }
            let calls = await facade.reads
            XCTAssertEqual(calls, 0, "an anonymous call must never reach the facade")
        }
    }

    func testStatusIsAReadAndTheMethodDisciplineIsUniform() async throws {
        try await withServer(OnboardingStubFacade()) { token in
            let read = try OnboardingProbe.get(
                port: routePort, path: ConsoleRoute.onboardingStatus, token: token)
            XCTAssertEqual(read.status, 200)
            let written = try OnboardingProbe.request(
                port: routePort, method: "POST", path: ConsoleRoute.onboardingStatus,
                token: token, json: [:])
            XCTAssertEqual(written.status, 405, "a poll must never spend first-run state")
            let qrViaPost = try OnboardingProbe.request(
                port: routePort, method: "POST", path: ConsoleRoute.onboardingQR,
                token: token, json: [:])
            XCTAssertEqual(qrViaPost.status, 405)
        }
    }

    func testStatusAnswersWithTheFacadesPayload() async throws {
        try await withServer(OnboardingStubFacade()) { token in
            let reply = try OnboardingProbe.get(
                port: routePort, path: ConsoleRoute.onboardingStatus, token: token)
            XCTAssertEqual(reply.status, 200)
            let body = try OnboardingProbe.json(reply)
            XCTAssertEqual(body["available"] as? Bool, true)
            XCTAssertEqual(body["nodeID"] as? String, "AABBCCDDEEFF0011")
            XCTAssertEqual(body["fingerprint"] as? String, "aabbccddeeff0011")
            XCTAssertEqual(body["tier"] as? String, OnboardingComputeTier.highPerformance.rawValue)
            XCTAssertEqual(body["pairingURI"] as? String,
                           "popopx://node/AABBCCDDEEFF0011?fp=aabbccddeeff0011")
            XCTAssertEqual(body["consolePort"] as? Int, 19_321)
        }
    }

    func testQRRouteServesAPNG() async throws {
        try await withServer(OnboardingStubFacade()) { token in
            let reply = try OnboardingProbe.get(
                port: routePort,
                path: ConsoleRoute.onboardingQR + "?size=256",
                token: token
            )
            XCTAssertEqual(reply.status, 200)
            XCTAssertTrue(reply.head.contains("image/png"), reply.head)
            XCTAssertGreaterThan(reply.body.count, 100)
            XCTAssertEqual(Array(reply.body.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG magic")
        }
    }

    func testQRRouteAnswers503WhenTheFacadeHasNoCode() async throws {
        let facade = OnboardingStubFacade()
        await facade.setQR(false)
        try await withServer(facade) { token in
            let reply = try OnboardingProbe.get(
                port: routePort, path: ConsoleRoute.onboardingQR, token: token)
            XCTAssertEqual(reply.status, 503)
            let body = try OnboardingProbe.json(reply)
            XCTAssertEqual(body["status"] as? Int, 503)
            let detail = try XCTUnwrap(body["error"] as? String)
            XCTAssertTrue(detail.contains("配对二维码尚未就绪"), detail)
        }
    }

    // MARK: - Web card anchors

    func testWebCardIsWiredToTheSameRoutesAndKeys() {
        let page = WEBConsoleHTML.document
        for id in ["ob-panel", "ob-badge", "ob-stats", "ob-advice", "ob-ready", "ob-optional",
                   "ob-refresh", "ob-note", "ob-id-tag", "ob-qr-wrap", "ob-qr", "ob-uri",
                   "ob-status"] {
            XCTAssertTrue(page.contains("id=\"\(id)\""), "missing anchor \(id)")
        }
        XCTAssertTrue(page.contains("onboardingStatus: \"/api/onboarding/status\""))
        XCTAssertTrue(page.contains("onboardingQR: \"/api/onboarding/qr.png\""))
        XCTAssertTrue(page.contains("data-ppx-click=\"PPX.obRefresh(true)\""))
        XCTAssertTrue(page.contains("obRefresh: obRefresh"))
        XCTAssertTrue(page.contains("obStartPoll()"))
        XCTAssertTrue(page.contains("obStopPoll()"))
        let keys = [
            "obTitle", "obDesc", "obReady", "obOptional", "obPairing", "obRegenerate",
            "obBoundary", "obBadgeReady", "obBadgeIncomplete", "obUnavailable",
            "obNoteDone", "obNoteSkipped", "obNotePending", "obIdentitySource",
            "obIdentityKeychain", "obIdentityFile", "obPort", "obLocalOnly",
            "obChip", "obMemory", "obDisk", "obTier", "obNoQR",
        ]
        for key in keys {
            XCTAssertTrue(page.contains("\(key): {"), "missing base i18n row \(key)")
        }
    }
}

// MARK: - Stub facade

/// Implements the onboarding surface with one real payload and a QR rendered
/// by the same code the app uses, so the route tests exercise the wire, not a
/// mock of it.
private actor OnboardingStubFacade: NodeConsoleFacade {
    private(set) var reads = 0
    private var serveQR = true

    func setQR(_ enabled: Bool) { serveQR = enabled }

    private func payload() -> OnboardingStatusPayload {
        OnboardingStatusPayload(
            available: true,
            completed: false,
            skipped: false,
            nodeName: "书房 Mac",
            localOnly: true,
            consoleHost: NodeWire.consoleHost,
            consolePort: 19_321,
            nodeID: "AABBCCDDEEFF0011",
            fingerprint: "aabbccddeeff0011",
            pairingURI: "popopx://node/AABBCCDDEEFF0011?fp=aabbccddeeff0011",
            chipName: "Apple M3 Pro",
            cpuArchitecture: "arm64",
            isAppleSilicon: true,
            memoryGB: 36,
            freeDiskGB: 420,
            tier: OnboardingComputeTier.highPerformance.rawValue,
            tierTitleZh: "高性能档",
            tierTitleEn: "High performance",
            recommendationZh: "32 GB 及以上：建议 6/8-bit 量化的 13–14B 本地模型。",
            recommendationEn: "32 GB or more: a 6/8-bit quantised 13–14B local model.",
            readyCapabilities: OnboardingCapability.zeroDownload,
            optionalPacks: OnboardingCapability.optionalPacks,
            identityInKeychain: true,
            identitySource: NodeIdentitySource.keychain.rawValue,
            completedAt: nil,
            warnings: []
        )
    }

    func onboardingStatus() async -> OnboardingStatusPayload {
        reads += 1
        return payload()
    }

    func onboardingQR(pixelSize: Int) async -> QRAsset? {
        reads += 1
        guard serveQR else { return nil }
        return OnboardingQRCode.render(
            uri: "popopx://node/AABBCCDDEEFF0011?fp=aabbccddeeff0011",
            pixelSize: pixelSize
        )
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("onboarding routes do not read the console snapshot") }
    nonisolated func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("onboarding routes do not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("onboarding routes do not run engines")
    }
    func openInFinder(path: String) async {}
}

// MARK: - Raw-socket probe

private struct OnboardingReply {
    let status: Int
    let head: String
    let body: Data
}

private enum OnboardingProbeError: Error {
    case setup(String)
}

private enum OnboardingProbe {
    static func json(_ reply: OnboardingReply) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else {
            throw OnboardingProbeError.setup("response is not a JSON object")
        }
        return object
    }

    static func get(port: UInt16, path: String, token: String?) throws -> OnboardingReply {
        try request(port: port, method: "GET", path: path, token: token)
    }

    static func request(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        json: [String: Any]? = nil
    ) throws -> OnboardingReply {
        var payload = Data()
        if let json {
            payload = try JSONSerialization.data(withJSONObject: json)
        }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw OnboardingProbeError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw OnboardingProbeError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw OnboardingProbeError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if !payload.isEmpty {
            request += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\n"
        } else if method == "POST" {
            request += "Content-Length: 0\r\n"
        }
        request += "\r\n"
        var outbound = Data(request.utf8)
        outbound.append(payload)
        let sent = outbound.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, outbound.count, 0) }
        guard sent == outbound.count else { throw OnboardingProbeError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        let marker = Data("\r\n\r\n".utf8)
        guard let headerRange = response.range(of: marker) else {
            throw OnboardingProbeError.setup("malformed response")
        }
        let head = String(decoding: response[..<headerRange.lowerBound], as: UTF8.self)
        guard let statusLine = head.split(separator: "\r\n").first else {
            throw OnboardingProbeError.setup("no status line")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw OnboardingProbeError.setup("no status line")
        }
        return OnboardingReply(status: status, head: head, body: Data(response[headerRange.upperBound...]))
    }
}
