import AppKit
import SwiftUI

// MARK: - Shared chrome

/// The strip at the top of every screen. It sits beside the window's traffic lights and drags the window.
struct TopBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 6) {
            leading
            Spacer(minLength: 8)
            trailing
        }
        .padding(.leading, TopBarMetrics.leadingInset).padding(.trailing, 16).frame(height: TopBarMetrics.height)
        .background(WindowDragArea())
    }
}

enum TopBarMetrics {
    /// A taller bar than macOS's default title bar, so nothing hugs the top edge. The traffic lights are moved to its centre.
    static let height: CGFloat = 52
    static let lightsX: CGFloat = 20
    static let lightsSpacing: CGFloat = 20
    static let leadingInset: CGFloat = 96  // clears the three traffic lights
}

/// Puts the close/minimise/zoom buttons in the vertical centre of the taller top bar (the same trick Electron's
/// trafficLightPosition uses). macOS resets them on resize, full screen and focus, so it is reapplied then.
@MainActor enum TrafficLights {
    static func place(in window: NSWindow) {
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        guard !window.styleMask.contains(.fullScreen), let close = window.standardWindowButton(.closeButton),
              let container = close.superview?.superview else { return }
        let height = TopBarMetrics.height
        var frame = container.frame
        frame.size.height = height
        frame.origin.y = window.frame.height - height
        container.frame = frame
        for (index, type) in types.enumerated() {
            guard let button = window.standardWindowButton(type) else { continue }
            button.setFrameOrigin(NSPoint(x: TopBarMetrics.lightsX + CGFloat(index) * TopBarMetrics.lightsSpacing,
                                          y: ((height - button.frame.height) / 2).rounded()))
        }
    }
}

/// Lets an empty area of our own top bar move the window, and double-click to zoom, like a normal title bar.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        private var observers: [NSObjectProtocol] = []
        override var mouseDownCanMoveWindow: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                    MainActor.assumeIsolated { if let window { TrafficLights.place(in: window) } }
                }
            }
            TrafficLights.place(in: window)
            DispatchQueue.main.async { [weak window] in if let window { TrafficLights.place(in: window) } }
        }
        override func layout() {
            super.layout()
            if let window { TrafficLights.place(in: window) }
        }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Round, quiet icon button used in the top bar.
struct IconButton: View {
    let icon: String
    let help: String
    var badge: Int = 0
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .regular)).frame(width: 30, height: 30)
                .background(hovered ? NotesTheme.ink.opacity(0.08) : .clear, in: Circle())
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text("\(badge)").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15).background(NotesTheme.accent, in: Capsule())
                            .offset(x: 3, y: -2)
                    }
                }
                .contentShape(Circle())
        }.buttonStyle(.plain).foregroundStyle(NotesTheme.ink.opacity(0.75)).help(help).accessibilityLabel(help)
            .onHover { hovered = $0 }
    }
}

/// Outlined capsule, e.g. "+ New note".
struct OutlinePill: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .medium)).foregroundStyle(NotesTheme.ink.opacity(0.9))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(NotesTheme.ink.opacity(configuration.isPressed ? 0.1 : 0.03), in: Capsule())
            .overlay(Capsule().strokeBorder(NotesTheme.ink.opacity(0.16)))
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Solid light capsule for the one action that matters right now, e.g. "Start now".
struct LightPill: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .medium)).foregroundStyle(NotesTheme.background)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(NotesTheme.ink.opacity(configuration.isPressed ? 0.75 : 0.9), in: Capsule())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// A dashed hairline, used between days in the calendar card.
struct DashedRule: View {
    var body: some View {
        Line().stroke(NotesTheme.ink.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 4])).frame(height: 1)
    }
    private struct Line: Shape {
        func path(in rect: CGRect) -> Path { Path { $0.move(to: CGPoint(x: 0, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) } }
    }
}

