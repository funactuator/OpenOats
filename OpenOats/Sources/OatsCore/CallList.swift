import Foundation

/// The date filter of the call list. Weeks start where the owner's calendar starts them.
public enum DateFilter: String, CaseIterable, Sendable {
    case all, thisWeek, lastWeek, thisMonth, lastMonth, thisYear, lastYear

    public var label: String {
        switch self {
        case .all: "All time"
        case .thisWeek: "This week"
        case .lastWeek: "Last week"
        case .thisMonth: "This month"
        case .lastMonth: "Last month"
        case .thisYear: "This year"
        case .lastYear: "Last year"
        }
    }

    /// The dates let through, the end not included; nil for all time.
    public func range(now: Date = .now, calendar: Calendar = .current) -> Range<Date>? {
        let (unit, back): (Calendar.Component, Int)
        switch self {
        case .all: return nil
        case .thisWeek: (unit, back) = (.weekOfYear, 0)
        case .lastWeek: (unit, back) = (.weekOfYear, -1)
        case .thisMonth: (unit, back) = (.month, 0)
        case .lastMonth: (unit, back) = (.month, -1)
        case .thisYear: (unit, back) = (.year, 0)
        case .lastYear: (unit, back) = (.year, -1)
        }
        guard let day = calendar.date(byAdding: unit, value: back, to: now),
              let span = calendar.dateInterval(of: unit, for: day) else { return nil }
        return span.start..<span.end
    }

    public func apply(_ entries: [MeetingEntry], now: Date = .now, calendar: Calendar = .current) -> [MeetingEntry] {
        guard let range = range(now: now, calendar: calendar) else { return entries }
        return entries.filter { range.contains($0.date) }
    }
}

/// The days of the call list the owner closed. A string, so it can be kept in the app's settings.
public struct CollapsedDays: RawRepresentable, Equatable, Sendable {
    private var days: Set<String>

    public init() { days = [] }
    public init(rawValue: String) { days = Set(rawValue.split(separator: ",").map(String.init)) }
    public var rawValue: String { days.sorted().joined(separator: ",") }

    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        days.contains(Self.key(date, calendar))
    }

    public mutating func set(_ collapsed: Bool, _ dates: [Date], calendar: Calendar = .current) {
        for key in dates.map({ Self.key($0, calendar) }) {
            if collapsed { days.insert(key) } else { days.remove(key) }
        }
    }

    /// The Meetings with a row on screen: those in open days.
    public func visible(_ meetings: [MeetingEntry], calendar: Calendar = .current) -> [MeetingEntry] {
        meetings.filter { !contains($0.date, calendar: calendar) }
    }

    /// The year, month and day, not a point in time: a closed day stays closed in another time zone.
    private static func key(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }
}

public enum CallList {
    /// The selection after the list changed: a call that is no longer in it gives way to the first row on screen.
    /// An id that isn't in `entries` yet (a new recording) is left alone.
    public static func selection(_ id: String?, entries: [MeetingEntry], in meetings: [MeetingEntry], visible: [MeetingEntry]) -> String? {
        if let id, meetings.contains(where: { $0.id == id }) || !entries.contains(where: { $0.id == id }) { return id }
        return visible.first?.id
    }

    /// The row above (-1) or below (1) the selected one. `visible` is `meetings` without the rows of closed days,
    /// so from a selection inside a closed day the arrows go to the nearest row on that side.
    public static func step(from id: String?, by: Int, in meetings: [MeetingEntry], visible: [MeetingEntry]) -> MeetingEntry? {
        if let i = visible.firstIndex(where: { $0.id == id }) {
            return visible.indices.contains(i + by) ? visible[i + by] : nil
        }
        guard let at = meetings.firstIndex(where: { $0.id == id }) else { return visible.first }
        let shown = Set(visible.map(\.id))
        let side = by > 0 ? Array(meetings[(at + 1)...]) : meetings[..<at].reversed()
        return side.first { shown.contains($0.id) }
    }
}
