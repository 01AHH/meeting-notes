import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    enum Step: Int, CaseIterable { case welcome, calendar, permissions, intelligence, ready }
    @State private var step: Step = .welcome
    @State private var entered = false
    @State private var micAllowed = false
    @State private var systemAllowed = false
    @State private var permissionRequesting = false
    @State private var aiMode = "local"
    @State private var cloudProvider = "openai"
    @State private var apiKey = ""
    @State private var saving = false
    @State private var setupError: String?

    var body: some View {
        ZStack {
            NotesTheme.background
            NotesGlow().opacity(step == .welcome ? 0.65 : 0.22)
                .animation(reduceMotion ? nil : .easeInOut(duration: 1.4), value: step)
            LinearGradient(colors: [.clear, NotesTheme.background.opacity(0.5), NotesTheme.background.opacity(0.9)], startPoint: .topTrailing, endPoint: .bottomLeading)
            VStack(spacing: 0) {
                topBar
                GeometryReader { space in
                    ScrollView {
                        content.frame(maxWidth: 760).padding(.horizontal, 40)
                            .frame(maxWidth: .infinity, minHeight: space.size.height)
                            .id(step).transition(transition)
                    }.scrollIndicators(.hidden)
                }
                HStack(spacing: 8) {
                    ForEach(Step.allCases, id: \.self) { item in
                        Capsule().fill(item == step ? NotesTheme.accent : NotesTheme.ink.opacity(0.18))
                            .frame(width: item == step ? 26 : 6, height: 5)
                    }
                }.padding(.vertical, 26).animation(reduceMotion ? nil : NotesTheme.spring, value: step)
            }
        }.foregroundStyle(NotesTheme.ink)
            .animation(reduceMotion ? nil : NotesTheme.spring, value: step)
            .onExitCommand { model.finishOnboarding() }
            .onAppear {
                refreshPermissions()
                aiMode = ["ollama", "local"].contains(model.status?.llm ?? "ollama") ? "local" : "cloud"
                withAnimation(reduceMotion ? nil : .easeOut(duration: 1)) { entered = true }
            }
    }

    private var transition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 22)).combined(with: .scale(scale: 0.985)), removal: .opacity.combined(with: .offset(y: -14)))
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.mic").font(.system(size: 21)).foregroundStyle(NotesTheme.accent)
            Text("Meeting Notes").font(.system(size: 14, weight: .semibold))
            Spacer()
            if step != .welcome {
                Button("Back") { go(Step(rawValue: step.rawValue - 1) ?? .welcome) }
                    .buttonStyle(.plain).foregroundStyle(NotesTheme.ink.opacity(0.6)).disabled(saving || permissionRequesting)
            }
            Button("Set up later") { model.finishOnboarding() }.buttonStyle(.plain).foregroundStyle(NotesTheme.ink.opacity(0.6))
        }.font(.system(size: 14)).padding(.horizontal, 34).padding(.vertical, 25)
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: welcome
        case .calendar: calendar
        case .permissions: permissions
        case .intelligence: intelligence
        case .ready: ready
        }
    }

    private var welcome: some View {
        VStack(spacing: 24) {
            Text("YOUR LOCAL WORKSPACE").font(.system(size: 11, weight: .medium, design: .monospaced)).tracking(2)
                .foregroundStyle(NotesTheme.ink.opacity(0.6)).padding(.horizontal, 14).padding(.vertical, 8)
                .background(NotesTheme.ink.opacity(0.04), in: Capsule()).overlay(Capsule().strokeBorder(NotesTheme.line))
            VStack(spacing: 4) {
                Text("Stay in the conversation.").foregroundStyle(NotesTheme.ink)
                Text("Keep what matters.").foregroundStyle(NotesTheme.ink.opacity(0.48))
            }.font(.system(size: 49, weight: .bold)).tracking(-1.9).minimumScaleFactor(0.65).lineLimit(1)
                .opacity(entered ? 1 : 0).blur(radius: entered ? 0 : 10).offset(y: entered ? 0 : 16)
            Text("Your voice, your notes, your next steps.\nA quieter way to make sense of every meeting.")
                .font(.system(size: 17)).foregroundStyle(NotesTheme.ink.opacity(0.6)).lineSpacing(5).multilineTextAlignment(.center)
            previewCard.padding(.vertical, 8)
            Button("Let’s begin") { go(.calendar) }.buttonStyle(NotesPrimaryButton())
            Text("No app account. No telemetry. Your originals stay on your Mac.")
                .font(.system(size: 12)).foregroundStyle(NotesTheme.ink.opacity(0.4))
        }.padding(.vertical, 22)
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Image(systemName: "doc.text").foregroundStyle(NotesTheme.accent)
                Text("Monday planning").font(.system(size: 14, weight: .medium))
                Spacer()
                Text("PREVIEW").font(.system(size: 10, design: .monospaced)).foregroundStyle(NotesTheme.ink.opacity(0.35))
            }
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2).fill(NotesTheme.accent).frame(width: 2, height: 36)
                Text("A clear summary. The decisions you made.\nThe things you actually need to do.")
                    .font(.system(size: 13)).foregroundStyle(NotesTheme.ink.opacity(0.58)).lineSpacing(4)
            }
            Divider().overlay(NotesTheme.line)
            Label("Send the updated brief", systemImage: "checkmark.circle")
                .font(.system(size: 13)).foregroundStyle(NotesTheme.ink.opacity(0.8))
        }.frame(width: 350).notesCard(padding: 20).rotationEffect(.degrees(-1))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 18)
    }

    private var calendar: some View {
        VStack(alignment: .leading, spacing: 23) {
            heading("Your calendar. One small connection.", "Get a quiet reminder five minutes before a meeting. Click the tiny red button when you’re ready to record.")
            CalendarLinkForm(calendar: model.calendar)
            if let error = model.calendar.error { message(error) }
            HStack {
                if model.calendar.hasAccess {
                    Label("\(model.calendar.feeds.count + model.calendar.accounts.count) connection(s) ready", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 14)).foregroundStyle(NotesTheme.accent)
                } else {
                    Text("You can connect calendars later.").font(.system(size: 14)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Continue") { go(.permissions) }.buttonStyle(NotesPrimaryButton())
            }
        }.padding(.vertical, 20)
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 25) {
            heading("Be present. We’ll remember.", "Record the meeting and jot down what matters. Your rough notes stay separate from the AI-enhanced version.")
            VStack(spacing: 22) {
                ReadinessRow(title: "Your microphone", detail: "Capture your side of the conversation.", ready: micAllowed)
                ReadinessRow(title: "System audio", detail: "Capture the meeting audio playing on your Mac.", ready: systemAllowed)
            }.notesCard(padding: 24)
            Text("macOS calls system audio access Screen & System Audio Recording. The app receives and saves audio only. Recording starts when you click Record.")
                .font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !micAllowed || !systemAllowed {
                    Button(permissionRequesting ? "Waiting for permission…" : "Allow recording access") { requestPermissions() }
                        .buttonStyle(NotesSecondaryButton()).disabled(permissionRequesting)
                }
                Button("Refresh access") { refreshPermissions() }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Button("Continue") { go(.intelligence) }.buttonStyle(NotesPrimaryButton()).disabled(permissionRequesting)
            }
        }.padding(.vertical, 20)
    }

    private var intelligence: some View {
        VStack(alignment: .leading, spacing: 22) {
            heading("Make sense of the conversation.", "Turn the full transcript and your notes into a summary, decisions, and tasks with owners.")
            HStack(spacing: 15) {
                modeCard("On your Mac", detail: "Local speech and text models. Audio and notes stay here.", icon: "desktopcomputer", mode: "local")
                modeCard("Use an API", detail: "Send audio and text to OpenAI or Groq with your own key.", icon: "sparkles", mode: "cloud")
            }
            if aiMode == "local" {
                VStack(spacing: 16) {
                    ReadinessRow(title: "Audio conversion", detail: model.status?.ffmpeg == true ? "ffmpeg is installed." : "Install ffmpeg before recording.", ready: model.status?.ffmpeg == true)
                    ReadinessRow(title: "Whisper medium", detail: "Local speech recognition needs the CLI and medium model.", ready: model.status?.whisper == true && model.status?.whisperModel == true)
                    ReadinessRow(title: "Local summaries", detail: "Run Ollama with a downloaded text model. Readiness is not checked here.", ready: false)
                }.notesCard()
                HStack {
                    Button("Local setup guide") { openGuide() }.buttonStyle(.plain).foregroundStyle(.secondary)
                    Spacer()
                    Button(saving ? "Saving…" : "Use local AI") { saveAI(mode: "local") }.buttonStyle(NotesPrimaryButton()).disabled(saving)
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Provider", selection: $cloudProvider) { Text("OpenAI").tag("openai"); Text("Groq").tag("groq") }.pickerStyle(.segmented)
                    SecureField("Paste an API key, or leave blank to use your saved key", text: $apiKey).textFieldStyle(.roundedBorder)
                    Text("Saved locally in your private .env. The app sends audio for transcription, and transcript text for summaries. No test call is made now.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }.notesCard()
                HStack {
                    Text("Provider charges may apply.").font(.system(size: 13)).foregroundStyle(.secondary)
                    Spacer()
                    Button(saving ? "Saving…" : "Save API settings") { saveAI(mode: cloudProvider) }.buttonStyle(NotesPrimaryButton()).disabled(saving)
                }
            }
            if let setupError { message(setupError) }
            Button("Set up AI later") { go(.ready) }.buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(.secondary)
        }.padding(.vertical, 20)
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 25) {
            Image(systemName: "checkmark.seal").font(.system(size: 38, weight: .light)).foregroundStyle(NotesTheme.accent)
            heading("A clearer head starts here.", "Write a note, bring in a voice memo, or record your next meeting. Your original audio and complete transcript are kept alongside every note.")
            VStack(spacing: 20) {
                ReadinessRow(title: "Your notes belong to you", detail: "Markdown, audio and structured tasks in ~/MeetingNotes.", ready: true)
                ReadinessRow(title: "Calendar reminders", detail: model.calendar.hasAccess ? "Connected. Keep the menu bar app running." : "Optional. Connect a calendar from the sidebar any time.", ready: model.calendar.hasAccess)
                ReadinessRow(title: "Your agents get the context", detail: "Local files and MCP include the full transcript and task evidence.", ready: true)
            }.notesCard(padding: 24)
            Text("Notion export is optional and starts only when you choose Send to Notion. Recording and AI features need their permissions, models or keys configured first.")
                .font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open your workspace") { model.finishOnboarding() }.buttonStyle(NotesPrimaryButton())
                Button("Read the setup guide") { openGuide() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 20)
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(title).font(.system(size: 36, weight: .bold)).tracking(-1.1).fixedSize(horizontal: false, vertical: true)
            Text(detail).font(.system(size: 16)).foregroundStyle(NotesTheme.ink.opacity(0.58)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func modeCard(_ title: String, detail: String, icon: String, mode: String) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : NotesTheme.spring) { aiMode = mode; setupError = nil }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Image(systemName: icon).font(.system(size: 22)).foregroundStyle(aiMode == mode ? NotesTheme.accent : NotesTheme.ink.opacity(0.5)); Spacer(); Image(systemName: aiMode == mode ? "checkmark.circle.fill" : "circle").foregroundStyle(aiMode == mode ? NotesTheme.accent : NotesTheme.ink.opacity(0.2)) }
                Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(NotesTheme.ink)
                Text(detail).font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, minHeight: 103, alignment: .leading).notesCard()
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(aiMode == mode ? NotesTheme.accent.opacity(0.7) : .clear))
        }.buttonStyle(.plain)
    }

    private func message(_ value: String) -> some View {
        Label(value, systemImage: "info.circle").font(.system(size: 13)).foregroundStyle(.orange).textSelection(.enabled)
    }
    private func go(_ next: Step) { setupError = nil; step = next }
    private func refreshPermissions() {
        micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        systemAllowed = CGPreflightScreenCaptureAccess()
    }
    private func requestPermissions() {
        permissionRequesting = true
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            _ = CGRequestScreenCaptureAccess()
            refreshPermissions()
            permissionRequesting = false
        }
    }
    private func saveAI(mode: String) {
        saving = true
        Task {
            if await model.configureAI(mode: mode, apiKey: apiKey) {
                apiKey = ""; saving = false; go(.ready)
            } else { saving = false; setupError = model.banner }
        }
    }
    private func openGuide() {
        if let url = Bundle.main.url(forResource: "README", withExtension: "md") { NSWorkspace.shared.open(url) }
    }
}
