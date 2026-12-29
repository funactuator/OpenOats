import AVFoundation
import Testing
@testable import OatsCore

/// Stands in for the neural canceller: subtracts a known echo and, like it, answers one hop late.
private final class KnownEcho: EchoCanceller {
    var last = [Float](repeating: 0, count: LocalVQE.hop)
    func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) {
        for i in 0..<LocalVQE.hop {
            out[i] = last[i]
            last[i] = mic[i] - 0.5 * reference[i]
        }
    }
}

private final class Failing: EchoCanceller {
    func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) throws { throw LocalVQE.Failure() }
}

private let second = Int(TrackAudio.sampleRate)
/// A second of `TrackAudio.samples`, which come at the model rate.
private let heard = Int(TrackAudio.modelRate)

/// Noise in syllable-like bursts.
private func voice(_ seconds: Int, level: Float, seed: UInt64) -> [Float] {
    var state = seed, smooth: Float = 0
    return (0..<seconds * second).map { i in
        state = state &* 6_364_136_223_846_793_005 &+ 1
        smooth = 0.6 * smooth + 0.4 * (Float(state >> 40) / Float(1 << 23) - 1)
        return smooth * level * Float(0.6 + 0.4 * sin(2 * .pi * 4 * Double(i) / TrackAudio.sampleRate))
    }
}

private func writeM4A(_ samples: [Float], to url: URL) throws {
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: TrackAudio.sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
    ], commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: TrackAudio.format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = buffer.frameCapacity
    for (i, sample) in samples.enumerated() { buffer.floatChannelData![0][i] = sample }
    try file.write(from: buffer)
}

private func decibels(_ x: ArraySlice<Float>) -> Float { 10 * log10(x.reduce(0) { $0 + $1 * $1 } / Float(x.count) + 1e-12) }

/// Far side talks in seconds 0–4 (heard by the Mic as an echo), the user quietly in seconds 5–9.
private func meeting() throws -> (folder: MeetingFolder, mic: URL, system: URL) {
    let folder = try MeetingStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)).create()
    var system = voice(4, level: 0.5, seed: 1)
    system += [Float](repeating: 0, count: 6 * second)
    var mic = system.map { $0 * 0.5 }
    let own = voice(4, level: 0.04, seed: 2)
    for i in own.indices { mic[5 * second + i] += own[i] }
    let micURL = folder.url.appendingPathComponent("mic.m4a"), systemURL = folder.url.appendingPathComponent("system.m4a")
    try writeM4A(mic, to: micURL)
    try writeM4A(system, to: systemURL)
    return (folder, micURL, systemURL)
}

@Suite struct CleanAudioTests {
    @Test func removesEchoRaisesTheUsersVoiceAndLeavesTheTracksAlone() throws {
        let m = try meeting()
        let before = try Data(contentsOf: m.mic)
        let clean = try CleanAudio.make(mic: m.mic, system: m.system, canceller: KnownEcho())
        let input = try TrackAudio.samples(of: m.mic), output = try TrackAudio.samples(of: clean)
        let echo = heard..<3 * heard, own = 6 * heard..<8 * heard
        #expect(decibels(output[echo]) < decibels(input[echo]) - 15)
        #expect(decibels(output[own]) > decibels(input[own]) + 10)
        #expect(output.allSatisfy { abs($0) <= 1 })
        #expect(abs(TrackAudio.duration(of: clean) - TrackAudio.duration(of: m.mic)) < 0.1)
        #expect(try Data(contentsOf: m.mic) == before)
        // Not a track: Processing and the Drive copy don't see it, and Delete takes it with the folder.
        #expect(Track.allCases.flatMap(m.folder.trackFiles).map(\.lastPathComponent).sorted() == ["mic.m4a", "system.m4a"])
    }

    @Test func aFailureLeavesNoCleanedCopy() throws {
        let m = try meeting()
        #expect(throws: (any Error).self) { try CleanAudio.make(mic: m.mic, system: m.system, canceller: Failing()) }
        #expect(!FileManager.default.fileExists(atPath: CleanAudio.url(besides: m.mic).path))
    }

    /// Runs the real canceller when it has been built and `OATS_LOCALVQE_DIR` names it.
    @Test(.enabled(if: EchoCleaner.localVQE13.installed)) func localVQERemovesASyntheticEcho() throws {
        let m = try meeting()
        let clean = try CleanAudio.make(mic: m.mic, system: m.system, canceller: EchoCleaner.localVQE13.canceller())
        let input = try TrackAudio.samples(of: m.mic), output = try TrackAudio.samples(of: clean)
        #expect(decibels(output[heard..<3 * heard]) < decibels(input[heard..<3 * heard]) - 15)
    }

    @Test func aCleanUpThatDiesGivesNoCopyAndHoldsNothingUp() async throws {
        let m = try meeting()
        // Stands in for a child that crashes: it writes nothing.
        let files = EchoCleaner.localVQE13.installed
        let cleaner = AudioCleaner { _, _, _ in }
        #expect(await cleaner.clean([m.mic, m.system], with: .localVQE13) == nil)
        let next = AudioCleaner { mic, _, _ in FileManager.default.createFile(atPath: CleanAudio.url(besides: mic).path, contents: Data()) }
        #expect(await next.clean([m.mic, m.system], with: .localVQE13) == (files ? CleanAudio.url(besides: m.mic) : nil))
    }

    /// The app's child: `oats clean`, over a half-written copy a crashed one left behind.
    @Test(.enabled(if: EchoCleaner.localVQE13.installed && RecordCommandTests.oats != nil)) func theChildCleansAMeeting() throws {
        let m = try meeting()
        let partial = m.folder.url.appendingPathComponent("mic-clean-2.partial.m4a")
        FileManager.default.createFile(atPath: partial.path, contents: Data("half".utf8))
        let process = Process()
        process.executableURL = RecordCommandTests.oats
        process.arguments = ["clean", m.mic.path, m.system.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["OATS_APP_CHILD": "1"]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(abs(TrackAudio.duration(of: CleanAudio.url(besides: m.mic)) - TrackAudio.duration(of: m.mic)) < 0.1)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    /// For measuring on a copy of a Meeting's tracks: `OATS_CLEAN_DIR=<folder with mic.m4a and system.m4a>`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OATS_CLEAN_DIR"] != nil)) func cleansAFolder() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OATS_CLEAN_DIR"]!)
        let mic = folder.appendingPathComponent("mic.m4a"), system = folder.appendingPathComponent("system.m4a")
        let levels = try CleanAudio.levels(mic: mic, system: system)
        print("own \(levels.own ?? .nan) dBFS, gain \(levels.gain) dB")
        let start = Date()
        try CleanAudio.make(mic: mic, system: system, canceller: EchoCleaner.localVQE13.canceller())
        print("cleaned \(TrackAudio.duration(of: mic)) s in \(Date().timeIntervalSince(start)) s")
    }
}
