//
//  CalendarNegotiationTests.swift
//  PopopxMacNodeTests — the A2A schedule negotiation's contract.
//
//  Five rules are asserted here, in the order the privacy brief names them:
//  busy time is cut out of what is offered, outgoing frames carry no calendar
//  text, counter-offers converge, nothing is written before the owner's HMAC
//  receipt is consumed, and a consumed receipt cannot write twice.
//

import XCTest
@testable import PopopxMacNode

final class CalendarNegotiationTests: XCTestCase {
    private static let zone = TimeZone(identifier: "Asia/Shanghai")!

    // MARK: Fixtures

    private func moment(day: Int = 7, hour: Int, minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    /// 2026-12-07 is a Monday.
    private func monday(hour: Int, minute: Int = 0) -> Date {
        moment(day: 7, hour: hour, minute: minute)
    }

    private func day(_ offset: Int, hour: Int, minute: Int = 0) -> Date {
        moment(day: 7 + offset, hour: hour, minute: minute)
    }

    private func freeWindows(days: Int = 7, startHour: Int = 10, endHour: Int = 12) -> [FreeSlot] {
        (0..<days).map { offset in
            FreeSlot(start: day(offset, hour: startHour), end: day(offset, hour: endHour))
        }
    }

    private func clock() -> ManualAssistantClock {
        ManualAssistantClock(monday(hour: 9))
    }

    private func makeEngine(
        free: [FreeSlot],
        writer: RecordingWriter,
        clock: ManualAssistantClock,
        config: ScheduleNegotiationConfig = ScheduleNegotiationConfig(enabled: true),
        refusal: String? = nil
    ) -> ScheduleNegotiationEngine {
        ScheduleNegotiationEngine(
            config: config,
            preferences: ScheduleNegotiationPreferences(
                timezoneIdentifier: "Asia/Shanghai",
                meetingMinutes: 30
            ),
            availability: StaticAvailability(slots: free, refusal: refusal),
            writer: writer,
            signer: OneShotApprovalSigner(key: Data(repeating: 0x5A, count: 32)),
            clock: clock
        )
    }

    private func frameJSON(
        _ type: String,
        session: String = "sess-test-0001",
        round: Int,
        slots: [(Date, Date)],
        extra: [String: String] = [:]
    ) -> String {
        let slotsJSON = slots.map { slot in
            "{\"start\":\"\(PrivacyStamp.iso(slot.0))\",\"end\":\"\(PrivacyStamp.iso(slot.1))\"}"
        }.joined(separator: ",")
        var fields = [
            "\"schema\":\"popopx.schedule.negotiate.v1\"",
            "\"type\":\"\(type)\"",
            "\"session_id\":\"\(session)\"",
            "\"round\":\(round)",
            "\"timezone\":\"Asia/Shanghai\"",
            "\"slots\":[\(slotsJSON)]"
        ]
        for (key, value) in extra {
            fields.append("\"\(key)\":\"\(value)\"")
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func jsonObject(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    // MARK: Busy time is cut out

    func testBusyConflictIsRemovedFromCounterOffers() async throws {
        let writer = RecordingWriter()
        let clock = clock()
        // The owner is busy 09:00–09:30 and 10:00–10:30; the peer asks for
        // exactly those two windows.
        let busy = [
            (monday(hour: 9), monday(hour: 9, minute: 30)),
            (monday(hour: 10), monday(hour: 10, minute: 30))
        ]
        let engine = makeEngine(
            free: [
                FreeSlot(start: monday(hour: 9, minute: 30), end: monday(hour: 10)),
                FreeSlot(start: monday(hour: 10, minute: 30), end: monday(hour: 12))
            ],
            writer: writer,
            clock: clock
        )
        let outcome = await engine.receive(json: frameJSON(
            "propose_slots", round: 0, slots: busy
        ))
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.state, .negotiating)
        let reply = try XCTUnwrap(outcome.reply)
        XCTAssertEqual(reply.type, .counterSlots)
        XCTAssertFalse(reply.slots.isEmpty)
        for slot in reply.slots {
            for block in busy {
                XCTAssertFalse(slot.start < block.1 && slot.end > block.0, "offered a slot overlapping a busy block")
            }
        }
        let expected = [
            ScheduleSlot(start: monday(hour: 9, minute: 30), end: monday(hour: 10)),
            ScheduleSlot(start: monday(hour: 10, minute: 30), end: monday(hour: 11))
        ]
        XCTAssertEqual(reply.slots, expected)
        let session = await engine.session(id: "sess-test-0001")
        XCTAssertEqual(session?.ourSlots, expected)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    // MARK: The privacy wall

    func testOutgoingFramesCarryNoCalendarText() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        // The peer sends its whole event: a title, a place, attendees and notes.
        // None of it has a field in the frame, and the reply must not either.
        let peerJSON = """
        {"schema":"popopx.schedule.negotiate.v1","type":"propose_slots","session_id":"sess-leak-0001",\
        "round":0,"timezone":"Asia/Shanghai",\
        "slots":[{"start":"\(PrivacyStamp.iso(monday(hour: 16)))",\
        "end":"\(PrivacyStamp.iso(monday(hour: 16, minute: 30)))",\
        "summary":"Q4-MERGER-SKYLINE","location":"HQ-12F"}],\
        "summary":"Q4-MERGER-SKYLINE","location":"HQ-12F",\
        "attendees":["ceo@example.com"],"notes":"budget 9.9M"}
        """
        let outcome = await engine.receive(json: peerJSON)
        XCTAssertTrue(outcome.ok)
        let reply = try XCTUnwrap(outcome.reply)
        XCTAssertEqual(reply.type, .counterSlots)
        let encoded = try XCTUnwrap(reply.encodedJSON())
        for canary in ["Q4-MERGER-SKYLINE", "HQ-12F", "ceo@example.com", "9.9M", "budget"] {
            XCTAssertFalse(encoded.contains(canary), "outgoing frame leaked \(canary)")
        }
        let frame = jsonObject(encoded)
        XCTAssertEqual(
            Set(frame.keys),
            ["schema", "type", "session_id", "round", "timezone", "slots"]
        )
        for slot in frame["slots"] as? [[String: Any]] ?? [] {
            XCTAssertEqual(Set(slot.keys), ["start", "end"])
            let start = slot["start"] as? String ?? ""
            let end = slot["end"] as? String ?? ""
            XCTAssertTrue(start.hasSuffix("Z"), "start is not UTC: \(start)")
            XCTAssertTrue(end.hasSuffix("Z"), "end is not UTC: \(end)")
        }
    }

    func testApprovalCardCarriesTheSlotAndNoCalendarText() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        let peerJSON = """
        {"schema":"popopx.schedule.negotiate.v1","type":"propose_slots","session_id":"sess-leak-0002",\
        "round":0,"timezone":"Asia/Shanghai",\
        "slots":[{"start":"\(PrivacyStamp.iso(day(1, hour: 10)))",\
        "end":"\(PrivacyStamp.iso(day(1, hour: 10, minute: 30)))",\
        "summary":"SECRET-BOARD-DINNER","location":"PENTHOUSE"}],\
        "summary":"SECRET-BOARD-DINNER","location":"PENTHOUSE"}
        """
        let outcome = await engine.receive(json: peerJSON)
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.state, .awaitingOwnerApproval)
        let card = try XCTUnwrap(outcome.approval)
        XCTAssertEqual(card.slot, ScheduleSlot(start: day(1, hour: 10), end: day(1, hour: 10, minute: 30)))
        XCTAssertEqual(card.schema, "popopx.agent.task.v1")
        XCTAssertFalse(card.receipt.isEmpty)
        let encoded = Self.encoded(card)
        for canary in ["SECRET-BOARD-DINNER", "PENTHOUSE"] {
            XCTAssertFalse(encoded.contains(canary), "approval card leaked \(canary)")
        }
        XCTAssertTrue(writer.writes.isEmpty, "a card is not a write")
    }

    // MARK: Convergence

    func testCounterSlotsConvergeOverMultipleRounds() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        let session = "sess-converge-01"

        let first = await engine.receive(json: frameJSON(
            "propose_slots", session: session, round: 0,
            slots: [(monday(hour: 14), monday(hour: 15))]
        ))
        let firstReply = try XCTUnwrap(first.reply)
        XCTAssertEqual(firstReply.type, .counterSlots)
        XCTAssertEqual(firstReply.slots.first?.start, day(1, hour: 10))

        let second = await engine.receive(json: frameJSON(
            "counter_slots", session: session, round: firstReply.round,
            slots: [(day(1, hour: 9), day(1, hour: 9, minute: 30))]
        ))
        let secondReply = try XCTUnwrap(second.reply)
        XCTAssertEqual(secondReply.type, .counterSlots)
        XCTAssertEqual(second.state, .negotiating)

        let third = await engine.receive(json: frameJSON(
            "counter_slots", session: session, round: secondReply.round,
            slots: [(day(1, hour: 10), day(1, hour: 10, minute: 30))]
        ))
        XCTAssertTrue(third.ok)
        XCTAssertEqual(third.state, .awaitingOwnerApproval)
        let card = try XCTUnwrap(third.approval)
        XCTAssertEqual(card.slot, ScheduleSlot(start: day(1, hour: 10), end: day(1, hour: 10, minute: 30)))
        XCTAssertEqual(third.reply?.type, .consensusReached)
        XCTAssertTrue(writer.writes.isEmpty, "consensus alone must not write")
    }