extension View {
    /// Row inside the home List: no separators, no selection fill, centred with a readable width.
    func homeRow(top: CGFloat = 0, bottom: CGFloat = 0) -> some View {
        // Vertical spacing goes on the row itself: macOS Lists ignore top/bottom row insets.
        padding(.top, top).padding(.bottom, bottom)
            .frame(maxWidth: 760).frame(maxWidth: .infinity)
            .listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 22))
            .listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
}

// MARK: - Home

/// The starting screen: what's coming up, then every note by day. Click a note to open it.
struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var calendar: CalendarMonitor
    @State private var searching = false
    @FocusState private var searchFocused: Bool

    private var openTasks: Int { model.notes.flatMap(\.tasks).filter { $0.status != "done" }.count }
    private var attention: [MeetingNote] {
        model.notes.filter { note in
            guard model.recordingID != note.id, !model.busy.contains(note.id) else { return false }
            // "No speech was detected" is information, not something to fix: it shows on the note, not up here.
            guard let error = note.error else { return false }
            return !error.lowercased().contains("no speech")
        }
    }
    private struct Day: Identifiable { let id: String; var notes: [MeetingNote] }
    private var days: [Day] {
        var result: [Day] = []
        for note in model.filtered where !(model.search.isEmpty && model.isEmpty(note) && NoteFormat.defaultTitles.contains(note.title)) {
            let name = NoteFormat.group(note)
            if result.last?.id == name { result[result.count - 1].notes.append(note) } else { result.append(Day(id: name, notes: [note])) }
        }
        return result
    }
    private var emptyIDs: [String] { model.notes.filter { model.isEmpty($0) && model.recordingID != $0.id }.map(\.id) }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                IconButton(icon: "magnifyingglass", help: "Search notes") { toggleSearch() }
                    .keyboardShortcut("f")
                IconButton(icon: "checklist", help: "Tasks", badge: openTasks) { model.showAllTasks = true }
            } trailing: {
                moreMenu
                Button { Task { _ = await model.create() } } label: { Label("New note", systemImage: "plus") }
                    .buttonStyle(OutlinePill()).help("Open a blank notepad (⌘N)")
            }
            ScrollViewReader { proxy in
            List {
                if searching { searchField.homeRow(top: 14, bottom: 0).id("search") }
                if model.search.isEmpty {
                    Text("Coming up").font(NotesTheme.heading).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 6).homeRow(top: 18, bottom: 14)
                    comingUp.homeRow(bottom: 18)
                    if !attention.isEmpty { needsAttention.homeRow(bottom: 18) }
                }
                ForEach(days) { day in
                    Text(day.id).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 6).homeRow(top: 16, bottom: 4)
                    ForEach(day.notes) { note in
                        NoteRow(note: note)
                            .contextMenu {
                                Button("Open") { model.select(note.id) }
                                Button("Move to Trash…", role: .destructive) { model.confirmDelete([note.id]) }
                                    .disabled(model.recordingID == note.id || model.busy.contains(note.id))
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { model.trashNow(note.id) } label: { Label("Delete", systemImage: "trash") }
                                    .disabled(model.recordingID == note.id || model.busy.contains(note.id))
                            }
                            .homeRow()
                    }
                }
                if days.isEmpty {
                    Text(model.search.isEmpty ? "Your notes will appear here. Press Record meeting below to start."
                         : "No notes match “\(model.search)”.")
                        .font(.system(size: 14)).foregroundStyle(.secondary).padding(.leading, 6)
                        .frame(maxWidth: .infinity, alignment: .leading).homeRow(top: 18)
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            // The list keeps its scroll position when the field is inserted, which would tuck it under the top bar.
            .onChange(of: searching) { _, open in
                if open { DispatchQueue.main.async { withAnimation(NotesTheme.spring) { proxy.scrollTo("search", anchor: .top) } } }
            }
            }
        }
        .onExitCommand { if searching { toggleSearch() } }
    }

    private func toggleSearch() {
        searching.toggle()
        if searching { DispatchQueue.main.async { searchFocused = true } } else { model.search = "" }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search notes and transcripts", text: $model.search).textFieldStyle(.plain).focused($searchFocused)
            Button { toggleSearch() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Close search")
        }.font(.system(size: 15)).padding(.horizontal, 14).padding(.vertical, 10)
            .background(NotesTheme.raised, in: Capsule()).overlay(Capsule().strokeBorder(NotesTheme.line))
    }

    private var moreMenu: some View {
        Menu {
            Button("Import audio…") { model.chooseAudio() }
            Button("Paste a transcript") { model.pasteVoiceOrTranscript() }
            Divider()
            Button("Calendars & reminders…") { model.openSettings(.calendar) }
            Button("Settings…") { model.openSettings() }
            Button("Show notes folder") { model.revealFolder() }
            Picker("Appearance", selection: Binding(get: { Appearance.current }, set: { Appearance.apply($0) })) {
                ForEach(Appearance.allCases) { Text($0.title).tag($0) }
            }
            Divider()
            Button("Clear empty notes (\(emptyIDs.count))…") { model.confirmDelete(emptyIDs) }.disabled(emptyIDs.isEmpty)
            Button("Delete all notes…", role: .destructive) { model.confirmDelete(model.notes.map(\.id)) }.disabled(model.notes.isEmpty)
        } label: { Image(systemName: "ellipsis").font(.system(size: 15)).frame(width: 30, height: 30).contentShape(Circle()) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().foregroundStyle(NotesTheme.ink.opacity(0.75)).help("More")
    }

    // MARK: Coming up

    private var comingUp: some View {
        VStack(spacing: 0) {
            let meetings = calendar.nextUp(limit: 6)
            if let error = calendar.error, meetings.isEmpty {
                message("Your calendar couldn’t load.", button: "Check calendars") { model.openSettings(.calendar) }
                    .help(error)
            } else if !calendar.enabled || !calendar.hasAccess {
                message("Connect your calendar to see meetings here and record them in one click.", button: "Connect") {
                    model.openSettings(.calendar)
                }
            } else if meetings.isEmpty {
                message(calendar.loading ? "Checking your calendar…" : "Nothing in the next 7 days.", button: nil) {}
            } else {
                // Re-render every 30 seconds so "Now" and "Start now" stay current.
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let groups = Self.byDay(meetings)
                    VStack(spacing: 0) {
                        ForEach(Array(groups.enumerated()), id: \.element.day) { index, group in
                            if index > 0 { DashedRule() }
                            dayBlock(group.day, group.meetings, now: context.date)
                        }
                        if calendar.showsSources { DashedRule(); calendarKey(meetings) }
                    }
                }
            }
        }
        .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(NotesTheme.line))
    }

    /// Which colour is which calendar, shown when meetings come from more than one.
    private func calendarKey(_ meetings: [CalendarMeeting]) -> some View {
        var seen = Set<String>()
        let sources = meetings.compactMap { meeting -> (id: String, color: Color, name: String)? in
            guard let id = meeting.calendarID, seen.insert(id).inserted, let source = calendar.source(of: meeting) else { return nil }
            return (id, source.color, source.name)
        }
        return HStack(spacing: 18) {
            ForEach(sources, id: \.id) { source in
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 1.5).fill(source.color).frame(width: 3, height: 13)
                    Text(source.name).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 20).padding(.vertical, 12)
    }

    private static func byDay(_ meetings: [CalendarMeeting]) -> [(day: Date, meetings: [CalendarMeeting])] {
        var result: [(day: Date, meetings: [CalendarMeeting])] = []
        for meeting in meetings {
            let day = Calendar.current.startOfDay(for: meeting.start)
            if result.last?.day == day { result[result.count - 1].meetings.append(meeting) } else { result.append((day, [meeting])) }
        }
        return result
    }

    private func dayBlock(_ day: Date, _ meetings: [CalendarMeeting], now: Date) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(day.formatted(.dateTime.day())).font(.system(size: 38, weight: .light, design: .serif))
                .frame(width: 46).padding(.top, -6)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(day.formatted(.dateTime.month(.wide))).font(.system(size: 14, weight: .medium))
                    if Calendar.current.isDateInToday(day) { Circle().fill(.red).frame(width: 6, height: 6) }
                }
                Text(day.formatted(.dateTime.weekday(.abbreviated))).font(.system(size: 13)).foregroundStyle(.secondary)
            }.frame(width: 86, alignment: .leading)
            VStack(alignment: .leading, spacing: 16) {
                ForEach(meetings) { meeting in meetingRow(meeting, now: now) }
            }
        }.padding(.horizontal, 20).padding(.vertical, 18)
    }

    private func meetingRow(_ meeting: CalendarMeeting, now: Date) -> some View {
        let live = meeting.start <= now && now < meeting.end
        let minutes = Int(meeting.start.timeIntervalSince(now) / 60)
        let soon = !live && minutes >= 0 && minutes < 15
        let range = NoteFormat.time(meeting.start) + " – " + NoteFormat.time(meeting.end)
        let when = live ? "Now · " + range : soon ? "In \(max(minutes, 1)) min · " + range : range
        let source = calendar.source(of: meeting)
        return HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 1.5).fill(source?.color ?? NotesTheme.meeting).frame(width: 3)
                .help(source?.name ?? meeting.calendar)
            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled meeting" : meeting.title)
                    .font(.system(size: 15, weight: .medium)).lineLimit(1).help(meeting.title)
                Text(when).font(.system(size: 13)).monospacedDigit().lineLimit(1)
                    .foregroundStyle(live || soon ? NotesTheme.meeting : .secondary)
            }.layoutPriority(1)  // the title and time get the room; the buttons stay compact
            Spacer(minLength: 8)
            // Small icon buttons, plus one labelled button for what matters right now.
            HStack(spacing: 6) {
                let prepped = model.note(for: meeting)?.research != nil
                IconAction(symbol: prepped ? "checkmark" : "person.text.rectangle", highlighted: prepped,
                           help: prepped ? "Open your prep for this meeting"
                                         : "Prep: who’s coming, earlier notes with them, and web research by ChatGPT or Claude") {
                    Task { await model.prepare(meeting) }
                }
                if (live || soon), meeting.joinURL != nil {
                    // Even after it has started: one click opens the call and a note that records it.
                    Button {
                        calendar.join(meeting)
                        if !model.isRecording && !model.starting { calendar.record(meeting) }
                    } label: {
                        Label("Join & record", systemImage: "video.fill").labelStyle(.titleAndIcon)
                    }.buttonStyle(LightPill())
                        .help("Open the " + meeting.joinService + " link and take notes on this meeting")
                } else if meeting.joinURL != nil {
                    IconAction(symbol: "video", help: "Join on " + meeting.joinService) { calendar.join(meeting) }
                }
                if live || soon {
                    if meeting.joinURL == nil {
                        Button("Start now") { calendar.record(meeting) }.buttonStyle(LightPill())
                            .disabled(model.isRecording || model.starting)
                            .help(model.isRecording ? "Stop the current recording first" : "Open a note for this meeting and start recording")
                    }
                } else {
                    HoverRecordButton { calendar.record(meeting) }.disabled(model.isRecording || model.starting)
                }
            }.fixedSize()
        }.fixedSize(horizontal: false, vertical: true)
            .help(meeting.calendar)
    }

    private func message(_ text: String, button: String?, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "calendar").foregroundStyle(.secondary)
            Text(text).font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let button { Button(button, action: action).buttonStyle(OutlinePill()) }
        }.padding(20)
    }

    // MARK: Needs attention

    private var needsAttention: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(attention) { note in
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Button { model.select(note.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(NoteFormat.displayTitle(note)).font(.system(size: 15, weight: .medium)).lineLimit(1)
                            Text(note.error.map { NoteFormat.friendlyError($0).title } ?? "")
                                .font(.system(size: 13)).foregroundStyle(.orange).lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button("Try again") { Task { await model.enhance(note.id) } }.buttonStyle(OutlinePill())
                }.padding(.horizontal, 18).padding(.vertical, 12)
                if note.id != attention.last?.id { DashedRule().padding(.horizontal, 18) }
            }
        }
        .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.orange.opacity(0.22)))
    }
}

