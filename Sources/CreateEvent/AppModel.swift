import AppKit
import OSLog
import SwiftUI
import EventKit
import EventCore

/// One extracted event with the text the preview shows for its dates and times.
struct EventItem: Identifiable {
    let id = UUID()
    var draft: EventDraft
    var startDate: String
    var endDate: String
    var startTime: String
    var endTime: String
    var included = true
    /// Left out only because the text named no date; entering one includes the event again.
    var waitsForDate = false
}

@MainActor
final class AppModel: ObservableObject {
    @Published var source = ""

    // All events of the current extraction. The fields below edit the selected one; `commitEditor()`
    // writes them back before anything reads the list.
    @Published var items: [EventItem] = []
    @Published var selected = 0
    @Published var draft = EventDraft()
    @Published var startDate = ""
    @Published var endDate = ""
    @Published var startTime = ""
    @Published var endTime = ""
    @Published var status = ""
    @Published var busy = false
    @Published var saving = false
    @Published var saved = false
    @Published var showsComposer = true
    @Published var calendars: [EKCalendar] = []
    @Published var calendarID = UserDefaults.standard.string(forKey: "calendarID") ?? ""
    @Published var showSettings = false
    @Published var model = UserDefaults.standard.string(forKey: "model") ?? "openrouter/free"
    @Published var allowPaidModels = UserDefaults.standard.bool(forKey: "allowPaidModels")
    @Published var provider = ExtractionProvider(rawValue: UserDefaults.standard.string(forKey: "provider") ?? "") ?? .openRouter
    @Published var localModels: [LocalModel] = []
    @Published var localModelID = ""
    @Published var discovering = false
    @Published var modelStatus = ""
    @Published var germanDates = UserDefaults.standard.object(forKey: "germanDates") as? Bool ?? (Locale.current.language.languageCode?.identifier == "de")

    // What is already in the calendars around each new event, by the id of the item.
    @Published var spans: [UUID: EventSpan] = [:]
    @Published var periods: [UUID: LoadedPeriod] = [:]
    @Published var calendarAccess = EKEventStore.authorizationStatus(for: .event) == .fullAccess
    @Published var calendarRevision = 0
    /// Replaced in tests, which have no calendar access.
    var readCalendar: @Sendable ([UUID: DateInterval], Set<String>) async -> [UUID: LoadedPeriod] = { [reader = CalendarReader()] in
        await reader.events(in: $0, hiding: $1)
    }

    /// All calendars, also read-only and subscribed ones, for choosing which to compare with.
    @Published var allCalendars: [EKCalendar] = []
    /// Stored as the hidden ones, so that a calendar added later is compared with by default.
    @Published var hiddenCalendars = Set(UserDefaults.standard.stringArray(forKey: "hiddenCalendars") ?? [])

    func setCalendar(_ id: String, shown: Bool) {
        if shown { hiddenCalendars.remove(id) } else { hiddenCalendars.insert(id) }
        UserDefaults.standard.set(hiddenCalendars.sorted(), forKey: "hiddenCalendars")
    }

    private let store = EKEventStore()
    private let extractionLog = Logger(subsystem: "org.aieventextractor.mac", category: "extraction")
    private var extraction: Task<Void, Never>?
    private var generation = UUID()
    private var discoveryGeneration = UUID()
    var onExtractionFinished: (() -> Void)?

    var presentation: DatePresentation { DatePresentation(locale: germanDates ? Locale(identifier: "de_DE") : .current) }

    func changeDatePreference(from old: Bool, to new: Bool) {
        let previous = DatePresentation(locale: old ? Locale(identifier: "de_DE") : .current)
        let updated = DatePresentation(locale: new ? Locale(identifier: "de_DE") : .current)

        func convert(_ input: String, date: Bool) -> String {
            guard let wire = try? previous.wire(input, date: date) else { return input }
            return updated.display(wire, date: date)
        }

        startDate = convert(startDate, date: true)
        endDate = convert(endDate, date: true)
        startTime = convert(startTime, date: false)
        endTime = convert(endTime, date: false)
        for index in items.indices where index != selected {
            items[index].startDate = convert(items[index].startDate, date: true)
            items[index].endDate = convert(items[index].endDate, date: true)
            items[index].startTime = convert(items[index].startTime, date: false)
            items[index].endTime = convert(items[index].endTime, date: false)
        }
        commitEditor()
        UserDefaults.standard.set(new, forKey: "germanDates")
    }

