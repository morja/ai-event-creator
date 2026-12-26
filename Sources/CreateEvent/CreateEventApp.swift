import AppKit
import EventKit
import OSLog
import SwiftUI
import EventCore

/// A plain AppKit entry point. A SwiftUI Settings scene would open its own window on every launch;
/// the settings live in a sheet of the main window instead.
@main
enum CreateEventApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.mainMenu = mainMenu(delegate: delegate)
        app.run()
    }

    /// Text fields need an Edit menu for copy, paste and undo shortcuts.
    @MainActor private static func mainMenu(delegate: AppDelegate) -> NSMenu {
        let menu = NSMenu()

        let appMenu = NSMenu()
        let settings = NSMenuItem(title: "Einstellungen…", action: #selector(AppDelegate.openSettings), keyEquivalent: ",")
        settings.target = delegate
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "AIEventExtractor beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(submenu: appMenu, title: "AIEventExtractor")

        let edit = NSMenu(title: "Bearbeiten")
        edit.addItem(withTitle: "Widerrufen", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Wiederholen", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Ausschneiden", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopieren", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Einsetzen", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Alles auswählen", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(submenu: edit, title: "Bearbeiten")

        let window = NSMenu(title: "Fenster")
        window.addItem(withTitle: "Schließen", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(submenu: window, title: "Fenster")
        return menu
    }
}

private extension NSMenu {
    func addItem(submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    private var window: NSWindow?
    private let serviceLog = Logger(subsystem: "org.aieventextractor.mac", category: "service")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        // The preview is taller than the loading view; centre the grown window again.
        model.onExtractionFinished = { [weak self] in self?.showWindow(recenter: true) }
        Task { await model.loadCalendarsIfAuthorized() }

        // A Services launch is not a default app launch. The service request opens the window itself.
        let defaultLaunch = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? NSNumber)?.boolValue ?? true
        serviceLog.info("Default launch: \(defaultLaunch)")
        if defaultLaunch { showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !model.busy { showWindow() }
        return true
    }

    @objc func openSettings() {
        showWindow()
        model.showSettings = true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    func showWindow(recenter: Bool = false) {
        if window == nil {
            // The content sets the smallest size; above that the window can be resized freely.
            let host = NSHostingController(rootView: ContentView(model: model))
            host.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: host)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.title = "AIEventExtractor"
            window.toolbarStyle = .unified
            let toolbar = NSToolbar(identifier: "main")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
            window.isReleasedWhenClosed = false
            window.delegate = self
            self.window = window
        }

        // The hosting controller reports its height only after layout. Size the window first, then
        // centre it on the screen under the pointer; centring the empty window left it off to one side.
        if let window, !window.isVisible || recenter, let content = window.contentViewController?.view {
            content.layoutSubtreeIfNeeded()
            let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
            var size = content.fittingSize
            if model.showsPreview {
                let wanted = previewSize
                let available = screen.map { window.contentRect(forFrameRect: $0.visibleFrame).size } ?? wanted
                size.width = max(size.width, min(wanted.width, available.width))
                size.height = max(size.height, min(wanted.height, available.height))
            }
            window.setContentSize(size)
            if let visible = screen?.visibleFrame {
                let frame = window.frame
                window.setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2,
                                              y: visible.midY - frame.height / 2))
            }
        }

        // While a window is open the app belongs in the Dock and in Command-Tab. Closing it quits the app.
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        serviceLog.info("App window visible: \(self.window?.isVisible ?? false), frame: \(NSStringFromRect(self.window?.frame ?? .zero))")
    }

    // MARK: Remembered window size

    /// With and without the list of events the preview needs a different width.
    private var previewSizeKey: String { model.items.count > 1 ? "previewSize.several" : "previewSize.single" }

    private var previewSize: NSSize {
        if let stored = UserDefaults.standard.string(forKey: previewSizeKey) {
            let size = NSSizeFromString(stored)
            if size.width > 0, size.height > 0 { return size }
        }
        let list = model.items.count > 1 ? Layout.listWidth : 0
        return NSSize(width: list + Layout.editorWidth + Layout.calendarWidth, height: Layout.previewHeight)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard model.showsPreview, let window else { return }
        UserDefaults.standard.set(NSStringFromSize(window.contentRect(forFrameRect: window.frame).size), forKey: previewSizeKey)
    }

    @objc func createEvent(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        serviceLog.info("Service request received")
        guard let plain = pasteboard.string(forType: .string), !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error.pointee = "Bitte zuerst Text auswählen."
            return
        }
        let text = Self.appendingHiddenLinks(to: plain, from: pasteboard)
        guard text.count <= 30000 else {
            error.pointee = "Bitte höchstens 30.000 Zeichen auswählen."
            return
        }

        // A second invocation must not silently discard an unsaved preview or edited input.
        if !model.source.isEmpty && !model.saved {
            showWindow()
            let alert = NSAlert()
            alert.messageText = "Aktuellen Entwurf ersetzen?"
            alert.informativeText = "Der neu ausgewählte Text ersetzt den noch nicht gespeicherten Termin."
            alert.addButton(withTitle: "Ersetzen")
            alert.addButton(withTitle: "Abbrechen")
            if let window {
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard response == .alertFirstButtonReturn else { return }
                    self?.model.receive(text, automatic: true)
                }
            }
            return
        }

        // Show the loading view right away: the click on the service is the moment macOS still lets
        // the window come to the front, and the Dock icon appears with it.
        model.receive(text, automatic: true)
        showWindow()
    }

    /// Buttons in mails hide their target in rich text only. List those links below the plain text.
    static func appendingHiddenLinks(to text: String, from pasteboard: NSPasteboard) -> String {
        let rich: NSAttributedString?
        if let data = pasteboard.data(forType: .rtf) {
            rich = NSAttributedString(rtf: data, documentAttributes: nil)
        } else if let data = pasteboard.data(forType: .rtfd) {
            rich = NSAttributedString(rtfd: data, documentAttributes: nil)
        } else if let data = pasteboard.data(forType: .html) {
            rich = NSAttributedString(html: data, documentAttributes: nil)
        } else {
            rich = nil
        }
        guard let rich else { return text }

        var lines: [String] = []
        rich.enumerateAttribute(.link, in: NSRange(location: 0, length: rich.length)) { value, range, _ in
            let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
            guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  !text.contains(url.absoluteString) else { return }
            let label = rich.attributedSubstring(from: range).string.trimmingCharacters(in: .whitespacesAndNewlines)
            let line = label.isEmpty ? url.absoluteString : "\(label): \(url.absoluteString)"
            if !lines.contains(line) { lines.append(line) }
        }
        return lines.isEmpty ? text : text + "\n\nLinks:\n" + lines.joined(separator: "\n")
    }
}