/// Record icon that's faint until hovered, so the calendar card stays calm.
/// A round icon-only button for secondary actions in a meeting row (prep, join).
struct IconAction: View {
    let symbol: String
    var highlighted = false
    let help: String
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(highlighted ? NotesTheme.accent : NotesTheme.ink.opacity(hovered ? 0.9 : 0.65))
                .frame(width: 32, height: 32)
                .background(highlighted ? NotesTheme.accent.opacity(0.12) : NotesTheme.ink.opacity(hovered ? 0.08 : 0.04), in: Circle())
                .overlay(Circle().strokeBorder(highlighted ? NotesTheme.accent.opacity(0.35) : NotesTheme.ink.opacity(0.12)))
                .contentShape(Circle())
        }.buttonStyle(.plain).onHover { hovered = $0 }.help(help).accessibilityLabel(help)
    }
}

struct HoverRecordButton: View {
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "record.circle").font(.system(size: 18)).foregroundStyle(NotesTheme.accent)
                .opacity(hovered ? 1 : 0.7).frame(width: 30, height: 30).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .help("Open a note for this meeting and start recording").accessibilityLabel("Record this meeting")
    }
}

/// One note in the home list: icon tile, title, a short line under it, and the time.
struct NoteRow: View {
    @EnvironmentObject var model: AppModel
    let note: MeetingNote
    @State private var hovered = false

