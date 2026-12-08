import XCTest
@testable import PopopxMacNode
#if canImport(Darwin)
import Darwin
#endif

/// P4-03: the ten engines' productization contract.
///
/// The audit found that the catalog, switches, cancellation and typed failures
/// already existed; what was missing was (a) a durable, content-free receipt for
/// every direct engine call (console button, paired phone, agent handle,
/// scheduler), (b) a read-only history wire route over it, (c) the real caller
/// behind the morning TV 「按计划」 schedule, and (d) the ledger write discipline
/// extended to the privacy proposal document. These suites hold each of those
/// down, including the failure paths, and pin the receipt's JSON shape so no
/// headline, body, payload or raw sender key can ever leak into the history.

// MARK: - Receipts

final class EngineExecutionReceiptTests: EngineProductizationBase {
    func testConsoleInvokeWritesAReceiptAndTheDocumentCarriesNoContent() async throws {
        let harness = await makeHarness()
        let marker = "SECRET-MARKER-\(UUID().uuidString)"
        let result = await harness.engines.invoke(
            .zerotraceStudio,
            action: "explode",
            payload: ["note": .string(marker)]
        )
        XCTAssertFalse(result.ok, "an unknown action must refuse, not run")

        let records = await harness.engines.recentExecutions(engine: .zerotraceStudio, limit: 10)
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.engine, EngineKind.zerotraceStudio.rawValue)
        XCTAssertEqual(record.action, "explode")
        XCTAssertEqual(record.source, "console")
        XCTAssertNil(record.caller, "the local console has no device identity to record")
        XCTAssertFalse(record.ok)
        XCTAssertEqual(record.errorCategory, NodeErrorCategory.userInput.rawValue)
        XCTAssertGreaterThanOrEqual(record.durationMs, 0)
        XCTAssertGreaterThanOrEqual(record.endedAt, record.startedAt)

