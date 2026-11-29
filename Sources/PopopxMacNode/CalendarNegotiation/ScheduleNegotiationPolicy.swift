//
//  ScheduleNegotiationPolicy.swift
//  PopopxMacNode — the configuration, the availability seam and the privacy wall
//  of the local A2A schedule negotiation.
//
//  Three rules shape this file:
//
//  * Availability is composed, never invented: the EventKit gateway answers for
//    the Mac's own calendars with its redaction boundary intact, and a remote
//    CalDAV server contributes busy intervals that are subtracted on the *free*
//    side. The engine never sees an event title, because nothing on this path
//    could carry one.
//  * A preference set is a `CalendarProbe` recipe: working hours, workdays,
//    lunch and buffer come from the same `PrivacyBridgeConfig` the calendar tool
//    already uses, so the console's switches govern both roads.
//  * `SchedulePrivacyWall` owns the two conversions that decide what other
//    people may learn: our free windows reduced to start instants plus the
//    meeting length, and the intersection of a peer's offer with our own free
//    time. Both produce `ScheduleSlot`, which has nowhere to put text.
//

import Foundation

// MARK: - Config

public struct ScheduleNegotiationConfig: Sendable, Equatable {
    public var enabled: Bool
    /// The shortest meeting the node will agree to, and the shortest gap a
    /// remote busy block may leave behind. 15 minutes matches the CalDAV bridge.
    public var minimumMeetingMinutes: Int
    public var maximumMeetingMinutes: Int
    /// Counter-offers exchanged before the node gives up and declines.
    public var maximumRounds: Int
    public var maximumSlotsPerFrame: Int
    public var horizonDays: Int
    /// How far past the peer's own window a counter-offer may look. Without
    /// this, a peer that proposes one busy afternoon and nothing else would
    /// leave the node with no alternative to name — a negotiation that cannot
    /// counter is a negotiation that always fails.
    public var counterLookaheadDays: Int
    public var approvalLifetime: TimeInterval
    public var maximumSessions: Int
    public var retentionHours: Int

    public init(
        enabled: Bool = false,
        minimumMeetingMinutes: Int = 15,
        maximumMeetingMinutes: Int = 240,
        maximumRounds: Int = 6,
        maximumSlotsPerFrame: Int = 8,
        horizonDays: Int = 60,
        counterLookaheadDays: Int = 7,
        approvalLifetime: TimeInterval = 600,
        maximumSessions: Int = 32,
        retentionHours: Int = 168
    ) {
        self.enabled = enabled
        self.minimumMeetingMinutes = minimumMeetingMinutes
        self.maximumMeetingMinutes = maximumMeetingMinutes
        self.maximumRounds = maximumRounds
        self.maximumSlotsPerFrame = maximumSlotsPerFrame
        self.horizonDays = horizonDays
        self.counterLookaheadDays = counterLookaheadDays
        self.approvalLifetime = approvalLifetime
        self.maximumSessions = maximumSessions
        self.retentionHours = retentionHours
    }

    public static let disabled = ScheduleNegotiationConfig()

    public var normalised: ScheduleNegotiationConfig {
        var copy = self
        copy.minimumMeetingMinutes = min(max(copy.minimumMeetingMinutes, 5), 480)
        copy.maximumMeetingMinutes = min(max(copy.maximumMeetingMinutes, copy.minimumMeetingMinutes), 480)
        copy.maximumRounds = min(max(copy.maximumRounds, 1), 12)
        copy.maximumSlotsPerFrame = min(max(copy.maximumSlotsPerFrame, 1), 16)
        copy.horizonDays = min(max(copy.horizonDays, 1), CalendarProbe.maximumWindowDays)
        copy.counterLookaheadDays = min(max(copy.counterLookaheadDays, 0), 30)
        copy.approvalLifetime = min(max(copy.approvalLifetime, 60), 1_800)
        copy.maximumSessions = min(max(copy.maximumSessions, 4), 128)
        copy.retentionHours = min(max(copy.retentionHours, 1), 720)
        return copy
    }
}

// MARK: - Preferences

/// The owner's working habits, already clamped by `PrivacyBridgeConfig`. The
/// meeting length is the owner's default duration: the peer proposes windows,
/// but how long the owner is willing to sit in one is the owner's number.
public struct ScheduleNegotiationPreferences: Sendable, Equatable {
    public var timezoneIdentifier: String
    public var workdayStartHour: Int
    public var workdayEndHour: Int
    public var workdays: [Int]
    public var blockLunch: Bool
    public var lunchStartHour: Int
    public var lunchEndHour: Int
    public var bufferMinutes: Int
    public var meetingMinutes: Int

