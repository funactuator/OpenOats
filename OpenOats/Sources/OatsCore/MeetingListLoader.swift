import Combine
import Foundation

/// Keeps the Meetings window's list current: scans Meeting folders on a background thread, one scan at a
/// time, and turns a burst of app-model changes into at most one scan, skipped when nothing that can change
/// the list changed (such as picking a row).
@MainActor
public final class MeetingListLoader: ObservableObject {
    /// The parts of the app model that can change the list.
    public struct Inputs: Equatable, Sendable {
        public var recorder: String?
        public var starting: Bool
        public var startedAt: Date?
        public var queue: [String]
        public var processing: String?

        public init(recorder: String? = nil, starting: Bool = false, startedAt: Date? = nil,
                    queue: [String] = [], processing: String? = nil) {
            self.recorder = recorder
            self.starting = starting
            self.startedAt = startedAt
            self.queue = queue
            self.processing = processing
        }
    }

    /// The list as last scanned.
    @Published public private(set) var entries: [MeetingEntry] = []
    /// Runs on the main actor right after a scan's result is applied, also when the result is unchanged.
    public var didApply: (@MainActor ([MeetingEntry]) -> Void)?
    /// True while a scan runs.
    public private(set) var scanning = false
    /// Scans started so far (tests).
    private(set) var scans = 0

    private var seen: Inputs?
    private var checkScheduled = false
    private var again = false
    private var scan: (@Sendable () -> [MeetingEntry])?

    public init() {}

    /// Scans now (window opened or became key, rename, delete, import), even if `inputs` didn't change.
    public func refresh(_ inputs: Inputs, scan: @escaping @Sendable () -> [MeetingEntry]) {
        seen = inputs
        self.scan = scan
        if scanning {
            again = true
        } else {
            start()
        }
    }

    /// The app model published: after the current run of changes has settled, scan once if `inputs` changed.
    public func modelChanged(
        _ inputs: @escaping @MainActor @Sendable () -> Inputs,
        scan: @escaping @Sendable () -> [MeetingEntry]
    ) {
        guard !checkScheduled else { return }
        checkScheduled = true
        Task { @MainActor in
            let now = inputs()
            checkScheduled = false
            guard now != seen else { return }
            refresh(now, scan: scan)
        }
    }

    private func start() {
        guard let scan else { return }
        scanning = true
        again = false
        scans += 1
        Task.detached(priority: .userInitiated) {
            let fresh = scan()
            await self.finish(fresh)
        }
    }

    private func finish(_ fresh: [MeetingEntry]) {
        scanning = false
        // A newer request came in while this scan ran, so this result is already out of date: its scan is next.
        if again {
            start()
            return
        }
        if fresh != entries { entries = fresh }
        didApply?(fresh)
    }
}