        let ledgerText = try ledgerText(harness)
        XCTAssertTrue(ledgerText.contains("explode"), "the receipt itself must be on disk")
        XCTAssertFalse(ledgerText.contains(marker), "payload content must never reach the ledger")
        XCTAssertFalse(ledgerText.contains("\"headline\""), "no result text in the history")
        XCTAssertFalse(ledgerText.contains("\"body\""), "no result body in the history")
    }

    func testReceiptJSONShapeIsTheContentFreeFieldSet() throws {
        let record = EngineExecutionRecord(
            executionID: UUID().uuidString,
            engine: "chrono_ark",
            action: "explode",
            source: "phone",
            caller: "sha256:0123456789ab",
            commandID: "cmd-1",
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_002),
            durationMs: 2_000,
            ok: false,
            errorCategory: "userInput",
            artifacts: 0,
            deterministic: false
        )
        let data = try XCTUnwrap(NodeJSON.encodeLine(record))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(
            Set(root.keys),
            [
                "executionID", "engine", "action", "source", "caller", "commandID",
                "startedAt", "endedAt", "durationMs", "ok", "errorCategory",
                "artifacts", "deterministic"
            ],
            "the receipt gained or lost a field; any content-bearing field is a leak"
        )
        XCTAssertEqual(root["artifacts"] as? Int, 0, "artifacts is the count, never the paths")
    }

    func testPairedPhoneCommandRecordsAHashedCallerNeverTheRawKey() async throws {
        let harness = await makeHarness()
        let key = "ed25519:phone-public-key-\(UUID().uuidString)"
        let command = NodeCommand(
            serviceId: EngineKind.chronoArk.rawValue,
            action: "explode",
            payload: "{}",
            senderPublicKey: key,
            authenticated: true
        )
        let result = await harness.engines.execute(command)
        XCTAssertFalse(result.ok, "the action is unknown; the receipt is what is under test")

        let records = await harness.engines.recentExecutions(engine: .chronoArk, limit: 5)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.source, "phone")
        XCTAssertEqual(record.commandID, command.id)
        XCTAssertNotNil(record.executionID, "the phone path mints the execution id it registered")

        let fingerprint = EngineCallOrigin.fingerprint(of: key)
        XCTAssertEqual(record.caller, fingerprint)
        XCTAssertTrue(fingerprint.hasPrefix("sha256:"))
        let hex = String(fingerprint.dropFirst("sha256:".count))
        XCTAssertEqual(hex.count, 12)
        XCTAssertTrue(hex.allSatisfy { $0.isHexDigit })

        let ledgerText = try ledgerText(harness)
        XCTAssertFalse(ledgerText.contains(key), "the raw sender key must never be persisted")
    }

    func testUnauthenticatedCommandIsRefusedBeforeAnyReceiptExists() async {
        let harness = await makeHarness()
        let command = NodeCommand(
            serviceId: EngineKind.chronoArk.rawValue,
            action: "explode",
            payload: "{}",
            senderPublicKey: "ed25519:not-paired",
            authenticated: false
        )
        let refused = await harness.engines.execute(command)
        XCTAssertFalse(refused.ok)
        let records = await harness.engines.recentExecutions(limit: 50)
        XCTAssertTrue(records.isEmpty, "a refusal at the pairing gate is not an execution")
    }

    func testAgentHandleReceiptKeepsItsMintedExecutionID() async throws {
        let harness = await makeHarness()
        let maybeHandle = await harness.engines.engineHandle(EngineKind.chronoArk.rawValue)
        let handle = try XCTUnwrap(maybeHandle)
        let id = UUID()
        let result = await handle.execute(action: "explode", payload: [:], executionID: id)
        XCTAssertFalse(result.ok)

        let records = await harness.engines.recentExecutions(engine: .chronoArk, limit: 5)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.source, "agent")
        XCTAssertNil(record.caller, "the in-process agent has no device identity")
        XCTAssertEqual(record.executionID, id.uuidString, "cancel needs the id the caller minted")
    }

    func testHistoryIsNewestFirstAndFiltersByEngine() async {
        let harness = await makeHarness()
        _ = await harness.engines.invoke(.zerotraceStudio, action: "explode", payload: [:])
        _ = await harness.engines.invoke(.chronoArk, action: "explode", payload: [:])
        _ = await harness.engines.invoke(.zerotraceStudio, action: "nope", payload: [:])

        let all = await harness.engines.recentExecutions(limit: 10)
        XCTAssertEqual(all.map(\.action), ["nope", "explode", "explode"])
        XCTAssertEqual(
            all.map(\.engine),
            [EngineKind.zerotraceStudio.rawValue, EngineKind.chronoArk.rawValue, EngineKind.zerotraceStudio.rawValue]
        )

        let studioOnly = await harness.engines.recentExecutions(engine: .zerotraceStudio, limit: 10)
        XCTAssertEqual(studioOnly.count, 2)
        XCTAssertEqual(studioOnly.first?.action, "nope")

        let limited = await harness.engines.recentExecutions(limit: 2)
        XCTAssertEqual(limited.count, 2, "limit narrows the page, not the ledger")
    }

    func testLedgerStatusOnAFreshNodeIsClean() async {
        let harness = await makeHarness()
        let status = await harness.engines.executionLedgerStatus()
        XCTAssertEqual(status.recordCount, 0)
        XCTAssertNil(status.warning)
        XCTAssertFalse(status.readOnly)
    }

    func testReceiptsPersistAcrossARelaunch() async throws {
        let harness = await makeHarness()
        let probe = "relaunch-probe-" + UUID().uuidString.prefix(8).lowercased()
        _ = await harness.engines.invoke(.zerotraceStudio, action: probe, payload: [:])

        let ledgerURL = harness.directory
            .appendingPathComponent("ledger", isDirectory: true)
            .appendingPathComponent("engine-executions.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600, "the ledger is owner-only")
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any]
        )
        XCTAssertEqual(envelope["schema_version"] as? Int, 1)

        let relaunched = TenBusinessEngines(
            settings: harness.settings,
            hub: ConsoleEventHub(),
            gate: nil,
            pairedDeviceAllowlist: nil,
            ledgerDirectory: harness.directory.appendingPathComponent("ledger", isDirectory: true)
        )
        let records = await relaunched.recentExecutions(engine: .zerotraceStudio, limit: 10)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.action, probe)
    }

    func testANewerSchemaDocumentIsReadOnlyAndNeverOverwritten() async throws {
        let harness = await makeHarness()
        let ledgerDirectory = harness.directory.appendingPathComponent("ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: ledgerDirectory, withIntermediateDirectories: true)
        let ledgerURL = ledgerDirectory.appendingPathComponent("engine-executions.json")
        let future = Data(#"{"schema_version":2,"saved_at":"2026-12-08T00:00:00Z","payload":{"records":[]}}"#.utf8)
        try future.write(to: ledgerURL)

        let status = await harness.engines.executionLedgerStatus()
        XCTAssertTrue(status.readOnly, "a future schema is not this build's to rewrite")
        XCTAssertNotNil(status.warning)

        _ = await harness.engines.invoke(.chronoArk, action: "explode", payload: [:])
        let after = await harness.engines.executionLedgerStatus()
        XCTAssertEqual(after.recordCount, 1, "the in-memory ring keeps serving")
        XCTAssertTrue(after.readOnly)
        XCTAssertEqual(try Data(contentsOf: ledgerURL), future, "the future document is byte-identical")
    }

    func testACorruptDocumentIsQuarantinedAndTheHistoryRestartsClean() async throws {
        let harness = await makeHarness()
        let ledgerDirectory = harness.directory.appendingPathComponent("ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: ledgerDirectory, withIntermediateDirectories: true)
        let ledgerURL = ledgerDirectory.appendingPathComponent("engine-executions.json")
        try Data("this is not a ledger".utf8).write(to: ledgerURL)

        _ = await harness.engines.invoke(.chronoArk, action: "explode", payload: [:])

        let status = await harness.engines.executionLedgerStatus()
        XCTAssertNotNil(status.warning, "the quarantine must be visible, not silent")
        XCTAssertFalse(status.readOnly, "quarantine recovered a writable document")
        XCTAssertEqual(status.recordCount, 1)
        let entries = try FileManager.default.contentsOfDirectory(atPath: ledgerDirectory.path)
        XCTAssertTrue(
            entries.contains { $0.contains("engine-executions.json.corrupt-") },
            "the corrupt bytes are kept for the owner: \(entries)"
        )
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: ledgerURL)) as? [String: Any]
        )
        XCTAssertEqual(envelope["schema_version"] as? Int, 1, "a fresh document replaced the garbage")
    }
}

