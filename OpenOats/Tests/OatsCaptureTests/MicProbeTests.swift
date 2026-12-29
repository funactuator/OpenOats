import CoreAudio
import Foundation
import Testing
@testable import OatsCapture
import OatsCore

/// Run by hand during a call: `MICPROBE=1 swift test --filter MicProbe` prints what the Mic delivers each second.
@Suite struct MicProbe {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MICPROBE"] != nil)) func probe() throws {
        let queue = DispatchQueue(label: "probe")
        let mic = MicCapture(queue: queue)
        final class Box: @unchecked Sendable { let lock = NSLock(); var n = 0; var peak: Int16 = 0 }
        let box = Box()
        let device = try #require(AudioDevices.defaultInput)
        print("call processes mic:", AudioDevices.callProcessesMic(device))
        let deliver: @Sendable (CapturedAudio) -> Void = { chunk in
            box.lock.lock(); box.n += chunk.samples.count
            box.peak = max(box.peak, chunk.samples.map { $0 == .min ? .max : abs($0) }.max() ?? 0); box.lock.unlock()
        }
        try queue.sync { try mic.start(device: device, deliver) }
        for i in 1...24 {
            Thread.sleep(forTimeInterval: 1)
            box.lock.lock(); let n = box.n, p = box.peak; box.n = 0; box.peak = 0; box.lock.unlock()
            queue.sync { print("sec", i, "samples", n, "dB", Int(20 * log10(Double(max(p, 1)) / 32767)), "rebound", mic.isRebound, "misses", mic.missesVoiceProcessing)
                // What the LiveCapture watchdog does.
                if mic.missesVoiceProcessing || mic.isRebound { do { try mic.start(device: device, deliver); print("rebuilt") } catch { print("rebuild failed", error) } }
            }
        }
        queue.sync { mic.stop() }
    }
}