    public init(
        timezoneIdentifier: String = TimeZone.current.identifier,
        workdayStartHour: Int = 9,
        workdayEndHour: Int = 18,
        workdays: [Int] = [1, 2, 3, 4, 5],
        blockLunch: Bool = false,
        lunchStartHour: Int = 12,
        lunchEndHour: Int = 13,
        bufferMinutes: Int = 0,
        meetingMinutes: Int = 30
    ) {
        self.timezoneIdentifier = timezoneIdentifier
        self.workdayStartHour = workdayStartHour
        self.workdayEndHour = workdayEndHour
        self.workdays = workdays
        self.blockLunch = blockLunch
        self.lunchStartHour = lunchStartHour
        self.lunchEndHour = lunchEndHour
        self.bufferMinutes = bufferMinutes
        self.meetingMinutes = meetingMinutes
    }

    public init(bridges: PrivacyBridgeConfig) {
        let normalised = bridges.normalised
        let zone = normalised.timezoneIdentifier.isEmpty
            ? TimeZone.current.identifier
            : normalised.timezoneIdentifier
        self.init(
            timezoneIdentifier: zone,
            workdayStartHour: normalised.workingStartHour,
            workdayEndHour: normalised.workingEndHour,
            workdays: normalised.workdays.isEmpty ? [1, 2, 3, 4, 5] : normalised.workdays,
            blockLunch: normalised.blockLunch,
            lunchStartHour: normalised.lunchStartHour,
            lunchEndHour: normalised.lunchEndHour,
            bufferMinutes: normalised.bufferMinutes,
            meetingMinutes: normalised.defaultDurationMinutes
        )
    }

    public var timeZone: TimeZone { TimeZone(identifier: timezoneIdentifier) ?? .autoupdatingCurrent }

    /// The probe recipe the availability adapter hands to the gateway. The
    /// engine's minimum becomes the probe's `durationMinutes`, so the EventKit
    /// engine never yields a run shorter than the meeting being negotiated.
    public func probe(start: Date, end: Date, minimumMinutes: Int) -> CalendarProbe {
        CalendarProbe(
            start: start,
            end: end,
            durationMinutes: max(minimumMinutes, 5),
            timeZoneIdentifier: timezoneIdentifier,
            workingStartHour: workdayStartHour,
            workingEndHour: workdayEndHour,
            workdays: workdays,
            blockLunch: blockLunch,
            lunchStartHour: lunchStartHour,
            lunchEndHour: lunchEndHour,
            bufferMinutes: bufferMinutes
        )
    }

    public var validationFailure: String? {
        probe(
            start: Date(timeIntervalSince1970: 0),
            end: Date(timeIntervalSince1970: 86_400),
            minimumMinutes: meetingMinutes
        ).validated()
    }
}

// MARK: - Availability

/// What the engine learns about one window. `refusal` is set when the answer is
/// "cannot tell" — an unavailable calendar must never read as "free".
public struct ScheduleAvailability: Sendable, Equatable {
    public var slots: [FreeSlot]
    public var refusal: String?
    public var remoteBusyCount: Int

    public init(slots: [FreeSlot] = [], refusal: String? = nil, remoteBusyCount: Int = 0) {
        self.slots = slots
        self.refusal = refusal
        self.remoteBusyCount = remoteBusyCount
    }

    public var ok: Bool { refusal == nil }

    public static func refused(_ reason: String) -> ScheduleAvailability {
        ScheduleAvailability(refusal: reason)
    }
}

public protocol ScheduleAvailabilityProviding: Sendable {
    func freeSlots(
        window: DateInterval,
        durationMinutes: Int,
        preferences: ScheduleNegotiationPreferences
    ) async -> ScheduleAvailability
}

/// The remote half of the merge. `CalDavBridge` is the production witness; a
/// test can hand the engine a fixed list without a socket.
public protocol ScheduleBusyProviding: Sendable {
    func busyIntervals(window: DateInterval, zone: TimeZone) async -> [RedactedBusyInterval]
}

extension CalDavBridge: ScheduleBusyProviding {}

/// EventKit first, CalDAV second, subtraction on the free side — the exact
/// composition `PrivacyToolEngine.availability` uses, so the negotiation can
/// never offer a window the calendar tool would call busy.
public struct CalendarNegotiationAvailability: ScheduleAvailabilityProviding {
    private let gateway: any CalendarGateway
    private let remote: (any ScheduleBusyProviding)?
    private let calendarEnabled: Bool

