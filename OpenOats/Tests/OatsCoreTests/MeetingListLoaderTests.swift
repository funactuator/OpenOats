import Foundation
@testable import OatsCore
import Testing

/// The Meetings list refresh path: one background scan at a time, a burst of app-model publishes becomes one
/// scan, and a selection-only publish (or another change that can't move the list) scans nothing.
@MainActor
@Suite final class MeetingListLoaderTests {
    final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var _scans = 0
        private var _scanOnMain: [Bool] = []
        private var _firstStarted = false
        var scans: Int {
            get { lock.withLock { _scans } }
            set { lock.withLock { _scans = newValue } }
        }
        var scanOnMain: [Bool] {
            get { lock.withLock { _scanOnMain } }
            set { lock.withLock { _scanOnMain = newValue } }
        }
        var firstStarted: Bool {
            get { lock.withLock { _firstStarted } }
            set { lock.withLock { _firstStarted = newValue } }
        }
        var applied: [[String]] = []
        var appliedOnMain: [Bool] = []
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    @Test func refreshScansOffMainAndAppliesOnMain() async throws {
        let loader = MeetingListLoader()
        let probe = Probe()
        loader.didApply = { fresh in
            probe.applied.append(fresh.map(\.id))
            probe.appliedOnMain.append(Thread.isMainThread)
        }
        loader.refresh(.init()) {
            probe.scanOnMain.append(Thread.isMainThread)
            return [makeEntry("a")]
        }
        try await waitUntil { probe.applied.count == 1 }
        #expect(probe.scanOnMain == [false], "the folder scan must not run on the main thread")
        #expect(probe.appliedOnMain == [true], "the result must be applied on the main thread")
        #expect(loader.entries.map(\.id) == ["a"])
        #expect(loader.scanning == false)
    }

    @Test func selectionOnlyPublishesScanNothingAndABurstScansOnce() async throws {
        let loader = MeetingListLoader()
        let probe = Probe()
        let initial = [makeEntry("a")]
        let finished = [makeEntry("b")]
        loader.refresh(.init()) {
            probe.scans += 1
            return initial
        }
        try await waitUntil { loader.entries.map(\.id) == ["a"] && !loader.scanning }
        #expect(probe.scans == 1)

        // Picking rows and other publishes with the same inputs: no scan.
        loader.modelChanged({ .init() }) { probe.scans += 1; return [] }
        loader.modelChanged({ .init() }) { probe.scans += 1; return [] }
        try await Task.sleep(for: .milliseconds(60))
        #expect(probe.scans == 1)

        // The end of a call: several publishes in one turn (Processing ended, queue changed) = one scan.
        loader.modelChanged({ .init(queue: ["next"]) }) { probe.scans += 1; return finished }
        loader.modelChanged({ .init(queue: ["next", "later"]) }) { probe.scans += 1; return finished }
        try await waitUntil { loader.entries.map(\.id) == ["b"] }
        #expect(probe.scans == 2)
    }

    @Test func requestDuringAScanRescansOnceAndDropsTheOutdatedResult() async throws {
        let loader = MeetingListLoader()
        let probe = Probe()
        let gate = DispatchSemaphore(value: 0)
        loader.didApply = { fresh in probe.applied.append(fresh.map(\.id)) }
        loader.refresh(.init()) {
            probe.scans += 1
            let n = probe.scans
            if n == 1 {
                probe.firstStarted = true
                gate.wait()
            }
            return [makeEntry("v\(n)")]
        }
        try await waitUntil { probe.firstStarted } // scan 1 is running, held on the gate
        loader.refresh(.init(processing: "p")) {
            probe.scans += 1
            return [makeEntry("v2")]
        }
        #expect(loader.scanning)
        gate.signal()
        try await waitUntil { probe.applied.count == 1 }
        #expect(probe.scans == 2, "a request during a scan runs one more scan")
        #expect(probe.applied == [["v2"]], "the outdated first result is not applied")
        #expect(loader.entries.map(\.id) == ["v2"])
    }

    @Test func appliesUnchangedResultsToo() async throws {
        let loader = MeetingListLoader()
        let probe = Probe()
        loader.didApply = { fresh in probe.applied.append(fresh.map(\.id)) }
        loader.refresh(.init()) { probe.scans += 1; return [makeEntry("a")] }
        try await waitUntil { probe.applied.count == 1 && !loader.scanning }
        loader.refresh(.init()) { probe.scans += 1; return [makeEntry("a")] }
        try await waitUntil { probe.applied.count == 2 }
        #expect(probe.applied == [["a"], ["a"]], "didApply runs on every result, so a missing selection is fixed")
        #expect(loader.entries.map(\.id) == ["a"])
    }
}

private func makeEntry(_ id: String) -> MeetingEntry {
    MeetingEntry(id: id, title: "Meeting \(id)", date: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                 state: .done, folder: nil, meetingFile: nil)
}
