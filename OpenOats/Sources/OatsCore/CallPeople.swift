import Foundation

/// One element of a call app's window, as Accessibility describes it.
public struct UINode: Sendable {
    public var role, title, description, value, identifier, domID, url: String
    public var classes: [String]
    public var children: [UINode]

    public init(_ role: String, title: String = "", description: String = "", value: String = "", identifier: String = "",
                domID: String = "", url: String = "", classes: [String] = [], children: [UINode] = []) {
        self.role = role
        self.title = title
        self.description = description
        self.value = value
        self.identifier = identifier
        self.domID = domID
        self.url = url
        self.classes = classes
        self.children = children
    }

    var labels: [String] { [title, description].filter { !$0.isEmpty } }
    var texts: [String] { [value, title, description].filter { !$0.isEmpty } }

    /// This element and everything under it.
    var all: [UINode] { [self] + children.flatMap(\.all) }

    /// Whether a button here is labelled one of `labels`, a keyboard shortcut after it aside ("Leave (⌘⇧H)").
    func hasButton(_ labels: String...) -> Bool {
        all.contains { node in
            node.role == "AXButton" && node.labels.contains { labels.contains($0.replacing(/\ *\([^()]*\)$/, with: "")) }
        }
    }
}

/// The people one look at a call window showed: its video boxes, its people list, and the app's own count of them.
public struct CallRead: Sendable, Equatable {
    public struct Person: Sendable, Equatable {
        public var name: String
        /// The app's own id for the person (Slack), so two of one name stay two and one person on two devices stays one.
        public var id: String?
        public var isMe: Bool

        public init(_ name: String, id: String? = nil, isMe: Bool = false) {
            self.name = name
            self.id = id
            self.isMe = isMe
        }
    }

    public var tiles: [Person] = []
    public var list: [Person] = []
    public var count: Int?
    /// The window marks the user without naming them (Meet's "You").
    public var sawMe = false

    public init(tiles: [Person] = [], list: [Person] = [], count: Int? = nil) {
        self.tiles = tiles
        self.list = list
        self.count = count
    }
}

/// Everyone seen in a Call, and the name that makes. A wrong name is much worse than none, so there is none until it
/// is known which of them is the user.
public struct CallRoster: Sendable {
    private var order: [String] = []
    private var people: [String: (name: String, times: Int)] = [:]
    private var mine: Set<String> = []
    private var count: Int?
    private var sawMe = false

    public init() {}

    public mutating func add(_ read: CallRead) {
        sawMe = sawMe || read.sawMe
        if let count = read.count { self.count = max(count, self.count ?? 0) }
        for (source, isList) in [(read.tiles, false), (read.list, true)] {
            var times: [String: Int] = [:]
            for person in source {
                if person.isMe {
                    sawMe = true
                    mine.insert(Self.words(person.name))
                }
                let key = person.id ?? Self.words(person.name)
                times[key, default: 0] += 1
                if people[key] == nil { order.append(key) }
                // One person can have two video boxes; only the list tells two of one name.
                people[key] = (person.name, max(people[key]?.times ?? 0, person.id == nil && isList ? times[key]! : 1))
            }
        }
    }

    /// "Ravi, Meera" or "Ravi, Meera +3", in the order they were first seen. The "+3" comes only from the app's count.
    public func name(user: String = NSFullUserName()) -> String? {
        let own = Self.words(user)
        let all = order.compactMap { people[$0] }
        guard sawMe || (!own.isEmpty && all.contains { Self.words($0.name) == own }) else { return nil }
        let others = all.flatMap { person in
            let words = Self.words(person.name)
            return mine.contains(words) || words == own ? [] : Array(repeating: person.name, count: person.times)
        }
        guard !others.isEmpty else { return nil }
        let shown = others.prefix(2)
        let more = count.map { max($0 - 1, others.count) - shown.count } ?? 0
        return shown.joined(separator: ", ") + (more > 0 ? " +\(more)" : "")
    }

    /// A name's words, whatever their order, case or accents: "Rao, Asha" is "Asha Rao".
    private static func words(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.sorted().joined(separator: " ")
    }
}

