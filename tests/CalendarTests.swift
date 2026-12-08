import Foundation

@main
struct CalendarTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fatalError(message) }
    }

    static func meeting(_ id: String, start: Date) -> CalendarMeeting {
        CalendarMeeting(id: id, title: "Planning", start: start, end: start.addingTimeInterval(1800),
                        calendar: "Work", account: "Google")
    }

    static func main() {
        let now = Date(timeIntervalSince1970: 1800000000)
        let soon = meeting("soon", start: now.addingTimeInterval(300))
        let late = meeting("late", start: now.addingTimeInterval(90))
        let future = meeting("future", start: now.addingTimeInterval(301))
        let started = meeting("started", start: now)
        check(CalendarReminderPolicy.due([soon], now: now, shown: []).map(\.id) == ["soon"], "Reminder must trigger five minutes before")
        check(CalendarReminderPolicy.due([future], now: now, shown: []).isEmpty, "Must not trigger early")
        check(CalendarReminderPolicy.due([soon], now: now, shown: ["soon"]).isEmpty, "Dismissed reminders must not repeat")
        check(CalendarReminderPolicy.due([started], now: now, shown: []).map(\.id) == ["started"], "A just-started meeting still gets its popup")
        check(CalendarReminderPolicy.due([future], now: now, shown: [], lead: 600).map(\.id) == ["future"], "A longer lead time reminds earlier")
        check(CalendarReminderPolicy.due([soon], now: now, shown: [], lead: 60).isEmpty, "A one-minute lead waits until a minute before")
        let wellUnderway = meeting("underway", start: now.addingTimeInterval(-15 * 60))
        check(CalendarReminderPolicy.due([wellUnderway], now: now, shown: []).isEmpty, "No popup once a meeting is well underway")
        let over = meeting("over", start: now.addingTimeInterval(-1800))
        check(CalendarReminderPolicy.due([over], now: now, shown: []).isEmpty, "No popup for meetings that have ended")
        let due = CalendarReminderPolicy.due([soon, late, soon, future], now: now, shown: [])
        check(due.map(\.id) == ["late", "soon"], "Handle wake-up and overlapping events in time order without duplicates")
        let first = CalendarMeeting.occurrenceID(externalID: "event", start: now)
        check(first == CalendarMeeting.occurrenceID(externalID: "event", start: now), "Cross-calendar event identity must be stable")
        check(first != CalendarMeeting.occurrenceID(externalID: "event", start: now.addingTimeInterval(86400)), "Recurring occurrences need separate reminders")
        check(soon.context["calendar"] == "Work", "The recording note must retain source calendar context, next-up time labels")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        check(soon.whenLabel(now: now, calendar: utc) == "in 5 min", "Next up shows minutes for meetings within the hour")
        check(started.whenLabel(now: now, calendar: utc) == "Now", "Next up shows Now once a meeting starts")
        let todayStart = utc.startOfDay(for: now)
        let laterToday = meeting("today", start: todayStart.addingTimeInterval(23 * 3600))
        check(laterToday.whenLabel(now: todayStart.addingTimeInterval(3600), calendar: utc).hasPrefix("Today "), "Later meetings today say Today")
        let tomorrow = meeting("tomorrow", start: todayStart.addingTimeInterval(33 * 3600))
        check(tomorrow.whenLabel(now: todayStart.addingTimeInterval(3600), calendar: utc).hasPrefix("Tomorrow "), "Next-day meetings say Tomorrow")
        let nextWeek = meeting("week", start: todayStart.addingTimeInterval(4 * 86400 + 3600))
        let label = nextWeek.whenLabel(now: todayStart.addingTimeInterval(3600), calendar: utc)
        check(!label.hasPrefix("Today") && !label.hasPrefix("Tomorrow") && !label.hasPrefix("in "), "Later meetings show the weekday")
        print("PASS: five-minute trigger, early/expired suppression, dismiss deduplication, wake-up, overlaps, recurrence, calendar context, next-up time labels")
    }
}
