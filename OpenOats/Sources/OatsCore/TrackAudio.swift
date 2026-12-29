import AVFoundation

/// Reading and compressing track audio. `.pcm` files are raw mono Int16 at `sampleRate` (Recorder output).
public enum TrackAudio {
    /// The rate Tracks are captured and kept at, so they sound good when played.
    public static let sampleRate = 48_000.0
    /// The rate transcription backends and the echo canceller take.
    public static let modelRate = 16_000.0
    static let format = monoFormat(sampleRate)
    static let modelFormat = monoFormat(modelRate)

    private static func monoFormat(_ rate: Double) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    }

    /// Length of a track in seconds.
    public static func duration(of url: URL) -> TimeInterval {
        if url.pathExtension == "pcm" {
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return Double(bytes / 2) / sampleRate
        }
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// All tracks laid over each other from time zero, so Mic and System play together.
    public static func composition(of urls: [URL]) async throws -> sending AVMutableComposition {
        let composition = AVMutableComposition()
        for url in urls {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            for source in try await asset.loadTracks(withMediaType: .audio) {
                let range = try await source.load(.timeRange)
                let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try track?.insertTimeRange(range, of: source, at: .zero)
            }
        }
        guard !composition.tracks.isEmpty else { throw ProcessingError.noTracks }
        return composition
    }

    /// A Transcript timestamp (`HH:MM:SS`) as seconds from the start of the tracks.
    public static func seconds(timestamp: String) -> TimeInterval? {
        let parts = timestamp.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let h = parts[0], let m = parts[1], let s = parts[2] else { return nil }
        return TimeInterval(h * 3600 + m * 60 + s)
    }

    /// The whole track as `modelRate` mono Float samples, for backends that take samples.
    public static func samples(of url: URL) throws -> [Float] {
        var out: [Float] = []
        try forEachChunk(of: url, as: modelFormat) { buffer in
            out.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        return out
    }

    /// Writes the track as mono AAC `.m4a` at `sampleRate`.
    public static func compress(_ url: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        let file = try AVAudioFile(forWriting: destination, settings: playbackSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try forEachChunk(of: url, as: format) { try file.write(from: $0) }
    }

    static let playbackSettings: [String: any Sendable] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000,
    ]

    /// Streams the track in mono Float buffers of the given format.
    static func forEachChunk(of url: URL, as target: AVAudioFormat, _ body: (AVAudioPCMBuffer) throws -> Void) throws {
        let chunk: AVAudioFrameCount = 160_000
        let source: AVAudioFormat
        let read: (AVAudioPCMBuffer) throws -> Void
        if url.pathExtension == "pcm" {
            let handle = try FileHandle(forReadingFrom: url)
            source = format
            read = { buffer in
                guard let data = try handle.read(upToCount: Int(chunk) * 2), data.count >= 2 else { buffer.frameLength = 0; return }
                buffer.frameLength = AVAudioFrameCount(data.count / 2)
                let dst = buffer.floatChannelData![0]
                data.withUnsafeBytes { raw in
                    for i in 0..<Int(buffer.frameLength) {
                        dst[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                    }
                }
            }
        } else {
            let file = try AVAudioFile(forReading: url)
            source = file.processingFormat
            read = { buffer in
                buffer.frameLength = 0
                if file.framePosition < file.length { try file.read(into: buffer, frameCount: chunk) }
            }
        }
        guard let converter = AVAudioConverter(from: source, to: target) else {
            throw ProcessingError.unreadableAudio(url.lastPathComponent)
        }
        let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk)!
        var finished = false
        while !finished {
            try autoreleasepool {
                let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunk)!
                nonisolated(unsafe) var readError: Error?
                let status = converter.convert(to: output, error: nil) { _, inputStatus in
                    do { try read(input) } catch { readError = error }
                    guard readError == nil, input.frameLength > 0 else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    inputStatus.pointee = .haveData
                    return input
                }
                if let readError { throw readError }
                if status == .error { throw ProcessingError.unreadableAudio(url.lastPathComponent) }
                if output.frameLength > 0 { try body(output) }
                finished = status == .endOfStream || (status == .inputRanDry && output.frameLength == 0)
            }
        }
    }
}
