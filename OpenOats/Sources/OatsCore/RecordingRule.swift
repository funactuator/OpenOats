import Foundation

/// "A Call is on and nothing records: start recording", asked about every second. Knows what must hold it back:
/// a recording the user stopped by hand, and a start that keeps failing. Times are on a clock that only goes forward.
public struct RecordingRule: Sendable {
    /// Seconds to the next try after each failure in a row.
    static let waits: [TimeInterval] = [2, 4, 8, 15, 30]
    /// A recording that ran this long before it broke wasn't a failed start.
    static let healthyAfter: TimeInterval = 60

    /// The Calls whose recording the user stopped, until they end.
    public private(set) var declined: Set<CallApp> = []
    private var failures = 0
    private var retryAt = -TimeInterval.infinity

    public init() {}

    /// The Call to start recording now, given the Calls that are on and that nothing records. `active`: the apps using
    /// audio now. One that uses none may have hung up already; a muted one still plays.
    public func callToRecord(_ calls: [CallApp], active: Set<CallApp>, at now: TimeInterval) -> CallApp? {
        now >= retryAt ? calls.last { !declined.contains($0) && active.contains($0) } : nil
    }

    /// The user stopped a recording: the Calls on now are left alone until they end.
    public mutating func stoppedByUser(during calls: [CallApp]) { declined.formUnion(calls) }

    /// The user asked to record this Call after all.
    public mutating func startedByUser(during calls: [CallApp]) { declined.subtract(calls) }

    /// Recording couldn't start. True when the user should hear about it: once, not at every try.
    public mutating func failed(at now: TimeInterval) -> Bool {
        retryAt = now + Self.waits[min(failures, Self.waits.count - 1)]
        failures += 1
        return failures == 1
    }

    /// The recording ended by itself after `seconds`. True when the user should hear about it.
    public mutating func broke(after seconds: TimeInterval, at now: TimeInterval) -> Bool {
        if seconds >= Self.healthyAfter { failures = 0 }
        return failed(at: now)
    }

    /// A Call ended: the app's next one is a new Call. Without any left, the next one starts with a clean slate.
    public mutating func ended(_ call: CallApp, remaining: [CallApp]) {
        declined.remove(call)
        guard remaining.isEmpty else { return }
        failures = 0
        retryAt = -.infinity
    }
}
