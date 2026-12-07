import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

private let accent = NotesTheme.accent

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTarget = false

    /// Record controls float at the bottom of Home, Tasks, any notepad that can still be recorded, and everywhere while recording.
    private var showDock: Bool { model.isRecording || model.selected.map(model.canRecordInto) ?? true }

    var body: some View {
        ZStack {
            if model.showAllTasks { TaskInbox().transition(.opacity) }
            else if let note = model.selected { NoteDetail(note: note).id(note.id).transition(.opacity) }
            else { HomeView(calendar: model.calendar).transition(.opacity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if let message = model.banner { toast(message).transition(.move(edge: .bottom).combined(with: .opacity)) }
                if showDock { RecordDock().transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            .padding(.horizontal, 22).padding(.bottom, showDock || model.banner != nil ? 18 : 0)
            .padding(.top, showDock || model.banner != nil ? 24 : 0)
            .frame(maxWidth: .infinity)
            .background(alignment: .bottom) {
                if showDock {
                    LinearGradient(colors: [NotesTheme.background.opacity(0), NotesTheme.background.opacity(0.92), NotesTheme.background],
                                   startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.selectedID)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.showAllTasks)
        .animation(reduceMotion ? nil : NotesTheme.spring, value: model.isRecording)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.banner)
        .ignoresSafeArea(.container, edges: .top)
        .tint(accent)
        
        .frame(minWidth: 460, minHeight: 560)
        .background(NotesTheme.background)
        .sheet(isPresented: $model.settingsPresented) { SettingsPanel().environmentObject(model) }
        .sheet(isPresented: $model.calendarSettingsPresented) { CalendarSettings(calendar: model.calendar) }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.importAudio(url) } }
            }
            return true
        }
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 14).stroke(accent, lineWidth: 2).padding(8)
                    .overlay(Label("Drop audio to import it", systemImage: "square.and.arrow.down").font(.system(size: 17, weight: .semibold))
                        .padding(16).background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 12)))
                    .allowsHitTesting(false)
            }
        }
        .task {
            await model.load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { break }
                await model.refresh()
            }
        }
        // Messages clear themselves; Undo stays a little longer.
        .task(id: model.banner) {
            guard let current = model.banner else { return }
            do { try await Task.sleep(for: .seconds(model.undoTrash.isEmpty ? 8 : 12)) } catch { return }
            if model.banner == current { model.banner = nil }
        }
    }

    /// A floating message above the record controls, instead of a bar across the window.
    private func toast(_ message: String) -> some View {
        let permissions = NoteFormat.friendlyError(message).fix == .permissions
        return HStack(spacing: 12) {
            Image(systemName: permissions ? "lock.shield" : "info.circle").foregroundStyle(accent)
            Text(message).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if permissions { Button("Open Privacy settings") { model.openPrivacySettings() }.buttonStyle(OutlinePill()) }
            if !model.undoTrash.isEmpty {
                Button("Undo") { Task { await model.undoDelete() } }.buttonStyle(LightPill()).keyboardShortcut("z")
            }
            Button { model.banner = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Dismiss")
        }
        .padding(.horizontal, 16).padding(.vertical, 11).frame(maxWidth: 620)
        .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(NotesTheme.ink.opacity(0.12)))
        .shadow(color: NotesTheme.shadow, radius: 18, y: 6)
    }
}

