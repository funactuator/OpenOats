import Foundation
@testable import OatsCapture
import Testing

private func peak(_ x: [Float]) -> Float { x.reduce(0) { max($0, abs($1)) } }

/// Half a second of a tone.
private func tone(_ level: Float) -> [Float] { (0..<24_000).map { level * sin(Float($0) * 0.05) } }

@Test func aMicLeft40dBTooQuietIsLifted() {
    var gain = QuietMicGain(), last: [Float] = []
    for _ in 0..<6 {
        last = tone(0.003)
        gain.apply(to: &last, rate: 48_000, on: true)
    }
    #expect(peak(last) > 0.25 && peak(last) <= 0.51)
}

@Test func aLoudMicIsNotPushedIntoDistortion() {
    var gain = QuietMicGain()
    var quiet = tone(0.003)
    for _ in 0..<4 { quiet = tone(0.003); gain.apply(to: &quiet, rate: 48_000, on: true) }
    var loud = tone(0.4)
    gain.apply(to: &loud, rate: 48_000, on: true)
    #expect(peak(loud) <= 0.51)
}

@Test func aNormalMicIsLeftAlone() {
    var gain = QuietMicGain(), samples = tone(0.003)
    gain.apply(to: &samples, rate: 48_000, on: false)
    #expect(samples == tone(0.003))
}

@Test func callModeIsOnlyForTheDefaultMicAndNotWhereItFailed() {
    #expect(MicCapture.wantsVoiceProcessing(isDefault: true, callProcesses: true, failed: false))
    // Krisp or BlackHole is the default: the built-in mic is recorded plainly, and not rebuilt every 2 s.
    #expect(!MicCapture.wantsVoiceProcessing(isDefault: false, callProcesses: true, failed: false))
    #expect(!MicCapture.wantsVoiceProcessing(isDefault: true, callProcesses: true, failed: true))
    #expect(!MicCapture.wantsVoiceProcessing(isDefault: true, callProcesses: false, failed: false))
}

@Test func aSystemTrackThatNeverStartedIsTriedAgain() {
    func rebuilds(started: Bool = true, worked: Bool = true, silent: Double = 4, output: Bool = true, tries: Int = 0) -> Bool {
        LiveCapture.rebuildsSystem(started: started, hasWorked: worked, silentFor: silent, outputRunning: output, tries: tries)
    }
    #expect(rebuilds(started: false, worked: false, output: false))
    #expect(rebuilds()) // never gave audio in this recording, while something plays
    #expect(!rebuilds(output: false)) // nothing plays
    #expect(!rebuilds(worked: false)) // the permission prompt may be up
    #expect(!rebuilds(silent: 3))
    // Further apart each time.
    #expect(!rebuilds(silent: 7, tries: 1) && rebuilds(silent: 8, tries: 1))
    #expect(!rebuilds(silent: 31, tries: 9) && rebuilds(silent: 32, tries: 9))
}
