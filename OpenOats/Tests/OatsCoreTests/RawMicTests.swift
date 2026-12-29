import AVFoundation
@testable import OatsCore
import Testing

private let second = 48_000

/// Every sample of an audio file at its own rate.
private func read(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
    var out: [Float] = []
    // One read can give less than asked for.
    while file.framePosition < file.length {
        try file.read(into: buffer)
        if buffer.frameLength == 0 { break }
        out += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    }
    #expect(out.count == Int(file.length))
    return out
}

private func tone(_ hz: Double, _ level: Float, _ seconds: Double) -> [Float] {
    (0..<Int(seconds * 48_000)).map { level * Float(sin(2 * .pi * hz * Double($0) / 48_000)) }
}

private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 48_000)) }

private func write(_ samples: [Float], to url: URL) throws {
    let file = try AVAudioFile(forWriting: url, settings: TrackAudio.playbackSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: TrackAudio.format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = buffer.frameCapacity
    for i in samples.indices { buffer.floatChannelData![0][i] = samples[i] }
    try file.write(from: buffer)
}

/// How much of a tone is in these samples (its amplitude).
private func amount(_ hz: Double, in x: ArraySlice<Float>) -> Double {
    var re = 0.0, im = 0.0
    for (i, v) in x.enumerated() { re += Double(v) * cos(2 * .pi * hz * Double(i) / 48_000); im += Double(v) * sin(2 * .pi * hz * Double(i) / 48_000) }
    return 2 * (re * re + im * im).squareRoot() / Double(x.count)
}

private final class PassThrough: EchoCanceller {
    var last = [Float](repeating: 0, count: LocalVQE.hop)
    func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) {
        for i in 0..<LocalVQE.hop { out[i] = last[i]; last[i] = mic[i] }
    }
}

@Suite(.serialized) final class RawMicTests: Sendable {
    let ws = Workspace()
    let source = FakeSource()
    let disk = FreeSpace(10_000_000_000)
    deinit { try? FileManager.default.removeItem(at: ws.root) }

    func start(flushInterval: TimeInterval = 2) throws -> Recorder {
        try Recorder.start(store: ws.store, source: source, language: "en", flushInterval: flushInterval,
                           clock: { [source] in source.now }, freeSpace: { [disk] _ in disk.bytes })
    }

    func recording(_ folder: MeetingFolder) -> URL { folder.url.appendingPathComponent(RawMic.recordingName) }

    @Test func isWrittenOnTheTracksTimeLine() throws {
        let recorder = try start()
        source.send(.mic, 100, seconds: 6, at: 0)
        source.sendRaw(0.001, seconds: 1, at: 2)
        source.sendRaw(0.002, seconds: 1, at: 3.02) // jitter
        source.sendRaw(0.003, seconds: 1, at: 5) // a hole
        source.sendRaw(0.004, seconds: 1, at: 5.5) // half of it was heard before
        source.now += 6.5
        let folder = try recorder.stop()
        let raw = try read(recording(folder))
        #expect(raw.count == Int(6.5 * 48_000))
        #expect(raw[..<(2 * second)].allSatisfy { $0 == 0 })
        #expect(raw[(2 * second)..<(3 * second)].allSatisfy { $0 == 0.001 })
        #expect(raw[(3 * second)..<(4 * second)].allSatisfy { $0 == 0.002 })
        #expect(raw[(4 * second)..<(5 * second)].allSatisfy { $0 == 0 })
        #expect(raw[(5 * second)..<(6 * second)].allSatisfy { $0 == 0.003 })
        #expect(raw[(6 * second)...].allSatisfy { $0 == 0.004 })
        // The Mic track is what it always was, and nothing else sees the extra file.
        #expect(try Data(contentsOf: folder.micTrackURL).count == 2 * Int(6.5 * 48_000))
        #expect(Track.allCases.flatMap(folder.trackFiles).count == 2)
    }

    @Test func aPlainMicMakesNoSecondCopy() throws {
        let recorder = try start()
        source.send(.mic, 100, seconds: 1, at: 0)
        #expect(!FileManager.default.fileExists(atPath: recording(try recorder.stop()).path))
    }

    @Test func isCutWithTheTracksAtTheEndOfACall() throws {
        let recorder = try start()
        source.send(.mic, 100, seconds: 10, at: 0)
        source.sendRaw(0.001, seconds: 10, at: 0)
        source.now += 10
        #expect(try read(recording(try recorder.stop(droppingLast: 6))).count == 4 * second)
    }

    @Test func aFailureLeavesTheRecordingAsItWas() throws {
        let recorder = try start()
        // Nothing can be written where this folder is.
        try FileManager.default.createDirectory(at: recording(recorder.folder), withIntermediateDirectories: false)
        source.sendRaw(0.001, seconds: 1, at: 0)
        source.send(.mic, 100, seconds: 2, at: 0)
        source.sendRaw(0.001, seconds: 1, at: 1)
        source.now += 2
        let folder = try recorder.stop()
        #expect(try folder.readStatus().state == .processing)
        #expect(try Data(contentsOf: folder.micTrackURL).count == 4 * second)
    }

