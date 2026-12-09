import AppKit
import AVFoundation
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General", calendar = "Calendar", notifications = "Notifications", recording = "Recording", connections = "Connections"
    var id: String { rawValue }
}

/// Settings as a page inside the main window, in the style of Granola: serif heading, section tabs,
/// and white cards of rows with a title, a grey description and one control on the right.
struct SettingsPage: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var calendar: CalendarMonitor
    @State private var micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var screenAllowed = SystemAudioAccess.status == .allowed
    @State private var appearance = Appearance.current
    @State private var advancedGoogle = false
    @AppStorage(LiveTranscript.enabledKey) private var liveOn = true
    @AppStorage(RecordingPanel.enabledKey) private var panelOn = true
    @AppStorage(AutoStop.enabledKey) private var autoStopOn = true

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                Button { model.goHome() } label: {
                    Label("Home", systemImage: "chevron.left").font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(NotesTheme.ink.opacity(0.75)).keyboardShortcut("[", modifiers: [.command])
            } trailing: { EmptyView() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Settings").font(NotesTheme.heading).padding(.top, 14)
                    tabs.padding(.top, 14).padding(.bottom, 26)
                    VStack(alignment: .leading, spacing: 30) { content }
                }
                .frame(maxWidth: 680, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, 30).padding(.bottom, 40)
            }
        }
        .task {
            await model.refresh()
            refreshAccess()
            await calendar.loadStatus()
            calendar.refresh(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshAccess() }
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(SettingsSection.allCases) { section in
                    Button { model.settingsSection = section } label: {
                        Text(section.rawValue).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(model.settingsSection == section ? NotesTheme.ink : NotesTheme.ink.opacity(0.55))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(model.settingsSection == section ? NotesTheme.ink.opacity(0.1) : .clear, in: Capsule())
                            .contentShape(Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.settingsSection {
        case .general: general
        case .calendar: calendarSection
        case .notifications: notifications
        case .recording: recording
        case .connections: connections
        }
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        SettingsGroup("Appearance") {
            SettingRow(title: "Theme", detail: "Light, dark or match your Mac.") {
                Picker("", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .onChange(of: appearance) { _, value in Appearance.apply(value) }
            }
        }
        SettingsGroup("Your notes") {
            SettingRow(title: "Notes folder", detail: model.status?.directory ?? "Everything is stored on this Mac.") {
                Button("Show in Finder") { model.revealFolder() }.buttonStyle(OutlinePill())
            }
            DashedRule()
            SettingRow(title: "Advanced settings", detail: "API keys, models and Notion IDs live in a private .env file.") {
                Button("Edit") { model.openConfig() }.buttonStyle(OutlinePill())
            }
            DashedRule()
            SettingRow(title: "Welcome tour", detail: "Walk through setup again.") {
                Button("Show") { model.onboardingPresented = true }.buttonStyle(OutlinePill())
            }
        }
        Text("Everything is stored on this Mac. Nothing is uploaded unless you set up a cloud provider or send a note to Notion.")
            .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Calendar

    @ViewBuilder private var calendarSection: some View {
        if let error = calendar.error {
            Label(error, systemImage: "exclamationmark.circle").font(.system(size: 13))
                .foregroundStyle(NotesTheme.accent).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        if calendar.hasAccess {
            SettingsGroup("Calendars", action: ("Refresh", { Task { await calendar.loadStatus(); calendar.refresh(force: true) } })) {
                SettingRow(title: "Show meetings", detail: "Coming up on the home page, and reminders before they start.") {
                    Toggle("", isOn: Binding(get: { calendar.enabled }, set: { calendar.setEnabled($0) }))
                        .toggleStyle(.switch).labelsHidden().tint(NotesTheme.accent)
                }
                ForEach(calendar.calendars) { item in
                    DashedRule()
                    SettingRow(title: item.title, detail: item.account, swatch: item.color) {
                        Toggle("", isOn: Binding(get: { calendar.selected.contains(item.id) }, set: { calendar.setSelected(item.id, value: $0) }))
                            .toggleStyle(.switch).labelsHidden().tint(NotesTheme.accent)
                    }
                }
                ForEach(calendar.feeds) { feed in
                    DashedRule()
                    SettingRow(title: feed.name, detail: "Private calendar link · read only") {
                        Button("Remove") { Task { await calendar.removeFeed(feed.id) } }.buttonStyle(OutlinePill())
                    }
                }
            }
        }
        SettingsGroup(calendar.hasAccess ? "Add another calendar" : "Connect your calendar") {
            CalendarLinkFields(calendar: calendar)
        }
        SettingsGroup("Google account sign-in") {
            ForEach(calendar.accounts) { account in
                SettingRow(title: account.email, detail: "Signed in with Google · read only") {
                    Button("Disconnect") { Task { await calendar.disconnect(account.id) } }.buttonStyle(OutlinePill())
                }
                DashedRule()
            }
            if calendar.configured {
                SettingRow(title: "Google account", detail: "Sign in instead of using a calendar link.") {
                    Button(calendar.requesting ? "Finish in your browser…" : "Connect") { Task { await calendar.connect() } }
                        .buttonStyle(OutlinePill()).disabled(calendar.requesting)
                }
            } else {
                SettingRow(title: "Advanced", detail: "Needs your own Google Desktop OAuth client. Calendar links work without it.") {
                    Button(advancedGoogle ? "Hide" : "Set up") { withAnimation(NotesTheme.spring) { advancedGoogle.toggle() } }
                        .buttonStyle(OutlinePill())
                }
                if advancedGoogle {
                    HStack(spacing: 16) {
                        Link("Enable Calendar API", destination: URL(string: "https://console.cloud.google.com/apis/library/calendar-json.googleapis.com")!)
                        Link("Create OAuth client", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                        Spacer()
                        Button("Import JSON…") { calendar.importCredentials() }.buttonStyle(OutlinePill())
                    }.font(.system(size: 13))
                }
            }
        }
    }

    // MARK: Notifications

    @ViewBuilder private var notifications: some View {
        SettingsGroup("Meeting notifications") {
            MeetingNotificationSettings(calendar: calendar) { model.settingsSection = .calendar }
            DashedRule()
            SettingRow(title: "Preview", detail: "See what the popup looks like.") {
                Button("Show") { calendar.showPreview() }.buttonStyle(OutlinePill())
            }
        }
        Text("The popup is part of Meeting Notes, so there is nothing to allow in System Settings. Keep the app running in the menu bar to get it.")
            .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Recording

    @ViewBuilder private var recording: some View {
        SettingsGroup("Recording access") {
            SettingRow(title: "Microphone", detail: micAllowed ? "Allowed. Your voice is recorded." : "Needed to record your voice.") {
                access(micAllowed) { await requestMic() }
            }
            DashedRule()
            SettingRow(title: "Meeting audio", detail: screenAllowed ? "Allowed. Meeting Notes records system audio only, never your screen."
                                                                      : "Needed to hear others on the call. System audio only, never your screen.") {
                access(screenAllowed) { await requestScreen() }
            }
        }
        SettingsGroup("While recording") {
            SettingRow(title: "Live transcript", detail: LiveTranscript.supported
                       ? "Transcribes as you talk, on this Mac, so notes are ready the moment the meeting ends."
                       : "Needs macOS 26. Recordings are transcribed when they stop instead.") {
                Toggle("", isOn: $liveOn).toggleStyle(.switch).labelsHidden().tint(NotesTheme.accent).disabled(!LiveTranscript.supported)
            }
            DashedRule()
            SettingRow(title: "Show transcript window", detail: "A small panel at the edge of the screen shows what’s being heard. Click it to open the transcript.") {
                Toggle("", isOn: $panelOn).toggleStyle(.switch).labelsHidden().tint(NotesTheme.accent)
            }
            DashedRule()
            SettingRow(title: "Stop when the meeting ends", detail: "After the calendar event ends and the call goes quiet, or after 15 quiet minutes, recording stops on its own. You get 30 seconds to keep it going.") {
                Toggle("", isOn: $autoStopOn).toggleStyle(.switch).labelsHidden().tint(NotesTheme.accent)
            }
        }
        if let status = model.status {
            SettingsGroup("Transcription") {
                switch status.transcription {
                case "openai": StatusRow(title: "OpenAI", detail: "In the cloud, with your API key.", ok: status.openAIConfigured == true, fix: "Add your OpenAI key in Advanced settings.")
                case "groq": StatusRow(title: "Groq", detail: "In the cloud, with your API key.", ok: status.groqConfigured == true, fix: "Add your Groq key in Advanced settings.")
                default: StatusRow(title: "Whisper", detail: "On this Mac. Audio never leaves it.", ok: status.whisper && status.whisperModel,
                                   fix: status.whisper ? "The Whisper model is missing. Run scripts/download-model.sh." : "Install it: brew install whisper-cpp")
                }
                DashedRule()
                StatusRow(title: "Audio converter", detail: "ffmpeg prepares recordings for transcription.", ok: status.ffmpeg, fix: "Install it: brew install ffmpeg")
            }
        }
    }

    // MARK: Connections

    @ViewBuilder private var connections: some View {
        if let status = model.status {
            SettingsGroup("Summaries & action items") {
                switch status.llm {
                case "openai": StatusRow(title: "OpenAI", detail: "In the cloud, with your API key.", ok: status.openAIConfigured == true, fix: "Add your OpenAI key in Advanced settings.")
                case "groq": StatusRow(title: "Groq", detail: "In the cloud, with your API key.", ok: status.groqConfigured == true, fix: "Add your Groq key in Advanced settings.")
                case "ollama": StatusRow(title: "Ollama", detail: "On this Mac.", ok: status.llmReady == true, fix: "Ollama isn’t running. Run: brew services start ollama")
                default: StatusRow(title: "Local model server", detail: "On this Mac.", ok: true, fix: "")
                }
            }
            SettingsGroup("Share") {
                StatusRow(title: "Notion", detail: status.notionConfigured ? "Notes and tasks can be sent to Notion." : "Add a Notion token in Advanced settings to share notes as links.",
                          ok: status.notionConfigured, fix: "")
            }
        }
        SettingsGroup("Assistants") {
            SettingRow(title: "Claude", detail: model.claudeDesktopConnected ? "Connected. Claude Desktop can read your notes and tasks." : "Let Claude Desktop read your notes and tasks.") {
                Button(model.claudeDesktopConnected ? "Reconnect" : "Connect") { model.connectClaudeDesktop() }.buttonStyle(OutlinePill())
            }
            DashedRule()
            SettingRow(title: "Claude Code", detail: "Copy the command that adds Meeting Notes to Claude Code.") {
                Button("Copy") { model.copyClaudeCodeCommand() }.buttonStyle(OutlinePill())
            }
            DashedRule()
            SettingRow(title: "ChatGPT", detail: model.chatGPTConnected ? "Connected in the ChatGPT Mac app." : "Let the ChatGPT Mac app read your notes and tasks.") {
                Button(model.chatGPTConnected ? "Reconnect" : "Connect") { model.connectChatGPT() }.buttonStyle(OutlinePill())
            }
        }
        Text("Read only and local: assistants read notes, transcripts and tasks from this Mac. This app uploads nothing; the assistant sends what it reads to its own model. ChatGPT works in its Mac app, not chatgpt.com.")
            .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Permissions

    @ViewBuilder private func access(_ allowed: Bool, request: @escaping () async -> Void) -> some View {
        if allowed {
            Label("Allowed", systemImage: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(.secondary)
        } else {
            Button("Allow") { Task { await request() } }.buttonStyle(LightPill())
        }
    }

    private func refreshAccess() {
        micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        screenAllowed = SystemAudioAccess.status == .allowed
    }

    /// Ask in place. macOS shows its prompt only once; after a refusal the switch lives in System Settings.
    private func requestMic() async {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: micAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        case .authorized: micAllowed = true
        default: model.openPrivacySettings(microphone: true)
        }
    }

    private func requestScreen() async {
        switch SystemAudioAccess.status {
        case .allowed: screenAllowed = true
        case .denied: model.openPrivacySettings()  // macOS will not ask twice; show the exact switch
        case .unknown:
            screenAllowed = await SystemAudioAccess.request()
            if !screenAllowed, SystemAudioAccess.status == .denied { model.openPrivacySettings() }
        }
    }
}

/// A titled white card of rows, as in Granola's settings.
struct SettingsGroup<Content: View>: View {
    let title: String
    var action: (String, () -> Void)? = nil
    @ViewBuilder let content: Content
    init(_ title: String, action: (String, () -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.action = action; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if let action {
                    Button(action.0, action: action.1).buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(NotesTheme.accent)
                }
            }.padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 14) { content }
                .padding(.horizontal, 18).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(NotesTheme.line))
        }
    }
}

/// Title and grey description on the left, a control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    let detail: String
    var swatch: Color? = nil
    @ViewBuilder let control: () -> Control
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            if let swatch { RoundedRectangle(cornerRadius: 2).fill(swatch).frame(width: 4, height: 30) }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(NotesTheme.ink)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            control()
        }
    }
}

/// A read-only status: a tick when ready, otherwise what to do about it.
struct StatusRow: View {
    let title: String, detail: String, ok: Bool, fix: String
    var body: some View {
        SettingRow(title: title, detail: ok || fix.isEmpty ? detail : fix) {
            Label(ok ? "Ready" : "Not set up", systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.system(size: 13)).foregroundStyle(ok ? Color.secondary : NotesTheme.accent)
        }
    }
}

/// Settings → Notifications. Observes the calendar so the switch and picker update live.
struct MeetingNotificationSettings: View {
    @ObservedObject var calendar: CalendarMonitor
    let addCalendar: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingRow(title: "Scheduled meetings",
                       detail: "Show a popup \(calendar.reminderLead) minute\(calendar.reminderLead == 1 ? "" : "s") before meetings start, based on your calendar. Join and start notes in one click.") {
                Toggle("", isOn: Binding(get: { calendar.remindersOn }, set: { calendar.setRemindersOn($0) }))
                    .toggleStyle(.switch).labelsHidden().tint(NotesTheme.accent)
            }
            if calendar.remindersOn {
                DashedRule()
                SettingRow(title: "Remind me", detail: "How long before the start time the popup appears.") {
                    Picker("", selection: Binding(get: { calendar.reminderLead }, set: { calendar.setReminderLead($0) })) {
                        ForEach(CalendarMonitor.leadChoices, id: \.self) { Text("\($0) min before").tag($0) }
                    }.labelsHidden().fixedSize()
                }
            }
            if !calendar.hasAccess {
                DashedRule()
                SettingRow(title: "No calendar connected", detail: "Add your calendar so meetings can remind you.") {
                    Button("Add calendar") { addCalendar() }.buttonStyle(OutlinePill())
                }
            }
        }
    }
}

/// The private iCal link fields, laid out for a settings card.
struct CalendarLinkFields: View {
    @ObservedObject var calendar: CalendarMonitor
    @State private var name = ""
    @State private var address = ""
    @State private var added = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Google Calendar: Settings → your calendar → Integrate calendar → Secret address in iCal format. It is stored in your Mac’s Keychain.")
                .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Name, e.g. Work", text: $name).textFieldStyle(.roundedBorder)
            SecureField("Paste the secret iCal link", text: $address).textFieldStyle(.roundedBorder)
            HStack {
                Link("Open Google Calendar", destination: URL(string: "https://calendar.google.com/calendar/u/0/r/settings")!)
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
                if added { Label("Connected", systemImage: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(NotesTheme.accent) }
                Button(calendar.requesting ? "Connecting…" : "Connect") {
                    added = false
                    Task { if await calendar.addFeed(name: name, url: address) { address = ""; name = ""; added = true } }
                }.buttonStyle(LightPill())
                    .disabled(calendar.requesting || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || address.isEmpty)
            }
        }
    }
}
