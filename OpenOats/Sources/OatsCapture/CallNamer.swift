import AppKit
import ApplicationServices
import OatsCore

/// Watches the Call app's windows through Accessibility while a Call is recorded, on its own queue, so a slow or stuck
/// app never holds up the recording or the screen. Reads the window titles and, while they give no name, the people the
/// call window shows.
public final class CallNamer: @unchecked Sendable {
    private let app: CallApp
    private let queue = DispatchQueue(label: "com.openoats.callname", qos: .utility)
    private let lock = NSLock()
    private let onName: @Sendable (String) -> Void
    private let onPeople: @Sendable (String) -> Void
    /// Where what the call window showed is kept, to fix a name that failed.
    private let dumpFile: URL?
    private var found: String?
    private var people: String?
    private var stopped = false
    /// Apps asked for their whole page and not yet put back.
    private static let asking = NSLock()
    private nonisolated(unsafe) static var asked: Set<pid_t> = []
    private nonisolated(unsafe) static var quitting = false
    // Only touched on `queue`.
    private var roster = CallRoster()
    private var ticks = 0
    private var dumps = ""
    private var dumped: Set<Int> = []
    private var dumpedAt = Date.distantPast
    private var askedTree: [pid_t: (at: Date, times: Int)] = [:]
    private var titles: Set<String> = []
    private var timer: DispatchSourceTimer?

