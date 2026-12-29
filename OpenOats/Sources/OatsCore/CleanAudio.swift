import AVFoundation

/// The playback copy of a Meeting's Mic track: the far side's echo removed and the user's voice levelled with the
/// System track. The tracks themselves are only read. It isn't named like a track, so Processing and the Drive copy
/// leave it alone, and Delete removes it with the folder.
public enum CleanAudio {
    public static let fileName = "mic-clean-2.m4a"
    private static let block = 320 // 20 ms at `modelRate`, for levels
    private static let peakLimit: Float = 0.89
    private static let rate = Int(TrackAudio.sampleRate)
    /// Samples at the Track rate for each one the canceller sees.
    private static let ratio = Int(TrackAudio.sampleRate / TrackAudio.modelRate)

    /// The Mic and System `.m4a` among a Meeting's tracks, when both are there.
    public static func pair(in files: [URL]) -> (mic: URL, system: URL)? {
        guard let mic = files.first(where: { $0.lastPathComponent == "mic.m4a" }),
              let system = files.first(where: { $0.lastPathComponent == "system.m4a" }) else { return nil }
        return (mic, system)
    }

    public static func url(besides mic: URL) -> URL { mic.deletingLastPathComponent().appendingPathComponent(fileName) }

    /// Seconds a clean-up of a Meeting this long may take: far more than it needs, also on a busy Mac. One that is
    /// ended leaves its `.partial` files; the next try writes over them, and they go with the Meeting.
    public static func timeLimit(for duration: TimeInterval) -> TimeInterval { 600 + 3 * duration }

    /// Writes the cleaned copy next to the tracks and returns it; an existing one is returned as is. It appears
    /// only when complete. Memory use doesn't grow with the Meeting's length beyond one flag per 20 ms.
    @discardableResult
    public static func make(mic: URL, system: URL, canceller: some EchoCanceller) throws -> URL {
        let destination = url(besides: mic)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        let partial = destination.deletingLastPathComponent().appendingPathComponent("mic-clean-2.partial.m4a")
        try write(mic: mic, system: system, to: partial, canceller: canceller)
        try FileManager.default.moveItem(at: partial, to: destination)
        return destination
    }

    /// What the levelling needs to know before the first sample is written.
    struct Levels {
        /// The far side is talking in or around this 20 ms block.
        var farNear: [Bool]
        /// The user's own speech level (dBFS) where only they talk; nil when they never do.
        var own: Float?
        var gain: Float
    }

    static func levels(mic: URL, system: URL) throws -> Levels {
        var far: [Bool] = [], micPower: [Float] = [], systemPower: [Float] = []
        let micReader = try Reader(mic, TrackAudio.modelFormat), systemReader = try Reader(system, TrackAudio.modelFormat)
        var m = [Float](repeating: 0, count: block), s = m
        while try micReader.read(into: &m) > 0 {
            _ = try systemReader.read(into: &s)
            let power = meanSquare(s)
            micPower.append(meanSquare(m))
            far.append(power > decibels(-55))
            if power > decibels(-50) { systemPower.append(power) }
        }
        var farNear = [Bool](repeating: false, count: far.count)
        for i in far.indices where far[i] {
            for j in max(0, i - 15)...min(far.count - 1, i + 15) { farNear[j] = true }
        }
        let own = activeLevel(far.indices.filter { !farNear[$0] && micPower[$0] > decibels(-50) }.map { micPower[$0] })
        let target = min(-16, max(-24, activeLevel(systemPower) ?? -20))
        return Levels(farNear: farNear, own: own, gain: own.map { min(24, max(0, target - $0)) } ?? 0)
    }

