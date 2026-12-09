import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published var notes: [MeetingNote] = []
    @Published var selectedID: String?
    @Published var status: AppStatus?
    @Published var recordingID: String?
    @Published var recordingStarted: Date?
    /// Set while a recording is paused: how much had been recorded when it was paused.
    @Published var pausedElapsed: TimeInterval?
    var isPaused: Bool { pausedElapsed != nil }
    @Published var busy: Set<String> = []
    @Published var starting = false
    @Published var banner: String? { didSet { if banner != undoBanner { undoTrash = [] } } }
    /// Files from the last delete, so the banner's Undo can put them back.
    @Published private(set) var undoTrash: [(original: URL, trashed: URL)] = []
    private var undoBanner: String?
    @Published var search = ""
    @Published var showAllTasks = false
    /// Settings is a page in the main window, like Tasks, not a separate window or sheet.
    @Published var settingsPresented = false
    @Published var settingsSection: SettingsSection = .general
    @Published var onboardingPresented = !UserDefaults.standard.bool(forKey: "onboarding.completed")
    let calendar = CalendarMonitor()
    var openMainWindow: (() -> Void)?
    private let capture = AudioCapture()
    /// What's being said, transcribed as it is recorded.
    lazy var live = LiveTranscript(feeds: capture.listeners)
    let panel = RecordingPanel()
    /// The calendar event being recorded, so the recording can stop when it ends.
    @Published private(set) var recordingMeeting: CalendarMeeting?
    /// Set when recording is about to stop on its own; "Keep recording" clears it.
    @Published private(set) var autoStopAt: Date?
    private var pendingMeeting: CalendarMeeting?
    private var autoStopSnoozed: Date?
    private var watchdog: Timer?
    private var pending: [String: [String: Any]] = [:]
    private var localEdits: [String: [String: String]] = [:]
    private var debounce: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private var refreshing = false
    var isRecording: Bool { recordingID != nil }
    var selected: MeetingNote? { notes.first { $0.id == selectedID } }
    var filtered: [MeetingNote] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? notes : notes.filter {
            ($0.title + " " + $0.notes + " " + $0.transcript).localizedCaseInsensitiveContains(query)
        }
    }

    init() {
        calendar.onRecord = { [weak self] meeting in
            Task { @MainActor in await self?.recordMeeting(meeting) }
        }
        // Assistants can write to notes (meeting research); show it when you come back to the app.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.status != nil { await self?.refresh() } }
        }
        capture.onFailure = { [weak self] message in
            Task { @MainActor in
                self?.banner = message
                if self?.isRecording == true { await self?.stopRecording(process: false) }
            }
        }
    }

    func load() async {
        do {
            try Backend.prepareConfig()
            calendar.start()
            await refresh()
        } catch { banner = error.localizedDescription }
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let result: [MeetingNote] = try await Backend.call("list")
            // Overlay local unsaved text so background status updates cannot undo typing.
            notes = result.map { note in
                var value = note
                if let edits = localEdits[note.id] {
                    value.notes = edits["notes"] ?? value.notes
                    value.title = edits["title"] ?? value.title
                    value.transcript = edits["transcript"] ?? value.transcript
                }
                return value
            }
            status = try await Backend.call("status")
        } catch { banner = error.localizedDescription }
    }

    func queueSave(id: String, field: String, value: String) {
        pending[id, default: [:]][field] = value
        localEdits[id, default: [:]][field] = value
        if let index = notes.firstIndex(where: { $0.id == id }) {
            switch field {
            case "title": notes[index].title = value
            case "notes": notes[index].notes = value
            case "transcript": notes[index].transcript = value
            default: break
            }
        }
        debounce?.cancel()
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            await flush()
        }
    }

    func flush() async {
        let edits = pending
        pending = [:]
        let previous = saving
        let work = Task { @MainActor in
            await previous?.value
            for (id, fields) in edits {
                do {
                    var args = fields
                    args["id"] = id
                    let _: MeetingNote = try await Backend.call("save", args)
                    for (key, value) in fields {
                        if localEdits[id]?[key] == value as? String { localEdits[id]?[key] = nil }
                    }
                } catch {
                    // Retryable save failures keep the latest unsaved text in memory.
                    pending[id] = fields.merging(pending[id] ?? [:]) { _, new in new }
                    banner = "Notes could not be saved: " + error.localizedDescription
                }
            }
        }
        saving = work
        await work.value
    }

    /// Home is shown when no note is selected and the task inbox is closed.
    var showingHome: Bool { selectedID == nil && !showAllTasks }

    func openSettings(_ section: SettingsSection? = nil) {
        if let section { settingsSection = section }
        settingsPresented = true
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func goHome() {
        selectedID = nil
        showAllTasks = false
        settingsPresented = false
        Task { await flush() }
    }

    /// The saved audio to play for a note: the mixed .wav when it exists, otherwise the recorded/imported file.
    func audioURL(for note: MeetingNote) -> URL? {
        let mixed = URL(fileURLWithPath: note.markdownPath).deletingLastPathComponent().appendingPathComponent(note.id + ".wav")
        if FileManager.default.fileExists(atPath: mixed.path) { return mixed }
        if let path = note.audioPath, FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        return nil
    }

    /// Nothing worth keeping: no typed notes, transcript, summary, tasks or saved audio.
    func isEmpty(_ note: MeetingNote) -> Bool {
        note.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && note.transcript.isEmpty &&
            note.summary.isEmpty && note.tasks.isEmpty && audioURL(for: note) == nil && recordingID != note.id
    }

    /// Asks first, then moves the notes' files (record, Markdown, transcript, audio) to the Trash.
    func confirmDelete(_ ids: [String]) {
        let targets = notes.filter { ids.contains($0.id) && $0.id != recordingID && !busy.contains($0.id) }
        guard !targets.isEmpty else {
            banner = "Stop the recording or wait for processing to finish before deleting that note."
            return
        }
        let alert = NSAlert()
        alert.messageText = targets.count == 1 ? "Move “\(targets[0].title)” to the Trash?" : "Move \(targets.count) notes to the Trash?"
        let withContent = targets.filter { !isEmpty($0) }
        var detail = "Their notes, transcripts and audio files go to the Trash, where you can still recover them until you empty it."
        if !withContent.isEmpty, targets.count > 1 {
            let names = withContent.prefix(3).map { "“\($0.title)”" }.joined(separator: ", ")
            detail += "\n\n\(withContent.count) of these have content or recordings, including \(names)."
        }
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await delete(targets.map(\.id)) }
    }

    /// Swipe to delete: no dialog, because the banner offers Undo and the files stay in the Trash.
    func trashNow(_ id: String) {
        guard id != recordingID, !busy.contains(id) else {
            banner = "Stop the recording or wait for processing to finish before deleting that note."
            return
        }
        Task { await delete([id]) }
    }

    func undoDelete() async {
        let moves = undoTrash
        banner = nil
        var failed = 0
        for move in moves {
            do { try FileManager.default.moveItem(at: move.trashed, to: move.original) } catch { failed += 1 }
        }
        do { let _: [String: Int] = try await Backend.call("reindex") } catch { banner = error.localizedDescription }
        await refresh()
        if failed > 0 { banner = "\(failed) file(s) could not be restored. They are still in the Trash." }
        else if let restored = moves.first.map({ $0.original.deletingPathExtension().lastPathComponent }),
                notes.contains(where: { $0.id == restored }) { select(restored) }
    }

    func delete(_ ids: [String]) async {
        await flush()
        for id in ids { pending[id] = nil; localEdits[id] = nil }
        var failed: [String] = []
        var moved: [(original: URL, trashed: URL)] = []
        do {
            let files: [String: [String]] = try await Backend.call("note-files", ["ids": ids])
            for path in files.values.flatMap({ $0 }) {
                let original = URL(fileURLWithPath: path)
                var trashed: NSURL?
                do {
                    try FileManager.default.trashItem(at: original, resultingItemURL: &trashed)
                    if let trashed { moved.append((original, trashed as URL)) }
                } catch { failed.append(original.lastPathComponent) }
            }
            let _: [String: Int] = try await Backend.call("reindex")
            if failed.isEmpty {
                let title = ids.count == 1 ? notes.first { $0.id == ids[0] }?.title : nil
                let message = title.map { "Moved “\($0)” to the Trash." } ?? "Moved \(ids.count) notes to the Trash."
                undoBanner = message
                banner = message
                // The note's .json record first, so Undo can reopen it.
                undoTrash = moved.sorted { ($0.original.pathExtension == "json" ? 0 : 1) < ($1.original.pathExtension == "json" ? 0 : 1) }
            } else { banner = "Some files could not be moved to the Trash: " + failed.joined(separator: ", ") }
        } catch { banner = error.localizedDescription }
        if let selectedID, ids.contains(selectedID) { self.selectedID = nil }
        await refresh()
    }

    func select(_ id: String) {
        selectedID = id
        showAllTasks = false
        settingsPresented = false
        Task { await flush() }
    }

    @discardableResult
    func create(kind: String = "note", title: String = "") async -> MeetingNote? {
        await flush()
        guard pending.isEmpty else { return nil }
        do {
            let note: MeetingNote = try await Backend.call("create", ["kind": kind, "title": title])
            notes.insert(note, at: 0)
            selectedID = note.id
            showAllTasks = false
            settingsPresented = false
            return note
        } catch { banner = error.localizedDescription; return nil }
    }

    /// A notepad that hasn't been recorded or processed yet; recording adds audio to it instead of making a new note.
    func canRecordInto(_ note: MeetingNote) -> Bool {
        note.audioPath == nil && note.transcript.isEmpty && note.state != "ready" && !busy.contains(note.id)
    }

    func startRecording(voiceOnly: Bool = false) async {
        guard !isRecording, !starting else { return }
        starting = true
        defer { starting = false }
        await refresh()
        guard status?.ffmpeg == true else {
            banner = "Install ffmpeg first: brew install ffmpeg. Then refresh Settings."
            return
        }
        // Capture into an existing unprocessed notepad, or create a fresh meeting.
        var note = selected
        if !(note.map(canRecordInto) ?? false) { note = await create(kind: voiceOnly ? "voice" : "meeting") }
        guard let active = note, let directory = status?.directory else { return }
        do {
            // Mark recording in the journal before capture begins; recoverable after a crash.
            let _: MeetingNote = try await Backend.call("prepare-recording", ["id": active.id, "kind": voiceOnly ? "voice" : "meeting"])
            try await capture.start(directory: URL(fileURLWithPath: directory), id: active.id, micOnly: voiceOnly)
            recordingID = active.id
            recordingStarted = Date()
            recordingMeeting = pendingMeeting ?? calendar.upcoming.filter { $0.start <= Date().addingTimeInterval(300) && $0.end > Date() }
                .max { $0.start < $1.start }
            pendingMeeting = nil
            live.start(sources: voiceOnly ? [.you] : [.you, .them])
            if RecordingPanel.enabled { panel.show(model: self) }
            startWatchdog()
            selectedID = active.id
            banner = nil
            await refresh()
        } catch {
            let message = error.localizedDescription
            banner = NoteFormat.friendlyError(message).fix == .permissions
                ? "macOS blocked recording. Allow Microphone and System Audio Recording in Settings → Recording, then try again."
                : "Recording couldn’t start: " + message
        }
    }

    func recordMeeting(_ meeting: CalendarMeeting) async {
        guard !isRecording, !starting else {
            banner = "A recording is already running. Stop it before starting another meeting."
            return
        }
        // Record into the note you prepped for this meeting, if there is one.
        let prepped = note(for: meeting).flatMap { canRecordInto($0) ? $0 : nil }
        var made = prepped
        if made == nil { made = await create(kind: "meeting", title: meeting.title) }
        guard let note = made else { return }
        if prepped != nil { selectedID = note.id }
        do {
            let _: MeetingNote = try await Backend.call("attach-event", ["id": note.id, "calendar": meeting.context])
            openMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
            pendingMeeting = meeting
            await startRecording()
            pendingMeeting = nil
        } catch { banner = error.localizedDescription }
    }

    // MARK: Meeting prep

    /// The note made for a calendar meeting (by prepping or recording it), if any.
    func note(for meeting: CalendarMeeting) -> MeetingNote? {
        notes.filter { $0.calendar?.eventID == meeting.id }.max { $0.createdAt < $1.createdAt }
    }

    /// Open a note for an upcoming meeting with who's coming, the invite and what you discussed with them before.
    func prepare(_ meeting: CalendarMeeting) async {
        if let existing = note(for: meeting) {
            select(existing.id)
            if existing.prep == nil { await refreshPrep(existing.id) }
            return
        }
        guard let note = await create(kind: "meeting", title: meeting.title) else { return }
        do {
            let _: MeetingNote = try await Backend.call("attach-event", ["id": note.id, "calendar": meeting.context])
        } catch { banner = error.localizedDescription }
        select(note.id)
        await refreshPrep(note.id)
    }

    func refreshPrep(_ id: String) async {
        busy.insert(id)
        defer { busy.remove(id) }
        do { let _: MeetingNote = try await Backend.call("prep", ["id": id]) } catch { banner = "Couldn’t prepare: " + error.localizedDescription }
        await refresh()
    }

    enum Assistant: String, CaseIterable { case chatGPT = "ChatGPT", claude = "Claude"
        private var bundleIDs: [String] { self == .chatGPT ? ["com.openai.codex", "com.openai.chat"] : ["com.anthropic.claudefordesktop"] }
        var appURL: URL? { bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first }
    }

    func connected(_ assistant: Assistant) -> Bool { assistant == .chatGPT ? chatGPTConnected : claudeDesktopConnected }

    /// Ask ChatGPT or Claude, which can search the web, to research the guests and save it into this note.
    func research(_ note: MeetingNote, with assistant: Assistant) {
        guard connected(assistant) else {
            assistant == .chatGPT ? connectChatGPT() : connectClaudeDesktop()
            banner = "Connected " + assistant.rawValue + " to your notes. Quit and reopen it, then choose Research again."
            return
        }
        let title = note.calendar?.title ?? note.title
        let when = note.calendar?.start.flatMap { ISO8601DateFormatter().date(from: $0) }
            .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "soon"
        let prompt = """
        Prepare me for my meeting "\(title)" (\(when)). Use the Meeting Notes tools: call upcoming_meetings to find it         (event_id \(note.calendar?.eventID ?? "unknown")) and see who's coming. Search the web for each guest and their company:         current role, background, what they're working on now, recent news. Then call save_meeting_prep with that event_id,         researched_by "\(assistant.rawValue)", and short Markdown: a "### Name" section per person with 3-6 bullets,         "### Worth asking" with 2-4 questions, and "**Sources:**" links. Only include what sources support, and say if         you can't identify someone.
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        if let app = assistant.appURL {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
        banner = "Request copied. Paste it into " + assistant.rawValue + " (⌘V). The research appears in this note’s Prep tab."
    }

    func pauseRecording() {
        guard isRecording, !isPaused, let started = recordingStarted else { return }
        capture.pause()
        pausedElapsed = Date().timeIntervalSince(started)
    }

    func resumeRecording() {
        guard isRecording, let elapsed = pausedElapsed else { return }
        do {
            try capture.resume()
            recordingStarted = Date().addingTimeInterval(-elapsed)  // the timer carries on from where it paused
            pausedElapsed = nil
            banner = nil
            live.resumed()
        } catch {
            banner = "Recording couldn’t resume: " + error.localizedDescription
        }
    }

    func togglePause() { if isPaused { resumeRecording() } else { pauseRecording() } }

    func stopRecording(process: Bool = true) async {
        guard let id = recordingID else { return }
        starting = true
        defer { starting = false }
        watchdog?.invalidate()
        watchdog = nil
        autoStopAt = nil
        autoStopSnoozed = nil
        do { try await capture.stop() } catch { banner = "Capture stopped: " + error.localizedDescription }
        panel.hide()
        let transcript = await live.finish()
        recordingID = nil
        recordingStarted = nil
        pausedElapsed = nil
        recordingMeeting = nil
        await flush()
        // The live transcript is used straight away; without one the audio is transcribed as before.
        if process { await enhance(id, recording: true, transcript: transcript) }
        else { await refresh() }
    }

    /// Stop a recording nobody stopped: the calendar event is over and the call has gone quiet,
    /// or nothing has been heard for 15 minutes. A 30-second countdown shows first.
    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkAutoStop() }
        }
    }

    private func checkAutoStop() {
        guard isRecording, !isPaused, !starting, AutoStop.enabled else { autoStopAt = nil; return }
        let now = Date()
        let quiet = now.timeIntervalSince(live.lastActivity)
        let ended = recordingMeeting.map { now > $0.end } ?? false
        let snoozed = autoStopSnoozed.map { now < $0 } ?? false
        guard !snoozed, (ended && quiet > 60) || quiet > 15 * 60 else { autoStopAt = nil; return }
        guard let deadline = autoStopAt else {
            autoStopAt = now.addingTimeInterval(30)
            panel.expand()
            return
        }
        if now >= deadline {
            autoStopAt = nil
            banner = ended ? "Recording stopped because the meeting ended." : "Recording stopped after 15 quiet minutes."
            Task { await stopRecording() }
        }
    }

    func keepRecording() {
        autoStopAt = nil
        autoStopSnoozed = Date().addingTimeInterval(10 * 60)
    }

    func enhance(_ id: String, recording: Bool = false, source: URL? = nil, transcript: String? = nil) async {
        guard !busy.contains(id), recordingID != id else { return }
        await flush()
        guard pending.isEmpty else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        var args: [String: Any] = ["id": id]
        if recording { args["recording"] = true }
        if let source { args["source"] = source.path }
        if let transcript, !transcript.isEmpty { args["transcript"] = transcript }
        var failure: String?
        do {
            let _: MeetingNote = try await Backend.call("process", args)
            banner = nil
        } catch { failure = error.localizedDescription }
        await refresh()
        // The note shows its own error with a fix button; only use the banner when it can't.
        if let failure, notes.first(where: { $0.id == id })?.error == nil { banner = failure }
    }

    func chooseAudio() {
        let panel = NSOpenPanel()
        panel.title = "Import a voice note or meeting recording"
        panel.allowedContentTypes = [.audio, .movie]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { importAudio(url) }
    }

    func importAudio(_ url: URL) {
        Task {
            if let note = await create(kind: "voice", title: url.deletingPathExtension().lastPathComponent) {
                await enhance(note.id, source: url)
            }
        }
    }

    func pasteVoiceOrTranscript() {
        if let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL], let url = urls.first {
            importAudio(url)
        } else if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            Task {
                if let note = await create(kind: "voice", title: "Pasted voice transcript") {
                    queueSave(id: note.id, field: "transcript", value: text)
                    await flush()
                    await enhance(note.id)
                }
            }
        } else { banner = "Copy an audio file from Finder or copy transcript text, then paste again. Audio blobs inside another app may need Export first." }
    }

    func toggleTask(noteID: String, task: MeetingTask) async {
        do {
            let _: MeetingNote = try await Backend.call("task", ["id": noteID, "task_id": task.id,
                                                               "status": task.status == "done" ? "todo" : "done"])
            await refresh()
        } catch { banner = error.localizedDescription }
    }

    func editTask(noteID: String, task: MeetingTask, title: String, owner: String, due: String, state: String) async {
        if !due.isEmpty && (due.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) == nil) {
            banner = "Use YYYY-MM-DD for the due date, or leave it blank."
            return
        }
        do {
            let _: MeetingNote = try await Backend.call("task", ["id": noteID, "task_id": task.id,
                "title": title, "owner": owner, "due_date": due, "status": state])
            await refresh()
        } catch { banner = error.localizedDescription }
    }

    func addTask(noteID: String, title: String) async {
        do {
            let _: MeetingNote = try await Backend.call("add-task", ["id": noteID, "title": title])
            await refresh()
        } catch { banner = error.localizedDescription }
    }

    /// Exports a note (and its tasks) to Notion. Returns the updated note, or nil if it couldn't.
    @discardableResult
    func sync(_ id: String, quiet: Bool = false) async -> MeetingNote? {
        guard !busy.contains(id), recordingID != id else { return nil }
        await flush()
        guard pending.isEmpty else { return nil }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            let note: MeetingNote = try await Backend.call("notion-sync", ["id": id])
            if !quiet { banner = "Sent to Notion. Your local copy is unchanged." }
            await refresh()
            return note
        } catch {
            banner = error.localizedDescription
            await refresh()
            return nil
        }
    }

    /// Publishes the note to Notion (or updates it) and copies the page link to share.
    func copyShareLink(_ note: MeetingNote) async {
        guard let synced = await sync(note.id, quiet: true) else { return }
        guard let link = synced.notion.url, !link.isEmpty else {
            banner = "Notion didn’t return a link for this note. Try again."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        banner = "Link copied. Anyone with access to your Notion notes page can open it."
    }

    /// Sends every note's action items to the Notion tasks database.
    func sendTasksToNotion() async {
        let ids = notes.filter { !$0.tasks.isEmpty }.map(\.id)
        guard !ids.isEmpty else { banner = "There are no tasks to send yet."; return }
        var sent = 0
        for id in ids {
            guard await sync(id, quiet: true) != nil else { return }  // sync already explained the error
            sent += 1
        }
        let count = notes.filter { ids.contains($0.id) }.flatMap(\.tasks).count
        banner = "Sent \(count) task\(count == 1 ? "" : "s") from \(sent) note\(sent == 1 ? "" : "s") to Notion."
    }

    // MARK: AI assistants (MCP)

    static let claudeConfig = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    var agentCommand: String { (Bundle.main.resourcePath ?? "") + "/run-agent.sh" }

    var claudeDesktopConnected: Bool {
        guard let data = try? Data(contentsOf: Self.claudeConfig),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = json["mcpServers"] as? [String: Any] else { return false }
        return servers["meeting-notes"] != nil
    }

    /// Adds this app's local, read-only MCP server to Claude Desktop, keeping a backup of the old settings.
    func connectClaudeDesktop() {
        let url = Self.claudeConfig
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                banner = "Claude’s settings file couldn’t be read, so it was left unchanged."
                return
            }
            json = existing
            try? data.write(to: url.appendingPathExtension("before-meeting-notes"))
        }
        var servers = json["mcpServers"] as? [String: Any] ?? [:]
        servers["meeting-notes"] = ["command": agentCommand]
        json["mcpServers"] = servers
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            banner = "Connected. Quit and reopen Claude, then ask it about your meetings or tasks."
        } catch { banner = "Couldn’t update Claude’s settings: " + error.localizedDescription }
        objectWillChange.send()
    }

    static let codexConfig = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")

    /// The ChatGPT Mac app runs local MCP servers listed in Codex's config.
    var chatGPTConnected: Bool {
        ((try? String(contentsOf: Self.codexConfig, encoding: .utf8)) ?? "").contains("[mcp_servers.meeting-notes]")
    }

    /// Registers the notes server for the ChatGPT Mac app and Codex, using Codex's own command when it's installed.
    func connectChatGPT() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let codex = [home + "/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        do {
            if let codex {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: codex)
                process.arguments = ["mcp", "add", "meeting-notes", "--", agentCommand]
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw CaptureError(message: "Codex couldn’t add the server.") }
            } else {
                let url = Self.codexConfig
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                if !existing.contains("[mcp_servers.meeting-notes]") {
                    let escaped = agentCommand.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                    try (existing + "\n[mcp_servers.meeting-notes]\ncommand = \"" + escaped + "\"\n").write(to: url, atomically: true, encoding: .utf8)
                }
            }
            banner = "Connected. Quit and reopen ChatGPT, then ask it about your meetings or tasks."
        } catch { banner = "Couldn’t connect ChatGPT: " + error.localizedDescription }
        objectWillChange.send()
    }

    func copyClaudeCodeCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("claude mcp add meeting-notes -s user -- \"\(agentCommand)\"", forType: .string)
        banner = "Command copied. Paste it into Terminal to add your notes to Claude Code."
    }

    func openPrivacySettings(microphone: Bool = false) {
        let pane = microphone ? "Privacy_Microphone" : "Privacy_AudioCapture"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    func revealFolder() {
        if let path = status?.directory { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }

    func openConfig() {
        do {
            try Backend.prepareConfig()
            NSWorkspace.shared.open([Backend.envURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        } catch { banner = error.localizedDescription }
    }

    func finishOnboarding() {
        UserDefaults.standard.set(true, forKey: "onboarding.completed")
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : NotesTheme.spring) { onboardingPresented = false }
    }

    func configureAI(mode: String, apiKey: String = "") async -> Bool {
        do {
            status = try await Backend.call("configure-ai", ["mode": mode, "api_key": apiKey])
            banner = nil
            return true
        } catch { banner = error.localizedDescription; return false }
    }

    /// The latest copy of a note, including text typed in the last moments before autosave.
    func current(_ note: MeetingNote) -> MeetingNote { notes.first { $0.id == note.id } ?? note }

    func copySummary(_ note: MeetingNote) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ShareText.make(current(note)), forType: .string)
        banner = "Copied the summary, decisions, action items and notes. Paste it anywhere to share."
    }

    func emailSummary(_ note: MeetingNote) {
        let note = current(note)
        guard let mail = NSSharingService(named: .composeEmail) else {
            banner = "No email app is set up. Use Copy summary and paste it into your email instead."
            return
        }
        mail.subject = "Notes: " + note.title
        mail.perform(withItems: [ShareText.make(note)])
    }

    func saveShareFile(_ note: MeetingNote, includeTranscript: Bool) {
        let note = current(note)
        let panel = NSSavePanel()
        panel.title = "Save notes to share"
        panel.nameFieldStringValue = ShareText.fileName(note)
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ShareText.make(note, includeTranscript: includeTranscript).write(to: url, atomically: true, encoding: .utf8)
            banner = "Saved " + url.lastPathComponent + "."
        } catch { banner = error.localizedDescription }
    }

    func copyMarkdown(_ note: MeetingNote) async {
        await flush()
        do {
            let content = try String(contentsOfFile: note.markdownPath, encoding: .utf8)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(content, forType: .string)
            banner = "Copied the complete note, including its full transcript."
        } catch { banner = error.localizedDescription }
    }
}

enum AutoStop {
    static let enabledKey = "recording.autoStop"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
}
