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

    @Test func aMoveFilesOnlyThatMeeting() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Standup"), entry("b", "Standup"), entry("c", "Standup"), entry("d", "Lunch")]
        book.move(all[0], to: work)
        #expect(ids(book, work, all + [entry("e", "Standup")]) == ["a"])
        #expect(book.autoNames(in: work).isEmpty)
        // The rest of the name still group on their own.
        #expect(CallFolders.items(book.sections(all).rest).map(\.id) == ["folder:standup", "d"])
    }

    @Test func yesTakesTheUnfiledAndLaterCallsOfTheName() throws {
        var book = FolderBook()
        let work = try book.create("Work"), home = try book.create("Home")
        let all = [entry("a", "Asha"), entry("b", "asha "), entry("c", "Asha")]
        book.move(all[2], to: home)
        book.move(all[0], to: work)
        #expect(book.asks(all[0], to: work))
        book.setAutoAdd(true, name: "Asha", folder: work, among: all)
        #expect(!book.asks(all[0], to: work))
        #expect(ids(book, work, all + [entry("d", "ASHA")]) == ["a", "b", "d"])
        #expect(ids(book, home, all) == ["c"])
    }

    @Test func offOrTakenOutEndsAutoAddAndMovesNothing() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Asha"), entry("b", "Asha"), entry("c", "Asha")]
        book.move(all[0], to: work)
        book.setAutoAdd(true, name: "Asha", folder: work, among: all)
        book.takeOut(all[1], among: all)
        #expect(!book.autoAdds("Asha", to: work))
        #expect(ids(book, work, all + [entry("d", "Asha")]) == ["a", "c"])
        book.setAutoAdd(true, name: "Asha", folder: work, among: all)
        book.setAutoAdd(false, name: "Asha", folder: work, among: all)
        #expect(ids(book, work, all + [entry("d", "Asha")]) == ["a", "c"])
    }

    @Test func genericNamesAreNotAskedAbout() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let fallback = MeetingFileWriter.fallbackTitle(Date(timeIntervalSince1970: 0))
        for title in ["", "Meeting", "Zoom Meeting", "Google Meet", "WhatsApp call", fallback] {
            #expect(!book.asks(entry("a", title), to: work), "\(title)")
        }
        #expect(book.asks(entry("a", "Asha Rao"), to: work))
    }

    @Test func removingAFolderOnlyUngroups() throws {
        var book = FolderBook()
        let work = try book.create("Work")
        let all = [entry("a", "Asha"), entry("b", "Asha")]
        book.setAutoAdd(true, name: "Asha", folder: work, among: all)
        book.remove(folder: work)
        #expect(book.folders.isEmpty)
        #expect(book.sections(all).rest == all)
    }

    @Test func searchMatchesMeetingAndFolderNames() throws {
        var book = FolderBook()
        let work = try book.create("Clients")
        let all = [entry("a", "Ásha sync"), entry("b", "Lunch"), entry("c", "Vendor call")]
        book.move(all[2], to: work)
        #expect(book.search("asha SY", in: all).map(\.meeting.id) == ["a"])
        #expect(book.search("client", in: all).map(\.meeting.id) == ["c"])
        #expect(book.search("vendor clients", in: all).first?.folder == "Clients")
        #expect(book.search("zzz", in: all).isEmpty)
    }

    @Test func placesAndDays() throws {
        var book = FolderBook()
        let work = try book.create("Clients")
        func at(_ id: String, _ time: TimeInterval) -> MeetingEntry {
            MeetingEntry(id: id, title: id, date: Date(timeIntervalSince1970: time), duration: nil,
                         state: .done, folder: nil, meetingFile: nil)
        }
        let all = [at("c", 90_000), at("b", 100), at("a", 50)]
        book.move(all[1], to: work)
        #expect(book.meetings(in: .all, of: all) == all)
        #expect(book.meetings(in: .noFolder, of: all).map(\.id) == ["c", "a"])
        #expect(book.meetings(in: .folder(work), of: all).map(\.id) == ["b"])
        #expect(book.meetings(in: .noFolder, query: "clients", of: all).map(\.id) == ["b"])
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(FolderBook.days(all, calendar: utc).map { $0.meetings.map(\.id) } == [["c"], ["b", "a"]])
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
        book.move(all[0], to: work)
        book.setAutoAdd(true, name: "Asha", folder: work, among: [all[0]])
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
