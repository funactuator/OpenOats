import AppKit
import ApplicationServices
import OatsCore

/// Watches the Call app's window titles through Accessibility while a Call is recorded, on its own queue, so a slow
/// or stuck app never holds up the recording or the screen. Reads titles only.
public final class CallNamer: @unchecked Sendable {
    private let app: CallApp
    private let queue = DispatchQueue(label: "com.openoats.callname", qos: .utility)
    private let lock = NSLock()
    private let onName: @Sendable (String) -> Void
    private var found: String?
    private var titles: Set<String> = []
    private var timer: DispatchSourceTimer?

    /// `onName` gets the name once, on a background thread, as soon as it is known.
    public init(_ app: CallApp, onName: @escaping @Sendable (String) -> Void = { _ in }) {
        self.app = app
        self.onName = onName
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2)
        timer.setEventHandler { [weak self] in self?.look() }
        self.timer = timer
        timer.resume()
    }

    /// Stops looking. The name, and every title seen, to tell why there is none.
    public func finish() -> (name: String?, titles: [String]) {
        lock.withLock {
            timer?.cancel()
            timer = nil
            return (found, titles.sorted())
        }
    }

    /// Whether window titles can be read; with `prompt`, macOS asks the user for Accessibility access if not.
    @discardableResult
    public static func allowed(prompt: Bool = false) -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    private func look() {
        guard AXIsProcessTrusted() else { return }
        let now = NSWorkspace.shared.runningApplications
            .filter { CallApp.of($0.bundleIdentifier ?? "")?.id == app.id }
            .flatMap { Self.windowTitles($0.processIdentifier) }
        let name = CallName.of(app, titles: now)
        let first = lock.withLock {
            titles.formUnion(now)
            guard found == nil, let name else { return false }
            found = name
            return true
        }
        if first, let name { onName(name) }
    }

    private static func windowTitles(_ pid: pid_t) -> [String] {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 1)
        func value(_ of: AXUIElement, _ name: String) -> AnyObject? {
            var result: AnyObject?
            return AXUIElementCopyAttributeValue(of, name as CFString, &result) == .success ? result : nil
        }
        return ((value(element, "AXWindows") as? [AXUIElement]) ?? []).compactMap { value($0, "AXTitle") as? String }
            .filter { !$0.isEmpty }
    }
}
