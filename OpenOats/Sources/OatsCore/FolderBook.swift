import Foundation

/// The folders the owner made, and which Meetings are in them. Only a view of the list: nothing moves on disk.
///
/// A Meeting is where the owner put it (a pin). Without a pin, it follows the auto-add rule of its name, if one
/// is on. Without both, it stays in the list as before (see `CallFolders`).
public struct FolderBook: Codable, Equatable, Sendable {
    public struct Folder: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public var name: String
        /// Off: Meetings put here make no auto-add, and the folder's auto-adds do nothing.
        public var autoAdd = true
    }

    /// Auto-add for one Meeting name. `folder` nil: the owner turned it off for this name.
    struct Rule: Codable, Equatable, Sendable {
        var name: String
        var folder: String?
    }

    public enum NameError: LocalizedError, Equatable {
        case empty, taken(String)
        public var errorDescription: String? {
            switch self {
            case .empty: "Give the folder a name."
            case let .taken(name): "A folder named “\(name)” already exists."
            }
        }
    }

    static let currentVersion = 1
    var version = FolderBook.currentVersion
    public private(set) var folders: [Folder] = []
    /// Meeting id → folder id. An empty folder id: the owner took the Meeting out, so no auto-add applies to it.
    var pins: [String: String] = [:]
    /// Name key (`CallFolders.key`) → rule.
    var rules: [String: Rule] = [:]

    public init() {}

    public func folder(_ id: String) -> Folder? { folders.first { $0.id == id } }

    public func folder(of entry: MeetingEntry) -> Folder? {
        if let pin = pins[entry.id] { return folder(pin) }
        guard let id = rules[CallFolders.key(entry.title)]?.folder, let folder = folder(id), folder.autoAdd else { return nil }
        return folder
    }

    /// Every folder by name, empty ones too, each with its Meetings in the order of `entries`; and the other Meetings.
    public func sections(_ entries: [MeetingEntry]) -> (folders: [(folder: Folder, meetings: [MeetingEntry])], rest: [MeetingEntry]) {
        var inside: [String: [MeetingEntry]] = [:]
        var rest: [MeetingEntry] = []
        for entry in entries {
            if let folder = folder(of: entry) { inside[folder.id, default: []].append(entry) } else { rest.append(entry) }
        }
        let sorted = folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (sorted.map { ($0, inside[$0.id] ?? []) }, rest)
    }

    /// The new folder's id. A name that exists already gives that folder.
    public mutating func create(_ name: String) throws -> String {
        let name = try Self.clean(name)
        if let same = folders.first(where: { CallFolders.key($0.name) == CallFolders.key(name) }) { return same.id }
        let folder = Folder(id: UUID().uuidString, name: name)
        folders.append(folder)
        return folder.id
    }

    public mutating func rename(folder id: String, to name: String) throws {
        let name = try Self.clean(name)
        if let same = folders.first(where: { $0.id != id && CallFolders.key($0.name) == CallFolders.key(name) }) {
            throw NameError.taken(same.name)
        }
        if let i = folders.firstIndex(where: { $0.id == id }) { folders[i].name = name }
    }

    /// Removes the grouping only. Its Meetings go back to the list.
    public mutating func remove(folder id: String) {
        folders.removeAll { $0.id == id }
        pins = pins.filter { $0.value != id }
        rules = rules.filter { $0.value.folder != id }
    }

    /// The owner's choice for one Meeting. Also turns on auto-add for its name, unless the owner turned that off.
    /// `entries` is the whole list: what the old rule had filed stays where it is.
    public mutating func move(_ entry: MeetingEntry, to id: String, among entries: [MeetingEntry]) {
        guard let target = folder(id) else { return }
        let key = CallFolders.key(entry.title)
        let rule = rules[key]
        if !key.isEmpty, target.autoAdd, rule == nil || (rule?.folder != nil && rule?.folder != id) {
            keep(entries) { CallFolders.key($0.title) == key }
            rules[key] = Rule(name: entry.title, folder: id)
        }
        pins[entry.id] = id
    }

    public mutating func takeOut(_ entry: MeetingEntry) { pins[entry.id] = "" }

    /// Pins the Meetings that are in a folder only by their name, so a change of rule or name doesn't move them.
    public mutating func keep(_ entries: [MeetingEntry], where matches: (MeetingEntry) -> Bool = { _ in true }) {
        for entry in entries where pins[entry.id] == nil && matches(entry) {
            if let folder = folder(of: entry) { pins[entry.id] = folder.id }
        }
    }

    /// A Meeting file without a Meeting folder is known by its path, which changes when it is renamed.
    public mutating func meetingRenamed(from old: String, to new: String) {
        guard old != new, let pin = pins.removeValue(forKey: old) else { return }
        pins[new] = pin
    }

    /// Does a new Meeting with this name go to this folder?
    public func autoAdds(_ title: String, to id: String) -> Bool {
        rules[CallFolders.key(title)]?.folder == id && folder(id)?.autoAdd == true
    }

    /// The names this folder has auto-add for.
    public func autoNames(in id: String) -> [String] {
        rules.values.filter { $0.folder == id }.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Turns auto-add for one name on (to this folder) or off (everywhere). Filed Meetings stay where they are.
    public mutating func setAutoAdd(_ on: Bool, name: String, folder id: String, among entries: [MeetingEntry]) {
        let key = CallFolders.key(name)
        guard !key.isEmpty, folder(id) != nil else { return }
        keep(entries) { CallFolders.key($0.title) == key }
        rules[key] = Rule(name: name, folder: on ? id : nil)
        if on, let i = folders.firstIndex(where: { $0.id == id }) { folders[i].autoAdd = true }
    }

    public mutating func setAutoAdd(_ on: Bool, folder id: String, among entries: [MeetingEntry]) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        let before = self
        if !on { keep(entries) { before.folder(of: $0)?.id == id } }
        folders[i].autoAdd = on
    }

    private static func clean(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw NameError.empty }
        return name
    }
}

/// `folders.json` in the app's support folder.
public struct FolderFile: Sendable {
    public struct Unreadable: LocalizedError {
        public let url: URL
        public var errorDescription: String? {
            "The folders file can't be read, so folders can't change. It is left as it is: \(url.path)"
        }
    }

    public let url: URL

    public init(url: URL) { self.url = url }

    /// Beside the Meetings folder.
    public init(store: MeetingStore) { url = store.root.deletingLastPathComponent().appendingPathComponent("folders.json") }

    /// An empty book when there is no file yet. Throws `Unreadable` for a file that is there but can't be used.
    public func load() throws -> FolderBook {
        do {
            let book = try JSONDecoder().decode(FolderBook.self, from: Data(contentsOf: url))
            guard book.version == FolderBook.currentVersion else { throw Unreadable(url: url) }
            return book
        } catch CocoaError.fileReadNoSuchFile {
            return FolderBook()
        } catch {
            throw Unreadable(url: url)
        }
    }

    /// Reads the file again, applies `change` and writes atomically. Never writes over an unreadable file.
    @discardableResult public func update(_ change: (inout FolderBook) throws -> Void) throws -> FolderBook {
        let old = try load()
        var book = old
        try change(&book)
        guard book != old else { return book }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(book).write(to: url, options: .atomic)
        return book
    }
}