extension AppDelegate: NSToolbarDelegate {
    private static let settingsItem = NSToolbarItem.Identifier("settings")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.settingsItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == Self.settingsItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Einstellungen"
        item.toolTip = "Einstellungen"
        item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Einstellungen")
        item.target = self
        item.action = #selector(openSettings)
        return item
    }
}

/// Spacing and sizes of the main window, kept in one place. Rows inside a group sit closer
/// together than the groups themselves.
enum Layout {
    static let windowWidth: CGFloat = 560
    // The preview: list of events (only with several), editor, existing events.
    static let listWidth: CGFloat = 368
    static let editorWidth: CGFloat = 440
    static let calendarWidth: CGFloat = 470
    static let calendarMinWidth: CGFloat = 380
    static let previewHeight: CGFloat = 680
    static let windowPadding: CGFloat = 20
    static let groupSpacing: CGFloat = 16
    static let rowSpacing: CGFloat = 10
    static let groupInset: CGFloat = 8
    static let labelWidth: CGFloat = 64
    /// A date or time field with its picker button; wide enough for a full date.
    static let pickerWidth: CGFloat = 130
}

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.groupSpacing) {
            if model.saved {
                success
            } else if model.showsComposer {
                composer
            } else if model.busy {
                progress
            } else if !model.hasPreview {
                failure
            } else {
                preview
            }
        }
        // The columns of the preview bring their own padding, so their dividers reach the edges.
        .padding(model.showsPreview ? 0 : Layout.windowPadding)
        .frame(minWidth: model.showsPreview ? nil : Layout.windowWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $model.showSettings) { SettingsView(model: model) }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: Layout.groupSpacing) {
            Text("Text für einen Termin einfügen").font(.title3.weight(.semibold))
            GroupBox {
                TextEditor(text: $model.source)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(height: 210)
                    .padding(Layout.groupInset)
                    .accessibilityLabel("Termintext")
            }
            Text("Oder Text in einer anderen App markieren und den Dienst „Termin mit AIEventExtractor erstellen“ wählen. Bei OpenRouter wird der Text dabei übertragen.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Terminvorschau erstellen") {
                    model.showsComposer = false
                    model.extract()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.large)
        }
    }

    private var progress: some View {
        VStack(spacing: Layout.groupSpacing) {
            ProgressView()
            Text("Terminvorschau wird erstellt…").font(.title3)
            Button("Abbrechen") {
                model.cancel()
                model.showsComposer = true
                model.status = ""
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }

    private var failure: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Keine Terminvorschau verfügbar").font(.title3.weight(.medium))
            Text(model.status.isEmpty ? "Bitte Einstellungen und Text prüfen." : model.status)
                .textSelection(.enabled)
            HStack {
                Button("Erneut versuchen") { model.extract() }
                    .buttonStyle(.borderedProminent)
                Button("Text bearbeiten") { model.showsComposer = true }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 220, alignment: .leading)
    }

    private var success: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Termin gespeichert").font(.title3.weight(.medium))
            Text(model.status)
            Button("Neuer Termin") { model.receive("", automatic: false) }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 220, alignment: .leading)
    }

    /// Several events: list, editor and calendar. A single event leaves out the list.
    private var preview: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The editor sets the smallest height, the outer columns scroll. Extra width goes to
            // the calendar, extra height also to the notes.
            HStack(alignment: .top, spacing: 0) {
                if model.items.count > 1 {
                    Color.clear.frame(width: Layout.listWidth).overlay { eventList }
                    Divider()
                }
                VStack(alignment: .leading, spacing: Layout.groupSpacing) {
                    editor
                    sourceText
                }
                .padding(Layout.windowPadding)
                .frame(width: Layout.editorWidth)
                .frame(maxHeight: .infinity, alignment: .top)
                Divider()
                Color.clear.frame(minWidth: Layout.calendarMinWidth, maxWidth: .infinity).overlay { CalendarPane(model: model) }
            }
            .frame(maxHeight: .infinity)

            Divider()
            footer
        }
        .disabled(model.saving || model.saved)
        .task(id: model.calendarRequest) { await model.refreshCalendarContext() }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged).receive(on: RunLoop.main)) { _ in
            model.calendarRevision += 1
        }
    }

    private var sourceText: some View {
        DisclosureGroup("Originaltext") {
            ScrollView {
                Text(model.source)
                    .textSelection(.enabled)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 120)
        }
    }

    /// Calendar choice and actions apply to all events, so they span the columns.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Layout.rowSpacing) {
            if !model.status.isEmpty {
                Text(model.status).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Layout.rowSpacing) {
                label("Kalender")
                HStack(spacing: Layout.rowSpacing) {
                    Picker("Kalender", selection: calendarSelection) {
                        Text("Standardkalender").tag("")
                        ForEach(model.calendars, id: \.calendarIdentifier) { calendar in
                            Text("\(calendar.title) · \(calendar.source.title)").tag(calendar.calendarIdentifier)
                        }
                    }
                    .labelsHidden()
                    Button { Task { await model.loadCalendars() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Kalender neu laden")
                    .accessibilityLabel("Kalender neu laden")
                }
                .frame(maxWidth: 290, alignment: .leading)
                Spacer()

                if model.saving { ProgressView().controlSize(.small) }
                Group {
                    Button("Verwerfen") { NSApp.terminate(nil) }
                        .keyboardShortcut(.cancelAction)
                    Button(saveTitle) {
                        Task {
                            await model.confirmAndSave()
                            if model.saved { NSApp.terminate(nil) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || model.saving || model.saved || model.includedCount == 0)
                }
                .controlSize(.large)
            }
        }
        .padding(.horizontal, Layout.windowPadding)
        .padding(.vertical, 14)
    }

    private var saveTitle: String {
        guard model.items.count > 1 else { return "Termin erstellen" }
        return model.includedCount == 1 ? "1 Termin erstellen" : "\(model.includedCount) Termine erstellen"
    }

    /// One row per event with its dates and how many existing events it overlaps.
    private var eventList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                    row(index, item)
                }
            }
            .padding(Layout.windowPadding / 2)
        }
    }

    private func row(_ index: Int, _ item: EventItem) -> some View {
        let open = index == model.selected
        return HStack(alignment: .firstTextBaseline, spacing: Layout.rowSpacing) {
            Toggle("Übernehmen", isOn: $model.items[index].included)
                .toggleStyle(.checkbox)
                .labelsHidden()
            Button { model.select(index) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rowTitle(open ? model.draft.title : item.draft.title))
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack {
                        if let span = model.spans[item.id] {
                            Text(SpanText.row(span, locale: model.presentation.locale)).foregroundStyle(.secondary)
                            Spacer()
                            OverlapLabel(count: model.overlapCount(for: item.id))
                        } else {
                            Text("Datum fehlt").foregroundStyle(.orange)
                            Spacer()
                        }
                    }
                    .lineLimit(1)
                }
                .opacity(item.included ? 1 : 0.6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(open ? .isSelected : [])
        }
        .padding(.horizontal, Layout.rowSpacing)
        .padding(.vertical, 8)
        .background(open ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func rowTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Ohne Titel" : title
    }

    /// The fields of the opened event.
    private var editor: some View {
        VStack(alignment: .leading, spacing: Layout.groupSpacing) {
            if !model.draft.uncertainties.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(model.draft.uncertainties.enumerated()), id: \.offset) { _, warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                    }
                }
                .font(.callout)
                .padding(Layout.groupInset + 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
            }

            GroupBox {
                VStack(alignment: .leading, spacing: Layout.rowSpacing) {
                    // A long title wraps, but stays one line of text: pasted line breaks become spaces.
                    TextField("Titel", text: singleLineTitle, axis: .vertical)
                        .lineLimit(1...4)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.title3.weight(.semibold))
                        .textFieldStyle(.plain)
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: Layout.rowSpacing, verticalSpacing: Layout.rowSpacing) {
                        GridRow {
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                            Toggle("Ganztägig", isOn: Binding(
                                get: { model.draft.allDay },
                                set: { model.setAllDay($0) }
                            ))
                        }
                        GridRow {
                            label("Beginn")
                            dateRow(date: $model.startDate, time: $model.startTime)
                        }
                        GridRow {
                            label(model.draft.allDay ? "Bis" : "Ende")
                            dateRow(date: $model.endDate, time: $model.endTime)
                        }
                    }
                }
                .padding(Layout.groupInset)
            }
            // Extra height belongs to the notes; without this the date fields stretch.
            .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                Grid(alignment: .leading, horizontalSpacing: Layout.rowSpacing, verticalSpacing: Layout.rowSpacing) {
                    GridRow(alignment: .firstTextBaseline) {
                        label("Ort")
                        // A pasted address often has several lines; the field and the window grow with it.
                        // Without fixedSize a wrapped line leaves the field too low and clips its text.
                        TextField("Optional", text: $model.draft.location, axis: .vertical)
                            .lineLimit(1...6)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    GridRow {
                        label("Link")
                        TextField("Optional", text: $model.draft.url)
                    }
                    GridRow {
                        label("Zeitzone")
                        TextField("Europe/Berlin", text: $model.draft.timeZone)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .padding(Layout.groupInset)
            }
            .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: Layout.rowSpacing) {
                    Text("Notizen").foregroundStyle(.secondary)
                    TextEditor(text: $model.draft.notes)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 76, maxHeight: .infinity)
                        // The text view's inner line padding would indent the text past the label above.
                        .padding(.leading, -5)
                }
                .padding(Layout.groupInset)
            }
        }
    }

    private var singleLineTitle: Binding<String> {
        Binding(
            get: { model.draft.title },
            set: { model.draft.title = $0.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ") }
        )
    }

    /// A stored calendar that is not loaded (yet) shows as the default calendar instead of an empty picker.
    private var calendarSelection: Binding<String> {
        Binding(
            get: { model.calendars.contains { $0.calendarIdentifier == model.calendarID } ? model.calendarID : "" },
            set: { model.calendarID = $0 }
        )
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(width: Layout.labelWidth, alignment: .leading)
    }

    private func dateRow(date: Binding<String>, time: Binding<String>) -> some View {
        HStack(spacing: Layout.rowSpacing) {
            PreviewPickerField(text: date, presentation: model.presentation, date: true)
                .frame(width: Layout.pickerWidth)
            if !model.draft.allDay {
                PreviewPickerField(text: time, presentation: model.presentation, date: false)
                    .frame(width: Layout.pickerWidth)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A native picker complements manual entry. UTC is only an internal picker anchor;
/// the text remains a civil date or clock time in the event's chosen time zone.
private struct PreviewPickerField: View {
    @Binding var text: String
    let presentation: DatePresentation
    let date: Bool
    @State private var pickerOpen = false

    private var utc: TimeZone { TimeZone(secondsFromGMT: 0)! }

    private var formatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = utc
        formatter.dateFormat = date ? "yyyy-MM-dd" : "HH:mm"
        return formatter
    }

    private var selection: Binding<Date> {
        Binding(
            get: {
                if let wire = try? presentation.wire(text, date: date),
                   let value = formatter.date(from: wire) { return value }
                if !date { return formatter.date(from: "09:00")! }

                // Opening an empty date picker starts at today's local civil date.
                let today = DateFormatter()
                today.locale = Locale(identifier: "en_US_POSIX")
                today.timeZone = .current
                today.dateFormat = "yyyy-MM-dd"
                return formatter.date(from: today.string(from: Date())) ?? Date()
            },
            set: { text = presentation.display(formatter.string(from: $0), date: date) }
        )
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField(date ? presentation.dateHint : presentation.timeHint, text: $text)
                .textFieldStyle(.roundedBorder)
            Button { pickerOpen = true } label: {
                Image(systemName: date ? "calendar" : "clock")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(date ? "Datum auswählen" : "Uhrzeit auswählen")
            .popover(isPresented: $pickerOpen) {
                if date {
                    DatePicker("Datum", selection: selection, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .environment(\.locale, presentation.locale)
                        .environment(\.timeZone, utc)
                        .padding(12)
                } else {
                    DatePicker("Uhrzeit", selection: selection, displayedComponents: .hourAndMinute)
                        .environment(\.locale, presentation.locale)
                        .environment(\.timeZone, utc)
                        .padding(12)
                }
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var key = ""
    @State private var message = ""
    @State private var configured = false

    private var developmentFilePresent: Bool {
        FileManager.default.fileExists(atPath: OpenRouterCredential.developmentFileURL.path)
    }

    private func refreshCredentialStatus() {
        do { configured = !(try OpenRouterCredential.read()).isEmpty }
        catch { message = error.localizedDescription }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Einstellungen").font(.title2.weight(.semibold))

                Picker("Texterkennung", selection: $model.provider) {
                    ForEach(ExtractionProvider.allCases, id: \.self) { provider in
                        Text(provider.name).tag(provider)
                    }
                }

                if model.provider.isLocal {
                    HStack {
                        Picker("Modell", selection: $model.localModelID) {
                            Text("Modell auswählen…").tag("")
                            ForEach(model.localModels) { local in Text(local.id).tag(local.id) }
                        }
                        Button("Aktualisieren") { Task { await model.discoverLocalModels() } }
                            .disabled(model.discovering)
                    }
                    if !model.modelStatus.isEmpty { Text(model.modelStatus).font(.callout).foregroundStyle(.secondary) }
                } else {
                    Link("OpenRouter-API-Schlüssel erstellen", destination: URL(string: "https://openrouter.ai/settings/keys")!)
                    if developmentFilePresent {
                        Text("Lokale Entwicklungsdatei gefunden: ~/.config/send-to-hammerspoon/openrouter-api-key. Die App liest sie zuerst; der Schlüsselbund wird dabei nicht geöffnet.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        SecureField(configured ? "Neuen API-Schlüssel eingeben" : "API-Schlüssel", text: $key)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Button("Schlüssel speichern") {
                                do {
                                    let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !value.isEmpty else { throw DraftError("Bitte einen Schlüssel eingeben.") }
                                    try Keychain.save(value)
                                    key = ""
                                    configured = true
                                    message = "Schlüssel im Schlüsselbund gespeichert."
                                } catch { message = error.localizedDescription }
                            }
                            Button("Schlüssel löschen") {
                                do { try Keychain.save(""); configured = false; message = "Schlüssel gelöscht." }
                                catch { message = error.localizedDescription }
                            }
                        }
                    }
                    TextField("OpenRouter-Modell", text: $model.model)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Bezahlte OpenRouter-Modelle erlauben", isOn: $model.allowPaidModels)
                    Text(model.allowPaidModels
                         ? "Ein Dienstaufruf startet die Extraktion sofort. Für dieses Modell können dadurch Kosten entstehen. Es gibt keinen Modell-Fallback."
                         : "Standard: openrouter/free. Andere kostenlose Modelle enden mit :free.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                Divider()
                Toggle("Deutsche Datumsanzeige und 24-Stunden-Zeit", isOn: $model.germanDates)

                HStack {
                    Button("Kalender verbinden") { Task { await model.loadCalendars() } }
                    Picker("Kalender", selection: $model.calendarID) {
                        Text("Standardkalender").tag("")
                        ForEach(model.calendars, id: \.calendarIdentifier) { calendar in
                            Text("\(calendar.title) · \(calendar.source.title)").tag(calendar.calendarIdentifier)
                        }
                    }
                }

                if !model.allCalendars.isEmpty {
                    GroupBox { CalendarChoice(model: model).padding(Layout.groupInset) }
                }

                Text("Der macOS-Dienst überträgt den ausgewählten Text sofort an den hier gewählten Anbieter. Erst „Termin erstellen“ schreibt in den Kalender.")
                    .font(.callout).foregroundStyle(.secondary)

                HStack {
                    Link("OpenRouter-Datenschutz", destination: URL(string: "https://openrouter.ai/privacy")!)
                    Spacer()
                    Button("Fertig") {
                        let selected = model.model.trimmingCharacters(in: .whitespacesAndNewlines)
                        if model.provider == .openRouter && !OpenRouterClient.isAllowedModel(selected, allowPaid: model.allowPaidModels) {
                            message = "Kostenloses Modell wählen oder bezahlte Modelle aktivieren und eine konkrete Modell-ID eintragen."
                            return
                        }
                        model.model = selected
                        UserDefaults.standard.set(selected, forKey: "model")
                        UserDefaults.standard.set(model.allowPaidModels, forKey: "allowPaidModels")
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                if !message.isEmpty { Text(message).font(.callout) }
            }
            .padding(24)
        }
        .frame(width: 570, height: 580)
        .onChange(of: model.provider) { _, value in
            model.selectProvider(value)
            if value == .openRouter { refreshCredentialStatus() }
        }
        .onChange(of: model.localModelID) { _, value in
            UserDefaults.standard.set(value, forKey: "localModel.\(model.provider.rawValue)")
        }
        .onChange(of: model.calendarID) { _, value in
            UserDefaults.standard.set(value, forKey: "calendarID")
        }
        .onChange(of: model.germanDates) { old, new in
            model.changeDatePreference(from: old, to: new)
        }
        .task {
            if model.provider.isLocal { await model.discoverLocalModels() }
            else { refreshCredentialStatus() }
        }
    }
}
