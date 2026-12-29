@preconcurrency import AVFoundation
import CoreAudio
import OatsCore

/// The mic as the hardware gives it, read straight from the device beside the voice-processed Mic track. Everything
/// happens on its own queue and nothing is reported back, so trouble here can't stop or delay the real tracks.
final class RawMicCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "openoats.capture.raw", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "openoats.capture.raw.io", qos: .userInteractive)
    private let activity = Activity()
    // On `queue`.
    private var wanted: AudioDeviceID?
    private var deliver: (@Sendable (RawMicAudio) -> Void)?
    private var running: (device: AudioDeviceID, proc: AudioDeviceIOProcID, rate: Double)?
    private var tries = 0

    /// Records `device`, or stops with nil. One already recorded goes on without a break.
    func follow(_ device: AudioDeviceID?, _ deliver: (@Sendable (RawMicAudio) -> Void)?) {
        queue.async { [self] in
            guard device != wanted || (device != nil && running == nil) else { return }
            close()
            wanted = deliver == nil ? nil : device
            self.deliver = deliver
            tries = 0
            open()
        }
    }

    /// Opens the device again when it stopped delivering or changed its rate; less and less often if that doesn't help.
    func check() {
        queue.async { [self] in
            guard let wanted else { return }
            if activity.flowing, activity.age < 1 { tries = 0 }
            let newRate = running.map { r in AudioDevices.nominalSampleRate(wanted).map { $0 > 0 && $0 != r.rate } ?? false } ?? false
            guard newRate || Self.reopens(silentFor: activity.age, tries: tries) else { return }
            tries += 1
            close()
            open()
        }
    }

    static func reopens(silentFor: TimeInterval, tries: Int) -> Bool {
        silentFor >= LiveCapture.stallAfter * Double(1 << min(tries, 4))
    }

    private func open() {
        activity.touch(delivered: false)
        guard let device = wanted, let deliver, let rate = AudioDevices.nominalSampleRate(device), rate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        let resampler = Resampler(.mic) { _ in }
        let activity = activity
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, ioQueue) { _, input, time, _, _ in
            guard let buffer = Self.firstChannel(of: input, format) else { return }
            activity.touch()
            let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : 0
            guard let (samples, start) = resampler.resample(buffer, hostTime: host) else { return }
            deliver(RawMicAudio(samples: samples, hostTime: start))
        }
        guard status == noErr, let proc else { return }
        guard AudioDeviceStart(device, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            return
        }
        running = (device, proc, rate)
    }

    private func close() {
        guard let running else { return }
        AudioDeviceStop(running.device, running.proc)
        AudioDeviceDestroyIOProcID(running.device, running.proc)
        self.running = nil
    }

    /// The first capsule: mixing several would colour the sound. An IOProc gets interleaved 32-bit floats.
    static func firstChannel(of input: UnsafePointer<AudioBufferList>, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, first.mNumberChannels > 0, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return nil }
        let channels = Int(first.mNumberChannels), frames = Int(first.mDataByteSize) / 4 / channels
        guard frames > 0, let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        mono.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { mono.floatChannelData![0][i] = data[i * channels] }
        return mono
    }
}