// MARK: - The document itself

final class EngineExecutionDocumentTests: XCTestCase {
    private func record(_ index: Int, engine: String = "chrono_ark", at offset: TimeInterval = 0) -> EngineExecutionRecord {
        EngineExecutionRecord(
            executionID: nil,
            engine: engine,
            action: "action-\(index)",
            source: "console",
            caller: nil,
            commandID: nil,
            startedAt: Date(timeIntervalSince1970: 1_000 + offset),
            endedAt: Date(timeIntervalSince1970: 1_001 + offset),
            durationMs: 1,
            ok: true,
            errorCategory: nil,
            artifacts: 0,
            deterministic: false
        )
    }

    func testAppendTrimsToTheMaximumKeepingTheNewest() {
        var document = EngineExecutionDocument.empty
        for index in 0..<(EngineExecutionDocument.maximumRecords + 8) {
            document.append(record(index))
        }
        XCTAssertEqual(document.records.count, EngineExecutionDocument.maximumRecords)
        XCTAssertEqual(document.records.first?.action, "action-8", "the eight oldest fell off")
        XCTAssertEqual(document.records.last?.action, "action-\(EngineExecutionDocument.maximumRecords + 7)")
    }

    func testRecentIsNewestFirstAndFiltersByEngine() {
        var document = EngineExecutionDocument.empty
        document.append(record(1, engine: "chrono_ark"))
        document.append(record(2, engine: "health_sentinel"))
        document.append(record(3, engine: "chrono_ark"))

        XCTAssertEqual(document.recent(engine: nil, limit: 10).map(\.action), ["action-3", "action-2", "action-1"])
        XCTAssertEqual(document.recent(engine: "chrono_ark", limit: 10).map(\.action), ["action-3", "action-1"])
        XCTAssertEqual(document.recent(engine: "ghost", limit: 10).count, 0)
    }

    func testRecentFloorsTheLimitAtOne() {
        var document = EngineExecutionDocument.empty
        document.append(record(1))
        document.append(record(2))
        XCTAssertEqual(document.recent(engine: nil, limit: 0).count, 1)
        XCTAssertEqual(document.recent(engine: nil, limit: -5).count, 1)
    }

    func testOriginLabelsAndCallers() {
        XCTAssertEqual(EngineCallOrigin.localConsole.label, "console")
        XCTAssertNil(EngineCallOrigin.localConsole.caller)
        XCTAssertEqual(EngineCallOrigin.agent.label, "agent")
        XCTAssertNil(EngineCallOrigin.agent.caller)
        XCTAssertEqual(EngineCallOrigin.scheduler.label, "scheduler")
        XCTAssertNil(EngineCallOrigin.scheduler.caller)
        XCTAssertEqual(EngineCallOrigin.pairedDevice(fingerprint: "sha256:ab").label, "phone")
        XCTAssertEqual(EngineCallOrigin.pairedDevice(fingerprint: "sha256:ab").caller, "sha256:ab")
    }

