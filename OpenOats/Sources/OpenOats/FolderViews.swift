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

/// A line of the folder column: icon, name and how many calls.
struct FolderItem: View {
    let name: String
    let symbol: String
    let count: Int
    let on: Bool
    /// Keeps room before the count for the row's "…" menu, which lies over it.
    var hasMenu = false

    var body: some View {
        HStack(spacing: Theme.s2) {
            Image(systemName: symbol).foregroundStyle(on ? Theme.accent : Theme.ink3).frame(width: 18)
            Text(name).font(on ? Theme.uiStrong : Theme.ui).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer(minLength: Theme.s1)
            if hasMenu { Color.clear.frame(width: Self.menuWidth, height: 1) }
            Text("\(count)").font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink3)
        }
        .padding(.horizontal, Theme.s2).frame(height: 30)
        .background(on ? Theme.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: Theme.r1, style: .continuous))
        .contentShape(Rectangle())
    }

    static let menuWidth: CGFloat = 20
}

/// The date beside a day's calls, written once.
struct DayStamp: View {
    let day: Date

    var body: some View {
        VStack(spacing: 0) {
            Text(day.formatted(.dateTime.day())).font(.system(size: 17, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.ink2)
            Text(day.formatted(.dateTime.month(.abbreviated))).font(Theme.caption).foregroundStyle(Theme.ink3)
            if !Calendar.current.isDate(day, equalTo: .now, toGranularity: .year) {
                Text(day.formatted(.dateTime.year())).font(Theme.caption).foregroundStyle(Theme.ink3)
            }
        }
        .frame(width: 34).padding(.top, Theme.s2 - 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
