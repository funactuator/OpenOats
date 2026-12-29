import Foundation
import os

extension Process {
    /// Runs the process until it exits. After `limit` seconds awake it is asked to end, and `grace` seconds later it is
    /// killed: a child that hangs must not hold up what waits for it. False when it couldn't run or was out of time.
    /// Takes over `terminationHandler`.
    public func runToEnd(atMost limit: TimeInterval, grace: TimeInterval = 5) async -> Bool {
        let late = OSAllocatedUnfairLock(initialState: false)
        let process = self
        let end = DispatchWorkItem {
            guard process.isRunning else { return }
            late.withLock { $0 = true }
            process.terminate()
        }
        let kill = DispatchWorkItem { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
        let ran = await withCheckedContinuation { (exited: CheckedContinuation<Bool, Never>) in
            process.terminationHandler = { _ in exited.resume(returning: true) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                return exited.resume(returning: false)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: end)
            DispatchQueue.global().asyncAfter(deadline: .now() + limit + grace, execute: kill)
        }
        end.cancel()
        kill.cancel()
        return ran && !late.withLock { $0 }
    }
}
