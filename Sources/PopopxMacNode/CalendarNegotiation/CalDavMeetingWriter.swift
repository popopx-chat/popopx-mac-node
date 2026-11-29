//
//  CalDavMeetingWriter.swift
//  PopopxMacNode — the one side effect the schedule negotiator can cause.
//
//  A thin adapter rather than logic: the bridge already knows how to resolve a
//  server, fetch its credential and speak `PUT`, and the engine already decided
//  that the owner approved this exact slot. Keeping the adapter this small is
//  what makes "zero writes before approval" auditable — there is no second code
//  path that could write anything else.
//

import Foundation

public struct CalDavMeetingWriter: ScheduleCalendarWriting {
    private let bridge: CalDavBridge
    private let serverID: String?
    private let calendarPath: String?

    /// - Parameter serverID: `nil` writes to the first usable server in the
    ///   settings document. The console passes an explicit id once the owner
    ///   has more than one.
    /// - Parameter calendarPath: `nil` uses the server's configured collection,
    ///   or the first one discovery finds.
    public init(bridge: CalDavBridge, serverID: String? = nil, calendarPath: String? = nil) {
        self.bridge = bridge
        self.serverID = serverID
        self.calendarPath = calendarPath
    }

    public func write(_ meeting: ScheduleMeeting) async -> ScheduleWriteOutcome {
        let request = CalDavWriteRequest(
            serverID: serverID,
            calendarPath: calendarPath,
            uid: meeting.uid,
            start: meeting.start,
            end: meeting.end,
            timeZoneIdentifier: meeting.timeZoneIdentifier,
            summary: meeting.summary,
            note: meeting.note
        )
        switch await bridge.createEvent(request) {
        case .written(let identifier):
            return .written(identifier: identifier)
        case .refused(let reason):
            return .refused(reason)
        }
    }
}
