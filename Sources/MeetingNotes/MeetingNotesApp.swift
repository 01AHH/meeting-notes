import AppKit
import SwiftUI

struct MainWindow: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) var openWindow
    var body: some View {
        ZStack {
            ContentView().environmentObject(model).allowsHitTesting(!model.onboardingPresented)
            if model.onboardingPresented {
                OnboardingView().environmentObject(model).transition(.opacity)
            }
        }
            .onAppear { model.openMainWindow = { openWindow(id: "main") } }
    }
}

@main
struct MeetingNotesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel.shared
    var body: some Scene {
        Window("Meeting Notes", id: "main") {
            MainWindow().environmentObject(model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 640, height: 860)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New notepad") { Task { _ = await model.create() } }.keyboardShortcut("n")
                Button("Import audio…") { model.chooseAudio() }.keyboardShortcut("o")
                Button("Paste voice note / transcript") { model.pasteVoiceOrTranscript() }.keyboardShortcut("v", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.openSettings() }.keyboardShortcut(",")
            }
            CommandMenu("Recording") {
                Button(model.isRecording ? "Stop recording" : "Start recording") {
                    Task { if model.isRecording { await model.stopRecording() } else { await model.startRecording() } }
                }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model.starting)
                Button(model.isPaused ? "Resume recording" : "Pause recording") { model.togglePause() }
                    .disabled(!model.isRecording || model.starting)
                Button("Record voice note") { Task { await model.startRecording(voiceOnly: true) } }.disabled(model.isRecording || model.starting)
            }
            CommandMenu("Getting Started") {
                Button("Show welcome…") {
                    model.openMainWindow?()
                    model.onboardingPresented = true
                }
            }
        }
        MenuBarExtra {
            TrayMenu().environmentObject(model)
        } label: {
            Image(systemName: model.isPaused ? "pause.circle.fill" : model.isRecording ? "record.circle.fill" : "waveform.badge.mic")
                .symbolRenderingMode(.palette).foregroundStyle(model.isRecording && !model.isPaused ? .red : .primary)
        }
    }
}

struct TrayMenu: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) var openWindow
    var body: some View {
        if model.isRecording {
            Text((model.isPaused ? "Paused · " : "Recording · ") + (model.notes.first { $0.id == model.recordingID }?.title ?? "Meeting"))
            Button(model.isPaused ? "Resume recording" : "Pause recording") { model.togglePause() }.disabled(model.starting)
            Button("Stop recording & process") { Task { await model.stopRecording() } }.disabled(model.starting)
        } else {
            Button("Start recording · system + mic") { Task { await model.startRecording() } }.disabled(model.starting)
            Button("Record voice note · mic only") { Task { await model.startRecording(voiceOnly: true) } }.disabled(model.starting)
        }
        TrayNextUp(calendar: model.calendar, recording: model.isRecording || model.starting)
        Divider()
        Button("Open notepad") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("New notepad") {
            openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true)
            Task { _ = await model.create() }
        }
        Button("Import audio…") { model.chooseAudio() }
        Button("Open notes folder") { model.revealFolder() }
        Button("Show welcome…") {
            openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true)
            model.onboardingPresented = true
        }
        Button("Calendar reminders…") {
            openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true)
            model.openSettings(.calendar)
        }
        Divider()
        Button("Quit Meeting Notes") { NSApp.terminate(nil) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) { Appearance.apply() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { AppModel.shared.openMainWindow?() }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        if !model.busy.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Your notes are still processing"
            alert.informativeText = "Keep the app open until processing finishes. Your audio and typed notes are already on disk."
            alert.addButton(withTitle: "Keep open")
            alert.runModal()
            return .terminateCancel
        }
        if model.isRecording {
            let alert = NSAlert()
            alert.messageText = "Stop and save this recording?"
            alert.informativeText = "The raw audio and notepad will be preserved. Reopen the note and choose Enhance to transcribe it later."
            alert.addButton(withTitle: "Stop, save & quit")
            alert.addButton(withTitle: "Keep recording")
            if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        Task {
            if model.isRecording { await model.stopRecording(process: false) }
            await model.flush()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Menu bar "Next up": the next meeting, which records when chosen.
struct TrayNextUp: View {
    @ObservedObject var calendar: CalendarMonitor
    var recording: Bool
    var body: some View {
        if calendar.enabled, let next = calendar.nextUp(limit: 1).first {
            Divider()
            Button("Next up: \(next.title) · \(next.whenLabel())") { calendar.record(next) }
                .disabled(recording)
        }
    }
}
