import Foundation

/// Human-facing wording for notes: names, dates, groups, status and errors. Pure functions so they are testable.
enum NoteFormat {
    static let defaultTitles: Set<String> = ["Untitled meeting", "Voice inbox", "Pasted voice transcript", ""]

    static func date(_ iso: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        if let value = parser.date(from: iso) { return value }
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: iso)
    }

    static func time(_ date: Date, calendar: Calendar = .current) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// "Meeting at 2:09 pm" for notes still carrying a placeholder title.
    static func displayTitle(_ note: MeetingNote, calendar: Calendar = .current) -> String {
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard defaultTitles.contains(title) else { return title }
        let kind = note.kind == "voice" ? "Voice note" : note.kind == "note" ? "Note" : "Meeting"
        guard let created = date(note.createdAt) else { return kind }
        return kind + " at " + time(created, calendar: calendar)
    }

    /// List section heading: Today, Yesterday, then one heading per day ("Tue 1 Dec"; year added when not this year).
    static func group(_ note: MeetingNote, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let created = date(note.createdAt) else { return "Earlier" }
        if calendar.isDate(created, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(created, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        var style = Date.FormatStyle().weekday(.abbreviated).day().month(.abbreviated)
        style.timeZone = calendar.timeZone
        if !calendar.isDate(created, equalTo: now, toGranularity: .year) { style = style.year() }
        return created.formatted(style)
    }

    /// "Mon 7 Dec · 2:09 pm" for the note header.
    static func headerDate(_ note: MeetingNote, calendar: Calendar = .current) -> String {
        guard let created = date(note.createdAt) else { return "" }
        var style = Date.FormatStyle().weekday(.abbreviated).day().month(.abbreviated)
        style.timeZone = calendar.timeZone
        if !calendar.isDate(created, equalTo: Date(), toGranularity: .year) { style = style.year() }
        return created.formatted(style) + " · " + time(created, calendar: calendar)
    }

    enum Status: Equatable { case recording, processing(String), attention, untranscribed, ready, draft }

    static func status(_ note: MeetingNote, recording: Bool, busy: Bool, hasAudio: Bool) -> Status {
        if recording { return .recording }
        if busy {
            return .processing(note.state == "transcribing" ? "Transcribing…" : note.state == "summarizing" ? "Writing summary…" : "Processing…")
        }
        if note.error != nil { return .attention }
        if hasAudio && note.transcript.isEmpty { return .untranscribed }
        if !note.summary.isEmpty { return .ready }
        return .draft
    }

    static func statusLabel(_ status: Status) -> String {
        switch status {
        case .recording: return "Recording"
        case .processing(let step): return step
        case .attention: return "Needs attention"
        case .untranscribed: return "Not transcribed"
        case .ready: return "Summary ready"
        case .draft: return "Draft"
        }
    }

    enum Fix: Equatable { case retry, transcribe, settings, permissions, none }

    /// Plain-English title, explanation and the most useful button for a processing error.
    static func friendlyError(_ raw: String) -> (title: String, detail: String, fix: Fix) {
        let text = raw.lowercased()
        if text.contains("cannot reach 127.0.0.1") || text.contains("cannot reach localhost") || text.contains("local model server") {
            return ("Couldn’t reach the summary model",
                    "Your transcript is saved. The local AI (Ollama) wasn’t running when this note was processed. It’s running now, so try again.", .retry)
        }
        if text.contains("whisper") && text.contains("missing") {
            return ("Speech recognition isn’t set up", "The Whisper model or program is missing. Your audio is saved, so check Settings and then transcribe again.", .settings)
        }
        if text.contains("no speech was detected") {
            return ("No speech detected", "The recording seems to be silent or very short. Your audio and notes are kept.", .none)
        }
        if text.contains("no audio was captured") || text.contains("declined tcc") || text.contains("permission") {
            return ("Recording permission needed", "macOS blocked audio capture. Allow Microphone and System Audio Recording for Meeting Notes in Settings → Recording, then try again.", .permissions)
        }
        if text.contains("invalid structure") || text.contains("wasn't notes") || text.contains("invalid task") {
            return ("The summary didn’t come out right", "This sometimes happens with local AI. Your transcript is safe, so try again.", .retry)
        }
        if text.contains("timed out") || text.contains("timeout") {
            return ("That took too long", "Processing timed out. Your audio and notes are saved, so try again.", .retry)
        }
        return ("Something went wrong", raw, .retry)
    }
}
