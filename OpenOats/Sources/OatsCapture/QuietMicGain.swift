import Foundation

/// Lifts a mic that a call app's voice processing leaves about 40 dB too quiet for everyone else, for when we can't
/// record through voice processing ourselves. Follows the loudest recent sample, so a mic that isn't quiet after all
/// isn't pushed into distortion.
struct QuietMicGain {
    static let most: Float = 100 // 40 dB
    private static let target: Float = 0.5
    private var loudest: Float = 0
    private(set) var gain: Float = 1

    mutating func apply(to samples: inout [Float], rate: Double, on: Bool) {
        guard on else { return gain = 1 }
        let seconds = Float(Double(samples.count) / rate)
        loudest = max(samples.reduce(0) { max($0, abs($1)) }, loudest * exp(-seconds / 3))
        guard loudest > 0 else { return }
        let wanted = min(Self.most, max(1, Self.target / loudest))
        // Down at once, up by 60 dB a second.
        gain = min(wanted, gain * pow(10, 3 * seconds))
        for i in samples.indices { samples[i] = max(-1, min(1, samples[i] * gain)) }
    }
}
