import Foundation

/// Notices a main thread that stopped answering. Call events are handled there, so a frozen screen would mean
/// Calls go unrecorded without anyone knowing.
public final class HangWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.openoats.watchdog", qos: .userInitiated)
    private let watched: DispatchQueue
    private let interval: TimeInterval
    private let limit: Int
    private let mayAct: @Sendable () -> Bool
    private let onHang: @Sendable () -> Void
    private var timer: DispatchSourceTimer?
    private var missed = 0

    /// Calls `onHang` once, after `limit` checks in a row find `watched` still busy with the first of them.
    /// Checks are counted rather than timed, so a Mac that slept doesn't look hung. While `mayAct` says no, it waits:
    /// `onHang` comes once it says yes, unless `watched` answers first.
    public init(watching watched: DispatchQueue = .main, interval: TimeInterval = 1, limit: Int = 20,
                mayAct: @escaping @Sendable () -> Bool = { true },
                onHang: @escaping @Sendable () -> Void) {
        self.watched = watched
        self.interval = interval
        self.limit = limit
        self.mayAct = mayAct
        self.onHang = onHang
    }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.check() }
            self.timer = timer
            timer.resume()
        }
    }

    private func check() {
        if missed == 0 {
            watched.async { [weak self] in self?.queue.async { self?.missed = 0 } }
        } else if missed >= limit, mayAct() {
            timer?.cancel()
            onHang()
        }
        missed += 1
    }
}
