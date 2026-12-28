import AVFoundation
import Foundation
import OatsCore
import Testing

@Suite struct PlaybackTests {
    @Test func parsesTranscriptTimestamps() {
        #expect(TrackAudio.seconds(timestamp: "00:00:00") == 0)
        #expect(TrackAudio.seconds(timestamp: "01:02:03") == 3723)
        #expect(TrackAudio.seconds(timestamp: "02:03") == nil)
        #expect(TrackAudio.seconds(timestamp: "aa:00:00") == nil)
    }

    @Test func compositionPlaysBothTracksFromTheStart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try [("mic", 2.0, 440.0), ("system", 3.0, 660.0)].map { name, seconds, hz in
            let pcm = dir.appendingPathComponent("\(name).pcm")
            let samples = (0..<Int(seconds * TrackAudio.sampleRate)).map { Int16(8000 * sin(2 * .pi * hz * Double($0) / TrackAudio.sampleRate)) }
            try samples.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: pcm)
            let m4a = dir.appendingPathComponent("\(name).m4a")
            try TrackAudio.compress(pcm, to: m4a)
            return m4a
        }

        let composition = try await TrackAudio.composition(of: urls)
        #expect(composition.tracks(withMediaType: .audio).count == 2)
        #expect(composition.tracks.allSatisfy { $0.timeRange.start == .zero })
        #expect(abs(composition.duration.seconds - 3) < 0.15)
    }
}
