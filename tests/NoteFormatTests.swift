import Foundation

@main
struct NoteFormatTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fatalError(message) }
    }

    static func note(_ title: String, kind: String = "meeting", created: String) -> MeetingNote {
        MeetingNote(id: "2026-12-07-1349", title: title, kind: kind, createdAt: created, updatedAt: created, notes: "",
                    transcript: "", summary: [], decisions: [], tasks: [], enhancedNotes: "", state: "draft", error: nil,
                    audioPath: nil, markdownPath: "/x/a.md", notion: NotionState(url: nil, syncedAt: nil))
    }

    static func main() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let now = NoteFormat.date("2026-12-07T15:00:00+00:00")!
        let today = note("Untitled meeting", created: "2026-12-07T14:09:00+00:00")
        check(NoteFormat.displayTitle(today, calendar: utc).hasPrefix("Meeting at "), "Placeholder titles become 'Meeting at <time>'")
        check(NoteFormat.displayTitle(note("Voice inbox", kind: "voice", created: today.createdAt), calendar: utc).hasPrefix("Voice note at "), "Voice notes named as such")
        check(NoteFormat.displayTitle(note("Phil sync", created: today.createdAt)) == "Phil sync", "Real titles are kept")
        check(NoteFormat.group(today, now: now, calendar: utc) == "Today", "Today group")
        check(NoteFormat.group(note("x", created: "2026-12-06T09:00:00+00:00"), now: now, calendar: utc) == "Yesterday", "Yesterday group")
        let weekday = NoteFormat.group(note("x", created: "2026-12-03T09:00:00+00:00"), now: now, calendar: utc)
        check(weekday.contains("3") && weekday.contains("Dec"), "Older days are headed by their date: \(weekday)")
        let lastYear = NoteFormat.group(note("x", created: "2025-11-01T09:00:00+00:00"), now: now, calendar: utc)
        check(lastYear.contains("2025"), "Other years include the year: \(lastYear)")
        check(NoteFormat.date("2026-12-07T13:49:23+11:00") != nil, "Parses stored timestamps with offsets")

        var failed = today
        failed.error = "Cannot reach 127.0.0.1. Check the connection or start your local model server."
        check(NoteFormat.status(failed, recording: false, busy: false, hasAudio: true) == .attention, "Errors need attention")
        check(NoteFormat.status(failed, recording: false, busy: true, hasAudio: true) == .processing("Processing…"), "Busy wins over a stale error")
        check(NoteFormat.status(today, recording: true, busy: false, hasAudio: false) == .recording, "Recording state")
        check(NoteFormat.status(today, recording: false, busy: false, hasAudio: true) == .untranscribed, "Audio without transcript")
        check(NoteFormat.friendlyError(failed.error!).fix == .retry, "Unreachable model offers Try again")
        check(NoteFormat.friendlyError("Whisper medium model is missing. See README or configure WHISPER_MODEL.").fix == .settings, "Missing Whisper points to settings")
        check(NoteFormat.friendlyError("The user declined TCCs for application, window, display capture").fix == .permissions, "Blocked capture points to permissions")
        check(NoteFormat.friendlyError("No speech was detected. Audio and typed notes are saved.").fix == .none, "Silence has nothing to retry")
        check(NoteFormat.friendlyError("weird").detail == "weird", "Unknown errors keep their message")
        print("PASS: display titles, day groups, note status, friendly errors")
    }
}
