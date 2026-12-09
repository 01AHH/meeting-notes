import AppKit
import SwiftUI

/// A small always-on-top panel at the edge of the screen while recording: a pill with a level meter
/// that makes it obvious recording is working, which opens into the live transcript.
@MainActor
final class RecordingPanel: ObservableObject {
    static let enabledKey = "recording.panel"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static let pill = CGSize(width: 32, height: 58)
    static let card = CGSize(width: 270, height: 320)
    static let gap: CGFloat = 6
    private static let positionKey = "recording.panel.position"

    @Published var expanded = false { didSet { if oldValue != expanded { layout(animated: true) } } }
    private var panel: NSPanel?

    func show(model: AppModel) {
        guard panel == nil else { return }
        expanded = false
        let view = FirstClickHostingView(rootView: RecordingPanelView(model: model, live: model.live, controller: self))
        let panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: Self.pill), styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        panel.title = "Live transcript"
        panel.appearance = NSApp.appearance
        panel.contentView = view
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false  // dragged by the pill and the transcript header instead
        // Back where you last left it, or at the right edge of the screen.
        let saved = UserDefaults.standard.string(forKey: Self.positionKey).map(NSPointFromString)
        let screen = saved.flatMap { point in NSScreen.screens.first { $0.visibleFrame.insetBy(dx: -2, dy: -2).contains(point) } }
            ?? NSScreen.main ?? NSScreen.screens.first
        if let area = screen?.visibleFrame {
            var origin = saved ?? NSPoint(x: area.maxX - Self.pill.width - 6, y: area.midY - Self.pill.height / 2 + 60)
            origin.x = min(max(origin.x, area.minX), area.maxX - Self.pill.width)
            origin.y = min(max(origin.y, area.minY), area.maxY - Self.pill.height)
            panel.setFrameOrigin(origin)
        }
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.close()
        panel = nil
        expanded = false
    }

    func expand() { if panel != nil { expanded = true } }

    // MARK: Dragging

    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    /// Move the panel with the mouse. Returns how far it has moved, so a tiny wiggle still counts as a click.
    @discardableResult
    func drag() -> CGFloat {
        guard let panel else { return 0 }
        let mouse = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (mouse, panel.frame.origin) }
        guard let start = dragStart else { return 0 }
        let dx = mouse.x - start.mouse.x, dy = mouse.y - start.mouse.y
        panel.setFrameOrigin(NSPoint(x: start.origin.x + dx, y: start.origin.y + dy))
        return hypot(dx, dy)
    }

    func endDrag() {
        dragStart = nil
        guard let panel else { return }
        // Keep it on screen, and remember where the pill sits for next time.
        if let area = (panel.screen ?? NSScreen.main)?.visibleFrame {
            var frame = panel.frame
            frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
            panel.setFrameOrigin(frame.origin)
        }
        UserDefaults.standard.set(NSStringFromPoint(pillOrigin), forKey: Self.positionKey)
    }

    private var pillOrigin: NSPoint {
        guard let frame = panel?.frame else { return .zero }
        return NSPoint(x: frame.maxX - Self.pill.width, y: frame.midY - Self.pill.height / 2)
    }

    /// Grow or shrink to the left, keeping the pill where it is.
    private func layout(animated: Bool) {
        guard let panel else { return }
        let size = expanded ? CGSize(width: Self.card.width + Self.gap + Self.pill.width, height: Self.card.height) : Self.pill
        let old = panel.frame
        var frame = NSRect(x: old.maxX - size.width, y: old.midY - size.height / 2, width: size.width, height: size.height)
        if let area = panel.screen?.visibleFrame {
            frame.origin.y = min(max(frame.minY, area.minY + 4), area.maxY - size.height - 4)
            frame.origin.x = min(max(frame.minX, area.minX + 4), area.maxX - size.width)
        }
        panel.setFrame(frame, display: true, animate: false)
    }
}

private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The panel never takes focus from your call, so its first click must work without activating it first.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct RecordingPanelView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveTranscript
    @ObservedObject var controller: RecordingPanel
    @State private var moved = false

    var body: some View {
        HStack(alignment: .center, spacing: RecordingPanel.gap) {
            if controller.expanded {
                TranscriptCard(model: model, live: live, controller: controller)
                    .frame(width: RecordingPanel.card.width, height: RecordingPanel.card.height)
            }
            pill
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private var pill: some View {
        VStack(spacing: 7) {
            if model.isPaused {
                Image(systemName: "pause.fill").font(.system(size: 9)).foregroundStyle(.secondary).frame(height: 12)
            } else {
                Circle().fill(Color.red).frame(width: 7, height: 7).frame(height: 12)
            }
            LevelBars(level: model.isPaused ? 0 : live.level)
        }
        .frame(width: RecordingPanel.pill.width, height: RecordingPanel.pill.height)
        .background(NotesTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(model.autoStopAt != nil ? NotesTheme.accent : NotesTheme.ink.opacity(0.14)))
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { _ in if controller.drag() > 3 { moved = true } }
            .onEnded { _ in
                controller.endDrag()
                if !moved { controller.expanded.toggle() }  // a click, not a drag
                moved = false
            })
        .help(controller.expanded ? "Click to hide the transcript. Drag to move." : "Click for the live transcript. Drag to move.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { controller.expanded.toggle() }
        .accessibilityLabel(model.isPaused ? "Recording paused. Show transcript" : "Recording. Show transcript")
    }
}

/// Three bars that move with the audio, like a VU meter.
private struct LevelBars: View {
    let level: Float
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { i in
                let weight: CGFloat = i == 1 ? 1 : 0.7
                Capsule().fill(NotesTheme.accent)
                    .frame(width: 2.5, height: 4 + 12 * min(1, CGFloat(level) * weight))
            }
        }
        .frame(height: 17)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}

