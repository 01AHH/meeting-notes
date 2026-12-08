import AppKit
import SwiftUI

struct CalendarLinkForm: View {
    @ObservedObject var calendar: CalendarMonitor
    @State private var name = ""
    @State private var address = ""
    @State private var added = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Connect with a private calendar link", systemImage: "link")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Text("READ ONLY").font(.system(size: 10, weight: .semibold)).tracking(1).foregroundStyle(NotesTheme.accent)
            }
            Text("Google Calendar: Settings → your calendar → Integrate calendar → Secret address in iCal format.")
                .font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Calendar name, e.g. Work or Personal", text: $name).textFieldStyle(.roundedBorder)
            SecureField("Paste your secret iCal link", text: $address).textFieldStyle(.roundedBorder)
                .help("Paste the secret link directly here. It is stored in your Mac’s Keychain.")
            HStack {
                Button(calendar.requesting ? "Connecting…" : "Connect calendar") {
                    added = false
                    Task {
                        if await calendar.addFeed(name: name, url: address) { address = ""; name = ""; added = true }
                    }
                }.buttonStyle(NotesPrimaryButton())
                    .disabled(calendar.requesting || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || address.isEmpty)
                Spacer()
                Link("Open Google Calendar", destination: URL(string: "https://calendar.google.com/calendar/u/0/r/settings")!)
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if added { Label("Calendar connected. Add another whenever you like.", systemImage: "checkmark.circle.fill")
                .font(.system(size: 13)).foregroundStyle(NotesTheme.accent) }
            Text("Anyone with this link can read the calendar. Keep it private. Work accounts may restrict this option.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 14)).notesCard()
    }
}
