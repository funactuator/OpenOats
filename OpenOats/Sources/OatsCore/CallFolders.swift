import Foundation

/// The meeting list with Meetings of the same name (the same person, group or meeting) put together. Only a view of
/// the list: nothing moves on disk.
public enum CallFolders {
    public enum Item: Identifiable, Equatable, Sendable {
        case meeting(MeetingEntry)
        /// Two or more Meetings with one name, newest first.
        case folder(key: String, name: String, meetings: [MeetingEntry])

        public var id: String {
            switch self {
            case let .meeting(entry): entry.id
            case let .folder(key, _, _): "folder:\(key)"
            }
        }

        /// Where the item sits in the list: its newest Meeting.
        public var date: Date {
            switch self {
            case let .meeting(entry): entry.date
            case let .folder(_, _, meetings): meetings[0].date
            }
        }
    }

    /// Names match without regard to case or extra spaces.
    public static func key(_ title: String) -> String {
        title.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// `entries` newest first, as `MeetingStore.entries` gives them. A folder takes the place of its newest Meeting.
    public static func items(_ entries: [MeetingEntry]) -> [Item] {
        let named = Dictionary(grouping: entries) { key($0.title) }
        var placed = Set<String>()
        return entries.compactMap { entry in
            let key = key(entry.title)
            guard !key.isEmpty, let same = named[key], same.count > 1 else { return .meeting(entry) }
            return placed.insert(key).inserted ? .folder(key: key, name: same[0].title, meetings: same) : nil
        }
    }

    /// The Meetings with a row on screen, top to bottom, for the arrow keys.
    public static func visible(_ items: [Item], open: Set<String>) -> [MeetingEntry] {
        items.flatMap { item -> [MeetingEntry] in
            switch item {
            case let .meeting(entry): [entry]
            case let .folder(key, _, meetings): open.contains(key) ? meetings : []
            }
        }
    }
}