    /// `onName` gets the titles' name once, on a background thread, as soon as it is known; `onPeople` the name made
    /// of the people, each time it changes. `folder` gets `call-window.txt`.
    public init(_ app: CallApp, folder: URL? = nil, onName: @escaping @Sendable (String) -> Void = { _ in },
                onPeople: @escaping @Sendable (String) -> Void = { _ in }) {
        self.app = app
        self.onName = onName
        self.onPeople = onPeople
        dumpFile = folder?.appendingPathComponent("call-window.txt")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2)
        timer.setEventHandler { [weak self] in self?.look() }
        self.timer = timer
        timer.resume()
    }

    /// Stops looking. The name, the name made of the people, and every title seen, to tell why there is none.
    public func finish() -> (name: String?, people: String?, titles: [String]) {
        lock.withLock {
            stopped = true
            timer?.cancel()
            timer = nil
            return (found, people, titles.sorted())
        }
    }

    /// Whether window titles can be read; with `prompt`, macOS asks the user for Accessibility access if not.
    @discardableResult
    public static func allowed(prompt: Bool = false) -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    /// Turns off what was asked of an app. Also for a quit in the middle of a read, which would leave it on.
    public static func putBack(quitting: Bool = false) {
        asking.withLock {
            if quitting { Self.quitting = true }
            for pid in asked { AXUIElementSetAttributeValue(element(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
            asked = []
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func look() {
        guard AXIsProcessTrusted() else { return }
        let pids = NSWorkspace.shared.runningApplications
            .filter { CallApp.of($0.bundleIdentifier ?? "")?.id == app.id }
            .map(\.processIdentifier)
        let now = pids.flatMap { Self.windowTitles($0) }
        let name = CallName.of(app, titles: now)
        let (first, named) = lock.withLock {
            titles.formUnion(now)
            guard found == nil, let name else { return (false, found != nil) }
            found = name
            return (true, true)
        }
        if first, let name { onName(name) }
        // The people take a long walk: every third look, and only while the titles give no name.
        defer { ticks += 1 }
        if !named, ticks % 3 == 0, CallPeople.reads(app) {
            // Helper processes have no window of the call.
            lookAtPeople(pids.filter { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular })
        }
    }

    private func lookAtPeople(_ pids: [pid_t]) {
        var walk = Walk(isStopped: { [weak self] in self?.isStopped ?? true })
        var windows: [UINode] = []
        for pid in pids {
            let element = Self.element(pid)
            if app.name == "Slack" { askSlack(element, pid) }
            var seen = read(element, &walk)
            // Teams and Chrome may show their own frame and no page until asked the way screen readers ask.
            if app.name != "Zoom", app.name != "Slack", !seen.hasPage, !walk.cutShort, let again = askForPage(element, pid, &walk) {
                seen = again
            }
            windows += seen.windows
        }
        guard !isStopped else { return }
        keep(windows, cutShort: walk.cutShort)
        // A read that was cut short proves nothing.
        guard !walk.cutShort, let shown = CallPeople.read(app, windows: windows) else { return }
        roster.add(shown)
        guard let name = roster.name() else { return }
        let changed = lock.withLock {
            guard !stopped, people != name else { return false }
            people = name
            return true
        }
        if changed { onPeople(name) }
    }

    /// The app's windows, or a browser's Meet pages and nothing else of it.
    private func read(_ element: AXUIElement, _ walk: inout Walk) -> (windows: [UINode], hasPage: Bool) {
        var windows = (Self.value(element, "AXWindows") as? [AXUIElement]) ?? []
        // A full-screen window can be missing from that list and still be a child of the app.
        windows += ((Self.value(element, "AXChildren") as? [AXUIElement]) ?? []).filter { child in
            Self.value(child, "AXRole") as? String == "AXWindow" && !windows.contains { CFEqual($0, child) }
        }
        if CallPeople.isBrowser(app) {
            var pages: [AXUIElement] = [], hasPage = false
            windows.forEach { walk.pages(under: $0, into: &pages, any: &hasPage) }
            return (pages.compactMap { walk.node($0) }, hasPage)
        }
        let nodes = windows.compactMap { walk.node($0) }
        func hasPage(_ node: UINode) -> Bool { node.role == "AXWebArea" || node.children.contains(where: hasPage) }
        return (nodes, nodes.contains(where: hasPage))
    }

    /// Sets `AXEnhancedUserInterface` for one more read, then puts it back: left on, it breaks window managers
    /// (yogurt, EnviousWispr). At most every 30 s, 5 times a Call.
    private func askForPage(_ element: AXUIElement, _ pid: pid_t, _ walk: inout Walk) -> (windows: [UINode], hasPage: Bool)? {
        let asked = askedTree[pid] ?? (.distantPast, 0)
        let flag = "AXEnhancedUserInterface" as CFString
        guard asked.times < 5, Date().timeIntervalSince(asked.at) > 30,
              Self.value(element, "AXEnhancedUserInterface") as? Bool != true else { return nil }
        askedTree[pid] = (Date(), asked.times + 1)
        let turnedOn = Self.asking.withLock {
            guard !Self.quitting else { return false }
            Self.asked.insert(pid)
            AXUIElementSetAttributeValue(element, flag, kCFBooleanTrue)
            return true
        }
        guard turnedOn else { return nil }
        defer { Self.putBack() }
        Thread.sleep(forTimeInterval: 1)
        walk.restart()
        return read(element, &walk)
    }

    /// Slack (Electron) builds its page only when asked, and keeps it until it quits (Pipit). Asked until it says yes,
    /// at most 5 times.
    private func askSlack(_ element: AXUIElement, _ pid: pid_t) {
        let asked = askedTree[pid] ?? (.distantPast, 0)
        guard asked.times < 5 else { return }
        let yes = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        askedTree[pid] = (Date(), yes ? 5 : asked.times + 1)
    }

    /// Adds what was just seen to `call-window.txt`, unless it says nothing new (ticking clocks aside): at most 8 times.
    private func keep(_ windows: [UINode], cutShort: Bool) {
        guard let dumpFile, !windows.isEmpty, dumped.count < 8, Date().timeIntervalSince(dumpedAt) > 20 else { return }
        let text = CallPeople.dump(app, windows: windows)
        guard dumped.insert(text.filter { !$0.isNumber }.hashValue).inserted else { return }
        dumpedAt = Date()
        dumps += "=== \(dumpedAt.ISO8601Format()) \(app.name)\(cutShort ? " (cut short)" : "")\n" + text
        try? dumps.write(to: dumpFile, atomically: true, encoding: .utf8)
    }

    /// One look's reading of an app's elements, bounded in count, depth and time, and over at the first call the app
    /// doesn't answer.
    private struct Walk {
        let isStopped: () -> Bool
        private var left = 8000
        private var deadline = Date().addingTimeInterval(5)
        private(set) var cutShort = false

        init(isStopped: @escaping () -> Bool) { self.isStopped = isStopped }

        mutating func restart() {
            left = 8000
            deadline = Date().addingTimeInterval(5)
        }

        private mutating func take() -> Bool {
            left -= 1
            if left < 0 || Date() > deadline || isStopped() { cutShort = true }
            return !cutShort
        }

        private mutating func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject]? {
            var values: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values)
            if result == .cannotComplete { cutShort = true }
            return result == .success ? values as [AnyObject]? : nil
        }

        /// The web pages under a window that show a Meet call; other pages are not looked into.
        mutating func pages(under element: AXUIElement, depth: Int = 0, into pages: inout [AXUIElement], any: inout Bool) {
            guard depth < 40, take(), let values = attributes(element, ["AXRole", "AXURL", "AXChildren"]) else { return }
            if values[0] as? String == "AXWebArea" {
                any = true
                if let url = values[1] as? URL, CallPeople.isMeetPage(url.absoluteString) { pages.append(element) }
                return
            }
            for child in values[2] as? [AXUIElement] ?? [] { self.pages(under: child, depth: depth + 1, into: &pages, any: &any) }
        }

        mutating func node(_ element: AXUIElement, depth: Int = 0) -> UINode? {
            let names = ["AXRole", "AXTitle", "AXDescription", "AXIdentifier", "AXDOMIdentifier", "AXDOMClassList", "AXURL"]
            guard take(), let values = attributes(element, names) else { return nil }
            var node = UINode(values[0] as? String ?? "", title: values[1] as? String ?? "",
                              description: values[2] as? String ?? "", identifier: values[3] as? String ?? "",
                              domID: values[4] as? String ?? "", url: (values[6] as? URL)?.absoluteString ?? "",
                              classes: values[5] as? [String] ?? [])
            // What someone is typing is never read. Zoom doesn't answer for what is under its `leave` and `more`.
            guard depth < 70, node.role != "AXTextField", node.role != "AXTextArea",
                  !(node.role == "AXButton" && ["leave", "more"].contains(node.identifier)) else { return node }
            if let value = attributes(element, ["AXValue", "AXChildren"]) {
                node.value = value[0] as? String ?? ""
                node.children = (value[1] as? [AXUIElement] ?? []).compactMap { self.node($0, depth: depth + 1) }
            }
            return node
        }
    }

    private static func element(_ pid: pid_t) -> AXUIElement {
        // On the system-wide element it holds for every element this app reads, not just the app's own.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 1)
        return element
    }

    private static func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var result: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func windowTitles(_ pid: pid_t) -> [String] {
        ((value(element(pid), "AXWindows") as? [AXUIElement]) ?? []).compactMap { value($0, "AXTitle") as? String }
            .filter { !$0.isEmpty }
    }
}
