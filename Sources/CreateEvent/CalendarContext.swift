import EventKit
import SwiftUI

/// An event that is already in one of the user's calendars.
struct BusyEvent: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    var color: Color = .gray
}

/// The time a new event would take, independent of its title and other fields.
struct EventSpan: Sendable, Equatable {
    let start: Date
    /// Exclusive, also for all-day events.
    let end: Date
    let allDay: Bool

    /// Timed events of less than a day are shown against the hours, everything else day by day.
    var usesHours: Bool { !allDay && end.timeIntervalSince(start) < 86400 }

    /// All-day entries such as birthdays and holidays do not block time, so they never count.
    func overlaps(_ event: BusyEvent) -> Bool {
        !event.allDay && event.start < end && event.end > start
    }

    /// The period shown next to the event: its day, or its days with one more on either side.
    func window(calendar: Calendar = .current) -> DateInterval {
        let first = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end.addingTimeInterval(-1))
        if usesHours {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: first)!
            return DateInterval(start: first, end: max(nextDay, end))
        }

        // A mistyped year must not load decades of events.
        let to = min(calendar.date(byAdding: .day, value: 2, to: last)!,
                     calendar.date(byAdding: .day, value: 366, to: first)!)
        return DateInterval(start: calendar.date(byAdding: .day, value: -1, to: first)!, end: to)
    }
}

/// The events loaded for one period. The period tells whether they still fit the edited dates.
struct LoadedPeriod: Sendable, Equatable {
    let window: DateInterval
    let events: [BusyEvent]
}

/// Reads existing events away from the main thread; the query is synchronous and can take a moment.
/// The store is created on the first read, which happens only after calendar access was granted.
actor CalendarReader {
    private lazy var store = EKEventStore()

    /// Reads all calendars except the hidden ones.
    func events(in windows: [UUID: DateInterval], hiding hidden: Set<String>) -> [UUID: LoadedPeriod] {
        let shown = store.calendars(for: .event).filter { !hidden.contains($0.calendarIdentifier) }
        return windows.mapValues { window in
            // EventKit would read every calendar when given none.
            guard !shown.isEmpty else { return LoadedPeriod(window: window, events: []) }
            let predicate = store.predicateForEvents(withStart: window.start, end: window.end, calendars: shown)
            var seen = Set<String>()
            let events = store.events(matching: predicate)
                .filter { !Self.isIgnored($0) }
                .sorted { $0.startDate < $1.startDate }
                .compactMap { event -> BusyEvent? in
                    let title = event.title ?? ""
                    // The same event in two calendars, for example a shared one, appears once.
                    let id = "\(title)|\(event.startDate.timeIntervalSince1970)|\(event.endDate.timeIntervalSince1970)"
                    guard seen.insert(id).inserted else { return nil }
                    return BusyEvent(id: id, title: title.isEmpty ? "Ohne Titel" : title,
                                     start: event.startDate, end: event.endDate, allDay: event.isAllDay,
                                     color: event.calendar?.cgColor.map { Color(cgColor: $0) } ?? .gray)
                }
            return LoadedPeriod(window: window, events: events)
        }
    }

    /// Cancelled events and declined invitations take no time.
    private static func isIgnored(_ event: EKEvent) -> Bool {
        event.status == .canceled
            || event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true
    }
}

/// Side-by-side placement of overlapping blocks in the hour view.
enum LaneLayout {
    struct Slot: Equatable {
        let lane: Int
        let count: Int
    }

    /// Expects intervals sorted by start. Blocks that touch the same group share its number of lanes.
    static func slots(for intervals: [DateInterval]) -> [Slot] {
        var result: [Slot] = []
        var lanes: [Date] = []
        var group: [Int] = []

        func closeGroup() {
            result += group.map { Slot(lane: $0, count: lanes.count) }
            lanes = []
            group = []
        }

        for interval in intervals {
            if let latest = lanes.max(), latest <= interval.start { closeGroup() }
            if let free = lanes.firstIndex(where: { $0 <= interval.start }) {
                lanes[free] = interval.end
                group.append(free)
            } else {
                lanes.append(interval.end)
                group.append(lanes.count - 1)
            }
        }
        closeGroup()
        return result
    }
}
