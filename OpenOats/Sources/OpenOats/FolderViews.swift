import OatsCore
import SwiftUI

/// A folder's row in the list: open or closed, name and count.
struct FolderRow: View {
    let name: String
    let count: Int
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.s2) {
                Image(systemName: open ? "folder.fill" : "folder").foregroundStyle(Theme.ink3)
                Text(name).font(Theme.ui).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer()
                Text("\(count)").font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink3)
                Image(systemName: open ? "chevron.down" : "chevron.right").font(Theme.meta).foregroundStyle(Theme.ink3)
            }
            .padding(.horizontal, Theme.s3).padding(.vertical, Theme.s2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(count) meetings")
        .accessibilityValue(open ? "open" : "closed")
    }
}

/// Under an open folder: which names go there on their own.
struct AutoAddNote: View {
    let on: Bool
    let names: [String]

    var body: some View {
        Text(!on ? "Auto-add is off." : names.isEmpty ? "No auto-add yet." : "Auto-adds: \(names.joined(separator: ", "))")
            .font(Theme.caption).foregroundStyle(Theme.ink3).lineLimit(2)
            .padding(.horizontal, Theme.s3).padding(.leading, Theme.s4)
            .help("Right-click the folder to change this")
    }
}