/// The floating pill at the bottom: Record / Voice note, or the live recording with Stop.
struct RecordDock: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 10) {
            if model.isRecording { recording } else { idle }
        }
        .padding(.leading, 20).padding(.trailing, 7).frame(height: 54).frame(maxWidth: 620)
        .background(NotesTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(model.isRecording ? Color.red.opacity(0.45) : NotesTheme.ink.opacity(0.13)))
        .shadow(color: NotesTheme.shadow, radius: 20, y: 8)
    }

    @ViewBuilder private var idle: some View {
        Button { Task { await model.startRecording() } } label: {
            HStack(spacing: 10) {
                if model.starting { ProgressView().controlSize(.small) }
                else { Circle().fill(NotesTheme.accent).frame(width: 11, height: 11) }
                Text(model.starting ? "Starting…" : model.selected == nil ? "Record meeting" : "Record this meeting").font(.system(size: 16))
                    .foregroundStyle(NotesTheme.ink.opacity(0.88))
                Spacer()
                Text("⇧⌘R").font(.system(size: 12)).foregroundStyle(.tertiary)
            }.frame(maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(model.starting)
            .help(model.selected == nil ? "Record your mic and the meeting’s audio (⇧⌘R)"
                  : "Record the meeting into this note. Your typed notes are kept (⇧⌘R)")
        Button { Task { await model.startRecording(voiceOnly: true) } } label: {
            Image(systemName: "mic").font(.system(size: 15)).frame(width: 40, height: 40)
                .background(NotesTheme.ink.opacity(0.07), in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).disabled(model.starting).help("Voice note: record just your mic")
    }

    @ViewBuilder private var recording: some View {
        let note = model.notes.first { $0.id == model.recordingID }
        Button { if let id = model.recordingID { model.select(id) } } label: {
            HStack(spacing: 10) {
                Circle().fill(.red).frame(width: 11, height: 11).opacity(pulse ? 0.35 : 1)
                    .onAppear { if !reduceMotion { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { pulse = true } } }
                Text(note.map { NoteFormat.displayTitle($0) } ?? "Recording").font(.system(size: 15, weight: .medium)).lineLimit(1)
                if let started = model.recordingStarted {
                    Text(started, style: .timer).font(.system(size: 14)).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
            }.frame(maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).help(model.selectedID == model.recordingID ? "Recording this note" : "Open this note")
        Button { Task { await model.stopRecording() } } label: {
            Label("Stop", systemImage: "stop.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 16).frame(height: 40).background(Color.red.opacity(0.85), in: Capsule())
        }.buttonStyle(.plain).disabled(model.starting).keyboardShortcut(".", modifiers: [.command])
            .help("Stop recording, then transcribe and summarise (⌘.)")
    }
}

struct NoteDetail: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let note: MeetingNote
    @State private var tab = "My notes"
    @State private var newTask = ""

    private var recording: Bool { model.recordingID == note.id }
    private var busy: Bool { model.busy.contains(note.id) }
    private var audio: URL? { model.audioURL(for: note) }
    private var hasContent: Bool { !note.notes.isEmpty || !note.transcript.isEmpty || audio != nil }

    private func binding(_ field: String) -> Binding<String> {
        Binding(get: {
            let current = model.current(note)
            switch field {
            case "title": return NoteFormat.defaultTitles.contains(current.title) ? "" : current.title
            case "notes": return current.notes
            default: return current.transcript
            }
        }, set: { model.queueSave(id: note.id, field: field, value: $0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TopBar {
                Button { model.goHome() } label: {
                    Label("Home", systemImage: "chevron.left").font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(NotesTheme.ink.opacity(0.75)).keyboardShortcut("[", modifiers: [.command])
                    .help("Back to all notes (⌘[)")
            } trailing: {
                shareMenu
                moreMenu
            }

            TextField(NoteFormat.displayTitle(note), text: binding("title"))
                .textFieldStyle(.plain).font(.system(size: 30, weight: .regular, design: .serif))
                .padding(.horizontal, 30).padding(.top, 2)
            Text(NoteFormat.headerDate(note))
                .font(.system(size: 13)).foregroundStyle(.secondary).padding(.horizontal, 30).padding(.top, 4)
                .padding(.bottom, 16)

            if !recording, let audio {
                AudioPlayerBar(note: note, url: audio).padding(.horizontal, 30).padding(.bottom, 14)
            }
            statusCard

            HStack(spacing: 4) {
                ForEach(["Summary", "My notes", "Transcript"], id: \.self) { name in
                    Button { tab = name } label: {
                        Text(name).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(tab == name ? NotesTheme.ink : NotesTheme.ink.opacity(0.55))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(tab == name ? NotesTheme.ink.opacity(0.1) : .clear, in: Capsule())
                            .contentShape(Capsule())
                    }.buttonStyle(.plain)
                }
                Spacer()
                if tab == "My notes" {
                    HStack(spacing: 12) {
                        formatButton("bold", icon: "bold", help: "Bold · ⌘B")
                        formatButton("heading", icon: "textformat.size", help: "Heading")
                        formatButton("list", icon: "list.bullet", help: "Bullet list")
                        formatButton("check", icon: "checklist", help: "Checklist")
                        formatButton("time", icon: "clock", help: "Insert the time")
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 26).padding(.bottom, 6)

            switch tab {
            case "My notes": notepad
            case "Transcript": transcript
            default: summary
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: tab)
        .onAppear { tab = defaultTab }
        // When processing finishes while the note is open, jump to the result.
        .onChange(of: note.summary.isEmpty) { _, empty in if !empty { tab = "Summary" } }
    }

    private var defaultTab: String {
        if recording { return "My notes" }
        if !note.summary.isEmpty { return "Summary" }
        if !note.transcript.isEmpty { return "Transcript" }
        return "My notes"
    }

    // MARK: Header menus

    private var shareMenu: some View {
        let latest = model.current(note)
        return Menu {
            if model.status?.notionConfigured == true {
                Button { Task { await model.copyShareLink(note) } } label: {
                    Label(latest.notion.url == nil ? "Create share link" : "Copy share link", systemImage: "link")
                }.disabled(busy || model.status?.offline == true)
                Divider()
            }
            ShareLink("Share summary…", item: ShareText.make(latest), subject: Text("Notes: " + latest.title))
            if !latest.transcript.isEmpty {
                ShareLink("Share with full transcript…", item: ShareText.make(latest, includeTranscript: true),
                          subject: Text("Notes: " + latest.title))
            }
            Button("Email summary…") { model.emailSummary(note) }
            Button("Copy summary") { model.copySummary(note) }
            Divider()
            Button("Save as Markdown file…") { model.saveShareFile(note, includeTranscript: false) }
            if !latest.transcript.isEmpty {
                Button("Save with full transcript…") { model.saveShareFile(note, includeTranscript: true) }
            }
        } label: { Label("Share", systemImage: "square.and.arrow.up").font(.system(size: 14, weight: .medium)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .padding(.horizontal, 12).padding(.vertical, 6).overlay(Capsule().strokeBorder(NotesTheme.ink.opacity(0.16)))
            .disabled(recording)
            .help("Share the summary, decisions and action items")
    }

    private var moreMenu: some View {
        Menu {
            Button(note.summary.isEmpty ? "Summarise" : "Regenerate summary") { Task { await model.enhance(note.id) } }
                .disabled(recording || busy || !hasContent)
            Divider()
            Button("Copy full note as Markdown") { Task { await model.copyMarkdown(note) } }
            Button("Show files in Finder") {
                Task { await model.flush(); NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: note.markdownPath)]) }
            }
            if let url = note.notion.url, let target = URL(string: url) { Button("Open in Notion") { NSWorkspace.shared.open(target) } }
            Divider()
            Button("Move to Trash…", role: .destructive) { model.confirmDelete([note.id]) }.disabled(recording || busy)
        } label: { Image(systemName: "ellipsis").font(.system(size: 15)).frame(width: 30, height: 30).contentShape(Circle()) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("More")
    }

    // MARK: Status

    @ViewBuilder private var statusCard: some View {
        if busy {
            card(icon: nil, tint: accent) {
                Text(note.state == "summarizing" ? "Writing your summary…" : "Transcribing your recording…")
                    .font(.system(size: 14, weight: .semibold))
                Text(note.state == "summarizing" ? "Pulling out decisions and action items. Almost there."
                     : "Long meetings can take a few minutes. You can keep working; the summary appears here when it’s ready.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            } action: { EmptyView() }
        } else if let error = note.error, !recording {
            let friendly = NoteFormat.friendlyError(error)
            card(icon: "exclamationmark.triangle.fill", tint: .orange) {
                Text(friendly.title).font(.system(size: 14, weight: .semibold))
                Text(friendly.detail).font(.system(size: 13)).foregroundStyle(.secondary).help(error)
            } action: {
                switch friendly.fix {
                case .retry: Button("Try again") { Task { await model.enhance(note.id) } }.buttonStyle(.borderedProminent)
                case .transcribe: Button("Transcribe") { Task { await model.enhance(note.id) } }.buttonStyle(.borderedProminent)
                case .settings: Button("Open settings") { model.settingsPresented = true }
                case .permissions: Button("Open Privacy settings") { model.openPrivacySettings() }
                case .none: EmptyView()
                }
            }
        } else if !recording, audio != nil, note.transcript.isEmpty {
            card(icon: "waveform", tint: accent) {
                Text("This recording hasn’t been transcribed yet").font(.system(size: 14, weight: .semibold))
                Text("Transcribe it to get the full transcript, a summary and action items.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            } action: {
                Button("Transcribe & summarise") { Task { await model.enhance(note.id) } }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func card<Body: View, Action: View>(icon: String?, tint: Color, @ViewBuilder body: () -> Body,
                                                @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .center, spacing: 14) {
            if let icon { Image(systemName: icon).font(.system(size: 18)).foregroundStyle(tint) }
            else { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 3) { body() }
            Spacer(minLength: 8)
            action()
        }.padding(14).background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.25)))
            .padding(.horizontal, 30).padding(.bottom, 14)
    }

    // MARK: Tabs

    private var notepad: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                Notepad(text: binding("notes"), noteID: note.id)
                if note.notes.isEmpty {
                    Text(recording ? "Jot down anything worth remembering. The transcript and summary are added when you stop."
                         : "Type your notes here. Names, questions, things to remember.")
                        .font(.system(size: 16)).foregroundStyle(.tertiary)
                        .padding(.horizontal, 26).padding(.top, 20).allowsHitTesting(false)
                }
            }
        }
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 0) {
            if note.transcript.isEmpty {
                emptyState(icon: "text.quote", title: busy ? "Transcribing…" : "No transcript yet",
                           detail: audio != nil ? "This recording hasn’t been transcribed." : "Record or import audio and the transcript appears here.") {
                    if audio != nil && !busy && !recording {
                        Button("Transcribe now") { Task { await model.enhance(note.id) } }.buttonStyle(.borderedProminent)
                    }
                }
            } else {
                Text("You can edit this to fix mistakes. The original transcript file is kept unchanged.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 30).padding(.top, 12)
                Notepad(text: binding("transcript"), noteID: note.id + "-transcript")
            }
        }
    }

    private var summary: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if note.summary.isEmpty {
                    emptyState(icon: "sparkles", title: busy ? "Working on it…" : "No summary yet",
                               detail: recording ? "Your summary is written when you stop recording."
                               : hasContent ? "Summarise this note to get key points, decisions and action items."
                               : "Record a meeting or type some notes, then summarise them.") {
                        if hasContent && !busy && !recording {
                            Button { Task { await model.enhance(note.id) } } label: { Label("Summarise", systemImage: "sparkles") }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    section("Key points") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(note.summary.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 10) {
                                    Circle().fill(accent).frame(width: 5, height: 5).padding(.top, 8)
                                    Text(item).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    if !note.decisions.isEmpty {
                        section("Decisions") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(note.decisions.enumerated()), id: \.offset) { _, item in
                                    Label { Text(item).textSelection(.enabled) } icon: { Image(systemName: "checkmark.seal").foregroundStyle(accent) }
                                }
                            }
                        }
                    }
                }
                if !note.summary.isEmpty || !note.tasks.isEmpty {
                    section(note.tasks.isEmpty ? "Action items" : "Action items · \(note.tasks.filter { $0.status != "done" }.count) open") {
                        VStack(spacing: 8) {
                            ForEach(note.tasks) { task in TaskRow(noteID: note.id, task: task) }
                            HStack {
                                Image(systemName: "plus").foregroundStyle(.secondary)
                                TextField("Add an action item", text: $newTask).textFieldStyle(.plain).onSubmit { addTask() }
                                if !newTask.isEmpty { Button("Add") { addTask() } }
                            }.padding(11).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                if !note.enhancedNotes.isEmpty {
                    section("Detailed notes") {
                        Text(.init(note.enhancedNotes)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.font(.system(size: 15)).frame(maxWidth: 780, alignment: .leading).padding(32).frame(maxWidth: .infinity)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func emptyState<Action: View>(icon: String, title: String, detail: String, @ViewBuilder action: () -> Action) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(accent.opacity(0.8))
            Text(title).font(.system(size: 18, weight: .semibold))
            Text(detail).font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            action().padding(.top, 4)
        }.frame(maxWidth: .infinity).padding(.vertical, 56)
    }

    private func formatButton(_ style: String, icon: String, help: String) -> some View {
        Button { NotificationCenter.default.post(name: .notepadFormat, object: nil, userInfo: ["id": note.id, "style": style]) }
            label: { Image(systemName: icon).frame(width: 22, height: 22) }.help(help)
    }

    private func addTask() {
        let title = newTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        newTask = ""
        Task { await model.addTask(noteID: note.id, title: title) }
    }
}

struct TaskRow: View {
    @EnvironmentObject var model: AppModel
    let noteID: String
    let task: MeetingTask
    @State private var editing = false
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button { Task { await model.toggleTask(noteID: noteID, task: task) } } label: {
                Image(systemName: task.status == "done" ? "checkmark.circle.fill" : task.status == "doing" ? "circle.lefthalf.filled" : "circle")
                    .font(.system(size: 21)).foregroundStyle(task.status == "done" ? accent : .secondary)
            }.buttonStyle(.plain).help(task.status == "done" ? "Mark incomplete" : "Mark done")
            VStack(alignment: .leading, spacing: 5) {
                Text(task.title).font(.system(size: 16)).strikethrough(task.status == "done")
                    .foregroundStyle(task.status == "done" ? .secondary : .primary).textSelection(.enabled)
                let meta = [task.owner == "Unassigned" ? nil : task.owner, task.dueDate.map { "Due " + $0 }].compactMap { $0 }
                if !meta.isEmpty { Text(meta.joined(separator: " · ")).font(.system(size: 13)).foregroundStyle(.secondary) }
                if let evidence = task.evidence, !evidence.isEmpty {
                    Text("“" + evidence + "”").font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                }
            }
            Spacer(minLength: 4)
            Button { editing = true } label: { Image(systemName: "pencil") }.buttonStyle(.plain).help("Edit owner, due date, or status")
        }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 10))
            .sheet(isPresented: $editing) { EditTaskPanel(noteID: noteID, task: task).environmentObject(model) }
    }
}

struct EditTaskPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let noteID: String
    let task: MeetingTask
    @State private var title = ""
    @State private var owner = ""
    @State private var due = ""
    @State private var state = "todo"
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Edit task").font(.title2)
            Form {
                TextField("Task", text: $title)
                TextField("Owner", text: $owner)
                TextField("Due · YYYY-MM-DD", text: $due)
                Picker("Status", selection: $state) {
                    Text("To do").tag("todo"); Text("In progress").tag("doing"); Text("Done").tag("done")
                }
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    Task { await model.editTask(noteID: noteID, task: task, title: title, owner: owner, due: due, state: state); dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(26).frame(width: 500).onAppear { title = task.title; owner = task.owner; due = task.dueDate ?? ""; state = task.status }
    }
}

struct TaskInbox: View {
    @EnvironmentObject var model: AppModel
    private var sending: Bool { model.notes.contains { !$0.tasks.isEmpty && model.busy.contains($0.id) } }
    @State private var filter = "open"
    @State private var owner = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TopBar {
                Button { model.goHome() } label: {
                    Label("Home", systemImage: "chevron.left").font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 10).frame(height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(NotesTheme.ink.opacity(0.75)).keyboardShortcut("[", modifiers: [.command])
            } trailing: {
                if model.status?.notionConfigured == true {
                    Button { Task { await model.sendTasksToNotion() } } label: {
                        Label(sending ? "Sending…" : "Send to Notion", systemImage: "arrow.up.right.square")
                    }.buttonStyle(OutlinePill()).disabled(sending || model.notes.allSatisfy { $0.tasks.isEmpty })
                        .help("Add or update every action item in your Notion tasks database")
                }
            }
            inbox.padding(.horizontal, 30).padding(.top, 20)
        }
    }

    private var inbox: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Tasks").font(NotesTheme.heading)
            Text("Action items from all your meetings and notes.")
                .font(.system(size: 16)).foregroundStyle(.secondary)
            HStack {
                Picker("Show", selection: $filter) {
                    Text("Open").tag("open"); Text("Done").tag("done"); Text("All").tag("all")
                }.pickerStyle(.segmented).frame(width: 260)
                TextField("Filter by owner", text: $owner).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(model.notes) { note in
                        let tasks = note.tasks.filter {
                            (filter == "all" || (filter == "done" ? $0.status == "done" : $0.status != "done")) &&
                            (owner.isEmpty || $0.owner.localizedCaseInsensitiveContains(owner))
                        }
                        if !tasks.isEmpty {
                            Button { model.select(note.id) } label: { Label(NoteFormat.displayTitle(note), systemImage: "doc.text").font(.system(size: 15, weight: .medium)) }.buttonStyle(.plain)
                            ForEach(tasks) { task in TaskRow(noteID: note.id, task: task) }
                        }
                    }
                    if model.notes.flatMap(\.tasks).isEmpty {
                        ContentUnavailableView("A clear head starts here", systemImage: "checklist", description: Text("Import a voice note or enhance a meeting to find your next steps."))
                    }
                }.padding(.vertical, 8)
            }
        }
    }
}

struct SettingsPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var screenAllowed = CGPreflightScreenCaptureAccess()
    @State private var appearance = Appearance.current

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Settings").font(.system(size: 24, weight: .bold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.bottom, 6)
            Text("Everything is stored on this Mac. Nothing is uploaded unless you set up a cloud provider or send a note to Notion.")
                .font(.system(size: 13)).foregroundStyle(.secondary).padding(.bottom, 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    group("Appearance") {
                        Picker("Appearance", selection: $appearance) {
                            ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 320)
                            .onChange(of: appearance) { _, value in Appearance.apply(value) }
                    }
                    group("Recording") {
                        check("Microphone", ok: micAllowed, fix: "Allow Meeting Notes in Privacy & Security → Microphone.")
                        check("Meeting audio (Screen & System Audio Recording)", ok: screenAllowed,
                              fix: "Allow Meeting Notes in Privacy & Security → Screen & System Audio Recording. Only audio is captured, never your screen.")
                        if !micAllowed || !screenAllowed {
                            Button("Open Privacy settings") { model.openPrivacySettings() }.padding(.top, 2)
                        }
                    }
                    if let status = model.status {
                        group("Transcription") {
                            switch status.transcription {
                            case "openai": check("OpenAI (cloud)", ok: status.openAIConfigured == true, fix: "Add your OpenAI API key.")
                            case "groq": check("Groq (cloud)", ok: status.groqConfigured == true, fix: "Add your Groq API key.")
                            default:
                                check("On this Mac with Whisper", ok: status.whisper && status.whisperModel,
                                      fix: status.whisper ? "The Whisper model is missing. Run scripts/download-model.sh." : "Install it: brew install whisper-cpp")
                            }
                            check("Audio converter (ffmpeg)", ok: status.ffmpeg, fix: "Install it: brew install ffmpeg")
                        }
                        group("Summaries & action items") {
                            switch status.llm {
                            case "openai": check("OpenAI (cloud)", ok: status.openAIConfigured == true, fix: "Add your OpenAI API key.")
                            case "groq": check("Groq (cloud)", ok: status.groqConfigured == true, fix: "Add your Groq API key.")
                            case "ollama": check("On this Mac with Ollama", ok: status.llmReady == true,
                                                 fix: "Ollama isn’t running or the model isn’t downloaded. Run: brew services start ollama")
                            default: check("On this Mac (local server)", ok: true, fix: "")
                            }
                        }
                        group("Connections") {
                            HStack {
                                Label("Calendars & meeting reminders", systemImage: "calendar")
                                Spacer()
                                Button("Manage…") { dismiss(); model.calendarSettingsPresented = true }
                            }
                            HStack {
                                Label(status.notionConfigured ? "Notion: connected" : "Notion: not set up", systemImage: "square.and.arrow.up")
                                Spacer()
                            }.foregroundStyle(status.notionConfigured ? .primary : .secondary)
                            HStack {
                                Label(model.claudeDesktopConnected ? "Claude: connected" : "Claude: let it read your notes and tasks",
                                      systemImage: "sparkle")
                                Spacer()
                                Button(model.claudeDesktopConnected ? "Reconnect" : "Connect Claude Desktop") { model.connectClaudeDesktop() }
                                Button("Copy Claude Code command") { model.copyClaudeCodeCommand() }
                            }
                            HStack {
                                Label(model.chatGPTConnected ? "ChatGPT: connected (Mac app)" : "ChatGPT: let it read your notes and tasks",
                                      systemImage: "bubble.left.and.text.bubble.right")
                                Spacer()
                                Button(model.chatGPTConnected ? "Reconnect" : "Connect ChatGPT") { model.connectChatGPT() }
                            }
                            Text("Read-only and local: the assistant reads notes, transcripts and tasks from this Mac. This app uploads nothing; the assistant sends what it reads to its own model. Works in the ChatGPT Mac app, not chatgpt.com.")
                                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        group("Your files") {
                            Text(status.directory).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                            HStack {
                                Button("Show notes folder") { model.revealFolder() }
                                Button("Edit advanced settings (.env)") { model.openConfig() }
                                Button("Open README") {
                                    if let url = Bundle.main.url(forResource: "README", withExtension: "md") { NSWorkspace.shared.open(url) }
                                }
                            }
                        }
                    } else {
                        ProgressView("Checking setup…")
                    }
                }
            }
        }.padding(28).frame(width: 620, height: 640)
            .task {
                await model.refresh()
                micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                screenAllowed = CGPreflightScreenCaptureAccess()
            }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(NotesTheme.ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func check(_ title: String, ok: Bool, fix: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14))
                if !ok && !fix.isEmpty { Text(fix).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled) }
            }
        }
    }
}