    func testPeerConsensusOnBusySlotIsRejectedWithACounter() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        let session = "sess-verify-0001"
        let busySlot = (monday(hour: 14), monday(hour: 15))

        let first = await engine.receive(json: frameJSON(
            "propose_slots", session: session, round: 0, slots: [busySlot]
        ))
        let counter = try XCTUnwrap(first.reply)

        let consensus = await engine.receive(json: frameJSON(
            "consensus_reached", session: session, round: counter.round,
            slots: [busySlot]
        ))
        XCTAssertTrue(consensus.ok)
        XCTAssertNil(consensus.approval, "a peer must not be able to name a busy slot into consensus")
        XCTAssertEqual(consensus.reply?.type, .counterSlots)
        XCTAssertEqual(consensus.state, .negotiating)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testRoundLimitDeclinesInsteadOfLooping() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(
            free: freeWindows(),
            writer: writer,
            clock: clock(),
            config: ScheduleNegotiationConfig(enabled: true, maximumRounds: 2)
        )
        let session = "sess-roundlimit"

        let first = await engine.receive(json: frameJSON(
            "propose_slots", session: session, round: 0,
            slots: [(monday(hour: 14), monday(hour: 14, minute: 30))]
        ))
        let r1 = try XCTUnwrap(first.reply)

