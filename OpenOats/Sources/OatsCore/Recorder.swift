import Foundation
import os

/// A Meeting's audio tracks: the Mic track and System track the Recorder writes, or one mixed track from an import.
public enum Track: String, Sendable, CaseIterable { case mic, system, mixed }

/// 16 kHz mono audio from one track. `hostTime` is when the first sample was captured, in seconds on the
/// Recorder's clock (default `ProcessInfo.systemUptime`, i.e. mach host time).
public struct CapturedAudio: Sendable {
    public var track: Track
    public var samples: [Int16]
    public var hostTime: TimeInterval

    public init(track: Track, samples: [Int16], hostTime: TimeInterval) {
        self.track = track
        self.samples = samples
        self.hostTime = hostTime
    }

    public init(track: Track, floats: [Float], hostTime: TimeInterval) {
        self.init(track: track, samples: floats.map { Int16(max(-1, min(1, $0)) * 32767) }, hostTime: hostTime)
    }
}

/// Mic and system capture. Gaps and device changes show up as jumps in `hostTime`; the Recorder writes silence over them.
public protocol CaptureSource: Sendable {
    /// `deliver` may be called on any thread.
    func start(_ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws
    func stop()
    /// Called before `start`: where the raw mic goes while the Mic track is a processed one. Any thread.
    func onRawMic(_ deliver: @escaping @Sendable (RawMicAudio) -> Void)
}

extension CaptureSource {
    public func onRawMic(_ deliver: @escaping @Sendable (RawMicAudio) -> Void) {}
}

public enum RecorderEvent: Sendable {
    /// Free disk space fell below 500 MB (sent once).
    case lowDisk(freeBytes: Int64)
    /// The Recorder stopped by itself (disk almost full, or a write failed); the Meeting is ready to queue.
    case stopped(MeetingFolder, reason: String)
}

public enum RecorderError: LocalizedError {
    case notEnoughDisk(freeBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case let .notEnoughDisk(free):
            "Not enough disk space to record (\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free, 1 GB needed)."
        }
    }
}

/// Writes a Meeting's tracks as raw PCM (`mic.pcm`, `system.pcm`), appended as audio arrives and synced to disk every
/// `flushInterval` seconds, so an abrupt end loses at most that much audio (ADR 0004).
public final class Recorder: @unchecked Sendable {
    public static let startMinimum: Int64 = 1_000_000_000
    public static let warnBelow: Int64 = 500_000_000
    public static let stopBelow: Int64 = 200_000_000
    /// Below this the raw mic (0.7 GB an hour) is given up, so it never ends a recording early: hours of tracks still fit.
    static let rawMicNeeds: Int64 = 5_000_000_000
    /// Timestamp jitter tolerated before writing silence (gap) or dropping overlap: 100 ms.
    static let slack = Int(TrackAudio.sampleRate / 10)