    func testFingerprintIsAStableDigestNotTheKey() {
        let key = "ed25519:AAAABBBBCCCCDDDD"
        let one = EngineCallOrigin.fingerprint(of: key)
        let two = EngineCallOrigin.fingerprint(of: key)
        XCTAssertEqual(one, two, "the same key must always map to the same line")
        XCTAssertNotEqual(one, EngineCallOrigin.fingerprint(of: key + "x"))
        XCTAssertFalse(one.contains("AAAABBBB"), "the raw key material must not survive")
        XCTAssertTrue(one.hasPrefix("sha256:"))
        XCTAssertEqual(String(one.dropFirst("sha256:".count)).count, 12)
    }

    func testUnavailableReportIsHonestEmptiness() {
        let report = EngineHistoryReport.unavailable
        XCTAssertFalse(report.ok, "an unwired node must not look like a clean history")
        XCTAssertTrue(report.records.isEmpty)
        XCTAssertNotNil(report.warning)
        XCTAssertFalse(report.readOnly)
    }

    func testRequestAndReportRoundTripThroughTheWireCodec() throws {
        let request = EngineHistoryRequest(engine: "morning_tv", limit: 5)
        let requestData = try XCTUnwrap(NodeJSON.encodeLine(request))
        XCTAssertEqual(
            try NodeJSON.decoder().decode(EngineHistoryRequest.self, from: requestData),
            request
        )
        let report = EngineHistoryReport(
            ok: true,
            records: [record(1)],
            warning: nil,
            readOnly: false
        )
        let reportData = try XCTUnwrap(NodeJSON.encodeLine(report))
        let decoded = try NodeJSON.decoder().decode(EngineHistoryReport.self, from: reportData)
        XCTAssertEqual(decoded.ok, true)
        XCTAssertEqual(decoded.records, report.records)
    }
}

// MARK: - The history route

final class EngineHistoryRouteTests: EngineProductizationBase {
    func testHistoryRouteRequiresTheBearer() async throws {
        let harness = await makeHarness()
        let server = LocalWebConsoleServer(
            facade: EngineHistoryConsoleFacade(engines: harness.engines),
            port: 19_210
        )
        try await server.start()
        defer { Task { await server.stop() } }
        let reply = try http(port: 19_210, method: "POST", path: ConsoleRoute.engineHistory, token: nil, body: "{}")
        XCTAssertEqual(reply?.status, 401)
    }

    func testHistoryRouteIsPostOnly() async throws {
        let harness = await makeHarness()
        let server = LocalWebConsoleServer(
            facade: EngineHistoryConsoleFacade(engines: harness.engines),
            port: 19_211
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }
        let reply = try http(port: 19_211, method: "GET", path: ConsoleRoute.engineHistory, token: token)
        XCTAssertEqual(reply?.status, 405)
    }

