@preconcurrency import AVFoundation
import OatsCore
import os

/// Converts capture buffers to Track-rate mono and stamps each chunk with the host time of its first sample.
final class Resampler: @unchecked Sendable {
    private static let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: TrackAudio.sampleRate, channels: 1, interleaved: false)!
    private let track: Track
    private let deliver: @Sendable (CapturedAudio) -> Void
    private var converter: AVAudioConverter?
    private var gain = QuietMicGain()
    private let tooQuiet: @Sendable () -> Bool

    /// `tooQuiet`: whether the source is a mic to lift, see `QuietMicGain`.
    init(_ track: Track, tooQuiet: @escaping @Sendable () -> Bool = { false }, _ deliver: @escaping @Sendable (CapturedAudio) -> Void) {
        self.track = track
        self.tooQuiet = tooQuiet
        self.deliver = deliver
    }

    /// `hostTime` in mach host ticks, 0 if unknown. Called on one capture thread at a time.
    func convert(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        guard var (samples, start) = resample(buffer, hostTime: hostTime) else { return }
        gain.apply(to: &samples, rate: TrackAudio.sampleRate, on: tooQuiet())
        deliver(CapturedAudio(track: track, floats: samples, hostTime: start))
    }

    /// The buffer at the Track rate, not lifted, and when its first sample was captured.
    func resample(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) -> ([Float], TimeInterval)? {
        let rate = buffer.format.sampleRate
        guard buffer.frameLength > 0, rate > 0 else { return nil }
        let start = hostTime > 0 ? AVAudioTime.seconds(forHostTime: hostTime)
            : ProcessInfo.processInfo.systemUptime - Double(buffer.frameLength) / rate
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.target)
            converter?.downmix = true
            converter?.primeMethod = .none
        }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * TrackAudio.sampleRate / rate) + 64
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var fed = false
        _ = converter.convert(to: out, error: nil) { _, status in
            status.pointee = fed ? .noDataNow : .haveData
            defer { fed = true }
            return fed ? nil : buffer
        }
        guard out.frameLength > 0, let data = out.floatChannelData else { return nil }
        return (Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength))), start)
    }
}

/// When a track last delivered audio (or was rebuilt), in `systemUptime` seconds, and whether it ever delivered.
final class Activity: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (last: ProcessInfo.processInfo.systemUptime, delivered: false, flowing: false))
    func touch(delivered: Bool = true) {
        state.withLock { $0 = (ProcessInfo.processInfo.systemUptime, $0.delivered || delivered, delivered) }
    }
    var age: TimeInterval { ProcessInfo.processInfo.systemUptime - state.withLock { $0.last } }
    var delivered: Bool { state.withLock { $0.delivered } }
    /// Audio has come since the last rebuild.
    var flowing: Bool { state.withLock { $0.flowing } }
}
