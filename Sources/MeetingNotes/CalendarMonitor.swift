import AppKit
import CryptoKit
import SwiftUI

struct CalendarChoice: Identifiable {
    let id: String
    let title: String
    let account: String
    let color: Color
}

struct CalendarMeeting: Identifiable, Equatable, Decodable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let calendar: String
    let account: String
    var calendarID: String? = nil
    var meetingURL: String? = nil
    enum CodingKeys: String, CodingKey {
        case id, title, start, end, calendar, account
        case calendarID = "calendar_id"
        case meetingURL = "meeting_url"
    }

    /// The video-call link, only if it is https.
    var joinURL: URL? {
        guard let meetingURL, let url = URL(string: meetingURL), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// "Meet", "Zoom", "Teams" or "call", for button labels such as "Join Meet".
    var joinService: String {
        let host = joinURL?.host?.lowercased() ?? ""
        if host.hasSuffix("meet.google.com") { return "Meet" }
        if host.hasSuffix("zoom.us") { return "Zoom" }
        if host.contains("teams.") { return "Teams" }
        if host.hasSuffix("webex.com") { return "Webex" }
        return "call"
    }
    var reminderDate: Date { reminderDate(lead: 5 * 60) }
    func reminderDate(lead: TimeInterval) -> Date { start.addingTimeInterval(-lead) }

    /// Short start-time label for the Next up list: "in 12 min", "Today 3:30 pm", "Tomorrow 9:00 am", "Wed 10:00 am".
    func whenLabel(now: Date = Date(), calendar: Calendar = .current) -> String {
        let minutes = Int((start.timeIntervalSince(now) / 60).rounded(.up))
        if minutes <= 0 { return "Now" }
        if minutes < 60 { return "in \(minutes) min" }
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = calendar.timeZone
        let time = start.formatted(style)
        if calendar.isDate(start, inSameDayAs: now) { return "Today \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(start, inSameDayAs: tomorrow) {
            return "Tomorrow \(time)"
        }
        var weekday = Date.FormatStyle().weekday(.abbreviated)
        weekday.timeZone = calendar.timeZone
        return start.formatted(weekday) + " " + time
    }
    var context: [String: String] {
        ["event_id": id, "title": title, "start": start.ISO8601Format(), "end": end.ISO8601Format(),
         "calendar": calendar, "account": account]
    }

    static func occurrenceID(externalID: String, start: Date) -> String {
        let data = Data((externalID + ":" + String(Int(start.timeIntervalSince1970))).utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct GoogleAccount: Identifiable, Decodable { let id: String; let email: String }
struct CalendarFeed: Identifiable, Decodable { let id: String; let name: String }
private struct GoogleStatus: Decodable {
    let accounts: [GoogleAccount]; let configured: Bool; let offline: Bool; let feeds: [CalendarFeed]?
}
private struct FeedResult: Decodable { let id: String?; let feeds: [CalendarFeed] }
private struct GoogleCalendarEntry: Decodable {
    let id: String; let title: String; let account: String; let color_hex: String
    var choice: CalendarChoice {
        let hex = UInt32(color_hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x336b50
        return CalendarChoice(id: id, title: title, account: account,
            color: Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255))
    }
}
private struct GoogleRefresh: Decodable {
    let accounts: [GoogleAccount]; let configured: Bool
    let calendars: [GoogleCalendarEntry]; let events: [CalendarMeeting]; let errors: [String]
    let feeds: [CalendarFeed]?
}

enum CalendarReminderPolicy {
    /// A meeting that started up to this long ago still gets its popup, e.g. when the Mac wakes or the app opens late.
    static let lateGrace: TimeInterval = 10 * 60

    static func due(_ meetings: [CalendarMeeting], now: Date, shown: Set<String>, lead: TimeInterval = 5 * 60) -> [CalendarMeeting] {
        var seen = shown
        return meetings.sorted { $0.start < $1.start }.filter { meeting in
            guard meeting.reminderDate(lead: lead) <= now, meeting.end > now, now < meeting.start.addingTimeInterval(lateGrace),
                  !seen.contains(meeting.id) else { return false }
            seen.insert(meeting.id)
            return true
        }
    }
}

@MainActor
final class CalendarMonitor: ObservableObject {
    @Published var calendars: [CalendarChoice] = []
    @Published var upcoming: [CalendarMeeting] = []
    @Published var enabled: Bool
    @Published var selected: Set<String>
    @Published var error: String?
    @Published var requesting = false
    @Published var accounts: [GoogleAccount] = []
    @Published var feeds: [CalendarFeed] = []
    @Published var configured = false
    @Published var loading = false
    /// Settings → Notifications: show the meeting popup at all, and how many minutes before the start.
    @Published private(set) var remindersOn: Bool
    @Published private(set) var reminderLead: Int
    static let leadChoices = [1, 2, 5, 10]
    private let defaults: UserDefaults
    private var task: Task<Void, Never>?
    private var reminderTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var lastFetch = Date.distantPast
    private var shown: [String: Double]
    private var queue: [CalendarMeeting] = []
    private var panel: NSPanel?
    private var activeReminder: CalendarMeeting?
    var onRecord: ((CalendarMeeting) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "googleCalendar.enabled")
        selected = Set(defaults.stringArray(forKey: "googleCalendar.selected") ?? [])
        shown = defaults.dictionary(forKey: "googleCalendar.shown") as? [String: Double] ?? [:]
        remindersOn = defaults.object(forKey: "reminders.enabled") as? Bool ?? true
        let lead = defaults.integer(forKey: "reminders.leadMinutes")
        reminderLead = Self.leadChoices.contains(lead) ? lead : 5
    }

    func setRemindersOn(_ value: Bool) {
        remindersOn = value
        defaults.set(value, forKey: "reminders.enabled")
        if !value { queue = []; panel?.close(); panel = nil; activeReminder = nil; reminderTask?.cancel() }
        evaluate()
    }

    func setReminderLead(_ minutes: Int) {
        guard Self.leadChoices.contains(minutes) else { return }
        reminderLead = minutes
        defaults.set(minutes, forKey: "reminders.leadMinutes")
        evaluate()
    }

    private var leadSeconds: TimeInterval { TimeInterval(reminderLead * 60) }

    var hasAccess: Bool { !accounts.isEmpty || !feeds.isEmpty }

    /// The colour and name of the calendar a meeting came from, for telling calendars apart.
    func source(of meeting: CalendarMeeting) -> (color: Color, name: String)? {
        guard let item = calendars.first(where: { $0.id == meeting.calendarID }) else { return nil }
        return (item.color, item.title)
    }

    /// True when meetings come from more than one calendar, so labelling them is worth it.
    var showsSources: Bool { Set(upcoming.compactMap(\.calendarID)).count > 1 }

    /// The next few meetings from the selected calendars, soonest first.
    func nextUp(limit: Int = 3) -> [CalendarMeeting] { Array(upcoming.prefix(limit)) }

    /// Start recording a listed meeting, the same as the reminder popup's Record button.
    func record(_ meeting: CalendarMeeting) { onRecord?(meeting) }

    /// Open the meeting's video call in the browser or its app.
    func join(_ meeting: CalendarMeeting) {
        if let url = meeting.joinURL { NSWorkspace.shared.open(url) }
    }

    func start() {
        guard task == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh(force: true) }
        }
        Task { await loadStatus(); refresh(force: true) }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    func loadStatus() async {
        do {
            let status: GoogleStatus = try await Backend.call("google-status")
            accounts = status.accounts
            feeds = status.feeds ?? []
            configured = status.configured
        } catch { self.error = error.localizedDescription }
    }

    func connect() async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        do {
            await loadStatus()
            guard configured else {
                error = "Complete the Google sign-in setup below, then connect your account."
                return
            }
            let result: GoogleStatus = try await Backend.call("google-connect")
            accounts = result.accounts
            configured = result.configured
            enabled = true
            defaults.set(true, forKey: "googleCalendar.enabled")
            error = nil
            await fetch()
        } catch { self.error = error.localizedDescription }
    }

    func importCredentials() {
        let panel = NSOpenPanel()
        panel.title = "Import Google OAuth Desktop app credentials"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do {
                    let _: [String: String] = try await Backend.call("google-import-client", ["path": url.path])
                    await loadStatus()
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    func addFeed(name: String, url: String) async -> Bool {
        guard !requesting else { return false }
        requesting = true
        defer { requesting = false }
        do {
            let result: FeedResult = try await Backend.call("google-feed-add", ["name": name, "url": url])
            feeds = result.feeds
            if let id = result.id { selected.insert(id) }
            defaults.set(Array(selected), forKey: "googleCalendar.selected")
            enabled = true
            defaults.set(true, forKey: "googleCalendar.enabled")
            error = nil
            await fetch()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func removeFeed(_ id: String) async {
        do {
            let result: FeedResult = try await Backend.call("google-feed-remove", ["id": id])
            feeds = result.feeds
            selected.remove(id)
            defaults.set(Array(selected), forKey: "googleCalendar.selected")
            calendars.removeAll { $0.id == id }
            upcoming.removeAll { $0.calendarID == id }
            evaluate()
        } catch { self.error = error.localizedDescription }
    }

    func disconnect(_ id: String) async {
        do {
            let result: GoogleStatus = try await Backend.call("google-disconnect", ["account_id": id])
            accounts = result.accounts
            selected = selected.filter { !$0.hasPrefix(id + ":") }
            defaults.set(Array(selected), forKey: "googleCalendar.selected")
            calendars.removeAll { $0.id.hasPrefix(id + ":") }
            upcoming.removeAll { $0.calendarID?.hasPrefix(id + ":") == true }
            evaluate()
        } catch { self.error = error.localizedDescription }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: "googleCalendar.enabled")
        if !value {
            reminderTask?.cancel()
            panel?.close()
            panel = nil
            activeReminder = nil
            queue = []
            upcoming = []
        } else { refresh(force: true) }
    }

    func setSelected(_ id: String, value: Bool) {
        if value { selected.insert(id) } else { selected.remove(id) }
        defaults.set(Array(selected), forKey: "googleCalendar.selected")
        upcoming.removeAll { !selected.contains($0.calendarID ?? "") }
        evaluate()
        refresh(force: true)
    }

    func refresh(force: Bool = false) {
        guard enabled else { return }
        if hasAccess && !loading && (force || Date().timeIntervalSince(lastFetch) >= 60) {
            Task { await fetch() }
        }
        evaluate()
    }

    private func fetch() async {
        guard !loading else { return }
        loading = true
        defer { loading = false; lastFetch = Date() }
        do {
            var value: GoogleRefresh = try await Backend.call("google-refresh", ["selected": Array(selected)])
            accounts = value.accounts
            feeds = value.feeds ?? []
            configured = value.configured
            if defaults.array(forKey: "googleCalendar.selected") == nil, !value.calendars.isEmpty {
                selected = Set(value.calendars.map(\.id))
                defaults.set(Array(selected), forKey: "googleCalendar.selected")
                value = try await Backend.call("google-refresh", ["selected": Array(selected)])
            }
            calendars = value.calendars.map(\.choice).sorted { ($0.account + $0.title) < ($1.account + $1.title) }
            upcoming = value.events.filter { $0.end > Date() && selected.contains($0.calendarID ?? "") }.sorted { $0.start < $1.start }
            error = value.errors.isEmpty ? nil : value.errors.joined(separator: "\n")
            evaluate()
        } catch { self.error = error.localizedDescription + " Existing reminders may be stale." }
    }

    private func evaluate(at now: Date = Date()) {
        guard enabled else { return }
        upcoming.removeAll { $0.end <= now }  // in-progress meetings stay joinable
        if selected.isEmpty {
            upcoming = []
        }
        shown = shown.filter { $0.value > now.addingTimeInterval(-2 * 24 * 60 * 60).timeIntervalSince1970 }
        let valid = Set(upcoming.map(\.id))
        queue.removeAll { !valid.contains($0.id) }
        if let active = activeReminder, !valid.contains(active.id) {
            panel?.close(); panel = nil; activeReminder = nil
        }
        guard remindersOn else { defaults.set(shown, forKey: "googleCalendar.shown"); return }
        let due = CalendarReminderPolicy.due(upcoming, now: now, shown: Set(shown.keys), lead: leadSeconds)
        for meeting in due {
            shown[meeting.id] = meeting.start.timeIntervalSince1970
            queue.append(meeting)
        }
        defaults.set(shown, forKey: "googleCalendar.shown")
        showNext()
        scheduleNext(now: now)
    }

    private func scheduleNext(now: Date) {
        reminderTask?.cancel()
        let lead = leadSeconds
        guard let next = upcoming.first(where: { $0.reminderDate(lead: lead) > now && shown[$0.id] == nil }) else { return }
        let seconds = max(0.05, next.reminderDate(lead: lead).timeIntervalSinceNow)
        reminderTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func showNext() {
        guard panel == nil, !queue.isEmpty else { return }
        let meeting = queue.removeFirst()
        activeReminder = meeting
        let content = MeetingReminderView(meeting: meeting, join: { [weak self] record in
            self?.dismissReminder()
            self?.join(meeting)
            if record { self?.onRecord?(meeting) }
        }, record: { [weak self] in
            self?.dismissReminder()
            self?.onRecord?(meeting)
        }, dismiss: { [weak self] in self?.dismissReminder() })
        let view = NSHostingView(rootView: content)
        let size = view.fittingSize
        let panel = ReminderPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Meeting reminder"
        panel.appearance = NSApp.appearance
        panel.contentView = view
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the card draws its own soft shadow
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.worksWhenModal = true
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main {
            panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - size.width - 4,
                                         y: screen.visibleFrame.maxY - size.height - 2))
        }
        self.panel = panel
        panel.orderFrontRegardless()
    }

    private func dismissReminder() {
        panel?.close()
        panel = nil
        activeReminder = nil
        showNext()
    }

    func showPreview() {
        let demo = CalendarMeeting(id: "preview", title: "Calendar reminder preview", start: Date().addingTimeInterval(300),
            end: Date().addingTimeInterval(2100), calendar: "Preview · not a real event", account: "Local",
            meetingURL: "https://meet.google.com/")
        queue.append(demo)
        showNext()
        // A deliberate preview can take focus for keyboard accessibility; real reminders do not.
        panel?.makeKey()
    }
}

private final class ReminderPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Floating "meeting starting" card: colour bar, title and time, a Join & record split button, and a close badge.
private struct MeetingReminderView: View {
    let meeting: CalendarMeeting
    let join: (_ record: Bool) -> Void
    let record: () -> Void
    let dismiss: () -> Void
    @State private var hovering = false

    private var title: String {
        meeting.title.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled meeting" : meeting.title
    }

    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 2).fill(NotesTheme.meeting).frame(width: 4, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(NotesTheme.ink)
                    .lineLimit(1).truncationMode(.tail)
                Text(NoteFormat.time(meeting.start) + " – " + NoteFormat.time(meeting.end))
                    .font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .help(title + " · " + meeting.calendar)
            actions
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 10)
        .frame(width: 400)
        .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(NotesTheme.line, lineWidth: 0.5))
        .shadow(color: NotesTheme.shadow, radius: 14, y: 4)
        .overlay(alignment: .topLeading) { closeButton.offset(x: -9, y: -9) }
        .onHover { hovering = $0 }
        .padding(.top, 12).padding(.leading, 12).padding(.trailing, 16).padding(.bottom, 22)
    }

    private var closeButton: some View {
        Button(action: dismiss) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(NotesTheme.ink.opacity(0.75))
                .frame(width: 22, height: 22)
                .background(NotesTheme.raised, in: Circle())
                .overlay(Circle().strokeBorder(NotesTheme.line, lineWidth: 0.5))
                .shadow(color: NotesTheme.shadow, radius: 3, y: 1)
        }.buttonStyle(.plain).opacity(hovering ? 1 : 0.85)
            .help("Dismiss").accessibilityLabel("Dismiss reminder")
    }

    @ViewBuilder private var actions: some View {
        let hasLink = meeting.joinURL != nil
        HStack(spacing: 0) {
            Button { hasLink ? join(true) : record() } label: {
                HStack(spacing: 10) {
                    Image(systemName: hasLink ? "video.fill" : "mic.fill")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(NotesTheme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(hasLink ? "Join " + meeting.joinService : "Start recording")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(NotesTheme.ink)
                        Text(hasLink ? "& record" : "& take notes").lineLimit(1)
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }.fixedSize()
                }.padding(.leading, 9).padding(.trailing, 12).frame(height: 50).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help(hasLink ? "Open the call and record it in Meeting Notes" : "Open a note for this meeting and record")
            if hasLink {
                Rectangle().fill(NotesTheme.line).frame(width: 1, height: 50)
                Menu {
                    Button("Join without recording") { join(false) }
                    Button("Record without joining") { record() }
                    Divider()
                    Button("Dismiss", action: dismiss)
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 34, height: 50).contentShape(Rectangle())
                }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("More options").accessibilityLabel("More options")
            }
        }
        .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(NotesTheme.ink.opacity(0.14), lineWidth: 1))
    }
}