/// Reads the people in a call from the Zoom, Teams, Slack or Google Meet window that proves it is the call's: English
/// labels only, and never just any list. The strings are what anarlog and Pipit (both MIT) read on real calls.
public enum CallPeople {
    public static func reads(_ app: CallApp) -> Bool {
        ["Zoom", "Microsoft Teams", "Slack"].contains(app.name) || isBrowser(app)
    }

    public static func isBrowser(_ app: CallApp) -> Bool { CallApp.showsConnections.contains(app.id) }

    public static func isMeetPage(_ url: String) -> Bool {
        url.wholeMatch(of: /https:\/\/meet\.google\.com\/(meet\/)?[a-z]{3}-[a-z]{4}-[a-z]{3}\/?([?#].*)?/) != nil
    }

    /// The people shown, or nil when nothing proves these windows hold one call.
    public static func read(_ app: CallApp, windows: [UINode]) -> CallRead? {
        let read: CallRead? = switch app.name {
        case "Zoom": zoom(windows)
        case "Microsoft Teams": teams(windows)
        case "Slack": slack(windows)
        default: isBrowser(app) ? meet(windows) : nil
        }
        guard var read else { return nil }
        read.tiles = read.tiles.filter { isName($0.name) }
        read.list = read.list.filter { isName($0.name) }
        return read
    }

    private static func isName(_ name: String) -> Bool {
        name.count <= 60 && name.contains(where: \.isLetter) && !name.contains(where: \.isNewline) && name != "Unknown user"
    }

    // MARK: Zoom

    private static let zoomAudio: Set<String> = [
        "Computer audio muted", "Computer audio unmuted", "Phone audio muted", "Phone audio unmuted", "No audio connected",
    ]

    private static func zoom(_ windows: [UINode]) -> CallRead? {
        let calls = windows.filter { window in
            guard window.identifier == "zm.meeting.window.main" else { return false }
            let buttons = Set(window.all.filter { $0.role == "AXButton" }.map(\.identifier))
            return window.all.contains { zoomTile($0) != nil } || buttons.isSuperset(of: ["leave", "participant"])
        }
        guard calls.count == 1 else { return nil }
        let all = calls[0].all
        var read = CallRead()
        read.tiles = all.compactMap(zoomTile).map(zoomPerson)
        for list in all where list.role == "AXOutline" && list.labels.contains("Participants list") {
            read.list += list.all.filter { $0.identifier == "ZMHCTableItemType_PANELIST" }.compactMap { cell in
                cell.all.first { $0.role == "AXStaticText" }?.texts.first.map(zoomPerson)
            }
        }
        for text in all.flatMap(\.texts) {
            if let match = text.firstMatch(of: /participants panel, (?:open|closed), (\d+) participants?|^Participants \((\d+)\)$/),
               let count = (match.1 ?? match.2).flatMap({ Int($0) }) {
                read.count = max(count, read.count ?? 0)
            }
        }
        return read
    }

    /// A video box: "Name, Computer audio muted, Video off". The name can hold commas.
    private static func zoomTile(_ node: UINode) -> String? {
        guard node.role == "AXTabGroup" else { return nil }
        let parts = node.description.components(separatedBy: ", ")
        if let state = parts.firstIndex(where: zoomAudio.contains), state > 0 {
            return parts[..<state].joined(separator: ", ")
        }
        // Zoom 7.2.5 also names the box's button, which tells the name apart from words we don't know.
        guard node.children.contains(where: { $0.role == "AXImage" }),
              let name = node.children.first(where: { $0.role == "AXButton" })?.description, !name.isEmpty,
              node.description == name || node.description.hasPrefix(name + ", ") else { return nil }
        return name
    }

    private static func zoomPerson(_ label: String) -> CallRead.Person {
        let tags = /\ *\((?:me|Host|Co-host|Guest)(?:, (?:me|Host|Co-host|Guest))*\)$/
        let tag = label.firstMatch(of: tags).map { String($0.0) } ?? ""
        return .init(label.replacing(tags, with: ""), isMe: tag.contains(/\bme\b/))
    }

    // MARK: Microsoft Teams

    private static func teams(_ windows: [UINode]) -> CallRead? {
        var calls = windows.filter(isTeamsCall)
        // While the user shares their screen, the small window shows the same people again.
        if calls.count > 1 { calls.removeAll { $0.title.hasPrefix("Meeting compact view") } }
        guard calls.count == 1 else { return nil }
        let all = calls[0].all
        var read = CallRead()
        read.tiles = all.compactMap(teamsTile)
        for list in all where list.role == "AXOutline" && list.labels.contains("Attendees") {
            for row in list.all where row.role == "AXRow" {
                let names = Set(row.all.filter { $0.role == "AXStaticText" }.flatMap(\.texts)
                    .filter { name in row.labels.contains { $0.hasPrefix(name + ", ") } })
                if names.count == 1, let name = names.first { read.list.append(.init(teamsName(name))) }
            }
        }
        for text in all.flatMap(\.texts) {
            if let match = text.firstMatch(of: /In this meeting, (\d+) total/) { read.count = Int(match.1) }
        }
        return read
    }

    private static func isTeamsCall(_ window: UINode) -> Bool {
        window.all.contains { $0.domID == "hangup-button" }
            || (window.hasButton("Leave") && window.hasButton("Mute mic", "Unmute mic"))
    }

    private static let teamsStates: Set<String> = [
        "muted", "unmuted", "video is on", "video is off", "video on", "video off", "pinned", "spotlighted", "hand raised",
        "raised hand", "speaking", "organizer", "attendee", "presenter", "presenting", "sharing",
    ]

    /// "Myself video, Name, Unmuted, Has context menu" is the user's box; "Name, Context menu is available" another's.
    private static func teamsTile(_ node: UINode) -> CallRead.Person? {
        guard node.role == "AXMenuItem" || node.role == "AXImage" else { return nil }
        var parts = (node.description.isEmpty ? node.title : node.description).components(separatedBy: ", ")
        if parts.first == "Myself video" {
            // A network warning can sit before the name.
            func isWords(_ part: String) -> Bool { !part.contains(/(?i)network|connection|indicator|context menu/) && !teamsStates.contains(part.lowercased()) }
            guard let at = parts.indices.dropFirst().first(where: { isWords(parts[$0]) }) else { return nil }
            var name = parts[at]
            // "Last, First".
            if !name.contains(" "), at + 1 < parts.count, isWords(parts[at + 1]), !parts[at + 1].contains(" ") { name += ", " + parts[at + 1] }
            return .init(teamsName(name), isMe: true)
        }
        guard node.role == "AXMenuItem", parts.count > 1, ["Context menu is available", "Has context menu"].contains(parts.removeLast())
        else { return nil }
        while parts.count > 1, teamsStates.contains(parts.last!.lowercased()) { parts.removeLast() }
        // "Last, First" is a name; anything longer holds words we don't know.
        guard parts.count == 1 || (parts.count == 2 && parts.allSatisfy { !$0.contains(" ") }) else { return nil }
        return .init(teamsName(parts.joined(separator: ", ")))
    }

    private static func teamsName(_ name: String) -> String {
        name.replacing(/(?:\ \((?:Guest|Unverified|External)\))+$/, with: "").trimmingCharacters(in: .whitespaces)
    }

    // MARK: Slack

    private static func slack(_ windows: [UINode]) -> CallRead? {
        guard windows.contains(where: { $0.hasButton("Leave Huddle", "Leave huddle") }) else { return nil }
        var read = CallRead()
        for tile in windows.flatMap(\.all) where isSlackTile(tile) {
            // The id ends in the person's Slack id; a box still loading says "pending" there.
            guard let id = tile.domID.split(separator: "_").last, id.wholeMatch(of: /[UWB][A-Z0-9]{8,}/) != nil else { continue }
            let isMe = tile.domID.contains("-self_")
            read.sawMe = read.sawMe || isMe
            for text in tile.all.flatMap(\.labels) {
                guard let match = text.wholeMatch(of: /View (.+)['’]s profile/) else { continue }
                read.tiles.append(.init(String(match.1), id: String(id), isMe: isMe))
                break
            }
        }
        return read
    }

    public static func isSlackTile(_ node: UINode) -> Bool {
        node.domID.hasPrefix("huddle-grid-gridcell") && !node.domID.contains("a11y_huddle_peer_tile_description")
    }

    // MARK: Google Meet

    private static func meet(_ windows: [UINode]) -> CallRead? {
        let calls = windows.flatMap(\.all).filter { page in
            page.role == "AXWebArea" && isMeetPage(page.url) && page.hasButton("Leave call")
                && page.hasButton("Turn on microphone", "Turn off microphone")
        }
        guard calls.count == 1 else { return nil }
        let all = calls[0].all
        var read = CallRead()
        // The People panel.
        for list in all where list.role == "AXList" && list.labels.contains("Participants") {
            for row in list.children where row.role == "AXGroup" {
                let labels = Set(row.labels)
                guard labels.count == 1, let label = labels.first else { continue }
                let name = label.replacing(/\ \(You\)$/, with: "")
                let texts = row.all.filter { $0.role == "AXStaticText" }.flatMap(\.texts)
                guard texts.contains(name) || texts.contains(name + " (You)") else { continue }
                read.list.append(.init(name, isMe: name != label || texts.contains("(You)") || texts.contains(name + " (You)")))
            }
        }
        // The video boxes, by the class EnviousWispr saw on them.
        var seen: Set<String> = []
        for box in all where box.role == "AXGroup" && box.classes.contains("oZRSLe") {
            let texts = box.all.filter { $0.role == "AXStaticText" }.flatMap(\.texts)
            guard let text = texts.first else { continue }
            let name = text.replacing(/\ *\([^()]*\)$/, with: "")
            let isMe = text.hasSuffix("(You)") || texts.contains("(You)")
            if name == "You" {
                read.sawMe = true
            } else if name.first?.isLowercase != true, !name.contains("_"), !name.hasPrefix("Your "), name.wholeMatch(of: /[^0-9.?!:…]+(?:\ (?:Jr|Sr)\.)?|(?:[^0-9?!:…]*\ )?\p{Lu}\.(?:\ [^0-9.?!:…]+)?/) != nil,
                      name.split(separator: " ").count <= 5, !name.localizedCaseInsensitiveContains("presentation"),
                      !text.hasSuffix("(Presenting)"), // may be the user, whose own box says only "You"
                      seen.insert(name).inserted {
                read.tiles.append(.init(name, isMe: isMe))
            }
        }
        return read
    }

    // MARK: What to keep for a name that failed

    /// The windows as text, one element a line. Words are kept only where the call is: in a window that may be the
    /// call's, or a Slack huddle's box. Elsewhere (chats, channels) only roles, ids and button labels.
    public static func dump(_ app: CallApp, windows: [UINode], limit: Int = 100_000) -> String {
        var out = ""
        var size = 0
        func add(_ node: UINode, _ depth: Int, _ words: Bool) {
            guard size < limit else { return }
            let words = words || (app.name == "Slack" && isSlackTile(node))
            func quoted(_ key: String, _ text: String) -> String {
                text.isEmpty ? "" : " \(key)=\"\(text.prefix(200).replacing("\n", with: " "))\""
            }
            var line = String(repeating: " ", count: depth) + node.role + quoted("id", node.identifier) + quoted("dom", node.domID)
            if words {
                line += quoted("title", node.title) + quoted("desc", node.description)
            } else if node.role == "AXButton" {
                line += quoted("title", String(node.title.prefix(30))) + quoted("desc", String(node.description.prefix(30)))
            }
            if words { line += quoted("value", node.value) + quoted("url", String(node.url.prefix { $0 != "?" && $0 != "#" })) + quoted("class", node.classes.joined(separator: " ")) }
            out += line + "\n"
            size += line.utf8.count + 1
            node.children.forEach { add($0, depth + 1, words) }
        }
        for window in windows {
            let words = switch app.name {
            case "Zoom": window.identifier.hasPrefix("zm.meeting")
            case "Microsoft Teams": isTeamsCall(window) || window.title.hasPrefix("Meeting compact view")
            case "Slack": window.title.hasPrefix("Huddle") && !window.title.hasPrefix("Huddles")
            default: true // a browser gives only its Meet pages
            }
            add(window, 0, words)
        }
        return out
    }
}
