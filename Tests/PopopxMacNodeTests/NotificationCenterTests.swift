import Foundation
import XCTest
@testable import PopopxMacNode

/// P4-07: the local notification center's own gates — persistence across a
/// restart, master switch, per-category mute, retention pruning, sanitization,
/// the content-free record shape, delivery honesty (denied permission and
/// failures stay visible) and the two hostile-file outcomes the shared ledger
/// already guarantees.
final class NotificationCenterTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-notify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var ledgerURL: URL { root.appendingPathComponent("notifications.json") }

    private func makeCenter(
        deliverer: NotificationDeliverer = SilentNotificationDeliverer(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> NodeNotificationCenter {
        NodeNotificationCenter(url: ledgerURL, deliverer: deliverer, now: now)
    }

    // MARK: - Persistence

    func testPublishedRecordsSurviveARestart() async throws {
        let first = makeCenter()
        let outcome = await first.publish(
            category: .engine, level: .success, title: "引擎完成", message: "shadow_cos 执行完成")
        guard case .recorded(let record) = outcome else {
            return XCTFail("the record must be stored: \(outcome)")
        }
        XCTAssertEqual(record.delivery, .unavailable, "the silent deliverer never claims a banner")

        let second = makeCenter()
        let records = await second.recentRecords(limit: 10)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, record.id)
        XCTAssertEqual(records.first?.category, .engine)
        XCTAssertEqual(records.first?.level, .success)
        XCTAssertEqual(records.first?.message, "shadow_cos 执行完成")
    }

    func testMasterSwitchOffIgnoresWithoutRecordingOrDelivering() async throws {
        let deliverer = RecordingDeliverer()
        let center = makeCenter(deliverer: deliverer)
        _ = await center.control(NotificationControlRequest(verb: "setenabled", enabled: false))
        let outcome = await center.publish(
            category: .system, level: .info, title: "x", message: "y")
        guard case .ignored(let reason) = outcome else {
            return XCTFail("a disabled center must ignore publishes: \(outcome)")
        }
        XCTAssertTrue(reason.contains("off"))
        let count = await center.recordCount()
        XCTAssertEqual(count, 0)
        let deliveries = await deliverer.count()
        XCTAssertEqual(deliveries, 0, "a disabled center must not reach the deliverer")
    }

    // MARK: - Mute

    func testMutedCategoryIsRecordedButNeverDelivered() async throws {
        let deliverer = RecordingDeliverer()
        let center = makeCenter(deliverer: deliverer)
        let muted = await center.control(NotificationControlRequest(verb: "mute", category: "engine"))
        XCTAssertTrue(muted.ok)
        XCTAssertEqual(muted.settings.muted, ["engine"])

        let outcome = await center.publish(
            category: .engine, level: .info, title: "t", message: "m")
        guard case .recorded(let record) = outcome else {
            return XCTFail("a muted category is still recorded: \(outcome)")
        }
        XCTAssertEqual(record.delivery, .muted)
        let deliveries = await deliverer.count()
        XCTAssertEqual(deliveries, 0, "muted means the deliverer is never called")

        let other = await center.publish(
            category: .pairing, level: .info, title: "t", message: "m")
        guard case .recorded(let otherRecord) = other else { return XCTFail("unrecorded") }
        XCTAssertEqual(otherRecord.delivery, .delivered)
        let after = await deliverer.count()
        XCTAssertEqual(after, 1)
    }

    func testUnmuteRestoresDelivery() async throws {
        let deliverer = RecordingDeliverer()
        let center = makeCenter(deliverer: deliverer)
        _ = await center.control(NotificationControlRequest(verb: "mute", category: "update"))
        let unmuted = await center.control(NotificationControlRequest(verb: "unmute", category: "update"))
        XCTAssertTrue(unmuted.ok)
        XCTAssertEqual(unmuted.settings.muted, [])
        let outcome = await center.publish(category: .update, level: .info, title: "t", message: "m")
        guard case .recorded(let record) = outcome else { return XCTFail("unrecorded") }
        XCTAssertEqual(record.delivery, .delivered)
    }

    // MARK: - Retention and bounds

    func testRetentionWindowPrunesOldRecordsOnPublish() async throws {
        let clock = NotificationTestClock()
        let center = makeCenter(now: { clock.now })
        _ = await center.publish(category: .system, level: .info, title: "old", message: "old")
        clock.advance(8 * 86_400)
        _ = await center.publish(category: .system, level: .info, title: "new", message: "new")
        let records = await center.recentRecords(limit: 10)
        XCTAssertEqual(records.map { $0.title }, ["new"],
                       "a 7-day default retention must drop the 8-day-old record")
    }

    func testRetentionVerbValidatesBoundsAndPrunesImmediately() async throws {
        let clock = NotificationTestClock()
        let center = makeCenter(now: { clock.now })
        _ = await center.publish(category: .system, level: .info, title: "old", message: "old")
        clock.advance(3 * 86_400)
        _ = await center.publish(category: .system, level: .info, title: "new", message: "new")

        for bad in [0, 31, -5] {
            let refused = await center.control(NotificationControlRequest(verb: "retention", days: bad))
            XCTAssertFalse(refused.ok, "retention \(bad) must be refused")
        }
        let applied = await center.control(NotificationControlRequest(verb: "retention", days: 2))
        XCTAssertTrue(applied.ok)
        XCTAssertEqual(applied.settings.retentionDays, 2)
        XCTAssertEqual(applied.records.map { $0.title }, ["new"],
                       "lowering the window must prune on the spot")
    }

    func testInboxRingIsBoundedToTheCap() async throws {
        let center = makeCenter()
        for index in 0..<(NodeNotificationLimits.maximumRecords + 5) {
            _ = await center.publish(
                category: .system, level: .info, title: "t\(index)", message: "m")
        }
        let count = await center.recordCount()
        XCTAssertEqual(count, NodeNotificationLimits.maximumRecords)
        let newest = await center.recentRecords(limit: 1)
        XCTAssertEqual(newest.first?.title, "t\(NodeNotificationLimits.maximumRecords + 4)")
    }

    func testClearEmptiesTheInbox() async throws {
        let center = makeCenter()
        _ = await center.publish(category: .system, level: .info, title: "t", message: "m")
        let cleared = await center.control(NotificationControlRequest(verb: "clear"))
        XCTAssertTrue(cleared.ok)
        XCTAssertEqual(cleared.total, 0)
        XCTAssertTrue(cleared.records.isEmpty)
        let count = await center.recordCount()
        XCTAssertEqual(count, 0)
    }

    // MARK: - Content discipline

    func testSanitizationCollapsesLinesAndCapsTheLength() async throws {
        let center = makeCenter()
        let hostile = "line one\r\nline two\ttabbed\u{0007}bell " + String(repeating: "x", count: 400)
        let outcome = await center.publish(
            category: .system, level: .warning, title: "  ", message: hostile)
        guard case .recorded(let record) = outcome else { return XCTFail("unrecorded") }
        XCTAssertFalse(record.message.contains("\n"), "a record is one line")
        XCTAssertFalse(record.message.contains("\r"))
        XCTAssertFalse(record.message.contains("\t"))
        XCTAssertTrue(record.message.hasPrefix("line one line two tabbed bell"))
        XCTAssertLessThanOrEqual(record.message.count, NodeNotificationLimits.maximumMessageLength)
        XCTAssertEqual(record.title, "system", "an empty title falls back to the category")
        let longTitle = String(repeating: "标", count: 200)
        let titled = await center.publish(
            category: .system, level: .info, title: longTitle, message: "m")
        guard case .recorded(let titleRecord) = titled else { return XCTFail("unrecorded") }
        XCTAssertLessThanOrEqual(titleRecord.title.count, NodeNotificationLimits.maximumTitleLength)
    }

    func testRecordShapeCarriesNoPayloadField() async throws {
        let center = makeCenter()
        _ = await center.publish(
            category: .engine, level: .info, title: "t", message: "m")
        // The envelope key named "payload" belongs to the shared ledger
        // format; the *records inside it* must carry the seven content fields
        // and nothing else. Anything extra needs a new design, not a slip.
        let raw = try Data(contentsOf: ledgerURL)
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let document = try XCTUnwrap(envelope["payload"] as? [String: Any])
        let stored = try XCTUnwrap(document["records"] as? [[String: Any]])
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(
            Set(stored[0].keys),
            ["id", "category", "level", "title", "message", "createdAt", "delivery"],
            "the record shape is the contract; the event payload is never a field")
        let records = await center.recentRecords(limit: 1)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(records[0])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(stored[0].keys),
                       "the in-memory model and the stored row must agree")
    }

    // MARK: - Delivery honesty

    func testPermissionDeniedStaysVisibleInTheRecord() async throws {
        let deliverer = RecordingDeliverer(outcome: .permissionDenied)
        let center = makeCenter(deliverer: deliverer)
        let outcome = await center.publish(
            category: .system, level: .info, title: "t", message: "m")
        guard case .recorded(let record) = outcome else { return XCTFail("unrecorded") }
        XCTAssertEqual(record.delivery, .permissionDenied)
        let restarted = makeCenter(deliverer: deliverer)
        let persisted = await restarted.recentRecords(limit: 1)
        XCTAssertEqual(persisted.first?.delivery, .permissionDenied,
                       "the denied state must survive the restart")
    }

    func testDelivererFailureIsRecordedAsFailed() async throws {
        let deliverer = RecordingDeliverer(outcome: .failed("banner queue full"))
        let center = makeCenter(deliverer: deliverer)
        let outcome = await center.publish(
            category: .system, level: .error, title: "t", message: "m")
        guard case .recorded(let record) = outcome else { return XCTFail("unrecorded") }
        XCTAssertEqual(record.delivery, .failed)
    }

    func testTestVerbPublishesAndReportsTheDeliveryOutcome() async throws {
        let deliverer = RecordingDeliverer(outcome: .permissionDenied)
        let center = makeCenter(deliverer: deliverer)
        let report = await center.control(NotificationControlRequest(verb: "test"))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.delivery, .permissionDenied,
                       "the page must be able to render 「权限被拒」 from the report")
        XCTAssertEqual(report.records.first?.category, .system)
        let deliveries = await deliverer.count()
        XCTAssertEqual(deliveries, 1)
    }

    // MARK: - Wire refusals

    func testUnknownVerbsAndCategoriesAreRefused() async throws {
        let center = makeCenter()
        let unknownVerb = await center.control(NotificationControlRequest(verb: "push-remote"))
        XCTAssertFalse(unknownVerb.ok)
        XCTAssertTrue(unknownVerb.detail.contains("push-remote"))

        let unknownCategory = await center.control(
            NotificationControlRequest(verb: "mute", category: "everything"))
        XCTAssertFalse(unknownCategory.ok)
        XCTAssertTrue(unknownCategory.detail.contains("everything"))

        let missingCategory = await center.control(NotificationControlRequest(verb: "mute"))
        XCTAssertFalse(missingCategory.ok)
    }

    func testListClampsTheLimitAndOrdersNewestFirst() async throws {
        let center = makeCenter()
        for index in 0..<5 {
            _ = await center.publish(
                category: .system, level: .info, title: "t\(index)", message: "m")
        }
        let listed = await center.control(NotificationControlRequest(verb: "list", limit: 9_999))
        XCTAssertTrue(listed.ok)
        XCTAssertEqual(listed.total, 5)
        XCTAssertEqual(listed.records.first?.title, "t4")
        let tiny = await center.control(NotificationControlRequest(verb: "list", limit: 2))
        XCTAssertEqual(tiny.records.count, 2)
        XCTAssertEqual(tiny.records.map { $0.title }, ["t4", "t3"])
    }

    // MARK: - Hostile ledgers

    func testCorruptLedgerIsQuarantinedAndTheCenterStaysWritable() async throws {
        try Data("{ not the ledger".utf8).write(to: ledgerURL)
        let center = makeCenter()
        let warning = await center.warning()
        XCTAssertNotNil(warning)
        let readOnly = await center.isReadOnly()
        XCTAssertFalse(readOnly)
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("notifications.json.corrupt-") }
        XCTAssertEqual(quarantined.count, 1, "the corrupt original must be moved aside, not deleted")
        let outcome = await center.publish(
            category: .system, level: .info, title: "t", message: "m")
        guard case .recorded = outcome else {
            return XCTFail("a quarantined ledger does not block new records: \(outcome)")
        }
    }

    func testFutureSchemaIsReadOnlyAndRefusesWrites() async throws {
        let envelope = """
        {"schema_version": 2, "saved_at": "2030-01-01T00:00:00Z", "payload": {"settings": {"enabled": true, "muted": [], "retentionDays": 7}, "records": []}}
        """
        try Data(envelope.utf8).write(to: ledgerURL)
        let center = makeCenter()
        let readOnly = await center.isReadOnly()
        XCTAssertTrue(readOnly, "a newer schema must never be overwritten")

        let outcome = await center.publish(
            category: .system, level: .info, title: "t", message: "m")
        guard case .ignored(let reason) = outcome else {
            return XCTFail("read-only publishes must be ignored, not delivered: \(outcome)")
        }
        XCTAssertTrue(reason.contains("read-only"))
        let refused = await center.control(NotificationControlRequest(verb: "setenabled", enabled: false))
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.readOnly)

        let untouched = try String(contentsOf: ledgerURL, encoding: .utf8)
        XCTAssertTrue(untouched.contains("\"schema_version\": 2")
                        || untouched.contains("\"schema_version\":2"),
                      "the future-schema file must remain byte-identical")
    }
}

// MARK: - Doubles

/// A deliverer the test drives: it counts calls, can answer a scripted
/// outcome, and keeps the last record it saw.
actor RecordingDeliverer: NotificationDeliverer {
    private var outcomes: [NotificationDeliveryOutcome]
    private var delivered: [NodeNotificationRecord] = []

    init(outcome: NotificationDeliveryOutcome = .delivered) {
        self.outcomes = [outcome]
    }

    func deliver(_ record: NodeNotificationRecord) async -> NotificationDeliveryOutcome {
        delivered.append(record)
        return outcomes.isEmpty ? .delivered : outcomes.removeFirst()
    }

    func count() -> Int { delivered.count }
    func last() -> NodeNotificationRecord? { delivered.last }
}

final class NotificationTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        _now = start
    }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return _now }
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        _now = _now.addingTimeInterval(seconds)
    }
}
