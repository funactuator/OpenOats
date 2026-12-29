import Foundation
import OatsCore

private func tracks(_ folder: MeetingFolder) -> (mic: URL, system: URL)? { CleanAudio.pair(in: folder.playableAudio) }

/// `oats compare`: the newest Meetings that can be compared, with the id to pass.
func compareList() {
    let meetings = meetingStore.list().filter { tracks($0) != nil }.suffix(15).reversed()
    print("Pick one, then run: oats compare <id>\n")
    for folder in meetings {
        guard let status = try? folder.readStatus() else { continue }
        let raw = tracks(folder).flatMap { RawMic.url(besides: $0.mic) } != nil
        print("\(folder.id)  \(status.startedAt.formatted(date: .abbreviated, time: .shortened))  "
            + "\(Int((status.length ?? 0) / 60)) min  \(status.title ?? "")\(raw ? "  [raw mic]" : "")")
    }
}

/// `oats compare <id>`: that Meeting's mic cleaned by every echo cleaner, in a new folder in Documents. The Meeting is
/// only read.
func compareCommand(_ id: String) throws {
    guard let folder = meetingStore.folder(id: id) else { throw CLIError("No Meeting \(id). `oats compare` lists them.") }
    guard let tracks = tracks(folder) else { throw CLIError("That Meeting has no finished mic and system audio.") }
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/OpenOats-compare")
    let made = try CleanAudio.compare(mic: tracks.mic, system: tracks.system, in: root, name: id) { cleaner, error in
        log("\(cleaner.name): \(error?.localizedDescription ?? "ready")")
    }
    print(made.path)
}
