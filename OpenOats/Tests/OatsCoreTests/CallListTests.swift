import Foundation
@testable import OatsCore
import Testing

@Suite struct CallListTests {
    static func calendar(firstWeekday: Int = 2) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.firstWeekday = firstWeekday
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        Self.calendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func call(_ id: String, _ date: Date) -> MeetingEntry {
        MeetingEntry(id: id, title: id, date: date, duration: nil, state: .done)
    }

    func ids(_ filter: DateFilter, _ entries: [MeetingEntry], now: Date, firstWeekday: Int = 2) -> [String] {
        filter.apply(entries, now: now, calendar: Self.calendar(firstWeekday: firstWeekday)).map(\.id)
    }

    /// 2027-01-01 is a Friday.
    @Test func rangesAcrossAYearEdge() {
        let now = date(2027, 1, 1)
        let calls = [call("today", now), call("monday", date(2026, 12, 28, 0)), call("sunday", date(2026, 12, 27, 23)),
                     call("december", date(2026, 12, 1, 0)), call("november", date(2026, 11, 30, 23)),
                     call("2025", date(2025, 12, 31, 23))]
        #expect(ids(.all, calls, now: now) == calls.map(\.id))
        #expect(ids(.thisWeek, calls, now: now) == ["today", "monday"])
        #expect(ids(.lastWeek, calls, now: now) == ["sunday"])
        #expect(ids(.thisMonth, calls, now: now) == ["today"])
        #expect(ids(.lastMonth, calls, now: now) == ["monday", "sunday", "december"])
        #expect(ids(.thisYear, calls, now: now) == ["today"])
        #expect(ids(.lastYear, calls, now: now) == ["monday", "sunday", "december", "november"])
    }

    @Test func weekStartFollowsTheCalendar() {
        let calls = [call("sunday", date(2027, 1, 3))]
        let monday = date(2027, 1, 4)
        #expect(ids(.thisWeek, calls, now: monday, firstWeekday: 2) == [])
        #expect(ids(.lastWeek, calls, now: monday, firstWeekday: 2) == ["sunday"])
        #expect(ids(.thisWeek, calls, now: monday, firstWeekday: 1) == ["sunday"])
    }

    @Test func theEndOfARangeIsNotInIt() {
        let calls = [call("first", date(2027, 1, 1, 0))]
        #expect(ids(.lastMonth, calls, now: date(2027, 1, 15)) == [])
        #expect(ids(.thisMonth, calls, now: date(2027, 1, 15)) == ["first"])
    }

    @Test func selectionStaysInTheList() {
        let day = date(2027, 1, 1)
        let a = call("a", day), b = call("b", day), c = call("c", day)
        let pick = { (id: String?, list: [MeetingEntry], rows: [MeetingEntry]) in
            CallList.selection(id, entries: [a, b, c], in: list, visible: rows)
        }
        #expect(pick("b", [a, b], [a, b]) == "b")
        #expect(pick("b", [a, b], [a]) == "b", "in a closed day")
        #expect(pick("c", [a, b], [a, b]) == "a")
        #expect(pick("c", [], []) == nil)
        #expect(pick(nil, [b], [b]) == "b")
        #expect(pick("new recording", [a], [a]) == "new recording")
    }

    @Test func emptyList() {
        for filter in DateFilter.allCases { #expect(filter.apply([]).isEmpty) }
        #expect(CollapsedDays().visible([]).isEmpty)
        #expect(CallList.step(from: nil, by: 1, in: [], visible: []) == nil)
    }

    @Test func closedDaysAreKeptAndHideTheirCalls() {
        let calendar = Self.calendar()
        var days = CollapsedDays()
        days.set(true, [date(2026, 12, 30, 9), date(2025, 12, 30)], calendar: calendar)
        let kept = CollapsedDays(rawValue: days.rawValue)
        #expect(kept == days)
        #expect(kept.contains(date(2026, 12, 30, 23), calendar: calendar))
        #expect(!kept.contains(date(2026, 12, 29), calendar: calendar))
        #expect(kept.visible([call("a", date(2026, 12, 30)), call("b", date(2026, 12, 29))], calendar: calendar).map(\.id) == ["b"])
        days.set(false, [date(2026, 12, 30), date(2025, 12, 30)], calendar: calendar)
        #expect(days == CollapsedDays())
    }

    @Test func arrowsSkipClosedDays() {
        let calls = ["a", "b", "c", "d"].map { call($0, date(2026, 12, 30)) }
        let visible = [calls[0], calls[3]]
        func step(_ id: String?, _ by: Int) -> String? { CallList.step(from: id, by: by, in: calls, visible: visible)?.id }
        #expect(step("a", 1) == "d")
        #expect(step("d", -1) == "a")
        #expect(step("d", 1) == nil)
        #expect(step("b", 1) == "d")
        #expect(step("c", -1) == "a")
        #expect(step(nil, 1) == "a")
    }
}