    /// The canceller's output for the whole Meeting, at `modelRate`, lined up with the Mic.
    private static func cancel(mic: URL, system: URL, to destination: URL, canceller: some EchoCanceller) throws {
        let file = try AVAudioFile(forWriting: destination, settings: TrackAudio.modelFormat.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let hop = LocalVQE.hop
        let micReader = try Reader(mic, TrackAudio.modelFormat), systemReader = try Reader(system, TrackAudio.modelFormat)
        var m = [Float](repeating: 0, count: hop), s = m, out = m
        let buffer = AVAudioPCMBuffer(pcmFormat: TrackAudio.modelFormat, frameCapacity: AVAudioFrameCount(hop))!
        var remaining = 0, started = false
        while true {
            let count = try micReader.read(into: &m)
            _ = try systemReader.read(into: &s)
            remaining += count
            try canceller.process(mic: m, reference: s, out: &out)
            // The canceller is one hop late, so its first output is dropped.
            if !started { started = true; if remaining == 0 { break }; continue }
            let n = min(hop, remaining)
            if n == 0 { break }
            buffer.frameLength = AVAudioFrameCount(n)
            for i in 0..<n { buffer.floatChannelData![0][i] = out[i] }
            try file.write(from: buffer)
            remaining -= n
        }
    }

    private static func write(mic: URL, system: URL, to destination: URL, canceller: some EchoCanceller) throws {
        let levels = try levels(mic: mic, system: system)
        let cancelled = destination.deletingLastPathComponent().appendingPathComponent("echo-cancelled.partial.caf")
        defer { try? FileManager.default.removeItem(at: cancelled) }
        try cancel(mic: mic, system: system, to: cancelled, canceller: canceller)

        let file = try AVAudioFile(forWriting: destination, settings: TrackAudio.playbackSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let hop = LocalVQE.hop * ratio
        let micReader = try Reader(mic, TrackAudio.format), cleanReader = try Reader(cancelled, TrackAudio.format)
        var m = [Float](repeating: 0, count: hop), out = m
        // The canceller cuts into the user's voice and works at a lower rate, so it is only heard while the far side
        // talks; the rest is the Mic as recorded. `mix` is how much of the canceller is in use.
        var mix: Float = 1
        let buffer = AVAudioPCMBuffer(pcmFormat: TrackAudio.format, frameCapacity: AVAudioFrameCount(hop))!
        let boost = pow(10, levels.gain / 20)
        // Boost speech only: quiet output and leftover echo (well under the user's own level) stay as they are.
        let speech = decibels(-55)
        let overFar = decibels(max(-38, levels.own ?? -30))
        var gain: Float = 1, hold = 0, position = 0
        while true {
            let n = try micReader.read(into: &m)
            _ = try cleanReader.read(into: &out)
            if n == 0 { break }
            let far = levels.farNear.isEmpty ? false : levels.farNear[min(levels.farNear.count - 1, position / (block * ratio))]
            let wanted: Float = far ? 1 : 0
            for i in 0..<hop {
                let w = mix + (wanted - mix) * Float(i + 1) / Float(hop)
                out[i] = out[i] * w + m[i] * (1 - w)
            }
            mix = wanted
            let power = meanSquare(out)
            // While the far side talks there is no hold and the boost drops fast, so leftover echo isn't raised.
            if power > (far ? overFar : speech) { hold = rate / 5 / hop } else { hold = far ? 0 : hold - 1 }
            var next = hold > 0 ? min(boost, gain * 1.6) : max(1, gain * (far ? 0.4 : 0.9))
            let peak = out.reduce(0) { max($0, abs($1)) }
            if peak * next > peakLimit { next = peakLimit / peak }
            let samples = buffer.floatChannelData![0]
            for i in 0..<n {
                let g = gain + (next - gain) * Float(i + 1) / Float(hop)
                samples[i] = min(peakLimit, max(-peakLimit, out[i] * g))
            }
            gain = next
            buffer.frameLength = AVAudioFrameCount(n)
            try file.write(from: buffer)
            position += n
        }
    }

    static func decibels(_ db: Float) -> Float { pow(10, db / 10) }

    static func meanSquare(_ x: [Float]) -> Float { x.reduce(0) { $0 + $1 * $1 } / Float(x.count) }

    /// Level (dBFS) of the blocks that carry speech, ignoring the quiet ones; nil with under a second of it.
    private static func activeLevel(_ powers: [Float]) -> Float? {
        guard powers.count >= 50 else { return nil }
        let mean = powers.reduce(0, +) / Float(powers.count)
        let loud = powers.filter { $0 > mean * 0.05 }
        return 10 * log10(loud.reduce(0, +) / Float(loud.count))
    }

    /// Reads a track in fixed-size pieces at the asked rate, padded with silence at the end.
    private final class Reader {
        private let file: AVAudioFile
        private let converter: AVAudioConverter
        private let input: AVAudioPCMBuffer
        private let output: AVAudioPCMBuffer
        private var used = 0
        private var ended = false

        init(_ url: URL, _ format: AVAudioFormat) throws {
            file = try AVAudioFile(forReading: url)
            guard file.processingFormat.channelCount == 1,
                  let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
                throw ProcessingError.unreadableAudio(url.lastPathComponent)
            }
            self.converter = converter
            input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
            output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        }

        /// The number of samples that came from the file.
        func read(into out: inout [Float]) throws -> Int {
            var filled = 0
            while filled < out.count {
                if used == Int(output.frameLength) {
                    if ended { break }
                    try refill()
                    continue
                }
                let n = min(out.count - filled, Int(output.frameLength) - used)
                for i in 0..<n { out[filled + i] = output.floatChannelData![0][used + i] }
                filled += n
                used += n
            }
            for i in filled..<out.count { out[i] = 0 }
            return filled
        }

        private func refill() throws {
            output.frameLength = 0
            used = 0
            nonisolated(unsafe) var readError: Error?
            let status = converter.convert(to: output, error: nil) { [file, input] _, inputStatus in
                input.frameLength = 0
                if file.framePosition < file.length {
                    do { try file.read(into: input) } catch { readError = error }
                }
                guard readError == nil, input.frameLength > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if let readError { throw readError }
            if status == .error { throw ProcessingError.unreadableAudio(file.url.lastPathComponent) }
            ended = status == .endOfStream || output.frameLength == 0
        }
    }
}

/// Has cleaned copies made, one at a time; asking again for one being made waits for it. The work is the `runner`'s: an
/// `oats clean` child for the app, as a crash in the canceller's native code must not end a recording.
public actor AudioCleaner {
    /// Makes the copy for this Mic and System track, or not.
    public typealias Runner = @Sendable (_ mic: URL, _ system: URL) async -> Void
    private let runner: Runner
    private var jobs: [URL: Task<URL?, Never>] = [:]
    private var last: Task<URL?, Never>?

    public init(runner: @escaping Runner) { self.runner = runner }

    /// The cleaned Mic track for these tracks, or nil when there is none to make (or it failed).
    public func clean(_ files: [URL]) async -> URL? {
        guard let pair = CleanAudio.pair(in: files) else { return nil }
        let destination = CleanAudio.url(besides: pair.mic)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        if let job = jobs[destination] { return await job.value }
        guard LocalVQE.Files.installed != nil else { return nil }
        let previous = last
        let job = Task.detached(priority: .utility) { [runner] () -> URL? in
            _ = await previous?.value
            await runner(pair.mic, pair.system)
            return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
        }
        jobs[destination] = job
        last = job
        let result = await job.value
        jobs[destination] = nil
        return result
    }
}