    func selectProvider(_ value: ExtractionProvider) {
        cancel()
        provider = value
        localModels = []
        discoveryGeneration = UUID()
        localModelID = UserDefaults.standard.string(forKey: "localModel.\(value.rawValue)") ?? ""
        UserDefaults.standard.set(value.rawValue, forKey: "provider")
        status = ""
        modelStatus = ""
        if value.isLocal { Task { await discoverLocalModels() } }
    }

    func discoverLocalModels() async {
        guard provider.isLocal else { return }
        let requested = provider
        discoveryGeneration = UUID()
        let token = discoveryGeneration
        discovering = true
        localModels = []
        modelStatus = "Checking \(requested.name) models…"
        defer { if discoveryGeneration == token { discovering = false } }
        do {
            let models = try await LocalModelClient().discover(requested)
            guard discoveryGeneration == token, provider == requested else { return }
            localModels = models
            if !models.contains(where: { $0.id == localModelID }) { localModelID = models.first?.id ?? "" }
            modelStatus = models.isEmpty ? "No usable models found in \(requested.name). Check the model download and server, then refresh." : "Found \(models.count) \(requested.name) model(s)."
        } catch is CancellationError { }
        catch { if discoveryGeneration == token { modelStatus = error.localizedDescription } }
    }

    func receive(_ text: String) {
        cancel()
        source = text
        items = []
        selected = 0
        draft = EventDraft()
        syncFields()
        status = ""
    }

    /// Show a new extraction. Every event starts included, the first one opened.
    func load(_ drafts: [EventDraft]) {
        items = drafts.map { draft in
            EventItem(draft: draft,
                      startDate: presentation.display(draft.startDate, date: true),
                      endDate: presentation.display(draft.endDate, date: true),
                      startTime: presentation.display(draft.startTime, date: false),
                      endTime: presentation.display(draft.endTime, date: false))
        }
        selected = 0
        draft = items.first?.draft ?? EventDraft()
        syncFields()

        // One event without a date must not block saving the others. A single event stays chosen.
        updateSpans()
        if items.count > 1 {
            for index in items.indices where spans[items[index].id] == nil {
                items[index].included = false
                items[index].waitsForDate = true
            }
        }
    }

    // MARK: Existing events

    var selectedID: UUID? { items.indices.contains(selected) ? items[selected].id : nil }

    /// The items including the unsaved edits of the opened one.
    private var editedItems: [EventItem] {
        var result = items
        guard result.indices.contains(selected) else { return result }
        result[selected].draft = draft
        result[selected].startDate = startDate
        result[selected].endDate = endDate
        result[selected].startTime = startTime
        result[selected].endTime = endTime
        return result
    }

    /// Changes whenever the existing events have to be looked up again.
    var calendarRequest: [String] {
        ["\(calendarAccess)", "\(calendarRevision)", hiddenCalendars.sorted().joined(separator: ",")] + editedItems.flatMap {
            [$0.id.uuidString, $0.startDate, $0.endDate, $0.startTime, $0.endTime, $0.draft.timeZone, "\($0.draft.allDay)"]
        }
    }

    private func span(of item: EventItem) -> EventSpan? {
        // Only the dates matter here; a missing title or a broken link is reported on saving.
        var item = item
        item.draft.title = "-"
        item.draft.url = ""
        item.draft.location = ""
        item.draft.notes = ""
        // All-day events have no zone in the calendar and are compared by this Mac's days.
        if item.draft.allDay { item.draft.timeZone = TimeZone.current.identifier }
        guard let event = try? validated(item) else { return nil }
        return EventSpan(start: event.start, end: event.end, allDay: item.draft.allDay)
    }

    func updateSpans() {
        var updated: [UUID: EventSpan] = [:]
        for item in editedItems { updated[item.id] = span(of: item) }
        if updated != spans { spans = updated }
        for index in items.indices where items[index].waitsForDate && updated[items[index].id] != nil {
            items[index].included = true
            items[index].waitsForDate = false
        }
    }

