import Foundation

/// Opens the app again when it dies without being quit. The app starts one `oats keep-open` child at launch and holds
/// a pipe to it: a clean quit writes `quitMessage` first, so the pipe closing without it means a crash, a kill or the
/// hang watchdog. No state is left on disk to go stale, and the app is opened as from Finder, so its permissions stay
/// its own. Opening at login stays with the user's Login Items.
public enum KeepOpen {
    public static let quitMessage = Data("quit".utf8)
    /// The app argument carrying how many times in a row it was opened again.
    public static let argument = "--reopened"
    /// Seconds to wait before each time in a row. After the last one it keeps trying every `slowWait`: a closed app
    /// records nothing, and what made it crash may have passed.
    static let waits: [TimeInterval] = [2, 10, 30, 60, 60, 60]
    static let slowWait: TimeInterval = 600
    /// Running this long ends a row.
    static let healthyAfter: TimeInterval = 600

    /// What to do after a crash, for an app that was itself opened again `count` times in a row.
    public static func next(count: Int, ranFor seconds: TimeInterval) -> (wait: TimeInterval, count: Int) {
        let row = seconds >= healthyAfter ? 0 : max(0, count)
        return (row < waits.count ? waits[row] : slowWait, row + 1)
    }

    public static func count(in arguments: [String]) -> Int {
        guard let i = arguments.firstIndex(of: argument), i + 1 < arguments.count else { return 0 }
        return Int(arguments[i + 1]) ?? 0
    }
}
