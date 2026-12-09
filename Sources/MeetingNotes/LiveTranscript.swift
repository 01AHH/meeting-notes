import AVFoundation
import Foundation
import Speech

/// Who said a line: "You" is the microphone, "Them" is everyone else on the call (system audio).
enum Speaker: String, Sendable { case you = "You", them = "Them" }

struct TranscriptLine: Identifiable, Equatable, Sendable {
    let id = UUID()
    var speaker: Speaker
    var text: String
    var start: Double
    var end: Double
}

/// Transcribes the meeting while it is recorded, on-device, with Apple's speech model (macOS 26+).
/// The mic and system audio are transcribed separately, so each line knows who said it. When recording
/// stops the transcript is already there, so nothing has to be transcribed again. If live transcription
/// can't run (older macOS, unsupported language), the recording is transcribed afterwards as before.
@MainActor
final class LiveTranscript: ObservableObject {
    enum Phase: Equatable { case off, preparing, live, unavailable }
    @Published private(set) var lines: [TranscriptLine] = []
    /// Words still being recognised, per speaker; replaced by a final line a moment later.
    @Published private(set) var pending: [Speaker: String] = [:]
    @Published private(set) var phase: Phase = .off
    /// 0…1 loudness for the recording indicator.
    @Published private(set) var level: Float = 0
    /// Last time anyone was heard, so a recording can stop itself after the meeting ends.
    private(set) var lastActivity = Date()
    private var engine: AnyObject?
    private var meter: Timer?
    nonisolated let feeds: FeedSet

    init(feeds: FeedSet = FeedSet()) { self.feeds = feeds }

    static var supported: Bool {
        if #available(macOS 26.0, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    func start(sources: [Speaker]) {
        stopMeter()
        lines = []
        pending = [:]
        lastActivity = Date()
        feeds.reset()
        meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        guard #available(macOS 26.0, *), Self.supported, UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true else {
            phase = .unavailable
            return
        }
        phase = .preparing
        let engine = SpeechEngine(owner: self)
        self.engine = engine
        Task {
            do {
                try await engine.start(sources: sources, feeds: feeds)
                if self.engine === engine { phase = .live }
            } catch {
                if self.engine === engine { phase = .unavailable; self.engine = nil }
            }
        }
    }

    /// Finish recognising what was already heard (a second or two), then return the whole transcript.
    func finish() async -> String {
        stopMeter()
        feeds.close()
        if #available(macOS 26.0, *), let engine = engine as? SpeechEngine {
            await engine.finish()
        }
        engine = nil
        let text = Self.text(lines: lines)
        phase = .off
        return text
    }

    func resumed() { lastActivity = Date() }

    func discard() {
        stopMeter()
        feeds.close()
        if #available(macOS 26.0, *), let engine = engine as? SpeechEngine { Task { await engine.cancel() } }
        engine = nil
        phase = .off
        lines = []
        pending = [:]
    }

    private func stopMeter() { meter?.invalidate(); meter = nil; level = 0 }

    private func tick() {
        let (loudness, heard) = feeds.takeLevel()
        level = max(loudness, level * 0.7)
        if heard { lastActivity = Date() }
    }

    // MARK: Results

    func volatile(_ text: String, from speaker: Speaker) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        pending[speaker] = clean.isEmpty ? nil : clean
        if !clean.isEmpty { lastActivity = Date() }
    }

    func final(_ text: String, from speaker: Speaker, start: Double, end: Double) {
        pending[speaker] = nil
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        lastActivity = Date()
        // Without headphones the mic also hears the other side; drop "You" lines that echo "Them".
        if speaker == .you, lines.contains(where: { $0.speaker == .them && abs($0.start - start) < 6 && Self.echoes(clean, $0.text) }) { return }
        var line = TranscriptLine(speaker: speaker, text: clean, start: start, end: end)
        let index = lines.firstIndex { $0.start > start } ?? lines.endIndex
        // Consecutive sentences from the same person read as one bubble.
        if index > 0, lines[index - 1].speaker == speaker, start - lines[index - 1].end < 2.5 {
            lines[index - 1].text += " " + clean
            lines[index - 1].end = max(lines[index - 1].end, end)
            return
        }
        if speaker == .them, let echo = lines.lastIndex(where: { $0.speaker == .you && abs($0.start - start) < 6 && Self.echoes($0.text, clean) }) {
            line.start = min(line.start, lines[echo].start)
            lines.remove(at: echo)
            lines.insert(line, at: min(index, lines.endIndex))
            return
        }
        lines.insert(line, at: index)
    }

    nonisolated static func echoes(_ a: String, _ b: String) -> Bool {
        let words = { (s: String) in Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)) }
        let x = words(a), y = words(b)
        guard x.count >= 3 else { return !x.isEmpty && x.isSubset(of: y) }
        return Double(x.intersection(y).count) / Double(x.count) >= 0.6
    }

    /// "You: …" / "Them: …" lines when both sides were recorded, plain text for a voice note.
    nonisolated static func text(lines: [TranscriptLine]) -> String {
        let labelled = Set(lines.map(\.speaker)).count > 1 || lines.contains { $0.speaker == .them }
        return lines.map { labelled ? $0.speaker.rawValue + ": " + $0.text : $0.text }.joined(separator: "\n")
    }

    static let enabledKey = "live.transcription"
}

