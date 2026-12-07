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
    enum CodingKeys: String, CodingKey {
        case id, title, start, end, calendar, account
        case calendarID = "calendar_id"
    }
    var reminderDate: Date { start.addingTimeInterval(-5 * 60) }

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
    static func due(_ meetings: [CalendarMeeting], now: Date, shown: Set<String>) -> [CalendarMeeting] {
        var seen = shown
        return meetings.sorted { $0.start < $1.start }.filter { meeting in
            guard meeting.reminderDate <= now, meeting.start > now, !seen.contains(meeting.id) else { return false }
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
    }

    var hasAccess: Bool { !accounts.isEmpty || !feeds.isEmpty }

    /// The next few meetings from the selected calendars, soonest first.
    func nextUp(limit: Int = 3) -> [CalendarMeeting] { Array(upcoming.prefix(limit)) }

    /// Start recording a listed meeting, the same as the reminder popup's Record button.
    func record(_ meeting: CalendarMeeting) { onRecord?(meeting) }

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
            upcoming = value.events.filter { $0.start > Date() && selected.contains($0.calendarID ?? "") }.sorted { $0.start < $1.start }
            error = value.errors.isEmpty ? nil : value.errors.joined(separator: "\n")
            evaluate()
        } catch { self.error = error.localizedDescription + " Existing reminders may be stale." }
    }

    private func evaluate(at now: Date = Date()) {
        guard enabled else { return }
        upcoming.removeAll { $0.start <= now }
        if selected.isEmpty {
            upcoming = []
        }
        shown = shown.filter { $0.value > now.addingTimeInterval(-2 * 24 * 60 * 60).timeIntervalSince1970 }
        let valid = Set(upcoming.map(\.id))
        queue.removeAll { !valid.contains($0.id) }
        if let active = activeReminder, !valid.contains(active.id) {
            panel?.close(); panel = nil; activeReminder = nil
        }
        let due = CalendarReminderPolicy.due(upcoming, now: now, shown: Set(shown.keys))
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
        guard let next = upcoming.first(where: { $0.reminderDate > now && shown[$0.id] == nil }) else { return }
        let seconds = max(0.05, next.reminderDate.timeIntervalSinceNow)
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
        let content = MeetingReminderView(meeting: meeting, record: { [weak self] in
            self?.dismissReminder()
            self?.onRecord?(meeting)
        }, dismiss: { [weak self] in self?.dismissReminder() })
        let view = NSHostingView(rootView: content)
        let size = NSSize(width: 210, height: 36)
        let panel = ReminderPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Meeting reminder"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = view
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.worksWhenModal = true
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main {
            panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - size.width - 20,
                                         y: screen.visibleFrame.maxY - size.height - 16))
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
            end: Date().addingTimeInterval(2100), calendar: "Preview · not a real event", account: "Local")
        queue.append(demo)
        showNext()
        // A deliberate preview can take focus for keyboard accessibility; real reminders do not.
        panel?.makeKey()
    }
}

private final class ReminderPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private struct MeetingReminderView: View {
    let meeting: CalendarMeeting
    let record: () -> Void
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 9) {
            Text(meeting.title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(meeting.title + " · " + meeting.start.formatted(date: .omitted, time: .shortened) + " · " + meeting.calendar)
            Button(action: record) { Image(systemName: "record.circle.fill").font(.system(size: 18)).foregroundStyle(.red) }
                .buttonStyle(.plain).help("Record meeting").accessibilityLabel("Record meeting")
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary) }
                .buttonStyle(.plain).help("Dismiss reminder").accessibilityLabel("Dismiss reminder")
        }.padding(.horizontal, 10).frame(width: 210, height: 36)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.15), lineWidth: 0.5))
    }
}
