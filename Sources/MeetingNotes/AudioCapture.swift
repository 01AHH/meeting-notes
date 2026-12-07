import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

// All file writes run on one serial sample queue. No screen output is registered.
// Raw files are flushed continuously, so a crash does not discard the meeting.
final class AudioTrackWriter {
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private let url: URL
    private let epoch: Double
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
        let pts = sample.presentationTimeStamp.seconds
        guard pts.isFinite else { return }
        let elapsed = max(0, pts - epoch)
        guard elapsed < 24 * 60 * 60 else {
            throw CaptureError(message: "Audio timestamps were invalid. Existing audio is saved.")
        }
        let target = Int64((elapsed * format.sampleRate).rounded())
        // ScreenCaptureKit may omit silent system-audio buffers. Fill those gaps so
        // remote speech stays aligned with the mic, including a delayed first sample.
        try pad(to: target)
        let count = AVAudioFrameCount(sample.numSamples)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw CaptureError(message: "Could not allocate an audio buffer.")
        }
        buffer.frameLength = count
        let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(count), into: buffer.mutableAudioBufferList)
        guard result == noErr else {
            throw CaptureError(message: "Could not copy captured audio (\(result)).")
        }
        try file.write(from: buffer)
        framesWritten += Int64(count)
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

    func finish(at elapsed: Double) throws {
        if let format { try pad(to: Int64(max(0, elapsed) * format.sampleRate)) }
        file = nil
    }
}

final class AudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "local.meetingnotes.audio", qos: .userInitiated)
    private var systemWriter: AudioTrackWriter?
    private var micWriter: AudioTrackWriter?
    private var epoch: Double = 0
    private var firstError: Error?
    private var stopping = false
    var onFailure: ((String) -> Void)?

    @MainActor
    func start(directory: URL, id: String, micOnly: Bool) async throws {
        guard stream == nil else { throw CaptureError(message: "A recording is already running.") }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            throw CaptureError(message: "Allow Microphone access in System Settings → Privacy & Security, then try again.")
        }
        // ScreenCaptureKit supplies both tracks from one clock. It requires screen/
        // system-audio permission even though we never receive or save video frames.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw CaptureError(message: "No display is available for system audio capture.")
        }
        let config = SCStreamConfiguration()
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        config.capturesAudio = !micOnly
        config.sampleRate = 48000
        config.channelCount = 1
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = true
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        if !micOnly { try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        try capture.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        epoch = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        firstError = nil
        stopping = false
        systemWriter = micOnly ? nil : AudioTrackWriter(url: directory.appendingPathComponent(id + ".system.caf"), epoch: epoch)
        micWriter = AudioTrackWriter(url: directory.appendingPathComponent(id + ".mic.caf"), epoch: epoch)
        stream = capture
        do {
            try await capture.startCapture()
        } catch {
            stream = nil
            queue.sync { systemWriter = nil; micWriter = nil }
            throw error
        }
    }

    @MainActor
    func stop() async throws {
        guard let capture = stream else { return }
        stopping = true
        var stopError: Error?
        do { try await capture.stopCapture() } catch { stopError = error }
        let elapsed = CMClockGetTime(CMClockGetHostTimeClock()).seconds - epoch
        queue.sync {
            do {
                try systemWriter?.finish(at: elapsed)
                try micWriter?.finish(at: elapsed)
            } catch { if firstError == nil { firstError = error } }
            systemWriter = nil
            micWriter = nil
        }
        stream = nil
        if let error = firstError ?? stopError { throw error }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard firstError == nil else { return }
        do {
            switch type {
            case .audio: try systemWriter?.append(sampleBuffer)
            case .microphone: try micWriter?.append(sampleBuffer)
            default: break
            }
        } catch {
            firstError = error
            DispatchQueue.main.async { self.onFailure?(error.localizedDescription) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            if !self.stopping { self.onFailure?(error.localizedDescription) }
        }
    }
}
