import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

@main
struct AudioCaptureTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw CaptureError(message: message) }
    }

    static func sample(format: AVAudioFormat, count: Int, time: Double, value: Float) throws -> CMSampleBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<count { buffer.floatChannelData![channel][frame] = value }
        }
        var description: CMAudioFormatDescription?
        var code = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        try check(code == noErr, "Could not create audio format")
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(format.sampleRate)),
            presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 1_000_000_000), decodeTimeStamp: .invalid)
        var output: CMSampleBuffer?
        code = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &output)
        try check(code == noErr, "Could not create sample")
        code = CMSampleBufferSetDataBufferFromAudioBufferList(output!, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList)
        try check(code == noErr, "Could not populate sample")
        CMSampleBufferSetDataReady(output!)
        return output!
    }

    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-audio-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let file = folder.appendingPathComponent("aligned.caf")
        let writer = AudioTrackWriter(url: file, epoch: 1000)
        // The first sound starts 0.25s late; then 0.4s of silence precedes another sound.
        try writer.append(sample(format: format, count: 4800, time: 1000.25, value: 0.4))
        try writer.append(sample(format: format, count: 4800, time: 1000.75, value: 0.6))
        try writer.finish(at: 1.0)
        let recorded = try AVAudioFile(forReading: file)
        try check(recorded.length == 48000, "Silent gaps must not shorten the recording")
        let data = AVAudioPCMBuffer(pcmFormat: recorded.processingFormat, frameCapacity: AVAudioFrameCount(recorded.length))!
        try recorded.read(into: data)
        let samples = data.floatChannelData![0]
        try check(abs(samples[1000]) < 0.0001, "Leading silence is missing")
        try check(abs(samples[13000] - 0.4) < 0.001, "First sound is not aligned")
        try check(abs(samples[25000]) < 0.0001, "Silent system audio gap is missing")
        try check(abs(samples[37000] - 0.6) < 0.001, "Second sound is not aligned")
        try check(abs(samples[47000]) < 0.0001, "Trailing silence is missing")

        // Pause for an hour after 0.1s, then record 0.1s more: the hour is left out, not stored as silence.
        let pausedFile = folder.appendingPathComponent("paused.caf")
        let paused = AudioTrackWriter(url: pausedFile, epoch: 50)
        try paused.append(sample(format: format, count: 4800, time: 50, value: 0.3))
        paused.skip(3600)
        try paused.append(sample(format: format, count: 4800, time: 3650.1, value: 0.7))
        try paused.finish(at: 0.2)
        let pausedAudio = try AVAudioFile(forReading: pausedFile)
        try check(pausedAudio.length == 9600, "Paused time must be left out of the recording: \(pausedAudio.length)")

        let stereo = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let stereoFile = folder.appendingPathComponent("stereo.caf")
        let stereoWriter = AudioTrackWriter(url: stereoFile, epoch: 10)
        try stereoWriter.append(sample(format: stereo, count: 4410, time: 10, value: 0.25))
        do {
            try stereoWriter.append(sample(format: format, count: 4800, time: 10.1, value: 0.5))
            throw CaptureError(message: "Device format changes must fail explicitly")
        } catch let error as CaptureError {
            try check(error.message.contains("changed format"), "Wrong format-change error")
        }
        try stereoWriter.finish(at: 0.1)
        let stereoRecorded = try AVAudioFile(forReading: stereoFile)
        try check(stereoRecorded.length == 4410, "Stereo native-rate samples were lost")
        print("PASS: audio alignment, pause skips paused time, leading/gap/trailing silence, native stereo sample rate, device-format recovery")
    }
}
