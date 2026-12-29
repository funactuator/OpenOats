import AVFoundation
import CoreAudio
import Foundation
import OatsCore
@testable import OatsCapture
import Testing

@Test func aSilentRawMicIsOpenedAgainLessAndLessOften() {
    #expect(!RawMicCapture.reopens(silentFor: 3.9, tries: 0))
    #expect(RawMicCapture.reopens(silentFor: 4, tries: 0))
    #expect(!RawMicCapture.reopens(silentFor: 31, tries: 3))
    #expect(RawMicCapture.reopens(silentFor: 64, tries: 99))
}

@Test func theRawMicIsTheFirstOfTheCapsules() {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    var samples: [Float] = [1, 9, 9, 2, 9, 9]
    samples.withUnsafeMutableBytes { bytes in
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 3, mDataByteSize: 24, mData: bytes.baseAddress))
        let mono = RawMicCapture.firstChannel(of: &list, format)
        #expect(mono?.frameLength == 2 && mono?.floatChannelData![0][0] == 1 && mono?.floatChannelData![0][1] == 2)
        list.mBuffers.mData = nil
        #expect(RawMicCapture.firstChannel(of: &list, format) == nil)
    }
}

/// Run by hand with no call on: `RAWPROBE=1 swift test --filter RawMicProbe` records a few seconds through both, in one
/// process, and prints levels only. Nothing is saved.
@Suite struct RawMicProbe {
    final class Meter: @unchecked Sendable {
        let lock = NSLock()
        var n = 0, squares = 0.0, last: TimeInterval?, gap = 0.0
        func add(_ x: [Float], _ at: TimeInterval) {
            lock.withLock {
                if let last { gap = max(gap, abs(at - last)) }
                last = at + Double(x.count) / 48_000
                n += x.count; squares += x.reduce(0) { $0 + Double($1 * $1) }
            }
        }
        func report(_ name: String) {
            lock.withLock {
                print(name, "samples", n, "dB", Int(10 * log10(squares / Double(max(1, n)) + 1e-15)), "largest jump ms", Int(gap * 1000))
                n = 0; squares = 0; gap = 0
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RAWPROBE"] != nil)) func both() throws {
        let device = try #require(AudioDevices.defaultInput)
        guard AudioDevices.value(device, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) == 0 else { return print("the mic is in use: not now") }
        let engine = AVAudioEngine(), processed = Meter(), raw = Meter()
        try engine.inputNode.setVoiceProcessingEnabled(true)
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, when in
            processed.add(Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))), AVAudioTime.seconds(forHostTime: when.hostTime))
        }
        engine.prepare()
        try engine.start()
        Thread.sleep(forTimeInterval: 1.5)
        processed.report("processed, alone")
        let capture = RawMicCapture()
        let started = Date()
        capture.follow(device) { raw.add($0.samples, $0.hostTime) }
        print("follow returned in ms", Int(Date().timeIntervalSince(started) * 1000))
        Thread.sleep(forTimeInterval: 2)
        processed.report("processed, with raw"); raw.report("raw")
        capture.follow(nil, nil)
        Thread.sleep(forTimeInterval: 1)
        processed.report("processed, raw stopped"); raw.report("raw, stopped")
        engine.stop()
        try engine.inputNode.setVoiceProcessingEnabled(false)
    }

    /// `RAWPROBE_CALL=1`, while another program holds the mic through voice processing: does the raw mic slow down a
    /// start or a stop, or cost the Mic track any sound?
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RAWPROBE_CALL"] != nil)) func startsAsFastWithIt() throws {
        for withRaw in [true, false, true, false, true, false] {
            let live = LiveCapture(), mic = Meter(), raw = Meter()
            if withRaw { live.onRawMic { raw.add($0.samples, $0.hostTime) } }
            let began = Date()
            try live.start { if $0.track == .mic { mic.add($0.samples.map { Float($0) / 32768 }, $0.hostTime) } }
            let started = Date()
            Thread.sleep(forTimeInterval: 1.5)
            let stopping = Date()
            live.stop()
            print("raw", withRaw, "start ms", Int(started.timeIntervalSince(began) * 1000), "stop ms", Int(Date().timeIntervalSince(stopping) * 1000))
            mic.report("  mic"); raw.report("  raw")
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}