/// Audio from the capture queue goes to whichever speech stream wants it. Thread-safe.
final class FeedSet: @unchecked Sendable {
    private let lock = NSLock()
    private var feeds: [Speaker: Feed] = [:]
    private var peak: Float = 0
    private var heard = false

    func reset() { lock.withLock { feeds = [:]; peak = 0; heard = false } }
    func add(_ feed: Feed, for speaker: Speaker) { lock.withLock { feeds[speaker] = feed } }
    func close() {
        let all = lock.withLock { let all = Array(feeds.values); feeds = [:]; return all }
        all.forEach { $0.close() }
    }

    /// Called on the capture queue for every buffer, with the position in the recording.
    func push(_ buffer: AVAudioPCMBuffer, from speaker: Speaker, at elapsed: Double) {
        let rms = Self.rms(buffer)
        let feed = lock.withLock { () -> Feed? in
            peak = max(peak, min(1, rms * 6))
            // Room noise on the mic doesn't count as someone talking; call audio usually is someone.
            if rms > (speaker == .them ? 0.004 : 0.03) { heard = true }
            return feeds[speaker]
        }
        feed?.push(buffer, at: elapsed)
    }

    func takeLevel() -> (Float, Bool) {
        lock.withLock { defer { peak = 0; heard = false }; return (peak, heard) }
    }

    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { let v = data[0][i]; sum += v * v }
        return (sum / Float(n)).squareRoot()
    }
}

/// Converts captured audio to the speech model's format and hands it over.
final class Feed: @unchecked Sendable {
    private let target: AVAudioFormat
    private let yield: (AVAudioPCMBuffer) -> Void
    private let finish: () -> Void
    private var converter: AVAudioConverter?
    private(set) var startOffset: Double?
    private var closed = false
    private let lock = NSLock()

    init(target: AVAudioFormat, yield: @escaping (AVAudioPCMBuffer) -> Void, finish: @escaping () -> Void) {
        self.target = target
        self.yield = yield
        self.finish = finish
    }

    /// Where in the recording this stream's audio began, so both speakers share one timeline.
    var offset: Double { lock.withLock { startOffset ?? 0 } }

    func push(_ buffer: AVAudioPCMBuffer, at elapsed: Double) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, buffer.frameLength > 0 else { return }
        if startOffset == nil { startOffset = elapsed }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var used = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, output.frameLength > 0 { yield(output) }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        finish()
    }
}

@available(macOS 26.0, *)
@MainActor
private final class SpeechEngine {
    private weak var owner: LiveTranscript?
    private var analyzers: [SpeechAnalyzer] = []
    private var readers: [Task<Void, Never>] = []

    init(owner: LiveTranscript) { self.owner = owner }

    func start(sources: [Speaker], feeds: FeedSet) async throws {
        let wanted = Locale.current
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw CaptureError(message: "Live transcription doesn’t support \(wanted.identifier) yet.")
        }
        for speaker in sources {
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                                reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
            if speaker == sources.first, let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()  // the language model, once per Mac
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw CaptureError(message: "No audio format for live transcription.")
            }
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
            let feed = Feed(target: format, yield: { continuation.yield(AnalyzerInput(buffer: $0)) },
                            finish: { continuation.finish() })
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: stream)
            analyzers.append(analyzer)
            readers.append(Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        let text = String(result.text.characters)
                        let offset = feed.offset
                        await MainActor.run {
                            guard let owner = self?.owner else { return }
                            if result.isFinal {
                                owner.final(text, from: speaker, start: offset + result.range.start.seconds,
                                            end: offset + result.range.end.seconds)
                            } else {
                                owner.volatile(text, from: speaker)
                            }
                        }
                    }
                } catch {}
            })
            feeds.add(feed, for: speaker)
        }
    }

    func finish() async {
        for analyzer in analyzers { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
        // Wait for the last results, but never hold up stopping for long.
        let readers = self.readers
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for reader in readers { await reader.value } }
            group.addTask { try? await Task.sleep(for: .seconds(8)) }
            await group.next()
            group.cancelAll()
        }
        readers.forEach { $0.cancel() }
    }

    func cancel() async {
        for analyzer in analyzers { await analyzer.cancelAndFinishNow() }
        readers.forEach { $0.cancel() }
    }
}