    func testHistoryRouteRejectsUnknownAndOverlongEngineIDs() async throws {
        let harness = await makeHarness()
        let server = LocalWebConsoleServer(
            facade: EngineHistoryConsoleFacade(engines: harness.engines),
            port: 19_212
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let unknown = try http(
            port: 19_212, method: "POST", path: ConsoleRoute.engineHistory, token: token,
            body: #"{"engine":"ghost_engine"}"#
        )
        XCTAssertEqual(unknown?.status, 400, unknown?.body ?? "nil")

        let overlong = try http(
            port: 19_212, method: "POST", path: ConsoleRoute.engineHistory, token: token,
            body: "{\"engine\":\"\(String(repeating: "x", count: 65))\"}"
        )
        XCTAssertEqual(overlong?.status, 400, overlong?.body ?? "nil")
    }

    func testHistoryRouteRoundTripsAnAliasAndRecords() async throws {
        let harness = await makeHarness()
        _ = await harness.engines.invoke(.morningTv, action: "explode", payload: [:])
        _ = await harness.engines.invoke(.chronoArk, action: "explode", payload: [:])
        let server = LocalWebConsoleServer(
            facade: EngineHistoryConsoleFacade(engines: harness.engines),
            port: 19_213
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try http(
            port: 19_213, method: "POST", path: ConsoleRoute.engineHistory, token: token,
            body: #"{"engine":"tv","limit":5}"#
        )
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let data = try XCTUnwrap(reply?.body.data(using: .utf8))
        let report = try NodeJSON.decoder().decode(EngineHistoryReport.self, from: data)
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.records.count, 1, "the alias folded onto morning_tv")
        XCTAssertEqual(report.records.first?.engine, EngineKind.morningTv.rawValue)
        XCTAssertEqual(report.records.first?.action, "explode")
    }

    func testHistoryRouteLimitZeroStillReturnsTheNewestRecord() async throws {
        let harness = await makeHarness()
        _ = await harness.engines.invoke(.zerotraceStudio, action: "explode", payload: [:])
        _ = await harness.engines.invoke(.chronoArk, action: "nope", payload: [:])
        let server = LocalWebConsoleServer(
            facade: EngineHistoryConsoleFacade(engines: harness.engines),
            port: 19_214
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try http(
            port: 19_214, method: "POST", path: ConsoleRoute.engineHistory, token: token,
            body: #"{"limit":0}"#
        )
        let data = try XCTUnwrap(reply?.body.data(using: .utf8))
        let report = try NodeJSON.decoder().decode(EngineHistoryReport.self, from: data)
        XCTAssertEqual(report.records.count, 1, "the floor is one record, never an empty 200")
        XCTAssertEqual(report.records.first?.action, "nope")
    }

    func testHistoryRouteDefaultsToAllEngines() async throws {
        let harness = await makeHarness()
        _ = await harness.engines.invoke(.zerotraceStudio, action: "explode", payload: [:])
        _ = await harness.engines.invoke(.chronoArk, action: "explode", payload: [:])
        let server = LocalWebConsoleServer(
            facade: EngineHistoryConsoleFacade(engines: harness.engines),
            port: 19_215
        )
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try http(port: 19_215, method: "POST", path: ConsoleRoute.engineHistory, token: token, body: "{}")
        let data = try XCTUnwrap(reply?.body.data(using: .utf8))
        let report = try NodeJSON.decoder().decode(EngineHistoryReport.self, from: data)
        XCTAssertEqual(report.records.count, 2)
        XCTAssertEqual(Set(report.records.map(\.engine)).count, 2)
    }

    func testAFacadeWithoutTheEngineLayerAnswersUnavailable() async throws {
        let server = LocalWebConsoleServer(facade: BareHistoryConsoleFacade(), port: 19_216)
        try await server.start()
        let token = await server.token
        defer { Task { await server.stop() } }

        let reply = try http(port: 19_216, method: "POST", path: ConsoleRoute.engineHistory, token: token, body: "{}")
        XCTAssertEqual(reply?.status, 200, reply?.body ?? "nil")
        let data = try XCTUnwrap(reply?.body.data(using: .utf8))
        let report = try NodeJSON.decoder().decode(EngineHistoryReport.self, from: data)
        XCTAssertFalse(report.ok, "the default must not fabricate an empty-but-healthy history")
        XCTAssertTrue(report.records.isEmpty)
        XCTAssertNotNil(report.warning)
    }
}

// MARK: - The morning schedule

final class MorningSchedulerTriggerTests: EngineProductizationBase {
    private func instant(_ hour: Int, _ minute: Int, day: Int = 8) -> Date {
        Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)
        )!
    }

    private var testMorningConfig: MorningTvConfig {
        MorningTvConfig(fireHour: 6, fireMinute: 30, feeds: ["https://feeds.example.test/rss.xml"])
    }

    private func isDue(_ harness: Harness, at date: Date, document: NodeSettings) async -> Bool {
        await harness.engines.morningScheduledDue(now: date, document: document, calendar: .current)
    }

    func testDueInsideTheWindowAndAtBothBoundaries() async {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        let document = await harness.settings.current()
        var due = await isDue(harness, at: instant(6, 30), document: document)
        XCTAssertTrue(due, "the fire minute itself is due")
        due = await isDue(harness, at: instant(6, 40), document: document)
        XCTAssertTrue(due)
        due = await isDue(harness, at: instant(8, 0), document: document)
        XCTAssertTrue(due, "the 90-minute grace closes inclusively")
        due = await isDue(harness, at: instant(6, 29), document: document)
        XCTAssertFalse(due)
        due = await isDue(harness, at: instant(8, 1), document: document)
        XCTAssertFalse(due)
    }

    func testNotDueWithEmptyFeeds() async {
        let harness = await makeHarness(morningConfig: MorningTvConfig(fireHour: 6, fireMinute: 30, feeds: []))
        let document = await harness.settings.current()
        let due = await isDue(harness, at: instant(6, 40), document: document)
        XCTAssertFalse(due)
    }

    func testNotDueWhenTheEngineSwitchIsOff() async {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        var document = await harness.settings.current()
        document.enginesEnabled[EngineKind.morningTv.rawValue] = false
        _ = await harness.settings.apply(document)
        let updated = await harness.settings.current()
        let due = await isDue(harness, at: instant(6, 40), document: updated)
        XCTAssertFalse(due)
    }

