import AppKit
import AVFoundation
import CoreMedia
import CoreAudio

// All file writes run on one serial sample queue.
// Raw files are flushed continuously, so a crash does not discard the meeting.
final class AudioTrackWriter {
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private let url: URL
    private var epoch: Double
    private(set) var framesWritten: Int64 = 0

    init(url: URL, epoch: Double) {
        self.url = url
        self.epoch = epoch
    }

    func append(_ sample: CMSampleBuffer) throws {
        guard sample.isValid, sample.numSamples > 0,
              let description = sample.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let incoming = AVAudioFormat(streamDescription: asbd) else { return }
        let count = AVAudioFrameCount(sample.numSamples)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: incoming, frameCapacity: count) else {
            throw CaptureError(message: "Could not allocate an audio buffer.")
        }
        buffer.frameLength = count
        let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(count), into: buffer.mutableAudioBufferList)
        guard result == noErr else {
            throw CaptureError(message: "Could not copy captured audio (\(result)).")
        }
        try append(buffer, at: sample.presentationTimeStamp.seconds)
    }

    /// Write `buffer`, which started at host-clock time `seconds`, padding any gap with silence.
    func append(_ buffer: AVAudioPCMBuffer, at seconds: Double) throws {
        guard buffer.frameLength > 0 else { return }
        let incoming = buffer.format
        if file == nil {
            format = incoming
            var diskSettings = incoming.settings
            diskSettings[AVLinearPCMIsNonInterleaved] = false
            file = try AVAudioFile(forWriting: url, settings: diskSettings,
                                   commonFormat: incoming.commonFormat, interleaved: incoming.isInterleaved)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        guard let file, let format else { return }
        guard incoming == format else {
            throw CaptureError(message: "An audio device changed format. Recording was stopped; existing audio is saved.")
        }
        guard seconds.isFinite else { return }
        let elapsed = max(0, seconds - epoch)
        guard elapsed < 24 * 60 * 60 else {
            throw CaptureError(message: "Audio timestamps were invalid. Existing audio is saved.")
        }
        // Silent stretches may arrive late or not at all. Fill gaps so remote speech stays aligned
        // with the mic, including a delayed first buffer.
        try pad(to: Int64((elapsed * format.sampleRate).rounded()))
        try file.write(from: buffer)
        framesWritten += Int64(buffer.frameLength)
    }

    private func pad(to target: Int64) throws {
        guard let file, let format else { return }
        while framesWritten < target {
            let count = AVAudioFrameCount(min(8192, target - framesWritten))
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return }
            silence.frameLength = count
            for audioBuffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                if let data = audioBuffer.mData { memset(data, 0, Int(audioBuffer.mDataByteSize)) }
            }
            try file.write(from: silence)
            framesWritten += Int64(count)
        }
    }

    /// Where host-clock time `seconds` falls in the recording.
    func position(of seconds: Double) -> Double { max(0, seconds - epoch) }

    /// After a pause: later audio is placed as if the paused time never happened.
    func skip(_ seconds: Double) { epoch += max(0, seconds) }

    func finish(at elapsed: Double) throws {
        if let format { try pad(to: Int64(max(0, elapsed) * format.sampleRate)) }
        file = nil
    }
}

/// "System Audio Recording Only" access (Privacy & Security), the permission Granola and Fathom use.
/// Apple has no public check for it, so this uses the TCC calls macOS's own audio-capture sample relies on,
/// and falls back to "unknown" if they are unavailable.
enum SystemAudioAccess {
    enum Status { case allowed, denied, unknown }
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @convention(block) @escaping (Bool) -> Void) -> Void

    static var status: Status {
        guard let tcc, let symbol = dlsym(tcc, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .allowed
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows macOS's "allow system audio recording" prompt if it has not been answered yet.
    static func request() async -> Bool {
        guard let tcc, let symbol = dlsym(tcc, "TCCAccessRequest") else { return false }
        let request = unsafeBitCast(symbol, to: Request.self)
        return await withCheckedContinuation { continuation in
            request(service, nil) { granted in continuation.resume(returning: granted) }
        }
    }
}

private func audioProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T,
                              qualifier: UnsafeRawPointer? = nil, qualifierSize: UInt32 = 0) -> OSStatus {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &address, qualifierSize, qualifier, &size, &value)
}

/// Records the Mac's system audio (everyone else on the call) with a Core Audio process tap, and your
/// microphone with AVAudioEngine, into two time-aligned files. Needs only Microphone and
/// System Audio Recording access: nothing touches the screen.
final class AudioCapture: NSObject {
    private let queue = DispatchQueue(label: "local.meetingnotes.audio", qos: .userInitiated)
    private var systemWriter: AudioTrackWriter?
    private var micWriter: AudioTrackWriter?
    private var engine: AVAudioEngine?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var epoch: Double = 0
    private var firstError: Error?
    private var running = false
    private var micOnly = false
    private var pausedAt: Double?
    var isPaused: Bool { pausedAt != nil }
    var onFailure: ((String) -> Void)?
    /// Every captured buffer also goes here, for live transcription and the level meter.
    let listeners = FeedSet()

