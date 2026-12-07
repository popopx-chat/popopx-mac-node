import XCTest
@testable import PopopxMacNode

/// P1-05 Scheduler State: `ledger/scheduler.json` keeps terminal job records
/// and the idempotency evidence for them. The tests that matter are the
/// restart ones — a succeeded idempotency key must still refuse a replay in the
/// next process — and the failure ones: corruption is quarantined with its
/// bytes kept, a newer schema is never overwritten, and a symlink path is
/// refused on both read and write.
final class SchedulerRecordLedgerTests: XCTestCase {
    private enum WaitFailure: Error {
        case timeout
    }

    private struct Harness {
        let directory: URL
        var historyURL: URL { directory.appendingPathComponent("scheduler.json") }
    }

    private func makeHarness(maximumRecords: Int = 32) -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-scheduler-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        _ = maximumRecords
        return Harness(directory: directory)
    }

    private func waitFor(
        _ scheduler: EngineScheduler,
        id: String,
        state: SchedulerTaskState,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> SchedulerRecord {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let record = await scheduler.record(id), record.state == state {
                return record
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let current = await scheduler.record(id)?.state.rawValue ?? "missing"
        XCTFail("job \(id) did not reach \(state.rawValue); it is \(current)", file: file, line: line)
        throw WaitFailure.timeout
    }

    private struct Envelope: Encodable {
        var schema_version: Int
        var updated_at: Date
        var records: [SchedulerPersistedRecord]
    }

    private func writeEnvelope(
        _ records: [SchedulerPersistedRecord],
        schemaVersion: Int = SchedulerRecordHistoryState.currentSchemaVersion,
        to url: URL
    ) throws {
        let data = try NodeJSON.encoder(prettyPrinted: true).encode(
            Envelope(schema_version: schemaVersion, updated_at: Date(), records: records)
        )
        try data.write(to: url)
    }

    private func persistedRecords(at url: URL) throws -> [SchedulerPersistedRecord] {
        let data = try Data(contentsOf: url)
        return try FileSchedulerRecordLedger.decode(data).records
    }

    // MARK: - Restart behaviour

    func testSucceededHistoryAndIdempotencySurviveRestart() async throws {
        let harness = makeHarness()
        let first = EngineScheduler(historyURL: harness.historyURL)
        let submission = await first.submit(SchedulerJob(id: "job-1", idempotencyKey: "k-1") {})
        XCTAssertEqual(submission, .accepted(id: "job-1"))
        _ = try await waitFor(first, id: "job-1", state: .succeeded)

        let onDisk = try persistedRecords(at: harness.historyURL)
        XCTAssertEqual(onDisk.map(\.id), ["job-1"])
        XCTAssertEqual(onDisk.first?.idempotencyKey, "k-1")
        XCTAssertEqual(onDisk.first?.state, .succeeded)
        XCTAssertEqual(onDisk.first?.attempts, 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: harness.historyURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let second = EngineScheduler(historyURL: harness.historyURL)
        let restored = await second.record("job-1")
        XCTAssertEqual(restored?.state, .succeeded, "terminal history must survive the restart")
        XCTAssertNotNil(restored?.finishedAt)
        let records = await second.records(limit: 50)
        XCTAssertEqual(records.map(\.id), ["job-1"])

        let replay = await second.submit(SchedulerJob(id: "job-1-replay", idempotencyKey: "k-1") {})
        XCTAssertEqual(replay, .deduplicated(id: "job-1"), "a restart must not open a replay hole")
        let fresh = await second.submit(SchedulerJob(id: "job-2", idempotencyKey: "k-2") {})
        XCTAssertEqual(fresh, .accepted(id: "job-2"))
        _ = try await waitFor(second, id: "job-2", state: .succeeded)

        let afterBoth = try persistedRecords(at: harness.historyURL)
        XCTAssertEqual(afterBoth.map(\.id), ["job-1", "job-2"])
    }

    func testFailedJobCanBeResubmittedAfterRestart() async throws {
        struct Boom: Error {}
        let harness = makeHarness()
        let first = EngineScheduler(historyURL: harness.historyURL)
        _ = await first.submit(SchedulerJob(id: "job-fail", idempotencyKey: "k-fail") { throw Boom() })
        let failed = try await waitFor(first, id: "job-fail", state: .failed)
        XCTAssertNotNil(failed.lastError)

        let second = EngineScheduler(historyURL: harness.historyURL)
        let retry = await second.submit(SchedulerJob(id: "job-fail-2", idempotencyKey: "k-fail") {})
        XCTAssertEqual(retry, .accepted(id: "job-fail-2"), "failed work may be resubmitted, as within one process")
        _ = try await waitFor(second, id: "job-fail-2", state: .succeeded)
    }

    func testNonTerminalRowsAreNotAdopted() async throws {
        let harness = makeHarness()
        let running = SchedulerPersistedRecord(
            id: "interrupted",
            idempotencyKey: "k-interrupted",
            priority: .normal,
            state: .running,
            attempts: 1,
            maximumAttempts: 1,
            cost: 1,
            submittedAt: Date(),
            startedAt: Date(),
            finishedAt: nil,
            lastError: nil
        )
        let done = SchedulerPersistedRecord(
            id: "done",
            idempotencyKey: "k-done",
            priority: .normal,
            state: .succeeded,
            attempts: 1,
            maximumAttempts: 1,
            cost: 1,
            submittedAt: Date(),
            startedAt: Date(),
            finishedAt: Date(),
            lastError: nil
        )
        try writeEnvelope([running, done], to: harness.historyURL)

        let scheduler = EngineScheduler(historyURL: harness.historyURL)
        let interrupted = await scheduler.record("interrupted")
        XCTAssertNil(interrupted, "a persisted running row has no task behind it and must not be revived")
        let adopted = await scheduler.record("done")
        XCTAssertEqual(adopted?.state, .succeeded, "the control row proves the file was parsed")
        let status = await scheduler.historyStatus()
        XCTAssertTrue(status.warning?.contains("non-terminal") == true)

        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.runningCount, 0)
        XCTAssertEqual(snapshot.counts[.succeeded], 1)

        // The interrupted key must not block a resubmission.
        let resubmit = await scheduler.submit(SchedulerJob(id: "interrupted-2", idempotencyKey: "k-interrupted") {})
        XCTAssertEqual(resubmit, .accepted(id: "interrupted-2"))
    }

    // MARK: - Failure handling

    func testCorruptHistoryIsQuarantinedWithBytesPreserved() async throws {
        let harness = makeHarness()
        let garbage = Data("<not json at all>".utf8)
        try garbage.write(to: harness.historyURL)

        let scheduler = EngineScheduler(historyURL: harness.historyURL)
        let status = await scheduler.historyStatus()
        XCTAssertTrue(status.warning?.contains("已隔离") == true, "corruption must be reported, not hidden")
        XCTAssertFalse(status.readOnly)

        let names = try FileManager.default.contentsOfDirectory(atPath: harness.directory.path)
        let quarantined = try XCTUnwrap(names.first { $0.hasPrefix("scheduler.json.corrupt-") })
        let kept = try Data(contentsOf: harness.directory.appendingPathComponent(quarantined))
        XCTAssertEqual(kept, garbage, "the original bytes must survive the quarantine")

        _ = await scheduler.submit(SchedulerJob(id: "job-1") {})
        _ = try await waitFor(scheduler, id: "job-1", state: .succeeded)
        let healed = try persistedRecords(at: harness.historyURL)
        XCTAssertEqual(healed.map(\.id), ["job-1"])
        let healedStatus = await scheduler.historyStatus()
        XCTAssertNil(healedStatus.warning, "a successful write clears the load warning")
    }

    func testFutureSchemaIsReadOnlyAndNeverOverwritten() async throws {
        let harness = makeHarness()
        let future = Data(
            #"{"schema_version":99,"updated_at":"2026-12-07T00:00:00Z","records":[]}"#.utf8
        )
        try future.write(to: harness.historyURL)

        let scheduler = EngineScheduler(historyURL: harness.historyURL)
        let status = await scheduler.historyStatus()
        XCTAssertTrue(status.readOnly)
        XCTAssertTrue(status.warning?.contains("schema") == true)

        _ = await scheduler.submit(SchedulerJob(id: "job-1") {})
        _ = try await waitFor(scheduler, id: "job-1", state: .succeeded)

        let bytes = try Data(contentsOf: harness.historyURL)
        XCTAssertEqual(bytes, future, "a newer schema must survive this build's run untouched")
        let after = await scheduler.historyStatus()
        XCTAssertEqual(after.writeFailures, 0, "a read-only document is skipped on purpose, not a write failure")
    }

    func testSymlinkHistoryPathIsRefusedOnReadAndWrite() async throws {
        let harness = makeHarness()
        let target = harness.directory.appendingPathComponent("target.json")
        let original = Data(
            #"{"schema_version":1,"updated_at":"2026-12-07T00:00:00Z","records":[]}"#.utf8
        )
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: harness.historyURL, withDestinationURL: target)

        let scheduler = EngineScheduler(historyURL: harness.historyURL)
        let loaded = await scheduler.historyStatus()
        XCTAssertTrue(loaded.warning?.contains("symbolic link") == true || loaded.warning?.contains("路径不安全") == true)

        _ = await scheduler.submit(SchedulerJob(id: "job-1") {})
        _ = try await waitFor(scheduler, id: "job-1", state: .succeeded)

        let status = await scheduler.historyStatus()
        XCTAssertGreaterThanOrEqual(status.writeFailures, 1, "O_NOFOLLOW must refuse writing through the link")
        let untouched = try Data(contentsOf: target)
        XCTAssertEqual(untouched, original, "the symlink target must not be replaced or rewritten")
    }

    func testHistoryAndRingAreBoundedByMaximumRecords() async throws {
        let harness = makeHarness()
        let scheduler = EngineScheduler(maximumConcurrency: 4, maximumCost: 16, maximumRecords: 16, historyURL: harness.historyURL)
        for index in 0..<20 {
            _ = await scheduler.submit(SchedulerJob(id: "bulk-\(index)") {})
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let snapshot = await scheduler.snapshot()
            let terminal = SchedulerTaskState.allCases
                .filter(\.isTerminal)
                .reduce(0) { $0 + (snapshot.counts[$1] ?? 0) }
            if terminal == 20 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let onDisk = try persistedRecords(at: harness.historyURL)
        XCTAssertLessThanOrEqual(onDisk.count, 16, "the on-disk ring must stay bounded between submits")
        XCTAssertEqual(onDisk.last?.id, "bulk-19", "the newest records are the ones kept")
    }
}