    func testNotDueTwiceOnTheSameDay() async {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        var document = await harness.settings.current()
        document.morningTv.lastBroadcastAt = instant(5, 55)
        _ = await harness.settings.apply(document)
        let updated = await harness.settings.current()
        let due = await isDue(harness, at: instant(6, 40), document: updated)
        XCTAssertFalse(due, "one bulletin per day is the schedule's contract")
    }

    func testDueAgainTheNextDay() async {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        var document = await harness.settings.current()
        document.morningTv.lastBroadcastAt = instant(6, 35, day: 7)
        _ = await harness.settings.apply(document)
        let updated = await harness.settings.current()
        let due = await isDue(harness, at: instant(6, 40, day: 8), document: updated)
        XCTAssertTrue(due)
    }

    func testTickReturnsNilAndWritesNoReceiptWhenNotDue() async {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        let counter = CallCounter()
        let result = await harness.engines.morningScheduledTick(now: instant(3, 0), calendar: .current) {
            await counter.bump()
            return CommandResult(engine: .morningTv, ok: true, headline: "injected")
        }
        XCTAssertNil(result)
        let calls = await counter.value
        XCTAssertEqual(calls, 0, "a tick outside the window must not start a broadcast")
        let records = await harness.engines.recentExecutions(engine: .morningTv, limit: 10)
        XCTAssertTrue(records.isEmpty, "an idle tick must not mint a receipt every minute")
    }

    func testTickFiresTheInjectedBroadcasterOnceAndRecordsASchedulerReceipt() async throws {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        let counter = CallCounter()
        let result = await harness.engines.morningScheduledTick(now: instant(6, 40), calendar: .current) {
            await counter.bump()
            return CommandResult(engine: .morningTv, ok: true, headline: "injected broadcast")
        }
        XCTAssertEqual(result?.ok, true)
        let calls = await counter.value
        XCTAssertEqual(calls, 1)

        let records = await harness.engines.recentExecutions(engine: .morningTv, limit: 5)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.source, "scheduler")
        XCTAssertEqual(record.action, "scheduled")
        XCTAssertTrue(record.ok)
        XCTAssertNotNil(record.executionID, "the tick mints the id it registers")
        XCTAssertNil(record.errorCategory)

        let ledgerText = try ledgerText(harness)
        XCTAssertFalse(ledgerText.contains("injected broadcast"), "the receipt carries no result text")
    }

    func testTickFailureIsRecordedAsAFailedSchedulerReceipt() async throws {
        let harness = await makeHarness(morningConfig: testMorningConfig)
        let result = await harness.engines.morningScheduledTick(now: instant(6, 40), calendar: .current) {
            CommandResult(
                engine: .morningTv,
                ok: false,
                headline: "feed fetch failed",
                metrics: ["errorCategory": .string(NodeErrorCategory.externalDependency.rawValue)]
            )
        }
        XCTAssertEqual(result?.ok, false)
        let records = await harness.engines.recentExecutions(engine: .morningTv, limit: 5)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.source, "scheduler")
        XCTAssertFalse(record.ok)
        XCTAssertEqual(record.errorCategory, NodeErrorCategory.externalDependency.rawValue)
    }
}

// MARK: - The write discipline

