import Foundation

/// Notices a main thread that stopped answering. Call events are handled there, so a frozen screen would mean
/// Calls go unrecorded without anyone knowing.
public final class HangWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.openoats.watchdog", qos: .userInitiated)
    private let watched: DispatchQueue
    private let interval: TimeInterval
    private let limit: Int
    private let onHang: @Sendable () -> Void
    private var timer: DispatchSourceTimer?
    private var missed = 0

    /// Calls `onHang` once, after `limit` checks in a row find `watched` still busy with the first of them.
    /// Checks are counted rather than timed, so a Mac that slept doesn't look hung.
    public init(watching watched: DispatchQueue = .main, interval: TimeInterval = 1, limit: Int = 20,
                onHang: @escaping @Sendable () -> Void) {
        self.watched = watched
        self.interval = interval
        self.limit = limit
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
        } else if missed >= limit {
            timer?.cancel()
            onHang()
        }
        missed += 1
    }
}
