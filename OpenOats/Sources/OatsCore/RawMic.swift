import AVFoundation
import os

/// 48 kHz mono samples of the mic as the hardware gives them, while the Mic track is recorded through Apple's voice
/// processing. Floats, as they are about 40 dB too quiet for Int16. `hostTime` as in `CapturedAudio`.
public struct RawMicAudio: Sendable {
    public var samples: [Float]
    public var hostTime: TimeInterval

    public init(samples: [Float], hostTime: TimeInterval) {
        self.samples = samples
        self.hostTime = hostTime
    }
}

/// The extra copy of the mic kept beside a Meeting's tracks, so a word that Apple's echo removal cuts isn't lost.
/// It isn't a Track: transcription, the player and the Drive copy don't see it, and Delete takes it with the folder.
/// It has the tracks' time line, and zeros where there is no raw mic (the Mic track is itself plain there).
public enum RawMic {
    public static let recordingName = "mic-raw.caf"
    public static let keptName = "mic-raw.m4a"

    /// The raw mic beside this Mic track, if there is one.
    public static func url(besides mic: URL) -> URL? {
        let folder = mic.deletingLastPathComponent()
        return [keptName, recordingName].map(folder.appendingPathComponent).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Turns the recording into an `.m4a` like the tracks', or deletes it with them. Never throws: when it can't be
    /// compressed it stays as it was recorded, which the cleaner reads as well.
    static func finish(in folder: URL, keep: Bool) {
        let fm = FileManager.default
        let recording = folder.appendingPathComponent(recordingName), kept = folder.appendingPathComponent(keptName)
        guard keep else {
            for file in [recording, kept] { try? fm.removeItem(at: file) }
            return
        }
        guard fm.fileExists(atPath: recording.path), !fm.fileExists(atPath: kept.path) else { return }
        let partial = folder.appendingPathComponent("mic-raw.partial.m4a")
        do {
            try compress(recording, to: partial)
            guard abs(TrackAudio.duration(of: partial) - TrackAudio.duration(of: recording)) < 0.2 else { return }
            try fm.moveItem(at: partial, to: kept)
            try fm.removeItem(at: recording)
        } catch {}
    }

    /// AAC throws away what is too quiet to hear, so the whole file is lifted by one steady amount first.
    private static func compress(_ url: URL, to destination: URL) throws {
        var peaks: [Float] = []
        try TrackAudio.forEachChunk(of: url, as: TrackAudio.format) { buffer in
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            for start in stride(from: 0, to: samples.count, by: 960) {
                peaks.append(samples[start..<min(start + 960, samples.count)].reduce(0) { max($0, abs($1)) })
            }
        }
        let lift = max(1, steadyLift(peaks: peaks) ?? 1)
        let file = try AVAudioFile(forWriting: destination, settings: TrackAudio.playbackSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try TrackAudio.forEachChunk(of: url, as: TrackAudio.format) { buffer in
            let samples = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) { samples[i] = max(-1, min(1, samples[i] * lift)) }
            try file.write(from: buffer)
        }
    }

    /// What brings the loud parts to a quarter of full scale, given the peak of each short block; a click or a blip
    /// from a mode switch (under 1% of the blocks) doesn't count. nil when there is no sound at all.
    static func steadyLift(peaks: [Float]) -> Float? {
        let heard = peaks.filter { $0 > 1e-6 }.sorted()
        guard !heard.isEmpty else { return nil }
        return min(1000, 0.25 / heard[min(heard.count - 1, heard.count * 99 / 100)])
    }
}

/// Writes `mic-raw.caf`, on a queue of its own. Nothing here reaches the Recorder: any failure ends this file only.
final class RawMicWriter: @unchecked Sendable {
    /// Length "until the end of the file", so a recording cut off by a crash still opens.
    static let header: Data = {
        var d = Data("caff".utf8)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { d.append(contentsOf: $0) } }
        add(UInt16(1)); add(UInt16(0))
        d += Data("desc".utf8); add(Int64(32))
        add(TrackAudio.sampleRate.bitPattern)
        d += Data("lpcm".utf8)
        add(UInt32(3)) // float, little endian
        add(UInt32(4)); add(UInt32(1)); add(UInt32(1)); add(UInt32(32))
        d += Data("data".utf8); add(Int64(-1)); add(UInt32(0))
        return d
    }()
    /// Chunks waiting for a disk that doesn't answer; more are dropped (about half a minute's worth).
    private static let mostWaiting = 3000

    private let url: URL
    private let startTime: TimeInterval
    private let queue = DispatchQueue(label: "openoats.recorder.raw", qos: .userInitiated)
    private let waiting = OSAllocatedUnfairLock(initialState: 0)
    // On `queue`.
    private var handle: FileHandle?
    private var position = 0
    private var ended = false

    init(folder: URL, startTime: TimeInterval) {
        url = folder.appendingPathComponent(RawMic.recordingName)
        self.startTime = startTime
    }

    func append(_ audio: RawMicAudio) {
        guard waiting.withLock({ n in n < Self.mostWaiting ? { n += 1; return true }() : false }) else { return }
        queue.async { [self] in
            defer { waiting.withLock { $0 -= 1 } }
            guard !ended else { return }
            do { try write(audio) } catch { end() }
        }
    }

    private func write(_ audio: RawMicAudio) throws {
        let offset = Int(((audio.hostTime - startTime) * TrackAudio.sampleRate).rounded())
        var samples = audio.samples[...], at = position
        if offset > position + Recorder.slack {
            at = offset // the file has a hole there, which reads as zeros
        } else if offset < position - Recorder.slack {
            samples = samples.dropFirst(position - offset)
        }
        guard !samples.isEmpty else { return }
        if handle == nil {
            guard FileManager.default.createFile(atPath: url.path, contents: Self.header) else { throw CocoaError(.fileWriteUnknown) }
            handle = try FileHandle(forWritingTo: url)
        }
        try handle?.seek(toOffset: UInt64(Self.header.count + 4 * at))
        try handle?.write(contentsOf: samples.withUnsafeBytes { Data($0) })
        position = at + samples.count
    }

    private func end() {
        ended = true
        try? handle?.close()
        handle = nil
    }

    /// Writes no more; what is there stays.
    func abandon() { queue.async { self.end() } }

    /// Writes what is waiting and closes the file, cut to `length` samples when the tracks were cut too. Waits for a
    /// stuck disk no longer than `limit`.
    func finish(cutTo length: Int?, atMost limit: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            if !ended, let length, position > length { try? handle?.truncate(atOffset: UInt64(Self.header.count + 4 * length)) }
            end()
            done.signal()
        }
        _ = done.wait(timeout: .now() + limit)
    }
}