final class HardenedFileWriteDisciplineTests: XCTestCase {
    private func makeScratch() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-hardened-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    func testWriteCreatesAnOwnerOnlyFileInsideAnOwnerOnlyDirectory() throws {
        let root = makeScratch()
        let url = root.appendingPathComponent("vault/state.json")
        try HardenedFileWrite.write(Data(#"{"a":1}"#.utf8), to: url)

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), #"{"a":1}"#)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(fileAttributes[.posixPermissions] as? Int, 0o600)
        let directory = url.deletingLastPathComponent()
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(directoryAttributes[.posixPermissions] as? Int, 0o700)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(entries.contains { $0.contains(".tmp-") }, "no partial temp file may survive: \(entries)")
    }

    func testRewriteTightensAnExistingLooseFileAndReplacesTheBytes() throws {
        let root = makeScratch()
        let directory = root.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("state.json")
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        try HardenedFileWrite.write(Data("new".utf8), to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600, "the rename installs the hardened temp, not the old mode")
    }

    func testASymlinkTargetIsRefusedAndLeftAlone() throws {
        let root = makeScratch()
        let directory = root.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let real = root.appendingPathComponent("outside.txt")
        try Data("original".utf8).write(to: real)
        let url = directory.appendingPathComponent("state.json")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)

        XCTAssertThrowsError(try HardenedFileWrite.write(Data("hijacked".utf8), to: url)) { error in
            guard case PersistenceError.unsafePath = error else {
                return XCTFail("expected unsafePath, got \(error)")
            }
            XCTAssertEqual((error as? PersistenceError)?.category, .securityViolation)
        }
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "original", "the link was never followed")
    }

    func testABlockedParentIsADirectoryCreationFailure() throws {
        let root = makeScratch()
        let blocker = root.appendingPathComponent("blocked")
        try Data("a regular file where a directory belongs".utf8).write(to: blocker)
        let url = blocker.appendingPathComponent("state.json")

        XCTAssertThrowsError(try HardenedFileWrite.write(Data("x".utf8), to: url)) { error in
            guard case PersistenceError.directoryCreationFailed = error else {
                return XCTFail("expected directoryCreationFailed, got \(error)")
            }
            XCTAssertEqual((error as? PersistenceError)?.category, .retryable)
        }
    }

    func testPersistenceErrorClassificationStaysPinned() {
        XCTAssertEqual(PersistenceError.unsafePath("x").category, .securityViolation)
        XCTAssertEqual(PersistenceError.permissionFailed("x").category, .securityViolation)
        XCTAssertEqual(PersistenceError.writeFailed("x").category, .retryable)
        XCTAssertEqual(PersistenceError.directoryCreationFailed("x").category, .retryable)
        XCTAssertEqual(PersistenceError.readOnly("x").category, .nonRetryable)
        XCTAssertEqual(PersistenceError.incompatibleSchema(found: 2, supported: 1).category, .nonRetryable)
    }
}

// MARK: - Privacy ledger hardening (P4-F10)

final class PrivacyLedgerHardeningTests: XCTestCase {
    private struct NoopProposalExecutor: ProposalExecutor {
        func execute(_ proposal: PrivacyProposal) async -> PrivacyExecution {
            .succeeded("noop", "noop")
        }
    }

    private func makeScratch() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-privacy-ledger-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func makeLedger(url: URL, loadFromDisk: Bool) -> PrivacyProposalLedger {
        PrivacyProposalLedger(
            signer: PrivacyApprovalSigner(key: Data(repeating: 7, count: 32)),
            executor: NoopProposalExecutor(),
            fileURL: url,
            loadFromDisk: loadFromDisk
        )
    }

    func testPersistUsesTheHardenedWriteDiscipline() async throws {
        let root = makeScratch()
        let url = root.appendingPathComponent("privacy/proposals.json")
        let ledger = makeLedger(url: url, loadFromDisk: false)
        await ledger.clearAll()

        let failures = await ledger.persistFailures
        XCTAssertEqual(failures, 0)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let directory = url.deletingLastPathComponent()
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(directoryAttributes[.posixPermissions] as? Int, 0o700)
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains(".tmp-") }
        )

        let reloaded = makeLedger(url: url, loadFromDisk: true)
        let loadError = await reloaded.loadError
        XCTAssertEqual(loadError, "", "the hardened write must produce a document this actor can read back")
    }

    func testAFailedPersistIsCountedNotSilent() async {
        let root = makeScratch()
        let blocker = root.appendingPathComponent("blocked")
        try? Data("not a directory".utf8).write(to: blocker)
        let url = blocker.appendingPathComponent("proposals.json")
        let ledger = makeLedger(url: url, loadFromDisk: false)
        await ledger.clearAll()

        let failures = await ledger.persistFailures
        let error = await ledger.lastPersistError
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(error.isEmpty)
    }

    func testAnUnreadableDocumentIsNeverOverwritten() async throws {
        let root = makeScratch()
        let url = root.appendingPathComponent("privacy/proposals.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("not a proposal ledger".utf8)
        try garbage.write(to: url)

        let ledger = makeLedger(url: url, loadFromDisk: true)
        let loadError = await ledger.loadError
        XCTAssertFalse(loadError.isEmpty, "the unreadable file is remembered")

        await ledger.clearAll()
        let failures = await ledger.persistFailures
        let error = await ledger.lastPersistError
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(error.contains("refusing to overwrite"), error)
        XCTAssertEqual(try Data(contentsOf: url), garbage, "the owner's file is byte-identical")
    }
}

// MARK: - Shared harness

class EngineProductizationBase: XCTestCase {
    struct Harness {
        let engines: TenBusinessEngines
        let settings: SettingsStore
        let directory: URL
    }