    public let folder: MeetingFolder
    private let source: any CaptureSource
    private let clock: @Sendable () -> TimeInterval
    private let freeSpace: @Sendable (URL) -> Int64
    private let onEvent: @Sendable (RecorderEvent) -> Void
    private let queue = DispatchQueue(label: "openoats.recorder", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var startTime: TimeInterval = 0
    private var writers: [Track: Writer] = [:]
    private var rawMic: RawMicWriter?
    private var lock: MeetingLock?
    /// Written on the recorder queue, read by the level meters without waiting on it.
    private let trackLevels = OSAllocatedUnfairLock(initialState: [Track: Float]())
    /// When the System track last held sound; the start of the recording until it does.
    private let systemSound = OSAllocatedUnfairLock(initialState: Date())
    /// When each track last held anything but zeros; the start of the recording until it does.
    private let nonzeroAt = OSAllocatedUnfairLock(initialState: [Track: Date]())
    private let began = Date()
    private let writtenAt = OSAllocatedUnfairLock(initialState: Date())
    /// Samples of the System track up to the end of its last sound.
    private var systemSoundEnd = 0
    /// A sample at or above this (-60 dBFS) is sound, not a codec's noise floor.
    static let soundPeak: UInt16 = 32
    private var warned = false
    /// Free-space answers in a row below `warnBelow` and `stopBelow`. macOS now and then says 0 for a disk with room.
    private var lowAnswers = 0, fullAnswers = 0, scarceAnswers = 0
    static let answersNeeded = 3
    private var finished = false

    private struct Writer {
        let handle: FileHandle
        var written = 0
        var pending: [Int16] = []
        var position: Int { written + pending.count }
    }

    /// Creates a Meeting in state `recording` and starts capturing into it. If capture can't start, the new Meeting
    /// folder is removed again.
    public static func start(
        store: MeetingStore, source: any CaptureSource, language: String?, flushInterval: TimeInterval = 2,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        freeSpace: @escaping @Sendable (URL) -> Int64 = Recorder.freeSpace,
        onEvent: @escaping @Sendable (RecorderEvent) -> Void = { _ in }
    ) throws -> Recorder {
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        let free = freeSpace(store.root)
        guard free >= startMinimum else { throw RecorderError.notEnoughDisk(freeBytes: free) }
        let folder = try store.create(language: language)
        do {
            let recorder = try Recorder(folder: folder, source: source, clock: clock, freeSpace: freeSpace, onEvent: onEvent)
            try recorder.begin(flushInterval: flushInterval)
            return recorder
        } catch {
            try? FileManager.default.removeItem(at: folder.url)
            throw error
        }
    }

    private init(folder: MeetingFolder, source: any CaptureSource, clock: @escaping @Sendable () -> TimeInterval,
                 freeSpace: @escaping @Sendable (URL) -> Int64, onEvent: @escaping @Sendable (RecorderEvent) -> Void) throws {
        self.folder = folder
        self.source = source
        self.clock = clock
        self.freeSpace = freeSpace
        self.onEvent = onEvent
        lock = try folder.lock()
        for (track, url) in [(Track.mic, folder.micTrackURL), (.system, folder.systemTrackURL)] {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            writers[track] = Writer(handle: try FileHandle(forWritingTo: url))
        }
    }

    private func begin(flushInterval: TimeInterval) throws {
        startTime = clock()
        let rawMic = RawMicWriter(folder: folder.url, startTime: startTime)
        self.rawMic = rawMic
        source.onRawMic { rawMic.append($0) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + flushInterval, repeating: flushInterval)
        timer.setEventHandler { [weak self] in self?.flush() }
        self.timer = timer
        timer.resume()
        do {
            try source.start { [weak self] chunk in self?.queue.async { self?.append(chunk) } }
        } catch {
            source.stop()
            queue.sync {
                finished = true
                timer.cancel()
                writers.values.forEach { try? $0.handle.close() }
                lock = nil
            }
            throw error
        }
    }

    /// Current RMS level per track, 0…1, for the level meters.
    public var levels: [Track: Float] { trackLevels.withLock { $0 } }

    /// When the Mac last played something, for telling a Call that only let go of the mic from one that is over.
    public var systemSoundAt: Date { systemSound.withLock { $0 } }

    /// Seconds since audio last arrived and was written, whichever track.
    public var idle: TimeInterval { Date().timeIntervalSince(writtenAt.withLock { $0 }) }

    /// How long each track has held only exact zeros, or nothing at all, in seconds.
    public var silence: [Track: TimeInterval] {
        let last = nonzeroAt.withLock { $0 }
        return Dictionary(uniqueKeysWithValues: [Track.mic, .system].map { ($0, Date().timeIntervalSince(last[$0] ?? began)) })
    }

    /// Stops capture, writes what's left, and moves the Meeting to `processing` (queue it next).
    /// `droppingLast` cuts that many seconds off the end of both tracks: the wait that confirms a Call is over. It cuts
    /// less when the System track still has sound there, which may be the Call.
    @discardableResult
    public func stop(droppingLast tail: TimeInterval = 0) throws -> MeetingFolder {
        source.stop()
        var cutTo: Int?
        // After the tracks are safe, whether or not that went well.
        defer { rawMic?.finish(cutTo: cutTo) }
        try queue.sync {
            guard !finished else { return }
            try padStoppedTracks()
            let dropped = tail > 0 ? try drop(tail) : 0
            if dropped > 0 { cutTo = writers.values.map(\.written).max() }
            try finish(droppedTail: dropped)
        }
        return folder
    }

    /// A track that stopped delivering before Stop (a mic gone silent) ends with silence, like a gap, so the tracks end
    /// together. One that never delivered stays empty. Written 10 s at a time, so a long silence stays small in memory.
    private func padStoppedTracks() throws {
        try write()
        let end = Int(((clock() - startTime) * TrackAudio.sampleRate).rounded())
        let chunk = 10 * Int(TrackAudio.sampleRate), zeros = Data(count: 2 * chunk)
        for (track, var writer) in writers where writer.written > 0 && writer.written < end {
            while writer.written < end {
                let count = min(chunk, end - writer.written)
                try writer.handle.write(contentsOf: zeros.prefix(2 * count))
                writer.written += count
            }
            writers[track] = writer
        }
    }

    /// Returns the seconds cut; nothing is cut from a recording that isn't longer than `tail`, nor up to 2 s after the
    /// last sound on the System track.
    private func drop(_ tail: TimeInterval) throws -> TimeInterval {
        let end = Int(((clock() - startTime) * TrackAudio.sampleRate).rounded())
        var keep = end - Int((tail * TrackAudio.sampleRate).rounded())
        guard keep > 0 else { return 0 }
        if systemSoundEnd > 0 { keep = max(keep, systemSoundEnd + 2 * Int(TrackAudio.sampleRate)) }
        guard keep < end else { return 0 }
        for (track, var writer) in writers where writer.written > keep {
            try writer.handle.truncate(atOffset: UInt64(2 * keep))
            writer.written = keep
            writers[track] = writer
        }
        return Double(end - keep) / TrackAudio.sampleRate
    }

    private func append(_ chunk: CapturedAudio) {
        guard !finished, var writer = writers[chunk.track] else { return }
        let offset = Int(((chunk.hostTime - startTime) * TrackAudio.sampleRate).rounded())
        var samples = chunk.samples[...]
        if offset > writer.position + Self.slack {
            writer.pending += repeatElement(0, count: offset - writer.position)
        } else if offset < writer.position - Self.slack {
            samples = samples.dropFirst(writer.position - offset)
        }
        writer.pending += samples
        writers[chunk.track] = writer
        if chunk.track == .system, chunk.samples.contains(where: { $0.magnitude >= Self.soundPeak }) {
            systemSoundEnd = writer.position
            systemSound.withLock { $0 = Date() }
        }
        if chunk.samples.contains(where: { $0 != 0 }) { nonzeroAt.withLock { $0[chunk.track] = Date() } }
        let squares = chunk.samples.reduce(Float(0)) { $0 + Float($1) * Float($1) }
        let level = min(1, (squares / Float(max(1, chunk.samples.count))).squareRoot() / 32768 * 25)
        trackLevels.withLock { $0[chunk.track] = level }
        // A failed write keeps its samples pending; the next flush retries it and stops the recording if it fails again.
        if (try? write()) != nil { writtenAt.withLock { $0 = Date() } }
    }

    private func flush() {
        guard !finished else { return }
        let free = freeSpace(folder.url)
        do {
            try sync()
            fullAnswers = free < Self.stopBelow ? fullAnswers + 1 : 0
            lowAnswers = free < Self.warnBelow ? lowAnswers + 1 : 0
            scarceAnswers = free < Self.rawMicNeeds ? scarceAnswers + 1 : 0
            if scarceAnswers == Self.answersNeeded { rawMic?.abandon() }
            if fullAnswers >= Self.answersNeeded {
                try finish()
                stopped("Recording stopped: the disk is almost full.")
            } else if lowAnswers >= Self.answersNeeded, !warned {
                warned = true
                onEvent(.lowDisk(freeBytes: free))
            }
        } catch {
            try? finish()
            stopped("Recording stopped: \(error.localizedDescription)")
        }
    }

    /// The recording ended by itself: lets go of the mic and the Mac's sound, then says so, so whatever starts next
    /// finds them free. Off the recorder queue, which capture may be waiting for.
    private func stopped(_ reason: String) {
        DispatchQueue.global(qos: .userInitiated).async { [source, onEvent, folder, rawMic] in
            source.stop()
            rawMic?.finish(cutTo: nil)
            onEvent(.stopped(folder, reason: reason))
        }
    }

    /// Titles the Meeting while it records, so the name survives a crash. A title it already has stays.
    public func name(_ title: String) {
        queue.async { [self] in
            guard !finished else { return }
            _ = try? folder.updateStatus { $0.title = $0.title ?? title }
        }
    }

    /// Keeps the name made of the people in the call, which may still grow.
    public func people(_ name: String) {
        queue.async { [self] in
            guard !finished else { return }
            _ = try? folder.updateStatus { $0.people = name }
        }
    }

    /// Appends pending samples to the track files, where other processes can read them at once.
    private func write() throws {
        for (track, var writer) in writers where !writer.pending.isEmpty {
            try writer.pending.withUnsafeBufferPointer { try writer.handle.write(contentsOf: Data(buffer: $0)) }
            writer.written += writer.pending.count
            writer.pending.removeAll(keepingCapacity: true)
            writers[track] = writer
        }
    }

    /// Writes what's pending and syncs the track files to disk, so they survive power loss.
    private func sync() throws {
        try write()
        try writers.values.forEach { try $0.handle.synchronize() }
    }

    private func finish(droppedTail: TimeInterval = 0) throws {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        defer {
            writers.values.forEach { try? $0.handle.close() }
            lock = nil
        }
        try sync()
        try folder.updateStatus {
            $0.state = .processing
            $0.endedAt = Date().addingTimeInterval(-droppedTail)
        }
    }

    /// Free space on the volume holding `url`: for important data, which counts what macOS would clear, or the plain
    /// number when that is higher (the first one is 0 on some volumes that have room).
    public static func freeSpace(_ url: URL) -> Int64 {
        let fresh = URL(fileURLWithPath: url.path) // a URL keeps the answers it got before
        let values = try? fresh.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let answers = [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)]
        return answers.compactMap(\.self).max() ?? .max
    }
}

