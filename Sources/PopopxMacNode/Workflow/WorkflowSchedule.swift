//
//  WorkflowSchedule.swift
//  PopopxMacNode — P4-02: local-time schedule evaluation.
//
//  The contract is "at most one trigger per local day". Occurrences are built
//  with the workflow's own `Calendar`/`TimeZone`, which means:
//    - a spring-forward gap (02:30 does not exist) resolves to the shifted
//      wall time Foundation picks (03:30 local for America/Los_Angeles) and
//      fires once;
//    - a fall-back repeat (01:30 happens twice) fires on the first `>=`
//      evaluation and the bookmark blocks the second pass of the same day;
//    - everything is evaluated against the persisted `lastFiredDay` bookmark,
//      so a tick storm cannot mint duplicate runs.
//
//  Missed occurrences are a policy decision made by the definition
//  (`skip` / `runOnce`); this type only reports the facts.
//

import Foundation

public struct WorkflowDue: Sendable, Equatable {
    public var isDue: Bool
    public var trigger: WorkflowTriggerKind
    /// The scheduled instant the run represents (today's occurrence, or the
    /// most recent missed one for a catch-up).
    public var scheduledFor: Date?
    /// Local day the bookmark moves to when the run is created.
    public var fireDay: String
    /// Whole scheduled days skipped before today. 0 when the node was away for
    /// less than a day.
    public var missedDays: Int

    public static let notDue = WorkflowDue(
        isDue: false, trigger: .schedule, scheduledFor: nil, fireDay: "", missedDays: 0
    )
}

public enum WorkflowScheduleMath {
    /// "yyyy-MM-dd" in the given timezone, derived from calendar components —
    /// the same shape the bookmark is stored in.
    public static func localDay(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The instant a wall-clock occurrence maps to on one local day. A DST gap
    /// is resolved by Foundation to the shifted wall time; nil only when the
    /// calendar refuses the components outright.
    public static func occurrence(
        onDay day: String,
        schedule: WorkflowSchedule,
        timeZone: TimeZone
    ) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = schedule.hour
        components.minute = schedule.minute
        components.second = 0
        return calendar.date(from: components)
    }

    /// The most recent scheduled day strictly before `today` that matches the
    /// weekday filter, searched over a bounded window (two weeks covers every
    /// weekday pattern; holidays are not modelled).
    private static func latestMatchingDayBefore(
        _ today: String,
        schedule: WorkflowSchedule,
        timeZone: TimeZone
    ) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let todayInstant = occurrence(onDay: today, schedule: schedule, timeZone: timeZone) else {
            return nil
        }
        for offset in 1...14 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: todayInstant) else { return nil }
            let weekday = calendar.component(.weekday, from: day)
            if !schedule.weekdays.isEmpty && !schedule.weekdays.contains(weekday) { continue }
            let dayString = localDay(day, timeZone: timeZone)
            return occurrence(onDay: dayString, schedule: schedule, timeZone: timeZone)
        }
        return nil
    }

    /// Whole scheduled days in `(lastFiredDay, today)` — the days the node was
    /// away for. Weekday-restricted schedules count only matching days. The
    /// window is bounded at 60 days; older bookmarks count as 60.
    public static func missedDays(
        lastFiredDay: String,
        today: String,
        schedule: WorkflowSchedule,
        timeZone: TimeZone
    ) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let firedInstant = occurrence(onDay: lastFiredDay, schedule: schedule, timeZone: timeZone),
              occurrence(onDay: today, schedule: schedule, timeZone: timeZone) != nil else {
            return 0
        }
        var count = 0
        var cursor = firedInstant
        for _ in 0..<61 {
            cursor = calendar.date(byAdding: .day, value: 1, to: cursor) ?? cursor
            if localDay(cursor, timeZone: timeZone) >= today { break }
            let weekday = calendar.component(.weekday, from: cursor)
            if schedule.weekdays.isEmpty || schedule.weekdays.contains(weekday) {
                count += 1
            }
        }
        return count
    }

    public static func evaluate(definition: WorkflowDefinition, now: Date) -> WorkflowDue {
        guard let schedule = definition.schedule,
              let timeZone = TimeZone(identifier: definition.timezone) else {
            return .notDue
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = localDay(now, timeZone: timeZone)
        let weekday = calendar.component(.weekday, from: now)
        let occursToday = schedule.weekdays.isEmpty || schedule.weekdays.contains(weekday)
        let todayOccurrence = occursToday
            ? occurrence(onDay: today, schedule: schedule, timeZone: timeZone)
            : nil
        let firedToday = definition.lastFiredDay == today

        if !firedToday, let occurrence = todayOccurrence, now >= occurrence {
            // A definition created after today's occurrence waits for tomorrow;
            // it did not miss a trigger that predates its existence.
            if definition.lastFiredDay == nil && definition.createdAt > occurrence {
                return .notDue
            }
            let missed = definition.lastFiredDay.map {
                missedDays(lastFiredDay: $0, today: today, schedule: schedule, timeZone: timeZone)
            } ?? 0
            return WorkflowDue(
                isDue: true, trigger: .schedule, scheduledFor: occurrence,
                fireDay: today, missedDays: missed
            )
        }

        // Catch-up: days strictly before today that never fired. Today's own
        // occurrence is handled above and is never reported as "missed".
        if !firedToday, definition.missedRunPolicy == .runOnce,
           let lastFired = definition.lastFiredDay, lastFired < today {
            let missed = missedDays(lastFiredDay: lastFired, today: today, schedule: schedule, timeZone: timeZone)
            if missed > 0 {
                return WorkflowDue(
                    isDue: true, trigger: .missed,
                    scheduledFor: latestMatchingDayBefore(today, schedule: schedule, timeZone: timeZone),
                    fireDay: today, missedDays: missed
                )
            }
        }
        return .notDue
    }
}