        let second = await engine.receive(json: frameJSON(
            "counter_slots", session: session, round: r1.round,
            slots: [(monday(hour: 14, minute: 30), monday(hour: 15))]
        ))
        let r2 = try XCTUnwrap(second.reply)

        let third = await engine.receive(json: frameJSON(
            "counter_slots", session: session, round: r2.round,
            slots: [(monday(hour: 15), monday(hour: 15, minute: 30))]
        ))
        XCTAssertFalse(third.ok)
        XCTAssertEqual(third.state, .declined)
        XCTAssertEqual(third.reply?.type, .declined)
        XCTAssertEqual(third.reply?.reason, "round_limit")
        XCTAssertTrue(writer.writes.isEmpty)
    }

    // MARK: The approval gate

    func testNoWriteBeforeTheOwnersReceiptIsAuthorized() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        let session = "sess-gate-000001"
        let agreed = ScheduleSlot(start: day(1, hour: 10), end: day(1, hour: 10, minute: 30))
        let outcome = await engine.receive(json: frameJSON(
            "propose_slots", session: session, round: 0, slots: [(agreed.start, agreed.end)]
        ))
        let card = try XCTUnwrap(outcome.approval)
        XCTAssertTrue(writer.writes.isEmpty, "no approval, no write")

        do {
            _ = try await engine.decide(negotiationID: session, verb: "approve", receipt: "deadbeef")
            XCTFail("a forged receipt was accepted")
        } catch {
            XCTAssertEqual(error as? OneShotApprovalError, .receiptInvalid)
        }
        do {
            _ = try await engine.decide(negotiationID: session, verb: "approve", receipt: "")
            XCTFail("an empty receipt was accepted")
        } catch {}
        XCTAssertTrue(writer.writes.isEmpty, "a refused receipt still wrote")

        let before = await engine.session(id: session)
        XCTAssertEqual(before?.state, .awaitingOwnerApproval)

        let decision = try await engine.decide(negotiationID: session, verb: "approve", receipt: card.receipt)
        XCTAssertTrue(decision.ok)
        XCTAssertEqual(decision.state, .confirmed)
        XCTAssertEqual(writer.writes.count, 1)
        let meeting = try XCTUnwrap(writer.writes.first)
        XCTAssertEqual(meeting.start, agreed.start)
        XCTAssertEqual(meeting.end, agreed.end)
        XCTAssertEqual(meeting.summary, ScheduleNegotiationEngine.meetingSummary)
        XCTAssertEqual(meeting.negotiationID, session)
        XCTAssertEqual(decision.confirmation?.status, "written")
        XCTAssertEqual(decision.reply?.type, .confirmed)

        do {
            _ = try await engine.decide(negotiationID: session, verb: "approve", receipt: card.receipt)
            XCTFail("a replayed approval was accepted")
        } catch {}
        XCTAssertEqual(writer.writes.count, 1, "the approval was consumed; a second write is forbidden")
    }

    func testOwnerRejectionNeverReachesTheWriter() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        let session = "sess-reject-0001"
        let agreed = ScheduleSlot(start: day(1, hour: 10), end: day(1, hour: 10, minute: 30))
        let outcome = await engine.receive(json: frameJSON(
            "propose_slots", session: session, round: 0, slots: [(agreed.start, agreed.end)]
        ))
        let card = try XCTUnwrap(outcome.approval)
        let decision = try await engine.decide(negotiationID: session, verb: "reject", receipt: card.receipt)
        XCTAssertTrue(decision.ok)
        XCTAssertEqual(decision.state, .ownerDeclined)
        XCTAssertTrue(writer.writes.isEmpty)
        do {
            _ = try await engine.decide(negotiationID: session, verb: "approve", receipt: card.receipt)
            XCTFail("an approval after rejection was accepted")
        } catch {}
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testExpiredApprovalCannotWrite() async throws {
        let writer = RecordingWriter()
        let clock = clock()
        let engine = makeEngine(
            free: freeWindows(),
            writer: writer,
            clock: clock,
            config: ScheduleNegotiationConfig(enabled: true, approvalLifetime: 60)
        )
        let session = "sess-expiry-0001"
        let agreed = ScheduleSlot(start: day(1, hour: 10), end: day(1, hour: 10, minute: 30))
        let outcome = await engine.receive(json: frameJSON(
            "propose_slots", session: session, round: 0, slots: [(agreed.start, agreed.end)]
        ))
        let card = try XCTUnwrap(outcome.approval)
        clock.advance(61)
        do {
            _ = try await engine.decide(negotiationID: session, verb: "approve", receipt: card.receipt)
            XCTFail("an expired approval was accepted")
        } catch {}
        XCTAssertTrue(writer.writes.isEmpty)
        let after = await engine.session(id: session)
        XCTAssertEqual(after?.state, .expired)
    }

    // MARK: Frame hygiene

    func testMalformedAndUnknownFramesAreRefused() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock())
        let malformed = await engine.receive(json: "{not json")
        XCTAssertFalse(malformed.ok)

        let wrongSchema = await engine.receive(json: """
        {"schema":"popopx.schedule.negotiate.v0","type":"propose_slots","session_id":"sess-bad-000001","round":0,"timezone":"UTC","slots":[]}
        """)
        XCTAssertFalse(wrongSchema.ok)

        let unknownCounter = await engine.receive(json: frameJSON(
            "counter_slots", session: "sess-unknown-01", round: 1,
            slots: [(day(1, hour: 10), day(1, hour: 10, minute: 30))]
        ))
        XCTAssertFalse(unknownCounter.ok)
        XCTAssertTrue(unknownCounter.detail.contains("propose_slots"))

        let inverted = await engine.receive(json: """
        {"type":"propose_slots","session_id":"sess-bad-000002","round":0,"timezone":"UTC",\
        "slots":[{"start":"2026-12-08T10:00:00Z","end":"2026-12-08T09:00:00Z"}]}
        """)
        XCTAssertFalse(inverted.ok)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testDisabledEngineRefusesFrames() async throws {
        let writer = RecordingWriter()
        let engine = makeEngine(free: freeWindows(), writer: writer, clock: clock(), config: .disabled)
        let outcome = await engine.receive(json: frameJSON(
            "propose_slots", round: 0,
            slots: [(day(1, hour: 10), day(1, hour: 10, minute: 30))]
        ))
        XCTAssertFalse(outcome.ok)
        XCTAssertTrue(outcome.detail.contains("未启用"))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testUnknownKeyInsideSlotIsDroppedOnDecode() throws {
        let json = """
        {"type":"propose_slots","session_id":"sess-slot-000001","round":0,"timezone":"Asia/Shanghai",\
        "slots":[{"start":"2026-12-08T02:00:00Z","end":"2026-12-08T02:30:00Z","summary":"LEAK","location":"HERE"}]}
        """
        let frame = try ScheduleNegotiationFrame.decode(json: json)
        let encoded = try XCTUnwrap(frame.encodedJSON())
        XCTAssertFalse(encoded.contains("LEAK"))
        XCTAssertFalse(encoded.contains("HERE"))
        XCTAssertEqual(frame.slots.first?.minutes, 30)
    }

    func testComposerDeclaresNegotiationAsAsk() async {
        let rows = DeviceRegistryComposer.compose(DeviceRegistryFacts(
            calendarConfigured: true,
            calendarState: "",
            calendarServerCount: 1
        ))
        let calendar = rows.first { $0.deviceID == DeviceRegistryComposer.calendarDeviceID }
        let entry = calendar?.capability(DeviceCapabilities.calendarNegotiate)
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.permissions, .ask)
        XCTAssertEqual(entry?.sensitive, false)
        XCTAssertEqual(DeviceCapabilities.defaultPermission(for: DeviceCapabilities.calendarNegotiate), .ask)
    }

    // MARK: Availability composition

    func testAvailabilityAdapterSubtractsRemoteBusy() async {
        let gateway = StubGateway(free: [
            FreeSlot(start: monday(hour: 10), end: monday(hour: 12))
        ])
        let remote = StubBusy(intervals: [
            RedactedBusyInterval(start: monday(hour: 10, minute: 30), end: monday(hour: 11))
        ])
        let availability = CalendarNegotiationAvailability(gateway: gateway, remote: remote, calendarEnabled: true)
        let result = await availability.freeSlots(
            window: DateInterval(start: monday(hour: 9), end: monday(hour: 13)),
            durationMinutes: 30,
            preferences: ScheduleNegotiationPreferences(timezoneIdentifier: "Asia/Shanghai")
        )
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.slots, [
            FreeSlot(start: monday(hour: 10), end: monday(hour: 10, minute: 30)),
            FreeSlot(start: monday(hour: 11), end: monday(hour: 12))
        ])
        XCTAssertEqual(result.remoteBusyCount, 1)

        let off = CalendarNegotiationAvailability(gateway: gateway, remote: remote, calendarEnabled: false)
        let refused = await off.freeSlots(
            window: DateInterval(start: monday(hour: 9), end: monday(hour: 13)),
            durationMinutes: 30,
            preferences: ScheduleNegotiationPreferences(timezoneIdentifier: "Asia/Shanghai")
        )
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.slots.isEmpty)
    }

    // MARK: CalDAV write

    func testBridgeWriteUsesPutWithPrecondition() async {
        let transport = RecordingCalDavTransport()
        var config = HubConfig.disabled
        config.allowCalDavBridge = true
        config.calDav = CalDavConfig(
            servers: [
                CalDavServerConfig(
                    id: "lan",
                    url: "https://192.168.1.30/remote.php/dav",
                    username: "ada",
                    passwordRef: "caldav/lan/password",
                    calendarPath: "/calendars/ada/home/"
                )
            ],
            lookaheadDays: 14
        )
        let bridge = CalDavBridge(config: config, secrets: VolatileSecretStore(), transport: transport)
        let stored = await bridge.storePassword("s3cret", for: "lan")
        XCTAssertTrue(stored.isStored)

        let outcome = await bridge.createEvent(CalDavWriteRequest(
            uid: "ppx-neg-abcdef012345",
            start: day(1, hour: 10),
            end: day(1, hour: 10, minute: 30),
            timeZoneIdentifier: "Asia/Shanghai",
            summary: ScheduleNegotiationEngine.meetingSummary,
            note: "POPOPX 双人协商"
        ))
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.identifier, "ppx-neg-abcdef012345")
        let request = transport.requests.first
        XCTAssertEqual(request?.method, "PUT")
        XCTAssertEqual(request?.headers["If-None-Match"], "*")
        XCTAssertEqual(request?.headers["Content-Type"], "text/calendar; charset=utf-8")
        XCTAssertTrue(request?.url.path.hasSuffix("/calendars/ada/home/ppx-neg-abcdef012345.ics") ?? false)
        let body = String(data: request?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("BEGIN:VCALENDAR"))
        XCTAssertTrue(body.contains("SUMMARY:POPOPX"))
        XCTAssertTrue(body.contains("DTSTART;TZID=Asia/Shanghai:"))
    }

    func testBridgeWriteRefusesWithoutAServer() async {
        let bridge = CalDavBridge(config: .disabled)
        let outcome = await bridge.createEvent(CalDavWriteRequest(
            uid: "ppx-neg-abcdef012345",
            start: day(1, hour: 10),
            end: day(1, hour: 10, minute: 30),
            timeZoneIdentifier: "Asia/Shanghai",
            summary: "meeting"
        ))
        XCTAssertFalse(outcome.ok)
    }

    func testPutRejectsAPathShapedUID() async {
        let transport = RecordingCalDavTransport()
        let server = CalDavServerConfig(
            id: "lan",
            url: "https://192.168.1.30/remote.php/dav",
            username: "ada",
            passwordRef: "caldav/lan/password"
        )
        let client = try! CalDavClient(config: server, password: "s3cret", transport: transport)
        do {
            _ = try await client.putCalendarObject(
                calendarPath: "/calendars/ada/home/",
                uid: "../../evil",
                ics: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"
            )
            XCTFail("a traversal-shaped uid was accepted")
        } catch {}
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testPutSurfacesANon2xxStatus() async {
        let transport = RecordingCalDavTransport(status: 412)
        let server = CalDavServerConfig(
            id: "lan",
            url: "https://192.168.1.30/remote.php/dav",
            username: "ada",
            passwordRef: "caldav/lan/password"
        )
        let client = try! CalDavClient(config: server, password: "s3cret", transport: transport)
        do {
            _ = try await client.putCalendarObject(
                calendarPath: "/calendars/ada/home/",
                uid: "ppx-neg-abcdef012345",
                ics: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"
            )
            XCTFail("a 412 was accepted")
        } catch {
            XCTAssertEqual(error as? CalDavError, .httpStatus(412))
        }
    }

    // MARK: Helpers

    private static func encoded<T: Encodable>(_ value: T) -> String {
        guard let data = NodeJSON.encodeLine(value) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - Doubles

private struct StaticAvailability: ScheduleAvailabilityProviding {
    var slots: [FreeSlot]
    var refusal: String?

    func freeSlots(
        window: DateInterval,
        durationMinutes: Int,
        preferences: ScheduleNegotiationPreferences
    ) async -> ScheduleAvailability {
        if let refusal { return .refused(refusal) }
        let clipped = slots.compactMap { slot -> FreeSlot? in
            let start = max(slot.start, window.start)
            let end = min(slot.end, window.end)
            guard end.timeIntervalSince(start) >= Double(durationMinutes) * 60 else { return nil }
            return FreeSlot(start: start, end: end)
        }
        return ScheduleAvailability(slots: clipped.sorted { $0.start < $1.start })
    }
}

private final class RecordingWriter: ScheduleCalendarWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ScheduleMeeting] = []

    var writes: [ScheduleMeeting] {
        lock.withLock { recorded }
    }

    func write(_ meeting: ScheduleMeeting) async -> ScheduleWriteOutcome {
        lock.withLock { recorded.append(meeting) }
        return .written(identifier: meeting.uid)
    }
}