/// A Meeting found in `recording` on launch and closed by `recoverInterruptedMeetings()`.
public struct RecoveredMeeting: Sendable, Equatable {
    public var folder: MeetingFolder
    public var startedAt: Date
    public var duration: TimeInterval

    /// Notification text, e.g. "Recovered your 10:02 meeting, 1h 12m".
    public var message: String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = duration < 60 ? [.second] : [.hour, .minute]
        return "Recovered your \(startedAt.formatted(date: .omitted, time: .shortened)) meeting, \(f.string(from: duration) ?? "")"
    }
}

extension MeetingStore {
    /// On launch, before `ProcessingQueue.resumePending()`: closes Meetings left in `recording` at their last written
    /// sample, marks them Interrupted and moves them to `processing`. Skips Meetings another process is still recording.
    public func recoverInterruptedMeetings() -> [RecoveredMeeting] {
        list().compactMap { folder in
            guard let status = try? folder.readStatus(), status.state == .recording, let lock = try? folder.lock() else { return nil }
            defer { withExtendedLifetime(lock) {} }
            var duration: TimeInterval = 0
            for url in [folder.micTrackURL, folder.systemTrackURL] {
                guard let handle = try? FileHandle(forWritingTo: url) else { continue }
                if let size = try? handle.seekToEnd(), size % 2 == 1 { try? handle.truncate(atOffset: size - 1) }
                try? handle.close()
                duration = max(duration, TrackAudio.duration(of: url))
            }
            let updated = try? folder.updateStatus {
                $0.state = .processing
                $0.interrupted = true
                $0.endedAt = $0.startedAt.addingTimeInterval(duration)
            }
            return updated.map { RecoveredMeeting(folder: folder, startedAt: $0.startedAt, duration: duration) }
        }
    }
}
