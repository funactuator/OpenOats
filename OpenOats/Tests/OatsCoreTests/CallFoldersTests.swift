import Foundation
@testable import OatsCore
import Testing

@Suite struct CallFoldersTests {
    private func entry(_ id: String, _ title: String, ago: TimeInterval) -> MeetingEntry {
        MeetingEntry(id: id, title: title, date: Date(timeIntervalSince1970: 1_000_000 - ago), duration: nil,
                     state: .done, folder: nil, meetingFile: nil)
    }

    @Test func meetingsWithOneNameShareAFolderAtTheNewest() {
        let items = CallFolders.items([
            entry("a", "Standup", ago: 1), entry("b", "Asha  Rao", ago: 2),
            entry("c", "Lunch", ago: 3), entry("d", "asha rao ", ago: 4),
        ])
        #expect(items.map(\.id) == ["a", "folder:asha rao", "c"])
        guard case let .folder(_, name, meetings) = items[1] else { Issue.record("not a folder"); return }
        #expect(name == "Asha  Rao")
        #expect(meetings.map(\.id) == ["b", "d"])
    }

    @Test func onlyOpenFoldersShowTheirRows() {
        let items = CallFolders.items([entry("a", "X", ago: 1), entry("b", "Y", ago: 2), entry("c", "X", ago: 3)])
        #expect(CallFolders.visible(items, open: []).map(\.id) == ["b"])
        #expect(CallFolders.visible(items, open: ["x"]).map(\.id) == ["a", "c", "b"])
    }
}
