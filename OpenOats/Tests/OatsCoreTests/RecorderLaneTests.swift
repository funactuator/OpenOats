import Foundation
import OatsCore
import Testing
import os

/// Counts the captures that are on at once, over all sources of a test.
final class CaptureCount: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (on: 0, most: 0, starts: 0))
    func started() { state.withLock { $0.on += 1; $0.starts += 1; $0.most = max($0.most, $0.on) } }
    func stopped() { state.withLock { $0.on -= 1 } }
    var on: Int { state.withLock { $0.on } }
    var most: Int { state.withLock { $0.most } }
    var starts: Int { state.withLock { $0.starts } }
}

/// Core Audio having a slow day: `start` waits for `gate`, then delivers a second of sound.
final class SlowSource: CaptureSource {
    let gate = DispatchSemaphore(value: 0)
    let count: CaptureCount
    let fails: Bool
    private let on = OSAllocatedUnfairLock(initialState: false)
    init(_ count: CaptureCount, fails: Bool = false, open: Bool = false) {
        self.count = count
        self.fails = fails
        if open { gate.signal() }
    }
    func start(_ deliver: @escaping @Sendable (CapturedAudio) -> Void) throws {
        gate.wait()
        if fails { throw CocoaError(.featureUnsupported) }
        on.withLock { $0 = true }
        count.started()
        deliver(CapturedAudio(track: .mic, samples: Array(repeating: 100, count: 48_000), hostTime: ProcessInfo.processInfo.systemUptime))
    }
    func stop() { if on.withLock({ on in defer { on = false }; return on }) { count.stopped() } }
}

@MainActor @Suite final class RecorderLaneTests {
    let ws = Workspace()
    let lane = RecorderLane()
    let count = CaptureCount()
    var log: [String] = []
    var folders: [MeetingFolder] = []
    deinit { try? FileManager.default.removeItem(at: ws.root) }

    func start(_ name: String, _ source: SlowSource, freeSpace: @escaping @Sendable (URL) -> Int64 = { _ in .max },
               flushInterval: TimeInterval = 2, onEvent: @escaping @Sendable (RecorderEvent) -> Void = { _ in }) {
        lane.start({ [store = ws.store] in
            try Recorder.start(store: store, source: source, language: "en", flushInterval: flushInterval, freeSpace: freeSpace, onEvent: onEvent)
        }, then: { result in self.log.append((try? result.get()) == nil ? "\(name) failed" : "\(name) started") })
    }

    func stop(_ name: String) {
        lane.stop { folder, error in
            self.log.append(folder == nil ? "\(name) nothing" : error == nil ? "\(name) stopped" : "\(name) broken")
            if let folder { self.folders.append(folder) }
        }
    }

    func until(_ entries: Int) async throws {
        for _ in 0..<500 where log.count < entries { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Capture is being started: its Meeting is there.
    func underWay() async throws {
        for _ in 0..<500 where ws.store.list().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!ws.store.list().isEmpty)
    }

    @Test func aSlowStartDoesNotHoldUpTheCaller() async throws {
        let source = SlowSource(count), before = Date()
        start("a", source)
        #expect(Date().timeIntervalSince(before) < 0.5)
        #expect(log.isEmpty)
        source.gate.signal()
        try await until(1)
        #expect(log == ["a started"])
        #expect(count.on == 1)
        stop("a")
        try await until(2)
        #expect(count.on == 0)
    }

    @Test func aStopWhileStartingEndsItAndKeepsItsSound() async throws {
        let source = SlowSource(count)
        start("a", source)
        stop("a")
        source.gate.signal()
        try await until(2)
        #expect(log == ["a started", "a stopped"])
        #expect(count.on == 0)
        let folder = try #require(folders.first)
        #expect(try folder.readStatus().state == .processing)
        #expect(try Data(contentsOf: folder.micTrackURL).count >= 96_000)
    }

    @Test func stopAndStartAgainWhileStartingRecordsTheSecondAlone() async throws {
        let first = SlowSource(count)
        start("a", first)
        stop("a")
        start("b", SlowSource(count, open: true))
        first.gate.signal()
        try await until(3)
        #expect(log == ["a started", "a stopped", "b started"])
        #expect(count.on == 1)
        #expect(count.most == 1)
        #expect(lane.close(atMost: 5))
        #expect(count.on == 0)
    }

    @Test func aFailedStartBlocksNothing() async throws {
        start("a", SlowSource(count, fails: true, open: true))
        stop("a")
        start("b", SlowSource(count, open: true))
        try await until(3)
        #expect(log == ["a failed", "a nothing", "b started"])
        #expect(lane.close(atMost: 5))
    }

    @Test func newsOfARecordingNeverOvertakesItsStart() async throws {
        // The disk fills up while capture is still starting: the recording is over before it is there.
        let source = SlowSource(count), lane = lane
        let space = OSAllocatedUnfairLock(initialState: Int64.max)
        start("a", source, freeSpace: { _ in space.withLock { $0 } }, flushInterval: 0.02) { event in
            if case .stopped = event { lane.afterwards { self.log.append("a ended") } }
        }
        try await Task.sleep(for: .milliseconds(100))
        space.withLock { $0 = 0 }
        try await Task.sleep(for: .milliseconds(300))
        source.gate.signal()
        try await until(2)
        #expect(log == ["a started", "a ended"])
        start("b", SlowSource(count, open: true))
        try await until(3)
        #expect(log.last == "b started")
        #expect(count.on == 1)
        #expect(lane.close(atMost: 5))
    }

    @Test func quittingWhileStartingClosesTheRecording() async throws {
        let source = SlowSource(count)
        start("a", source)
        try await underWay()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { source.gate.signal() }
        #expect(lane.close(atMost: 5)) // holds the main thread, as quitting does
        #expect(count.on == 0)
        let folder = try #require(ws.store.list().first)
        #expect(try folder.readStatus().state == .processing)
        start("b", SlowSource(count, open: true))
        #expect(lane.wait(atMost: 5))
        #expect(count.starts == 1)
    }

    @Test func quittingWhileStoppingWaitsForIt() async throws {
        start("a", SlowSource(count, open: true))
        try await until(1)
        stop("a")
        #expect(lane.close(atMost: 5))
        #expect(try #require(ws.store.list().first).readStatus().state == .processing)
    }

    @Test func aStuckStartHoldsUpQuittingOnlyForAWhileAndIsNoticed() async throws {
        let source = SlowSource(count), noticed = OSAllocatedUnfairLock(initialState: 0)
        let watchdog = HangWatchdog(watching: lane.queue, interval: 0.05, limit: 6) { noticed.withLock { $0 += 1 } }
        watchdog.start()
        start("a", source)
        try await underWay()
        let before = Date()
        #expect(!lane.close(atMost: 0.8))
        #expect(Date().timeIntervalSince(before) < 3)
        #expect(noticed.withLock { $0 } == 1)
        source.gate.signal()
        #expect(lane.wait(atMost: 5))
        #expect(count.on == 0)
    }
}