    func makeHarness(
        morningConfig: MorningTvConfig? = nil,
        disable: Set<EngineKind> = []
    ) async -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-engine-product-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        var document = NodeSettings()
        for kind in EngineKind.allCases {
            document.enginesEnabled[kind.rawValue] = !disable.contains(kind)
        }
        if let morningConfig {
            document.morningTv = morningConfig
        }
        _ = await settings.apply(document)
        let engines = TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            gate: nil,
            pairedDeviceAllowlist: nil,
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
        return Harness(engines: engines, settings: settings, directory: directory)
    }

    func ledgerText(_ harness: Harness) throws -> String {
        var url = harness.directory
            .appendingPathComponent("ledger", isDirectory: true)
            .appendingPathComponent("engine-executions.json")
        if !FileManager.default.fileExists(atPath: url.path) {
            // The ledger name is the implementation's; read whatever single JSON
            // document the engine layer wrote so a rename fails loudly here.
            let entries = (try? FileManager.default.contentsOfDirectory(
                atPath: url.deletingLastPathComponent().path
            )) ?? []
            let documents = entries.filter { $0.hasSuffix(".json") }
            guard documents.count == 1 else {
                throw HistoryWireError.setup("expected one ledger document, found \(documents)")
            }
            url = url.deletingLastPathComponent().appendingPathComponent(documents[0])
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: HTTP

    func http(
        port: UInt16,
        method: String,
        path: String,
        token: String?,
        body: String? = nil
    ) throws -> (status: Int, body: String)? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HistoryWireError.setup("socket errno=\(errno)") }
        defer { Darwin.close(descriptor) }
        var budget = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &budget, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw HistoryWireError.setup("inet_pton refused 127.0.0.1")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw HistoryWireError.setup("connect errno=\(errno)") }

        var request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n"
        if let token { request += "X-PPX-Token: \(token)\r\n" }
        if let body {
            request += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        }
        request += "\r\n"
        if let body { request += body }
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw HistoryWireError.setup("send errno=\(errno)") }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: response, encoding: .utf8),
              let headerEnd = text.range(of: "\r\n\r\n") else {
            throw HistoryWireError.setup("malformed response")
        }
        let header = String(text[..<headerEnd.lowerBound])
        let statusLine = header.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw HistoryWireError.setup("no status line")
        }
        let payload = String(text[headerEnd.upperBound...])
        return (status, payload)
    }
}

private enum HistoryWireError: Error { case setup(String) }

private actor CallCounter {
    private(set) var value = 0
    func bump() { value += 1 }
}

/// Only the history route is forwarded through the real engine layer; every
/// other requirement keeps the protocol default or a never-called stub, the
/// same shape `WorkflowTests` uses for its route probes.
private final class EngineHistoryConsoleFacade: NodeConsoleFacade, @unchecked Sendable {
    private let engines: TenBusinessEngines

    init(engines: TenBusinessEngines) {
        self.engines = engines
    }

    func snapshot() async -> ConsoleSnapshot { fatalError("the history route does not read the snapshot") }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the history route does not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the history route never invokes an engine directly")
    }
    func openInFinder(path: String) async {}

    func engineHistory(engine: EngineKind?, limit: Int) async -> EngineHistoryReport {
        let status = await engines.executionLedgerStatus()
        let records = await engines.recentExecutions(engine: engine, limit: limit)
        return EngineHistoryReport(ok: true, records: records, warning: status.warning, readOnly: status.readOnly)
    }
}

/// The same stubs without an `engineHistory` override: proves the protocol
/// default reports honest emptiness instead of a fabricated clean history.
private final class BareHistoryConsoleFacade: NodeConsoleFacade, @unchecked Sendable {
    func snapshot() async -> ConsoleSnapshot { fatalError("the history route does not read the snapshot") }
    func events() -> AsyncStream<ConsoleEvent> { AsyncStream { $0.finish() } }
    func startInstall() async {}
    func cancelInstall() async {}
    func setEngineEnabled(_ kind: EngineKind, enabled: Bool) async {}
    func rotatePairing() async -> PairingOffer? { nil }
    func pairingQR(pixelSize: Int) async -> QRAsset? { nil }
    func revokePairing(publicKey: String) async -> Bool { false }
    func updateSettings(_ settings: NodeSettings) async -> NodeSettings { settings }
    func submitWireCommand(_ text: String) async -> CommandResult { fatalError("the history route does not run commands") }
    func invokeEngine(_ kind: EngineKind, action: String, payload: [String: JSONValue]) async -> CommandResult {
        fatalError("the history route never invokes an engine directly")
    }
    func openInFinder(path: String) async {}
}
