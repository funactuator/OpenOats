import Foundation
import OatsCore
import Testing
import os

@Suite struct HangWatchdogTests {
    private func hangs(blockFor seconds: TimeInterval) async throws -> Int {
        let watched = DispatchQueue(label: "watched"), count = OSAllocatedUnfairLock(initialState: 0)
        let watchdog = HangWatchdog(watching: watched, interval: 0.05, limit: 6) { count.withLock { $0 += 1 } }
        if seconds > 0 { watched.async { Thread.sleep(forTimeInterval: seconds) } }
        watchdog.start()
        try await Task.sleep(for: .seconds(1.2))
        withExtendedLifetime(watchdog) {}
        return count.withLock { $0 }
    }

    @Test func reportsAQueueThatStopsAnsweringOnce() async throws {
        #expect(try await hangs(blockFor: 2) == 1)
    }

    @Test func staysQuietWhileTheQueueAnswers() async throws {
        #expect(try await hangs(blockFor: 0) == 0)
    }
}