private final class StubGateway: CalendarGateway, @unchecked Sendable {
    private let slots: [FreeSlot]

    init(free: [FreeSlot]) {
        self.slots = free
    }

    func authorizationState() async -> String { "fullAccess" }
    func requestFullAccess() async -> String { "fullAccess" }
    func availability(_ probe: CalendarProbe) async -> AvailabilityOutcome {
        AvailabilityOutcome(freeSlots: slots)
    }
    func commit(_ draft: CalendarEventDraft) async -> CalendarCommitOutcome { .refused("test") }
    func reschedule(identifier: String, start: Date, end: Date) async -> CalendarCommitOutcome { .refused("test") }
    func remove(identifier: String) async -> CalendarCommitOutcome { .refused("test") }
    func exists(identifier: String) async -> Bool { false }
}

private struct StubBusy: ScheduleBusyProviding {
    var intervals: [RedactedBusyInterval]
    func busyIntervals(window: DateInterval, zone: TimeZone) async -> [RedactedBusyInterval] {
        intervals
    }
}

private final class RecordingCalDavTransport: CalDavTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [CalDavRequest] = []
    private let status: Int

    init(status: Int = 201) {
        self.status = status
    }

    var requests: [CalDavRequest] {
        lock.withLock { recorded }
    }

    func perform(_ request: CalDavRequest) async throws -> CalDavResponse {
        lock.withLock { recorded.append(request) }
        return CalDavResponse(statusCode: status, headers: ["content-type": "text/calendar"])
    }
}
