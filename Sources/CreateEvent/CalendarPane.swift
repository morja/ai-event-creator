import EventKit
import SwiftUI

/// "2 Überschneidungen", "frei" or nothing while the calendar is still loading.
struct OverlapLabel: View {
    let count: Int?

    var body: some View {
        if let count {
            Text(count == 0 ? "frei" : count == 1 ? "1 Überschneidung" : "\(count) Überschneidungen")
                .foregroundStyle(count == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        }
    }
}

/// The right column: what is already in the calendars around the opened event.
struct CalendarPane: View {
    @ObservedObject var model: AppModel

    @State private var choosesCalendars = false

    private var span: EventSpan? { model.selectedID.flatMap { model.spans[$0] } }
    private var locale: Locale { model.presentation.locale }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.rowSpacing) {
            if let span {
                header(span)
                if !model.calendarAccess {
                    Text("Verbinde deinen Kalender, dann stehen hier die vorhandenen Termine.")
                        .foregroundStyle(.secondary)
                    Button("Kalender verbinden") { Task { await model.loadCalendars() } }
                } else if let events = model.selectedID.flatMap({ model.events(for: $0) }) {
                    if span.usesHours {
                        HourView(span: span, title: model.draft.title, events: events, locale: locale)
                    } else {
                        DayView(span: span, events: events, locale: locale)
                    }
                }
            } else {
                Text("Kalender").foregroundStyle(.secondary)
                Text("Sobald ein gültiges Datum eingetragen ist, stehen hier die Termine in diesem Zeitraum.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Layout.windowPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func header(_ span: EventSpan) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(SpanText.period(span, locale: locale)).foregroundStyle(.secondary)
                Spacer()
                OverlapLabel(count: model.selectedID.flatMap { model.overlapCount(for: $0) })
                if model.calendarAccess {
                    Button { choosesCalendars = true } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Kalender für Überschneidungen auswählen")
                    .popover(isPresented: $choosesCalendars) {
                        ScrollView {
                            CalendarChoice(model: model).padding(16)
                        }
                        .frame(width: 300)
                        .frame(maxHeight: 420)
                    }
                }
            }
            .lineLimit(1)

            // The editor uses the event's own zone; this column always shows the time on this Mac.
            if span.usesHours, let zone = TimeZone(identifier: model.draft.timeZone),
               zone.secondsFromGMT(for: span.start) != TimeZone.current.secondsFromGMT(for: span.start) {
                Text("Uhrzeiten in \(TimeZone.current.identifier)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Which calendars are compared with new events. Used in the settings and next to the preview.
struct CalendarChoice: View {
    @ObservedObject var model: AppModel

    private var accounts: [(name: String, calendars: [EKCalendar])] {
        Dictionary(grouping: model.allCalendars) { $0.source?.title ?? "" }
            .map { (name: $0.key, calendars: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Bei Überschneidungen berücksichtigen").fontWeight(.semibold)
            ForEach(accounts, id: \.name) { account in
                VStack(alignment: .leading, spacing: 6) {
                    if !account.name.isEmpty { Text(account.name).font(.callout).foregroundStyle(.secondary) }
                    ForEach(account.calendars, id: \.calendarIdentifier) { calendar in
                        Toggle(isOn: shown(calendar.calendarIdentifier)) {
                            HStack(spacing: 6) {
                                Circle().fill(calendar.cgColor.map { Color(cgColor: $0) } ?? .gray).frame(width: 8, height: 8)
                                Text(calendar.title).lineLimit(1)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shown(_ id: String) -> Binding<Bool> {
        Binding(get: { !model.hiddenCalendars.contains(id) }, set: { model.setCalendar(id, shown: $0) })
    }
}

/// Dates of a new event as text for the list and the calendar column.
enum SpanText {
    static func period(_ span: EventSpan, locale: Locale) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.dateTemplate = span.usesHours ? "EEEdMMM" : "dMMM"
        // Hour view: name the day only, also when the event runs past midnight.
        return formatter.string(from: span.start, to: span.usesHours ? span.start : span.end.addingTimeInterval(-1))
    }

    static func row(_ span: EventSpan, locale: Locale) -> String {
        if span.usesHours { return text(span.start, "dMMMyyyyjmm", locale) }
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.dateTemplate = "dMMMyyyy"
        return formatter.string(from: span.start, to: span.end.addingTimeInterval(-1))
    }

    static func text(_ date: Date, _ template: String, _ locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }
}

/// One row per day, with a bar along the days the new event takes.
private struct DayView: View {
    let span: EventSpan
    let events: [BusyEvent]
    let locale: Locale

    private var days: [DateInterval] {
        let window = span.window()
        var result: [DateInterval] = []
        var day = window.start
        while day < window.end {
            let next = Calendar.current.date(byAdding: .day, value: 1, to: day)!
            result.append(DateInterval(start: day, end: next))
            day = next
        }
        return result
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(days, id: \.start) { day in row(day) }
            }
        }
    }

    private func row(_ day: DateInterval) -> some View {
        let taken = day.start < span.end && day.end > span.start
        let first = taken && day.start <= span.start
        let last = taken && day.end >= span.end
        return HStack(alignment: .top, spacing: Layout.rowSpacing) {
            Text(SpanText.text(day.start, "EEEdM", locale))
                .monospacedDigit()
                .foregroundStyle(taken ? .primary : .secondary)
                .frame(width: 68, alignment: .leading)
                .padding(.vertical, 6)
            UnevenRoundedRectangle(topLeadingRadius: first ? 3 : 0, bottomLeadingRadius: last ? 3 : 0,
                                   bottomTrailingRadius: last ? 3 : 0, topTrailingRadius: first ? 3 : 0)
                .fill(taken ? Color.accentColor : .clear)
                .frame(width: 6)
                .padding(.top, first ? 4 : 0)
                .padding(.bottom, last ? 4 : 0)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(events.filter { $0.start < day.end && $0.end > day.start }) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(event.allDay ? .gray : event.color).frame(width: 8, height: 8)
                        // One width for all, so the titles line up.
                        Text(time(of: event, on: day)).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .leading)
                        Text(event.title)
                            .lineLimit(2)
                            .foregroundStyle(span.overlaps(event) ? .primary : .secondary)
                    }
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 40, alignment: .top)
        // Drawn behind the bar, so the bar runs through without gaps.
        .background(alignment: .top) { Divider() }
        .accessibilityElement(children: .combine)
    }

    private func time(of event: BusyEvent, on day: DateInterval) -> String {
        if event.allDay || (event.start <= day.start && event.end >= day.end) { return "ganztägig" }
        if event.start >= day.start { return SpanText.text(event.start, "jmm", locale) }
        return "bis \(SpanText.text(event.end, "jmm", locale))"
    }
}

/// The hours of one day with the new event between the existing ones.
private struct HourView: View {
    let span: EventSpan
    let title: String
    let events: [BusyEvent]
    let locale: Locale

    private static let hourHeight: CGFloat = 28
    private static let labelWidth: CGFloat = 44

    private struct Block: Identifiable {
        let id: String
        let title: String
        let interval: DateInterval
        let color: Color
        let new: Bool
        var slot = LaneLayout.Slot(lane: 0, count: 1)
    }

    private var dayStart: Date { span.window().start }

    private func hours(_ date: Date) -> CGFloat { CGFloat(date.timeIntervalSince(dayStart) / 3600) }

    private var blocks: [Block] {
        let window = span.window()
        var result = events.filter { !$0.allDay }.compactMap { event -> Block? in
            guard let visible = DateInterval(start: event.start, end: max(event.start, event.end)).intersection(with: window) else { return nil }
            return Block(id: event.id, title: event.title, interval: visible, color: event.color, new: false)
        }
        result.append(Block(id: "new", title: title.isEmpty ? "Neuer Termin" : title,
                            interval: DateInterval(start: span.start, end: span.end), color: .accentColor, new: true))
        result.sort { ($0.interval.start, $0.new ? 1 : 0) < ($1.interval.start, $1.new ? 1 : 0) }

        // Very short events keep the height of one line, so they also need that much room.
        let slots = LaneLayout.slots(for: result.map { DateInterval(start: $0.interval.start, duration: max($0.interval.duration, 1800)) })
        for index in result.indices { result[index].slot = slots[index] }
        return result
    }

    var body: some View {
        let blocks = blocks
        // A usual day from 8 to 20, extended to whatever happens earlier or later.
        let from = min(8, blocks.map { Int(hours($0.interval.start)) }.min() ?? 8)
        let to = max(20, blocks.map { Int(hours($0.interval.end).rounded(.up)) }.max() ?? 20)
        let allDay = events.filter(\.allDay)

        VStack(alignment: .leading, spacing: Layout.rowSpacing) {
            if !allDay.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(allDay) { event in
                        Text("ganztägig  \(event.title)").lineLimit(1).foregroundStyle(.secondary)
                    }
                }
            }
            ScrollViewReader { reader in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 0) {
                            ForEach(from..<to, id: \.self) { hour in
                                hourLine(hour).frame(height: Self.hourHeight, alignment: .top).id(hour)
                            }
                        }
                        GeometryReader { area in
                            ForEach(blocks) { block in place(block, from: from, width: area.size.width) }
                        }
                        .padding(.leading, Self.labelWidth)
                    }
                }
                .onAppear { reader.scrollTo(max(from, Int(hours(span.start)) - 1), anchor: .center) }
                .onChange(of: span) { _, _ in reader.scrollTo(max(from, Int(hours(span.start)) - 1), anchor: .center) }
            }
        }
    }

    private func hourLine(_ hour: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Divider()
            if hour.isMultiple(of: 2) {
                Text(SpanText.text(dayStart.addingTimeInterval(Double(hour) * 3600), "jmm", locale))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func place(_ block: Block, from: Int, width: CGFloat) -> some View {
        let lane = width / CGFloat(block.slot.count)
        let height = max(CGFloat(block.interval.duration / 3600) * Self.hourHeight, 16) - 1
        return Text(block.title)
            .font(.caption.weight(block.new ? .semibold : .regular))
            .lineLimit(height < 28 ? 1 : 2)
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.top, height < 20 ? 0 : 2)
            .frame(width: lane - 2, height: height, alignment: .topLeading)
            .background(block.color.opacity(block.new ? 0.35 : 0.16))
            .overlay(alignment: .leading) { block.color.frame(width: 3) }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .offset(x: lane * CGFloat(block.slot.lane),
                    y: (hours(block.interval.start) - CGFloat(from)) * Self.hourHeight + 1)
    }
}