    @Test func aDiskThatRunsLowIsLeftToTheTracks() async throws {
        let recorder = try start(flushInterval: 0.02)
        source.sendRaw(0.001, seconds: 1, at: 0)
        disk.bytes = 4_000_000_000
        try await Task.sleep(for: .milliseconds(400))
        source.sendRaw(0.001, seconds: 1, at: 1)
        source.send(.mic, 100, seconds: 2, at: 0)
        source.now += 2
        let folder = try recorder.stop()
        #expect(try read(recording(folder)).count == second)
        #expect(try Data(contentsOf: folder.micTrackURL).count == 4 * second)
    }

    @Test func aRecordingCutOffByACrashStillOpens() async throws {
        let recorder = try start()
        source.sendRaw(0.001, seconds: 1, at: 0)
        let writing = recording(recorder.folder)
        for _ in 0..<200 where ((try? Data(contentsOf: writing).count) ?? 0) < 4 * second { try await Task.sleep(for: .milliseconds(10)) }
        // What a crash leaves behind: no closing of the file, and half a sample at the end.
        let left = ws.root.appendingPathComponent("left.caf")
        try (Data(contentsOf: writing) + Data([1, 2])).write(to: left)
        let raw = try read(left)
        #expect(raw.count == second && raw.allSatisfy { $0 == 0.001 })
        _ = try recorder.stop()
    }

    @Test func isCompressedLiftedAndDeletedWithTheTracks() throws {
        let folder = try ws.store.create()
        let writer = RawMicWriter(folder: folder.url, startTime: 0)
        writer.append(RawMicAudio(samples: tone(440, 0.003, 4), hostTime: 2))
        writer.finish(cutTo: nil)
        try Data(count: 12 * second).write(to: folder.micTrackURL)
        try Processing.finishAudio(folder, keep: true)
        #expect(!FileManager.default.fileExists(atPath: recording(folder).path))
        let kept = folder.url.appendingPathComponent(RawMic.keptName), raw = try read(kept)
        #expect(abs(amount(440, in: raw[(3 * second)..<(5 * second)]) - 0.25) < 0.02)
        #expect(raw[..<(second)].allSatisfy { abs($0) < 0.0001 })
        #expect(folder.playableAudio.map(\.lastPathComponent) == ["mic.m4a"])
        try Processing.finishAudio(folder, keep: false)
        #expect(!FileManager.default.fileExists(atPath: kept.path))
    }

    @Test func aBrokenOneDoesNotStopProcessing() throws {
        let folder = try ws.store.create()
        try Data(count: 2 * second).write(to: folder.micTrackURL)
        try Data("not audio".utf8).write(to: recording(folder))
        try Processing.finishAudio(folder, keep: true)
        #expect(folder.playableAudio.map(\.lastPathComponent) == ["mic.m4a"])
        #expect(FileManager.default.fileExists(atPath: recording(folder).path)) // kept, not lost
    }

    /// The Mic track lost a word (880 Hz, 4–6 s) that the raw mic has, 40 dB down. The raw mic stops at 8 s.
    @Test func theCleanCopyHasTheWordTheMicTrackLost() throws {
        let folder = try ws.store.create().url
        let mic = folder.appendingPathComponent("mic.m4a"), system = folder.appendingPathComponent("system.m4a")
        try write(tone(440, 0.2, 4) + silence(2) + tone(440, 0.2, 2) + tone(660, 0.2, 3), to: mic)
        try write(silence(11), to: system)
        #expect(CleanAudio.raw(mic: mic, system: system) == nil)
        let without = try read(CleanAudio.make(mic: mic, system: system, canceller: PassThrough()))
        let writer = RawMicWriter(folder: folder, startTime: 0)
        writer.append(RawMicAudio(samples: tone(440, 0.002, 4) + tone(880, 0.002, 2) + tone(440, 0.002, 2), hostTime: 0))
        writer.finish(cutTo: nil)
        for kept in [false, true] {
            if kept { RawMic.finish(in: folder, keep: true) }
            let with = try read(CleanAudio.make(mic: mic, system: system, canceller: PassThrough(), to: folder.appendingPathComponent("with-\(kept).m4a")))
            let word = (4 * second + second / 2)..<(5 * second + second / 2)
            #expect(amount(880, in: without[word]) < 0.001)
            #expect(amount(880, in: with[word]) > 0.1)
            // As loud as the Mic track before, and the Mic track itself after the raw mic ends.
            let own = second..<(3 * second), rest = (9 * second)..<(10 * second)
            #expect(abs(20 * log10(amount(440, in: with[own]) / amount(440, in: without[own]))) < 1.5)
            #expect(abs(20 * log10(amount(660, in: with[rest]) / amount(660, in: without[rest]))) < 1.5)
            #expect(abs(with.count - without.count) < 3000)
        }
    }

