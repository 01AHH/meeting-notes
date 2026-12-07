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

struct CalendarSettings: View {
    @ObservedObject var calendar: CalendarMonitor
    @Environment(\.dismiss) var dismiss
    @State private var advanced = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Your time, connected.").font(.system(size: 26, weight: .bold)).tracking(-0.6)
                    Text("A quiet reminder. One click to record.").font(.system(size: 14)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(NotesSecondaryButton()).keyboardShortcut(.cancelAction)
            }.padding(26)
            Divider().overlay(NotesTheme.line)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let error = calendar.error {
                        Label(error, systemImage: "exclamationmark.circle").font(.system(size: 14))
                            .foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    CalendarLinkForm(calendar: calendar)
                    if calendar.hasAccess {
                        VStack(alignment: .leading, spacing: 16) {
                            Toggle("Remind me five minutes before meetings", isOn: Binding(get: { calendar.enabled }, set: { calendar.setEnabled($0) }))
                                .font(.system(size: 15, weight: .medium))
                            ForEach(Array(Set(calendar.calendars.map(\.account))).sorted(), id: \.self) { account in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(account.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(1).foregroundStyle(.secondary)
                                    ForEach(calendar.calendars.filter { $0.account == account }) { item in
                                        Toggle(isOn: Binding(get: { calendar.selected.contains(item.id) }, set: { calendar.setSelected(item.id, value: $0) })) {
                                            Label { Text(item.title) } icon: { RoundedRectangle(cornerRadius: 2).fill(item.color).frame(width: 9, height: 13) }
                                        }.font(.system(size: 14))
                                    }
                                }
                            }
                            ForEach(calendar.feeds) { feed in
                                HStack {
                                    Label(feed.name, systemImage: "link").font(.system(size: 14))
                                    Spacer()
                                    Button("Remove link") { Task { await calendar.removeFeed(feed.id) } }.buttonStyle(.plain).foregroundStyle(.secondary)
                                }
                            }
                            if let next = calendar.upcoming.first {
                                Text("Next: " + next.title + " · " + next.start.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                        }.notesCard()
                    }
                    HStack {
                        Button("Preview the tiny reminder") { calendar.showPreview() }.buttonStyle(NotesSecondaryButton())
                        Button("Refresh") { Task { await calendar.loadStatus(); calendar.refresh(force: true) } }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                        if calendar.loading { ProgressView().controlSize(.small) }
                    }
                    DisclosureGroup("Google account sign-in (advanced)", isExpanded: $advanced) {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(calendar.accounts) { account in
                                HStack {
                                    Text(account.email).font(.system(size: 14)); Spacer()
                                    Button("Disconnect") { Task { await calendar.disconnect(account.id) } }
                                }
                            }
                            if calendar.configured {
                                Button(calendar.requesting ? "Finish sign-in in your browser…" : "Connect Google account") {
                                    Task { await calendar.connect() }
                                }.buttonStyle(NotesPrimaryButton()).disabled(calendar.requesting)
                            } else {
                                Text("Account sign-in needs a Google Desktop OAuth client. Calendar links above work without that setup.")
                                    .font(.system(size: 14)).foregroundStyle(.secondary)
                                Link("Enable Google Calendar API", destination: URL(string: "https://console.cloud.google.com/apis/library/calendar-json.googleapis.com")!)
                                Link("Create a Desktop OAuth client", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                            }
                            Button("Import OAuth client JSON…") { calendar.importCredentials() }.buttonStyle(NotesSecondaryButton())
                        }.padding(.top, 14)
                    }.font(.system(size: 14)).tint(NotesTheme.ink.opacity(0.6))
                    Text("Keep the menu bar app running for reminders. Changes appear after the feed updates and the next refresh. All-day and cancelled events are skipped. No recording starts automatically.")
                        .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(26)
            }
        }.frame(width: 680, height: 740).background(NotesTheme.background).tint(NotesTheme.accent)
            .task { await calendar.loadStatus(); calendar.refresh(force: true) }
    }
}
