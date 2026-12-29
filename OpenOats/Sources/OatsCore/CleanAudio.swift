import AVFoundation

/// The playback copy of a Meeting's Mic track: the far side's echo removed and the user's voice levelled with the
/// System track. Made from the raw mic where there is one. The tracks themselves are only read. It isn't named like a track, so Processing and the Drive copy
/// leave it alone, and Delete removes it with the folder.
public enum CleanAudio {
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

    public static func url(besides mic: URL, cleaner: EchoCleaner = .localVQE13) -> URL {
        mic.deletingLastPathComponent().appendingPathComponent(cleaner.fileName)
    }

    /// Seconds a clean-up of a Meeting this long may take: far more than it needs, also on a busy Mac. One that is
    /// ended leaves its `.partial` files; the next try writes over them, and they go with the Meeting.
    public static func timeLimit(for duration: TimeInterval) -> TimeInterval { 600 + 3 * duration }

    /// Writes the cleaned copy next to the tracks, or to `copy`, and returns it; an existing one is returned as is. It appears
    /// only when complete. Memory use doesn't grow with the Meeting's length beyond one flag per 20 ms.
    @discardableResult
    public static func make(mic: URL, system: URL, canceller: any EchoCanceller, cleaner: EchoCleaner = .localVQE13,
                            to copy: URL? = nil) throws -> URL {
        let destination = copy ?? url(besides: mic, cleaner: cleaner)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        let partial = destination.deletingPathExtension().appendingPathExtension("partial.m4a")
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

    /// The raw mic for a clean-up: how much to lift it, and in which 20 ms blocks there is one.
    struct Raw {
        var url: URL
        var lift: Float
        var present: [Bool]
    }

    /// nil without a raw mic, or when it holds nothing or can't be read: then the Mic track is all there is. It is lifted
    /// by one steady amount (a moving one would spoil the echo removal), to where the user sounds as loud as on the Mic
    /// track, so going from one to the other isn't heard.
    static func raw(mic: URL, system: URL) -> Raw? {
        guard let url = RawMic.url(besides: mic), let reader = try? Reader(url, TrackAudio.modelFormat),
              let micReader = try? Reader(mic, TrackAudio.modelFormat),
              let systemReader = try? Reader(system, TrackAudio.modelFormat) else { return nil }
        var power: [Float] = [], peaks: [Float] = [], micPower: [Float] = [], far: [Bool] = []
        var r = [Float](repeating: 0, count: block), m = r, s = r
        do {
            while try micReader.read(into: &m) > 0 {
                _ = try reader.read(into: &r)
                _ = try systemReader.read(into: &s)
                power.append(meanSquare(r))
                peaks.append(r.reduce(0) { max($0, abs($1)) })
                micPower.append(meanSquare(m))
                far.append(meanSquare(s) > decibels(-55))
            }
        } catch { return nil }
        guard let steady = RawMic.steadyLift(peaks: peaks) else { return nil }
        // Even a silent room is well above this once lifted; a hole is zeros.
        let present = power.map { $0 * steady * steady > decibels(-80) }
        guard present.contains(true) else { return nil }
        let farNear = near(far)
        let alone = power.indices.filter { present[$0] && !farNear[$0] && micPower[$0] > decibels(-50) }
        var lift = steady
        if let own = activeLevel(alone.map { micPower[$0] }), let quiet = activeLevel(alone.map { power[$0] }) {
            lift = min(steady * 3, max(steady / 4, pow(10, (own - quiet) / 20)))
        }
        return Raw(url: url, lift: lift, present: present)
    }

    /// Widens each stretch by 0.3 s on both sides.
    private static func near(_ far: [Bool]) -> [Bool] {
        var farNear = [Bool](repeating: false, count: far.count)
        for i in far.indices where far[i] {
            for j in max(0, i - 15)...min(far.count - 1, i + 15) { farNear[j] = true }
        }
        return farNear
    }

    static func levels(mic: URL, system: URL, raw: Raw? = nil) throws -> Levels {
        var far: [Bool] = [], micPower: [Float] = [], systemPower: [Float] = []
        let micReader = try MicReader(mic, raw, TrackAudio.modelFormat), systemReader = try Reader(system, TrackAudio.modelFormat)
        var m = [Float](repeating: 0, count: block), s = m
        while try micReader.read(into: &m) > 0 {
            _ = try systemReader.read(into: &s)
            let power = meanSquare(s)
            micPower.append(meanSquare(m))
            far.append(power > decibels(-55))
            if power > decibels(-50) { systemPower.append(power) }
        }
        let farNear = near(far)
        let own = activeLevel(far.indices.filter { !farNear[$0] && micPower[$0] > decibels(-50) }.map { micPower[$0] })
        let target = min(-16, max(-24, activeLevel(systemPower) ?? -20))
        return Levels(farNear: farNear, own: own, gain: own.map { min(24, max(0, target - $0)) } ?? 0)
    }

    /// The canceller's output for the whole Meeting, at its own rate, lined up with the Mic.
    private static func cancel(mic: URL, raw: Raw?, system: URL, to destination: URL, canceller: any EchoCanceller) throws {
        let format = canceller.rate == TrackAudio.sampleRate ? TrackAudio.format : TrackAudio.modelFormat
        let file = try AVAudioFile(forWriting: destination, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let hop = canceller.hop
        let micReader = try MicReader(mic, raw, format), systemReader = try Reader(system, format)
        var m = [Float](repeating: 0, count: hop), s = m, out = m
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(hop))!
        // What came in and hasn't been written; the output starts with `delay` samples that belong to nothing.
        var remaining = 0, late = canceller.delay
        while true {
            let count = try micReader.read(into: &m)
            _ = try systemReader.read(into: &s)
            remaining += count
            if remaining == 0 { break }
            try canceller.process(mic: m, reference: s, out: &out)
            let skip = min(late, hop)
            late -= skip
            let n = min(hop - skip, remaining)
            if n == 0 { continue }
            buffer.frameLength = AVAudioFrameCount(n)
            for i in 0..<n { buffer.floatChannelData![0][i] = out[skip + i] }
            try file.write(from: buffer)
            remaining -= n
        }
    }

    private static func write(mic: URL, system: URL, to destination: URL, canceller: any EchoCanceller) throws {
        let raw = raw(mic: mic, system: system)
        let levels = try levels(mic: mic, system: system, raw: raw)
        let cancelled = destination.deletingPathExtension().appendingPathExtension("echo-cancelled.caf")
        defer { try? FileManager.default.removeItem(at: cancelled) }
        try cancel(mic: mic, raw: raw, system: system, to: cancelled, canceller: canceller)

        let file = try AVAudioFile(forWriting: destination, settings: TrackAudio.playbackSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let hop = LocalVQE.hop * ratio
        let micReader = try MicReader(mic, raw, TrackAudio.format), cleanReader = try Reader(cancelled, TrackAudio.format)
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

    /// The Mic track, with the raw mic in its place where there is one, faded over 10 ms.
    private final class MicReader {
        private let mic: Reader, raw: Reader?
        private let use: Raw?
        private let blockSize: Int
        private let step: Float
        private var buffer: [Float] = []
        private var weight: Float = 0
        private var position = 0

        init(_ mic: URL, _ raw: Raw?, _ format: AVAudioFormat) throws {
            self.mic = try Reader(mic, format)
            self.raw = try raw.map { try Reader($0.url, format) }
            use = raw
            blockSize = Int(format.sampleRate / 50)
            step = Float(100 / format.sampleRate)
        }

        /// The number of samples that came from the Mic track.
        func read(into out: inout [Float]) throws -> Int {
            let count = try mic.read(into: &out)
            guard let raw, let use else { return count }
            if buffer.count != out.count { buffer = [Float](repeating: 0, count: out.count) }
            _ = try raw.read(into: &buffer)
            for i in 0..<count {
                let b = (position + i) / blockSize
                weight = b < use.present.count && use.present[b] ? min(1, weight + step) : max(0, weight - step)
                out[i] = out[i] * (1 - weight) + buffer[i] * use.lift * weight
            }
            position += count
            return count
        }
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
    public typealias Runner = @Sendable (_ mic: URL, _ system: URL, _ cleaner: EchoCleaner) async -> Void
    private let runner: Runner
    private var jobs: [URL: Task<URL?, Never>] = [:]
    private var last: Task<URL?, Never>?

    public init(runner: @escaping Runner) { self.runner = runner }

    /// The cleaned Mic track for these tracks, or nil when there is none to make (or it failed).
    public func clean(_ files: [URL], with cleaner: EchoCleaner) async -> URL? {
        guard let pair = CleanAudio.pair(in: files) else { return nil }
        let destination = CleanAudio.url(besides: pair.mic, cleaner: cleaner)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        if let job = jobs[destination] { return await job.value }
        guard cleaner.installed else { return nil }
        let previous = last
        let job = Task.detached(priority: .utility) { [runner] () -> URL? in
            _ = await previous?.value
            await runner(pair.mic, pair.system, cleaner)
            return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
        }
        jobs[destination] = job
        last = job
        let result = await job.value
        jobs[destination] = nil
        return result
    }
}

extension CleanAudio {
    /// Makes a copy with every cleaner in a new folder under `root`, and returns the folder. One that fails is left out.
    public static func compare(mic: URL, system: URL, in root: URL, name: String,
                               cleaners: [EchoCleaner] = EchoCleaner.allCases, progress: (EchoCleaner, (any Error)?) -> Void) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var folder = root.appendingPathComponent(name), n = 2
        while fm.fileExists(atPath: folder.path) {
            folder = root.appendingPathComponent("\(name)-\(n)")
            n += 1
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for cleaner in cleaners {
            do {
                try make(mic: mic, system: system, canceller: cleaner.canceller(), to: folder.appendingPathComponent("\(cleaner.rawValue).m4a"))
                progress(cleaner, nil)
            } catch { progress(cleaner, error) }
        }
        return folder
    }
}
