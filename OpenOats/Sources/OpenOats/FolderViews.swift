import OatsCore
import SwiftUI
import UniformTypeIdentifiers

/// A dragged meeting row: its id, in a type of its own, so a file or text drag never lands on a folder or heading.
/// Built from a tag: a type that Info.plist doesn't declare never reached the drop targets.
enum MeetingDrag {
    static let type = UTType(tag: "oatsmeetingrow", tagClass: .filenameExtension, conformingTo: .data)!

    static func provider(_ id: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { done in
            done(Data(id.utf8), nil)
            return nil
        }
        return provider
    }
}

/// The outline of what a dragged row will drop on.
struct DropRing: View {
    let on: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.r2, style: .continuous)
            .strokeBorder(Theme.accent, lineWidth: 2).opacity(on ? 1 : 0).allowsHitTesting(false)
    }
}

/// A folder's row in the list: open or closed, name and count.
struct FolderRow: View {
    let name: String
    let count: Int
    let open: Bool
    /// Calls of one name grouped by the app, not a folder the owner made: another icon.
    var sameName = false
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.s2) {
                Image(systemName: sameName ? (open ? "square.stack.fill" : "square.stack") : open ? "folder.fill" : "folder").foregroundStyle(Theme.ink3)
                Text(name).font(Theme.ui).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer()
                Text("\(count)").font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink3)
                Image(systemName: open ? "chevron.down" : "chevron.right").font(Theme.meta).foregroundStyle(Theme.ink3)
            }
            .padding(.horizontal, Theme.s3).padding(.vertical, Theme.s2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(sameName ? "Calls with the same name, grouped by the app" : "")
        .accessibilityLabel(sameName ? "\(name), \(count) calls with this name" : "\(name), \(count) meetings")
        .accessibilityValue(open ? "open" : "closed")
    }
}

/// Under an open folder: which names go there on their own.
struct AutoAddNote: View {
    let names: [String]

    var body: some View {
        Text(names.isEmpty ? "No auto-add." : "Auto-adds: \(names.joined(separator: ", "))")
            .font(Theme.caption).foregroundStyle(Theme.ink3).lineLimit(2)
            .padding(.horizontal, Theme.s3).padding(.leading, Theme.s4)
            .help("Right-click the folder to change this")
    }
}