    var body: some View {
        let status = NoteFormat.status(note, recording: model.recordingID == note.id, busy: model.busy.contains(note.id),
                                       hasAudio: model.audioURL(for: note) != nil)
        Button { model.select(note.id) } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(NotesTheme.ink.opacity(0.06))
                    RoundedRectangle(cornerRadius: 9).strokeBorder(NotesTheme.ink.opacity(0.1))
                    switch status {
                    case .recording: Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    case .processing: ProgressView().controlSize(.small)
                    case .attention: Image(systemName: "exclamationmark").foregroundStyle(.orange)
                    default: Image(systemName: note.kind == "voice" ? "waveform" : note.kind == "note" ? "doc.text" : "doc")
                            .foregroundStyle(NotesTheme.ink.opacity(0.7))
                    }
                }.frame(width: 36, height: 36).font(.system(size: 15))
                VStack(alignment: .leading, spacing: 2) {
                    Text(NoteFormat.displayTitle(note)).font(.system(size: 15, weight: .medium)).lineLimit(1)
                    Text(subtitle(status)).font(.system(size: 13)).lineLimit(1)
                        .foregroundStyle(status == .attention ? Color.orange : status == .recording ? Color.red : .secondary)
                }
                Spacer(minLength: 8)
                Text(NoteFormat.date(note.createdAt).map { NoteFormat.time($0) } ?? "")
                    .font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6).padding(.vertical, 7)
            .background(hovered ? NotesTheme.ink.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
    }

    private func subtitle(_ status: NoteFormat.Status) -> String {
        switch status {
        case .recording, .processing, .attention, .untranscribed: return NoteFormat.statusLabel(status)
        default:
            if let first = note.summary.first { return first }
            return note.kind == "voice" ? "Voice note" : note.kind == "note" ? "Notepad" : "Meeting"
        }
    }
}
