import AppKit
import OatsCore

/// `oats keep-open <app> <count>`: waits on stdin for the app to end, see `KeepOpen`.
func keepOpenCommand(app: String, count: Int) -> Never {
    setsid() // launchd ends the rest of a dead app's process group
    let start = ProcessInfo.processInfo.systemUptime
    let said = FileHandle.standardInput.readDataToEndOfFile()
    guard said != KeepOpen.quitMessage, let bundleID = Bundle(path: app)?.bundleIdentifier,
          let next = KeepOpen.next(count: count, ranFor: ProcessInfo.processInfo.systemUptime - start) else { exit(0) }
    Thread.sleep(forTimeInterval: next.wait)
    for _ in 0..<3 {
        // Opened by the user meanwhile: opening it once more would bring up its window.
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { exit(0) }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", app, "--args", KeepOpen.argument, "\(next.count)"]
        // `open` may hand its environment on; nothing meant for a child or a test may reach the app.
        open.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("OATS_") }
        if (try? open.run()) != nil {
            open.waitUntilExit()
            if open.terminationStatus == 0 { exit(0) }
        }
        Thread.sleep(forTimeInterval: 5)
    }
    exit(1)
}