private struct TranscriptCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveTranscript
    @ObservedObject var controller: RecordingPanel

    var body: some View {
        VStack(spacing: 0) {
            header
            if let deadline = model.autoStopAt { autoStop(deadline) }
            Divider().opacity(0.5)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if live.lines.isEmpty && live.pending.isEmpty { placeholder }
                        ForEach(live.lines) { line in Bubble(speaker: line.speaker, text: line.text, pending: false) }
                        ForEach([Speaker.them, .you], id: \.self) { speaker in
                            if let text = live.pending[speaker] { Bubble(speaker: speaker, text: text, pending: true) }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(9)
                }
                .onChange(of: live.lines) { withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo("end", anchor: .bottom) } }
                .onChange(of: live.pending) { reader.scrollTo("end", anchor: .bottom) }
                .onAppear { reader.scrollTo("end", anchor: .bottom) }
            }
        }
        .background(NotesTheme.raised, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(NotesTheme.ink.opacity(0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var header: some View {
        let note = model.notes.first { $0.id == model.recordingID }
        return HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 1) {
                Text(note.map { NoteFormat.displayTitle($0) } ?? "Recording").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    if let paused = model.pausedElapsed {
                        Text("Paused · " + Duration.seconds(paused).formatted(.time(pattern: .minuteSecond)))
                    } else if let started = model.recordingStarted {
                        Text(started, style: .timer).monospacedDigit()
                    }
                    if let meeting = model.recordingMeeting {
                        Text("· ends " + meeting.end.formatted(date: .omitted, time: .shortened))
                    }
                }.font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            iconButton(model.isPaused ? "play.fill" : "pause.fill", help: model.isPaused ? "Resume recording" : "Pause recording") { model.togglePause() }
            iconButton("stop.fill", help: "Stop and write up the notes", tint: .red) { Task { await model.stopRecording() } }
            iconButton("chevron.right", help: "Hide the transcript") { controller.expanded = false }
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .contentShape(Rectangle())
        // Drag the header to move the panel.
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { _ in controller.drag() }
            .onEnded { _ in controller.endDrag() })
    }

    private func autoStop(_ deadline: Date) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "stop.circle").foregroundStyle(NotesTheme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.recordingMeeting.map { Date() > $0.end } == true ? "The meeting has ended" : "It’s been quiet for a while")
                    .font(.system(size: 11.5, weight: .medium))
                HStack(spacing: 3) {
                    Text("Stopping in")
                    Text(timerInterval: Date()...max(Date(), deadline), countsDown: true).monospacedDigit()
                }.font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Keep recording") { model.keepRecording() }
                .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(NotesTheme.accent.opacity(0.18), in: Capsule()).foregroundStyle(NotesTheme.accent)
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .background(NotesTheme.accent.opacity(0.08))
    }

    @ViewBuilder private var placeholder: some View {
        let message: String = switch live.phase {
        case .preparing: "Getting live transcription ready…"
        case .unavailable: LiveTranscript.supported
            ? "Live transcript is off. The recording is transcribed when it stops."
            : "Live transcript needs macOS 26. The recording is transcribed when it stops."
        default: model.isPaused ? "Paused. Nothing is being recorded." : "Listening… the transcript appears here as people talk."
        }
        Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center).multilineTextAlignment(.center).padding(.top, 30)
    }

    private func iconButton(_ symbol: String, help: String, tint: Color = NotesTheme.ink.opacity(0.8), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 22, height: 22).background(NotesTheme.ink.opacity(0.07), in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

/// One turn of the conversation. Others on the left, you on the right in orange, like a chat.
private struct Bubble: View {
    let speaker: Speaker
    let text: String
    let pending: Bool

    var body: some View {
        let mine = speaker == .you
        VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
            if mine { Text("You").font(.system(size: 10, weight: .medium)).foregroundStyle(NotesTheme.accent) }
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(text).font(.system(size: 12)).foregroundStyle(NotesTheme.ink.opacity(pending ? 0.5 : 0.92))
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if pending { TypingDots() }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(mine ? NotesTheme.accent.opacity(0.16) : NotesTheme.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .padding(mine ? .leading : .trailing, 22)
    }
}

private struct TypingDots: View {
    @State private var phase = 0
    private let timer = Timer.publish(every: 0.35, on: .main, in: .common).autoconnect()
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { i in
                Circle().frame(width: 3, height: 3).opacity(i == phase ? 0.8 : 0.3)
            }
        }
        .foregroundStyle(NotesTheme.ink)
        .onReceive(timer) { _ in phase = (phase + 1) % 3 }
    }
}
