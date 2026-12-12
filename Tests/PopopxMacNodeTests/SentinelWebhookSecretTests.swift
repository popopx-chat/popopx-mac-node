import CryptoKit
import Darwin
import XCTest
@testable import PopopxMacNode

/// F6: `sentinel.webhookSecret` moves from `settings.json` into the
/// Keychain-backed store at boot. These pin the rollback contract (the
/// document is only blanked after a verified write), the engine-side
/// resolution order (document value wins, store fills the gap), and a real
/// loopback webhook whose HMAC proves the migrated secret is what signs.
final class SentinelWebhookSecretTests: XCTestCase {
    private let secret = "ppx-webhook-test-secret-6f2a"

    // MARK: - Test stores

    /// A store that claims persistence, so migration may blank the document.
    private final class PersistentTestStore: HubSecretStoring, @unchecked Sendable {
        enum Behavior { case normal, refuseWrites, lieOnRead }

        let behavior: Behavior
        let isPersistent = true
        var backingName: String { "test-keychain" }

        private var values: [String: String] = [:]
        private let lock = NSLock()

        init(behavior: Behavior = .normal, seeded: [String: String] = [:]) {
            self.behavior = behavior
            self.values = seeded
        }

        func store(_ value: String, for reference: String) -> Bool {
            guard behavior != .refuseWrites else { return false }
            lock.lock(); defer { lock.unlock() }
            values[reference] = value
            return true
        }

        func secret(for reference: String) -> String? {
            if behavior == .lieOnRead { return "something else entirely" }
            lock.lock(); defer { lock.unlock() }
            return values[reference]
        }

        func delete(reference: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return values.removeValue(forKey: reference) != nil
        }
    }

    private func document(secret: String, webhookURL: String = "") -> NodeSettings {
        var document = NodeSettings()
        document.sentinel = SentinelConfig(
            clipboardClear: false,
            unmountPaths: [],
            lockScreen: false,
            sleepDisplays: false,
            webhookURL: webhookURL,
            webhookSecret: secret
        )
        return document
    }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-sentinel-secret-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    // MARK: - Migration

    func testMigrationStoresTheSecretAndBlanksTheDocument() {
        let store = PersistentTestStore()
        var doc = document(secret: secret)
        let outcome = SentinelWebhookSecret.migrate(document: &doc, store: store)

        XCTAssertEqual(outcome, .migrated)
        XCTAssertEqual(doc.sentinel.webhookSecret, "", "the plaintext copy must leave the document")
        XCTAssertEqual(store.secret(for: SentinelWebhookSecret.reference), secret)
    }

    func testMigrationKeepsTheDocumentWhenTheStoreRefusesTheWrite() {
        let store = PersistentTestStore(behavior: .refuseWrites)
        var doc = document(secret: secret)
        let outcome = SentinelWebhookSecret.migrate(document: &doc, store: store)

        guard case .kept = outcome else {
            return XCTFail("a refused write must roll back to keeping the document, got \(outcome)")
        }
        XCTAssertEqual(doc.sentinel.webhookSecret, secret, "rollback leaves the original bytes in place")
        XCTAssertNil(store.secret(for: SentinelWebhookSecret.reference))
    }

    func testMigrationKeepsTheDocumentWhenTheReadBackDisagrees() {
        let store = PersistentTestStore(behavior: .lieOnRead)
        var doc = document(secret: secret)
        let outcome = SentinelWebhookSecret.migrate(document: &doc, store: store)

        guard case .kept = outcome else {
            return XCTFail("an unverifiable write must not blank the document, got \(outcome)")
        }
        XCTAssertEqual(doc.sentinel.webhookSecret, secret)
    }

    func testMigrationKeepsTheDocumentWithAVolatileStore() {
        let store = VolatileSecretStore()
        var doc = document(secret: secret)
        let outcome = SentinelWebhookSecret.migrate(document: &doc, store: store)

        guard case .kept = outcome else {
            return XCTFail("a non-persistent store cannot carry the secret across restarts, got \(outcome)")
        }
        XCTAssertEqual(doc.sentinel.webhookSecret, secret)
        XCTAssertNil(store.secret(for: SentinelWebhookSecret.reference),
                     "the volatile copy is cleaned up, never left as a second plaintext home")
    }

    func testMigrationIsANoOpWhenTheDocumentCarriesNoSecret() {
        let store = PersistentTestStore()
        var doc = document(secret: "")
        XCTAssertEqual(SentinelWebhookSecret.migrate(document: &doc, store: store), .nothingToDo)
        XCTAssertEqual(doc.sentinel.webhookSecret, "")
    }

    // MARK: - Resolution

    func testResolvePrefersTheDocumentValueSoRollbackKeepsSigning() {
        let store = PersistentTestStore(
            seeded: [SentinelWebhookSecret.reference: "store-secret"])
        let doc = document(secret: "document-secret")
        XCTAssertEqual(
            SentinelWebhookSecret.resolve(document: doc, store: store),
            "document-secret",
            "an un-migrated or rolled-back document must keep signing with its own value")
    }

    func testResolveFallsBackToTheStoreAfterMigration() {
        let store = PersistentTestStore(
            seeded: [SentinelWebhookSecret.reference: secret])
        let doc = document(secret: "")
        XCTAssertEqual(SentinelWebhookSecret.resolve(document: doc, store: store), secret)
    }

    func testResolveIsEmptyWhenNeitherSourceHasASecret() {
        XCTAssertEqual(
            SentinelWebhookSecret.resolve(document: document(secret: ""), store: PersistentTestStore()),
            "",
            "no secret means the webhook is honestly unsigned, not signed with a guess")
    }

    // MARK: - Engine