    private static func hostSeconds(_ hostTime: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(hostTime)) / 1e9 }

    @MainActor
    func start(directory: URL, id: String, micOnly: Bool) async throws {
        guard !running else { throw CaptureError(message: "A recording is already running.") }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw CaptureError(message: "Allow Microphone access for Meeting Notes in Settings → Recording, then try again.")
        }
        if !micOnly, SystemAudioAccess.status != .allowed { _ = await SystemAudioAccess.request() }
        epoch = Self.hostSeconds(AudioGetCurrentHostTime())
        firstError = nil
        let system = micOnly ? nil : AudioTrackWriter(url: directory.appendingPathComponent(id + ".system.caf"), epoch: epoch)
        let mic = AudioTrackWriter(url: directory.appendingPathComponent(id + ".mic.caf"), epoch: epoch)
        queue.sync { systemWriter = system; micWriter = mic }
        self.micOnly = micOnly
        pausedAt = nil
        running = true
        do {
            if !micOnly { try startSystemTap() }
            try startMicrophone()
        } catch {
            teardown()
            queue.sync { systemWriter = nil; micWriter = nil }
            running = false
            throw error
        }
    }

    private func startSystemTap() throws {
        // Tap every process's output except our own, without muting it.
        var excluded: [AudioObjectID] = []
        var pid = getpid()
        var me = AudioObjectID(kAudioObjectUnknown)
        if audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject, &me,
                         qualifier: &pid, qualifierSize: UInt32(MemoryLayout<pid_t>.size)) == noErr, me != kAudioObjectUnknown {
            excluded = [me]
        }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            throw CaptureError(message: "Couldn’t start system audio capture (\(status)). Allow System Audio Recording for Meeting Notes in Settings → Recording.")
        }
        var asbd = AudioStreamBasicDescription()
        status = audioProperty(tapID, kAudioTapPropertyFormat, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            throw CaptureError(message: "Couldn’t read the system audio format (\(status)).")
        }
        // A private aggregate device clocked by the current output device carries the tap.
        var outputID = AudioObjectID(kAudioObjectUnknown)
        var outputUID: CFString = "" as CFString
        _ = audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &outputID)
        _ = audioProperty(outputID, kAudioDevicePropertyDeviceUID, &outputUID)
        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Meeting Notes system audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        if !(outputUID as String).isEmpty {
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = outputUID as String
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID as String]]
        }
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw CaptureError(message: "Couldn’t prepare system audio capture (\(status)).") }
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, inputTime, _, _ in
            guard let self, self.firstError == nil,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            let time = inputTime.pointee
            let seconds = time.mFlags.contains(.hostTimeValid) ? Self.hostSeconds(time.mHostTime) : Self.hostSeconds(AudioGetCurrentHostTime())
            self.write(buffer, at: seconds, to: self.systemWriter)
        }
        guard status == noErr else { throw CaptureError(message: "Couldn’t read system audio (\(status)).") }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw CaptureError(message: "Couldn’t start system audio (\(status)).") }
    }

    private func startMicrophone() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError(message: "No microphone is available. Connect one, then try again.")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            guard let self else { return }
            let seconds = time.isHostTimeValid ? Self.hostSeconds(time.hostTime) : Self.hostSeconds(AudioGetCurrentHostTime())
            self.queue.sync { self.write(buffer, at: seconds, to: self.micWriter) }
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    /// Runs on `queue`.
    private func write(_ buffer: AVAudioPCMBuffer, at seconds: Double, to writer: AudioTrackWriter?) {
        guard firstError == nil, let writer else { return }
        do {
            try writer.append(buffer, at: seconds)
            listeners.push(buffer, from: writer === micWriter ? .you : .them, at: writer.position(of: seconds))
        } catch {
            firstError = error
            DispatchQueue.main.async { self.onFailure?(error.localizedDescription) }
        }
    }

    private func teardown() {
        if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        engine = nil
        if aggregateID != kAudioObjectUnknown {
            if let procID { AudioDeviceStop(aggregateID, procID); AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Release the mic and system audio but keep the files open, so recording can carry on later.
    @MainActor
    func pause() {
        guard running, pausedAt == nil else { return }
        teardown()
        pausedAt = Self.hostSeconds(AudioGetCurrentHostTime())
    }

    /// Carry on into the same files. The paused stretch is left out rather than filled with silence.
    @MainActor
    func resume() throws {
        guard running, let pausedAt else { return }
        let gap = Self.hostSeconds(AudioGetCurrentHostTime()) - pausedAt
        queue.sync {
            systemWriter?.skip(gap)
            micWriter?.skip(gap)
        }
        epoch += gap
        self.pausedAt = nil
        do {
            if !micOnly { try startSystemTap() }
            try startMicrophone()
        } catch {
            teardown()
            self.pausedAt = Self.hostSeconds(AudioGetCurrentHostTime())
            throw error
        }
    }

    @MainActor
    func stop() async throws {
        guard running else { return }
        teardown()
        let elapsed = (pausedAt ?? Self.hostSeconds(AudioGetCurrentHostTime())) - epoch
        pausedAt = nil
        queue.sync {
            do {
                try systemWriter?.finish(at: elapsed)
                try micWriter?.finish(at: elapsed)
            } catch { if firstError == nil { firstError = error } }
            systemWriter = nil
            micWriter = nil
        }
        running = false
        if let error = firstError { throw error }
    }
}
