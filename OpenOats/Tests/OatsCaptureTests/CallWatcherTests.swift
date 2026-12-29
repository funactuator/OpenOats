import Foundation
import OatsCapture
import Testing
import os

/// Reads who uses audio, never audio itself.
@Test func theWatcherKeepsLookingWithNoMicInUse() async throws {
    let samples = OSAllocatedUnfairLock(initialState: 0)
    let watcher = CallWatcher { _, _ in samples.withLock { $0 += 1 } }
    watcher.start()
    try await Task.sleep(for: .seconds(3.5))
    watcher.stop()
    let seen = samples.withLock { $0 }
    #expect(seen >= 3)
    try await Task.sleep(for: .seconds(1.5))
    #expect(samples.withLock { $0 } == seen)
}
