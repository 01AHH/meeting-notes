import Foundation

@main
struct ShareTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fatalError(message) }
    }

    static func main() {
        var note = MeetingNote(id: "2026-12-07-1349", title: "Phil / Arthur sync", kind: "meeting",
            createdAt: "2026-12-07T13:49:23+11:00", updatedAt: "2026-12-07T13:49:23+11:00",
            notes: "rough notes", transcript: "Hello there.", summary: ["Agreed pricing"], decisions: ["Ship Friday"],
            tasks: [MeetingTask(id: "t1", title: "Send deck", owner: "Phil", status: "todo", dueDate: "2026-12-10", evidence: "q"),
                    MeetingTask(id: "t2", title: "Book room", owner: "Unassigned", status: "done", dueDate: nil, evidence: nil)],
            enhancedNotes: "Clean notes", state: "ready", error: nil, audioPath: "/x/a.wav",
            markdownPath: "/x/2026-12-07-1349.md", notion: NotionState(url: nil, syncedAt: nil))
        let text = ShareText.make(note)
        check(text.hasPrefix("# Phil / Arthur sync\n"), "Starts with the title")
        check(text.contains("- Agreed pricing") && text.contains("- Ship Friday"), "Includes summary and decisions")
        check(text.contains("- [ ] Send deck — Phil (due 2026-12-10)"), "Open task shows owner and due date")
        check(text.contains("- [x] Book room\n"), "Done task, no Unassigned owner")
        check(text.contains("Clean notes") && !text.contains("rough notes"), "Prefers enhanced notes over rough notes")
        check(!text.contains("Hello there") && !text.contains("task:") && !text.contains("/x/"), "No transcript, IDs or paths by default")
        check(ShareText.make(note, includeTranscript: true).contains("## Full transcript\nHello there."), "Transcript on request")
        check(ShareText.displayDate(note.createdAt) != nil, "Parses stored timestamps")
        check(ShareText.fileName(note) == "Phil - Arthur sync.md", "File name strips path characters")
        note.summary = []; note.decisions = []; note.tasks = []; note.enhancedNotes = ""; note.notes = ""
        check(ShareText.make(note).contains("No summary or notes yet."), "Empty notes say so")
        print("PASS: share text sections, task formatting, no internal details, optional transcript, file names")
    }
}
