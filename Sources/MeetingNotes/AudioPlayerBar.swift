import AppKit
import AVFoundation
import SwiftUI

/// Plays a note's saved recording inside the app.
@MainActor
final class AudioPlayback: ObservableObject {
    @Published var playing = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    func load(_ url: URL) {
        stop()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        self.player = player
        Task { [weak self] in
            if let seconds = try? await item.asset.load(.duration).seconds, seconds.isFinite { self?.duration = seconds }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] value in
            Task { @MainActor in self?.time = value.seconds }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.playing = false
                self?.seek(to: 0)
            }
        }
    }

    func toggle() {
        guard let player else { return }
        if playing { player.pause() } else { player.play() }
        playing.toggle()
    }

    func seek(to seconds: Double) {
        time = seconds
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skip(_ seconds: Double) { seek(to: min(max(0, time + seconds), max(duration, 0))) }

    func stop() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player = nil
        playing = false
        time = 0
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Recording strip under a note's title: play/scrub the audio, transcribe it if that hasn't happened, reveal the files.
struct AudioPlayerBar: View {
    @EnvironmentObject var model: AppModel
    let note: MeetingNote
    let url: URL
    @StateObject private var playback = AudioPlayback()
    @State private var scrubbing: Double?

    var body: some View {
        HStack(spacing: 12) {
            Button { playback.toggle() } label: {
                Image(systemName: playback.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 26))
                    .foregroundStyle(NotesTheme.accent)
            }.buttonStyle(.plain).help(playback.playing ? "Pause" : "Play recording").keyboardShortcut(.space, modifiers: [.option])
            Button { playback.skip(-15) } label: { Image(systemName: "gobackward.15") }.buttonStyle(.plain).help("Back 15 seconds")
            Slider(value: Binding(get: { scrubbing ?? playback.time }, set: { scrubbing = $0 }),
                   in: 0...max(playback.duration, 1)) { editing in
                if !editing, let value = scrubbing { playback.seek(to: value); scrubbing = nil }
            }.controlSize(.small)
            Button { playback.skip(15) } label: { Image(systemName: "goforward.15") }.buttonStyle(.plain).help("Forward 15 seconds")
            Text(AudioPlayback.clock(scrubbing ?? playback.time) + " / " + AudioPlayback.clock(playback.duration))
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 92, alignment: .trailing)
            Button { revealFiles() } label: { Image(systemName: "folder") }.buttonStyle(.plain)
                .help("Show this note’s audio, transcript and Markdown files in Finder")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(NotesTheme.ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(NotesTheme.line))
        .onAppear { playback.load(url) }
        .onChange(of: url) { _, new in playback.load(new) }
        .onDisappear { playback.stop() }
    }

    private func revealFiles() {
        let folder = url.deletingLastPathComponent()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix(note.id + ".") && !$0.lastPathComponent.hasSuffix(".lock") } ?? [url]
        NSWorkspace.shared.activateFileViewerSelecting(files)
    }
}