    func testSentinelStatusReportsSignedFromTheMigratedSecret() async {
        let directory = temporaryDirectory()
        let store = PersistentTestStore(seeded: [SentinelWebhookSecret.reference: secret])
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true),
            sentinelSecrets: store
        )
        var doc = document(secret: "", webhookURL: "https://hooks.example.com/abc")

        let signed = await engines.sentinelStatus(document: doc, commandID: nil)
        XCTAssertEqual(signed.metrics["webhookConfigured"]?.boolValue, true)
        XCTAssertEqual(signed.metrics["webhookSigned"]?.boolValue, true,
                       "a migrated (document-blank) secret still counts as configured + signed")

        let withoutStore = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true),
            sentinelSecrets: PersistentTestStore()
        )
        let unsigned = await withoutStore.sentinelStatus(document: doc, commandID: nil)
        XCTAssertEqual(unsigned.metrics["webhookSigned"]?.boolValue, false,
                       "no store entry is a real unsigned state, not a fabricated signed one")

        doc.sentinel.webhookSecret = "document-still-carries-it"
        let rolledBack = await withoutStore.sentinelStatus(document: doc, commandID: nil)
        XCTAssertEqual(rolledBack.metrics["webhookSigned"]?.boolValue, true,
                       "rollback: the document value alone must still drive the signed flag")
    }

    func testWebhookSignsWithTheMigratedSecretAndCarriesAVerifiableHMAC() async throws {
        let catcher = try WebhookCatcher()
        let directory = temporaryDirectory()
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        let store = PersistentTestStore()
        var doc = document(
            secret: secret,
            webhookURL: "http://127.0.0.1:\(catcher.port)/hook"
        )
        XCTAssertEqual(SentinelWebhookSecret.migrate(document: &doc, store: store), .migrated)
        _ = await settings.apply(doc)

        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true),
            sentinelSecrets: store
        )
        let outcome = await engines.postLockdownWebhook(config: doc.sentinel, trigger: "unit-test")
        XCTAssertEqual(outcome.status, 200, outcome.outcome)

        let capture = try XCTUnwrap(catcher.wait(), "the webhook request never arrived")
        let signature = try XCTUnwrap(capture.headers["x-ppx-signature"])
        let timestamp = try XCTUnwrap(capture.headers["x-ppx-timestamp"])
        XCTAssertNotEqual(signature, "unsigned", "the migrated keychain secret must sign")
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data("\(timestamp).\(Digest.sha256Hex(capture.body))".utf8),
            using: SymmetricKey(data: Data(secret.utf8))
        )
        let expected = "t=\(timestamp),v1=" + mac.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(signature, expected, "the receiver must be able to recompute this HMAC")
    }

    func testWebhookIsHonestlyUnsignedWithoutAnySecret() async throws {
        let catcher = try WebhookCatcher()
        let directory = temporaryDirectory()
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true),
            sentinelSecrets: PersistentTestStore()
        )
        let doc = document(
            secret: "",
            webhookURL: "http://127.0.0.1:\(catcher.port)/hook"
        )
        let outcome = await engines.postLockdownWebhook(config: doc.sentinel, trigger: "unit-test")
        XCTAssertEqual(outcome.status, 200, outcome.outcome)

        let capture = try XCTUnwrap(catcher.wait(), "the webhook request never arrived")
        XCTAssertEqual(capture.headers["x-ppx-signature"], "unsigned")
    }
}

// MARK: - Loopback webhook receiver

private enum WebhookCatcherError: Error {
    case setup(String)
}

/// Accepts exactly one HTTP request on an ephemeral loopback port, records its
/// headers and body, and answers 200 so the engine's POST settles quickly.
private final class WebhookCatcher: @unchecked Sendable {
    struct Capture {
        let headers: [String: String]
        let body: Data
    }

    let port: UInt16
    private let listenDescriptor: Int32
    private let lock = NSLock()
    private var stored: Capture?
    private let done = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "ppx.webhook-catcher")

    init() throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WebhookCatcherError.setup("socket errno=\(errno)") }
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            Darwin.close(descriptor)
            throw WebhookCatcherError.setup("inet_pton refused 127.0.0.1")
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(descriptor, 1) == 0 else {
            Darwin.close(descriptor)
            throw WebhookCatcherError.setup("bind/listen errno=\(errno)")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard named == 0 else {
            Darwin.close(descriptor)
            throw WebhookCatcherError.setup("getsockname errno=\(errno)")
        }
        listenDescriptor = descriptor
        port = UInt16(bigEndian: actual.sin_port)
        queue.async { [self] in acceptOne() }
    }

    deinit {
        Darwin.close(listenDescriptor)
    }

    func wait(timeout: TimeInterval = 5) -> Capture? {
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    private func acceptOne() {
        let connection = Darwin.accept(listenDescriptor, nil, nil)
        guard connection >= 0 else { return }
        defer { Darwin.close(connection) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))

        let separator = Data("\r\n\r\n".utf8)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var expectedBody = Int.max
        while data.count < 1_048_576 {
            if let end = data.range(of: separator) {
                if expectedBody == Int.max {
                    let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
                    expectedBody = Self.contentLength(in: head)
                }
                if data.count >= end.upperBound + expectedBody { break }
            }
            let count = Darwin.recv(connection, &buffer, buffer.count, 0)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }

        let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        _ = reply.withUnsafeBytes { Darwin.send(connection, $0.baseAddress, reply.count, 0) }

        if let end = data.range(of: separator) {
            let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
            var headers: [String: String] = [:]
            for line in head.split(separator: "\r\n").dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
            }
            let capture = Capture(headers: headers, body: Data(data[end.upperBound...]))
            lock.lock(); stored = capture; lock.unlock()
        }
        done.signal()
    }

    private static func contentLength(in head: String) -> Int {
        for line in head.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { continue }
            return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }
}