    public init(
        gateway: any CalendarGateway,
        remote: (any ScheduleBusyProviding)? = nil,
        calendarEnabled: Bool = true
    ) {
        self.gateway = gateway
        self.remote = remote
        self.calendarEnabled = calendarEnabled
    }

    public func freeSlots(
        window: DateInterval,
        durationMinutes: Int,
        preferences: ScheduleNegotiationPreferences
    ) async -> ScheduleAvailability {
        guard calendarEnabled else {
            return .refused("日历桥接未开启 / the calendar bridge is off")
        }
        let probe = preferences.probe(start: window.start, end: window.end, minimumMinutes: durationMinutes)
        if let failure = probe.validated() {
            return .refused("偏好不合法 / invalid preferences: \(failure)")
        }
        let outcome = await gateway.availability(probe)
        guard outcome.ok else {
            let reason = outcome.probeRefused ?? outcome.refusal?.rawValue ?? "unavailable"
            return .refused("本地日历不可用 / local calendar unavailable: \(reason)")
        }
        var slots = outcome.freeSlots
        var remoteBusy = 0
        if let remote {
            let busy = await remote.busyIntervals(
                window: DateInterval(start: probe.start, end: probe.end),
                zone: probe.timeZone
            )
            remoteBusy = busy.count
            if !busy.isEmpty {
                slots = CalDavBridge.subtract(
                    busy: busy,
                    from: slots,
                    minimumMinutes: max(durationMinutes, CalDavBridge.minimumSlotMinutes)
                )
            }
        }
        return ScheduleAvailability(slots: slots, remoteBusyCount: remoteBusy)
    }
}

// MARK: - Privacy wall

/// The only conversions from local free time to peer-visible slots, and back.
///
/// `offers` deliberately publishes each window's *start* plus the meeting
/// length instead of the window's real end: the full extent of the owner's
/// afternoon is schedule detail of its own. A peer receives "09:00–09:30", not
/// "09:00–12:00 and again 14:00–18:00".
public enum SchedulePrivacyWall {
    public static func offers(
        from slots: [FreeSlot],
        meetingMinutes: Int,
        maximum: Int
    ) -> [ScheduleSlot] {
        let length = max(meetingMinutes, 5)
        var result: [ScheduleSlot] = []
        for slot in slots.sorted(by: { $0.start < $1.start }) {
            guard slot.minutes >= length else { continue }
            let end = min(slot.end, slot.start.addingTimeInterval(Double(length) * 60))
            let candidate = ScheduleSlot(start: slot.start, end: end)
            if let last = result.last, candidate.start < last.end { continue }
            result.append(candidate)
            if result.count >= maximum { break }
        }
        return result
    }

    public static func common(
        peer: [ScheduleSlot],
        mine: [FreeSlot],
        minimumMinutes: Int
    ) -> [ScheduleSlot] {
        peer.filter { contained($0, in: mine, minimumMinutes: minimumMinutes) }
    }

    public static func contained(
        _ slot: ScheduleSlot,
        in free: [FreeSlot],
        minimumMinutes: Int
    ) -> Bool {
        guard slot.minutes >= max(minimumMinutes, 5) else { return false }
        return free.contains { $0.start <= slot.start && $0.end >= slot.end }
    }
}

// MARK: - Write seam

/// What the owner approved, in the terms the writer needs. Every string is
/// node-authored: the summary is this node's fixed meeting label, the note
/// carries the negotiation id — never anything the peer sent.
public struct ScheduleMeeting: Sendable, Equatable {
    public var negotiationID: String
    public var uid: String
    public var start: Date
    public var end: Date
    public var timeZoneIdentifier: String
    public var summary: String
    public var note: String

    public init(
        negotiationID: String,
        uid: String,
        start: Date,
        end: Date,
        timeZoneIdentifier: String,
        summary: String,
        note: String
    ) {
        self.negotiationID = negotiationID
        self.uid = uid
        self.start = start
        self.end = end
        self.timeZoneIdentifier = timeZoneIdentifier
        self.summary = summary
        self.note = note
    }
}

public enum ScheduleWriteOutcome: Sendable, Equatable {
    case written(identifier: String)
    case refused(String)

    public var identifier: String? {
        if case .written(let value) = self { return value }
        return nil
    }

    public var refusal: String? {
        if case .refused(let value) = self { return value }
        return nil
    }

    public var ok: Bool { identifier != nil }
}

/// The one side effect the negotiation may cause, behind a protocol so a test
/// can prove the zero-write-before-approval rule by counting calls.
public protocol ScheduleCalendarWriting: Sendable {
    func write(_ meeting: ScheduleMeeting) async -> ScheduleWriteOutcome
}