    @Test func aBrokenRawMicIsLeftOut() throws {
        let folder = try ws.store.create().url
        let mic = folder.appendingPathComponent("mic.m4a"), system = folder.appendingPathComponent("system.m4a")
        try write(tone(440, 0.2, 2), to: mic)
        try write(silence(2), to: system)
        try Data("not audio".utf8).write(to: folder.appendingPathComponent(RawMic.keptName))
        #expect(try read(CleanAudio.make(mic: mic, system: system, canceller: PassThrough())).count > second)
    }
}

@Suite(.serialized) struct EchoCleanerTests {
    @Test func eachCleanerHasItsOwnCopyAndTheDefaultKeepsTheOldOne() {
        #expect(Set(EchoCleaner.allCases.map(\.fileName)).count == 3)
        #expect(EchoCleaner.localVQE13.fileName == "mic-clean-2.m4a")
        #expect(Settings().echoCleaner == .localVQE13)
    }

    @Test func anUnknownCleanerKeepsTheOtherSettings() throws {
        var settings = Settings()
        settings.language = "fr"
        settings.echoCleaner = .google
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(Settings.self, from: data) == settings)
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"google\"}", with: "\"x\"}").replacingOccurrences(of: "\"echoCleaner\":\"google\"", with: "\"echoCleaner\":\"x\"")
        let read = try JSONDecoder().decode(Settings.self, from: Data(newer.utf8))
        #expect(read.language == "fr" && read.echoCleaner == .localVQE13)
    }

    /// The real ones, on a synthetic call: the far side's echo goes, the user's later voice stays and stays in time.
    @Test(arguments: EchoCleaner.allCases.filter(\.installed)) func removesTheEchoAndKeepsTheVoice(_ cleaner: EchoCleaner) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mic = folder.appendingPathComponent("mic.m4a"), system = folder.appendingPathComponent("system.m4a")
        var state: UInt64 = 7, smooth: Float = 0
        let far = (0..<(8 * second)).map { i -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            smooth = 0.6 * smooth + 0.4 * (Float(state >> 40) / Float(1 << 23) - 1)
            return smooth * 0.4 * Float(0.6 + 0.4 * sin(2 * .pi * 4 * Double(i) / 48_000))
        } + silence(4)
        let delay = 2400
        var heard = silence(12)
        for i in delay..<heard.count { heard[i] = far[i - delay] * 0.4 }
        for (i, v) in tone(440, 0.1, 2).enumerated() { heard[9 * second + i] += v }
        try write(heard, to: mic)
        try write(far, to: system)
        let made = try CleanAudio.compare(mic: mic, system: system, in: folder.appendingPathComponent("out"), name: "a", cleaners: [cleaner]) { #expect($1 == nil, "\($0)") }
        let out = try read(made.appendingPathComponent("\(cleaner.rawValue).m4a"))
        let echo = (4 * second)..<(7 * second)
        let power = { (x: ArraySlice<Float>) in 10 * log10(x.reduce(0) { $0 + $1 * $1 } / Float(x.count) + 1e-12) }
        print("\(cleaner.rawValue): echo \(power(heard[echo])) → \(power(out[echo])) dB, voice \(amount(440, in: out[(9 * second + 9600)..<(10 * second)]))")
        #expect(power(out[echo]) < power(heard[echo]) - 15)
        #expect(amount(440, in: out[(9 * second + 9600)..<(10 * second)]) > 0.05)
        #expect(out[(8 * second + 28_800)..<(9 * second - 4800)].allSatisfy { abs($0) < 0.05 })
        // Again: a second folder, nothing written over.
        let again = try CleanAudio.compare(mic: mic, system: system, in: folder.appendingPathComponent("out"), name: "a", cleaners: []) { _, _ in }
        #expect(again.lastPathComponent == "a-2")
    }

    @Test(.enabled(if: EchoCleaner.google.installed)) func googlesOutputIsLateByWhatWeSay() throws {
        let canceller = try WebRTCEchoCanceller()
        let mic = tone(440, 0.1, 2) , none = [Float](repeating: 0, count: 480)
        var out = [Float](repeating: 0, count: 480), all: [Float] = []
        // A burst in the middle, so its start can be found.
        for start in stride(from: 0, to: mic.count - 479, by: 480) {
            let chunk = start >= second ? Array(mic[start..<(start + 480)]) : none
            try canceller.process(mic: chunk, reference: none, out: &out)
            all += out
        }
        let start = try #require(all.firstIndex { abs($0) > 0.02 })
        #expect(abs(start - second - canceller.delay) < 60)
    }
}
