import Foundation
import os

/// Starts and stops the app's Recorder off the main thread, strictly one after the other in the order asked: Core
/// Audio can take seconds over either, or never answer. As a stop waits its turn, one asked while a start is under way
/// ends that recording once it exists, and the next start finds the mic and the Mac's sound free.
public final class RecorderLane: Sendable {
    /// For a `HangWatchdog`: a start or stop that never returns would block every later recording.
    public let queue = DispatchQueue(label: "com.openoats.lane", qos: .userInitiated)
    private struct State {
        var open: Recorder?
        var closed = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Runs `make` in turn, then `then` on the main thread, also when a stop was asked meanwhile.
    public func start(_ make: @escaping @Sendable () throws -> Recorder,
                      then: @escaping @MainActor @Sendable (Result<Recorder, any Error>) -> Void) {
        queue.async { [self] in
            guard !state.withLock({ $0.closed }) else { return }
            _ = try? take()?.stop() // one that ended by itself; never two at once
            let result = Result(catching: make)
            state.withLock { $0.open = try? result.get() }
            Self.onMain { then(result) }
        }
    }

    /// Stops the recording that is on, or being started, by then. `then` gets its Meeting on the main thread, nil when
    /// it never started, and what went wrong while closing it.
    public func stop(droppingLast tail: TimeInterval = 0,
                     then: @escaping @MainActor @Sendable (MeetingFolder?, (any Error)?) -> Void) {
        queue.async { [self] in
            let recorder = take()
            var problem: (any Error)?
            do { try recorder?.stop(droppingLast: tail) } catch { problem = error }
            Self.onMain { [problem] in then(recorder?.folder, problem) }
        }
    }

    /// Runs `body` on the main thread after what was asked before it, and after its `then`: news from a Recorder must
    /// not overtake the news that it started.
    public func afterwards(_ body: @escaping @MainActor @Sendable () -> Void) {
        queue.async { Self.onMain(body) }
    }

    /// Waits until everything asked so far is done, at most `limit` seconds. False when it isn't.
    @discardableResult
    public func wait(atMost limit: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + limit) == .success
    }

    /// On quit: starts nothing more, and stops what is on or being started. What isn't closed in time is picked up as
    /// an interrupted Meeting on the next launch.
    @discardableResult
    public func close(atMost limit: TimeInterval) -> Bool {
        state.withLock { $0.closed = true }
        queue.async { [self] in _ = try? take()?.stop() }
        return wait(atMost: limit)
    }

    private func take() -> Recorder? {
        state.withLock { state in
            defer { state.open = nil }
            return state.open
        }
    }

    private static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
}
