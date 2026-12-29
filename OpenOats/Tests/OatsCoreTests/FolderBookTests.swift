import Foundation
@testable import OatsCore
import Testing

@Suite struct FolderBookTests {
    private func entry(_ id: String, _ title: String) -> MeetingEntry {
        MeetingEntry(id: id, title: title, date: Date(timeIntervalSince1970: 0), duration: nil,
                     state: .done, folder: nil, meetingFile: nil)
    }

    private func ids(_ book: FolderBook, _ folder: String, _ entries: [MeetingEntry]) -> [String] {
        book.sections(entries).folders.first { $0.folder.id == folder }?.meetings.map(\.id) ?? []
    }

    @Test func movingOneMeetingAlsoTakesItsNameOldAndNew() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Standup"), entry("b", "standup "), entry("c", "Lunch")]
        book.move(all[0], to: work, among: all)
        #expect(ids(book, work, all) == ["a", "b"])
        #expect(ids(book, work, all + [entry("d", "STANDUP")]) == ["a", "b", "d"])
        #expect(book.sections(all).rest.map(\.id) == ["c"])
        #expect(book.autoNames(in: work) == ["Standup"])
    }

    @Test func theOwnersChoiceWinsOverTheName() throws {
        var book = FolderBook()
        let work = try book.create("Work"), home = try book.create("Home")
        let all = [entry("a", "Asha"), entry("b", "Asha"), entry("c", "Asha")]
        book.move(all[0], to: work, among: all)
        book.takeOut(all[1])
        #expect(ids(book, work, all) == ["a", "c"])
        // The rule follows the newest choice; what it had filed stays.
        book.move(all[1], to: home, among: all)
        #expect(ids(book, work, all) == ["a", "c"])
        #expect(ids(book, home, all) == ["b"])
        #expect(ids(book, home, all + [entry("d", "Asha")]) == ["b", "d"])
    }

    @Test func autoAddTurnedOffForANameStaysOffAndMovesNothing() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Asha"), entry("b", "Asha")]
        book.move(all[0], to: work, among: all)
        book.setAutoAdd(false, name: "Asha", folder: work, among: all)
        let new = entry("c", "Asha")
        #expect(ids(book, work, all + [new]) == ["a", "b"])
        book.move(new, to: work, among: all + [new])
        #expect(!book.autoAdds("Asha", to: work))
        book.setAutoAdd(true, name: "Asha", folder: work, among: all)
        #expect(book.autoAdds("asha", to: work))
    }

    @Test func autoAddTurnedOffForAFolder() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Asha"), entry("b", "Asha")]
        book.move(all[0], to: work, among: all)
        book.setAutoAdd(false, folder: work, among: all)
        #expect(ids(book, work, all + [entry("c", "Asha")]) == ["a", "b"])
    }

    @Test func removingAFolderOnlyUngroups() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Asha"), entry("b", "Asha")]
        book.move(all[0], to: work, among: all)
        book.remove(folder: work)
        #expect(book.folders.isEmpty)
        #expect(book.sections(all).rest == all)
    }

    @Test func folderNames() throws {
        var book = FolderBook()
        let work = try book.create(" Work ")
        #expect(try book.create("work") == work)
        _ = try book.create("Home")
        #expect(throws: FolderBook.NameError.taken("Home")) { try book.rename(folder: work, to: "home") }
        #expect(throws: FolderBook.NameError.empty) { try book.create("  ") }
        try book.rename(folder: work, to: "Office")
        #expect(book.folder(work)?.name == "Office")
    }

    @Test func aRenamedMeetingStays() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Asha"), entry("/n/b.md", "Asha")]
        book.move(all[0], to: work, among: all)
        book.keep([all[1]])
        book.meetingRenamed(from: "/n/b.md", to: "/n/c.md")
        #expect(ids(book, work, [entry("/n/c.md", "Other")]) == ["/n/c.md"])
    }

    @Test func savedReadAndABrokenFileIsLeftAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = FolderFile(url: dir.appendingPathComponent("folders.json"))
        #expect(try file.load() == FolderBook())
        let saved = try file.update { _ = try $0.create("Work") }
        #expect(try file.load() == saved)
        for bad in ["not json", #"{"version":2,"folders":[],"pins":{},"rules":{}}"#] {
            try Data(bad.utf8).write(to: file.url)
            #expect(throws: FolderFile.Unreadable.self) { try file.load() }
            #expect(throws: FolderFile.Unreadable.self) { try file.update { _ = try $0.create("New") } }
            #expect(try String(contentsOf: file.url, encoding: .utf8) == bad)
        }
    }
}
