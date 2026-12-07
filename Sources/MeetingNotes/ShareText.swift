import Foundation

/// Clean, readable text for sharing a note with other people (no internal IDs, file paths or processing status).
enum ShareText {
    static func make(_ note: MeetingNote, includeTranscript: Bool = false) -> String {
        var lines = ["# " + note.title]
        if let date = displayDate(note.createdAt) { lines.append(date) }

        if !note.summary.isEmpty {
            lines += ["", "## Summary"] + note.summary.map { "- " + $0.replacingOccurrences(of: "\n", with: " ") }
        }
        if !note.decisions.isEmpty {
            lines += ["", "## Decisions"] + note.decisions.map { "- " + $0 }
        }
        if !note.tasks.isEmpty {
            lines += ["", "## Action items"]
            for task in note.tasks {
                var line = "- [" + (task.status == "done" ? "x" : " ") + "] " + task.title
                if task.owner != "Unassigned" { line += " — " + task.owner }
                if let due = task.dueDate, !due.isEmpty { line += " (due " + due + ")" }
                lines.append(line)
            }
        }
        let notes = note.enhancedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? note.notes : note.enhancedNotes
        if !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines += ["", "## Notes", notes.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        if includeTranscript && !note.transcript.isEmpty {
            lines += ["", "## Full transcript", note.transcript.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        if lines.count == 1 || (lines.count == 2 && displayDate(note.createdAt) != nil) {
            lines += ["", "No summary or notes yet."]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// "Mon 7 Dec 2026, 1:49 pm" from the note's ISO timestamp, in the current locale.
    static func displayDate(_ iso: String) -> String? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: iso) ?? {
            parser.formatOptions = [.withInternetDateTime]
            return parser.date(from: iso)
        }()
        return date?.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute())
    }

    /// A safe file name for "Save as Markdown file…".
    static func fileName(_ note: MeetingNote) -> String {
        let cleaned = note.title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty ? "Meeting notes" : String(cleaned.prefix(80))) + ".md"
    }
}