    func refreshCalendarContext() async {
        updateSpans()
        guard calendarAccess, !spans.isEmpty else { return }

        // Wait for a pause in typing, but show the first result right away.
        if !periods.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
        }
        let loaded = await readCalendar(spans.mapValues { $0.window() }, hiddenCalendars)
        guard !Task.isCancelled else { return }
        periods = loaded
    }

    /// Existing events around an item; nil while they are loading or without calendar access.
    func events(for id: UUID) -> [BusyEvent]? {
        guard let span = spans[id], let period = periods[id], period.window == span.window() else { return nil }
        return period.events
    }

    func overlapCount(for id: UUID) -> Int? {
        guard let span = spans[id], let events = events(for: id) else { return nil }
        return events.filter(span.overlaps).count
    }

    /// Open another event for editing and keep the edits of the one that was open.
    func select(_ index: Int) {
        guard items.indices.contains(index), index != selected else { return }
        commitEditor()
        selected = index
        let item = items[index]
        draft = item.draft
        (startDate, endDate, startTime, endTime) = (item.startDate, item.endDate, item.startTime, item.endTime)
    }

    func commitEditor() {
        guard items.indices.contains(selected) else { return }
        items[selected].draft = draft
        items[selected].startDate = startDate
        items[selected].endDate = endDate
        items[selected].startTime = startTime
        items[selected].endTime = endTime
    }

    var includedCount: Int { items.filter(\.included).count }

    /// A preview is shown when the model found at least one event with a title.
    var hasPreview: Bool { items.contains { !$0.draft.title.isEmpty } || !draft.title.isEmpty }

    var showsPreview: Bool { !saved && !showsComposer && !busy && hasPreview }

    func receive(_ text: String, automatic: Bool) {
        receive(text)
        showsComposer = !automatic
        if automatic { extract() }
    }

    func cancel() {
        extraction?.cancel()
        generation = UUID()
        busy = false
    }

    func syncFields() {
        startDate = presentation.display(draft.startDate, date: true)
        endDate = presentation.display(draft.endDate, date: true)
        startTime = presentation.display(draft.startTime, date: false)
        endTime = presentation.display(draft.endTime, date: false)
        saved = false
    }

    func setAllDay(_ value: Bool) {
        guard draft.allDay != value else { return }
        let updated = draft.settingAllDay(value)
        draft.allDay = updated.allDay

        // Keep the user's edited dates and times. Fill only clocks that were empty.
        if !value {
            if startTime.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                startTime = presentation.display(updated.startTime, date: false)
            }
            if endTime.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                endTime = presentation.display(updated.endTime, date: false)
            }
            if endDate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { endDate = startDate }
        }
    }

    func extract() {
        cancel()
        saved = false
        busy = true
        status = ""
        let input = source
        let selectedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let paidEnabled = allowPaidModels
        let selectedProvider = provider
        let selectedLocalModel = LocalModel(id: localModelID, provider: selectedProvider)
        let requestedAt = Date()
        let displayZone = TimeZone.current
        let token = generation
        extraction = Task {
            do {
                let result: [EventDraft]
                if selectedProvider.isLocal {
                    guard localModels.contains(selectedLocalModel) else { throw DraftError("Refresh and choose an available local model first.") }
                    result = try await LocalModelClient().extract(text: input, model: selectedLocalModel,
                                                                  now: requestedAt, zone: displayZone)
                } else {
                    let key = try OpenRouterCredential.read()
                    guard !key.isEmpty else { throw DraftError("Bitte zuerst den OpenRouter-API-Schlüssel in den Einstellungen speichern.") }
                    result = try await OpenRouterClient().extract(text: input, key: key, model: selectedModel,
                                                                  allowPaid: paidEnabled, now: requestedAt, zone: displayZone)
                }
                guard generation == token, !Task.isCancelled else { return }
                load(EventExtraction.resolve(result, source: input, now: requestedAt, zone: displayZone))
                showsComposer = false
                status = ""
                busy = false
                extractionLog.info("Preview ready")
                onExtractionFinished?()
            } catch is CancellationError { }
            catch {
                if generation == token {
                    extractionLog.error("Preview unavailable")
                    status = selectedProvider == .openRouter
                        ? "\(error.localizedDescription) Gewähltes Modell: \(selectedModel)."
                        : error.localizedDescription
                    busy = false
                    onExtractionFinished?()
                }
            }
        }
    }

    /// The opened event as it would be saved.
    func currentEvent() throws -> ValidatedEvent {
        try validated(EventItem(draft: draft, startDate: startDate, endDate: endDate,
                                startTime: startTime, endTime: endTime))
    }

    private func validated(_ item: EventItem) throws -> ValidatedEvent {
        var value = item.draft
        value.startDate = try presentation.wire(item.startDate, date: true)
        value.endDate = try presentation.wire(item.endDate, date: true)
        if !value.allDay {
            value.startTime = try presentation.wire(item.startTime, date: false)
            value.endTime = try presentation.wire(item.endTime, date: false)
        }
        return try value.validated()
    }

    @discardableResult
    func loadCalendars() async -> Bool {
        do {
            // Full access is needed to list real calendars for the user's explicit choice.
            let granted = try await store.requestFullAccessToEvents()
            calendarAccess = granted
            guard granted else { throw DraftError("Calendar access was denied. Enable Create Event in System Settings → Privacy & Security → Calendars, then try again.") }
            allCalendars = store.calendars(for: .event)
                .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            calendars = allCalendars.filter(\.allowsContentModifications)
            if !calendars.contains(where: { $0.calendarIdentifier == calendarID }) {
                calendarID = calendars.first(where: { $0.calendarIdentifier == store.defaultCalendarForNewEvents?.calendarIdentifier })?.calendarIdentifier ?? calendars.first?.calendarIdentifier ?? ""
            }
            UserDefaults.standard.set(calendarID, forKey: "calendarID")
            status = calendars.isEmpty ? "No writable calendar is available. Add one in Calendar, then refresh." : ""
            return !calendars.isEmpty
        } catch { status = error.localizedDescription; return false }
    }

    /// Fill the calendar picker at launch. Without prior permission this waits for "Termin erstellen",
    /// so macOS does not ask before the user wants to save anything.
    func loadCalendarsIfAuthorized() async {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess, calendars.isEmpty else { return }
        await loadCalendars()
    }

    func confirmAndSave() async {
        guard !saved, !busy, !saving else { return }
        saving = true
        defer { saving = false }

        // The first confirmation may also trigger macOS's Calendar permission prompt.
        if EKEventStore.authorizationStatus(for: .event) != .fullAccess || calendarID.isEmpty || calendars.isEmpty {
            guard await loadCalendars() else { return }
        }
        save()
    }

    func save() {
        commitEditor()
        do {
            guard !saved, !busy else { throw DraftError("The event is not ready to save.") }
            let chosen = items.filter(\.included)
            guard !chosen.isEmpty else { throw DraftError("Choose at least one event.") }

            // Check every chosen event before writing any, so that nothing is saved halfway.
            var values: [ValidatedEvent] = []
            for item in chosen {
                do { values.append(try validated(item)) }
                catch where chosen.count > 1 {
                    if let index = items.firstIndex(where: { $0.id == item.id }) { select(index) }
                    let name = item.draft.title.isEmpty ? "Ohne Titel" : item.draft.title
                    throw DraftError("„\(name)“: \(error.localizedDescription)")
                }
            }

            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                throw DraftError("Connect Calendar first. If permission changed, reconnect it.")
            }
            guard let calendar = store.calendar(withIdentifier: calendarID), calendar.allowsContentModifications else {
                throw DraftError("Choose a writable calendar. Refresh calendars if it was removed.")
            }

            for value in values {
                let event = EKEvent(eventStore: store)
                event.calendar = calendar
                event.title = value.draft.title
                event.startDate = value.start
                event.endDate = value.end
                event.isAllDay = value.draft.allDay
                event.timeZone = value.zone
                event.location = value.draft.location
                event.notes = value.draft.notes
                event.url = value.url
                try store.save(event, span: .thisEvent, commit: false)
            }
            try store.commit()
            saved = true
            status = values.count == 1
                ? "Termin in „\(calendar.title)“ gespeichert."
                : "\(values.count) Termine in „\(calendar.title)“ gespeichert."
        } catch {
            store.reset()
            status = error.localizedDescription
        }
    }
}
