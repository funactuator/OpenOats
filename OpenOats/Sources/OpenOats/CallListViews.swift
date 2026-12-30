import AppKit
import OatsCore
import SwiftUI

/// The date filter beside search. Off, it is one icon. On, it names the range and clears with one click.
struct DateFilterControl: View {
    @Binding var range: DateFilter

    var body: some View {
        HStack(spacing: Theme.s1) {
            Menu {
                Picker("Show calls from", selection: $range) {
                    ForEach(DateFilter.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                HStack(spacing: Theme.s1) {
                    Image(systemName: "calendar")
                    if range != .all { Text(range.label).font(Theme.meta.weight(.medium)) }
                }
                .foregroundStyle(range == .all ? Theme.ink3 : Theme.accent)
                .padding(.horizontal, Theme.s2 - 2).frame(height: 27)
                .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Filter by date")
            .accessibilityLabel("Date filter: \(range.label)")
            .accessibilityIdentifier("meetings.dateFilter")
            if range != .all {
                Button { range = .all } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 22, height: 27).contentShape(Rectangle())
                }
                    .buttonStyle(.plain).foregroundStyle(Theme.accent)
                    .help("Show all time").accessibilityLabel("Clear date filter")
            }
        }
        .background(range == .all ? .clear : Theme.accent.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: Theme.r1, style: .continuous))
    }
}

/// One day of the call list: the date at the side, then its calls, or how many there are when the day is closed.
struct DayGroup<Rows: View>: View {
    let day: Date
    let count: Int
    let collapsed: Bool
    /// False in search results, which are always open.
    let canCollapse: Bool
    let holdsSelection: Bool
    let toggle: () -> Void
    let setAll: (_ collapsed: Bool) -> Void
    @ViewBuilder let rows: () -> Rows

    @State private var hover = false

    private var calls: String { count == 1 ? "1 call" : "\(count) calls" }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.s1) {
            if canCollapse {
                Button(action: toggle) {
                    VStack(spacing: 2) {
                        DayStamp(day: day)
                        if !collapsed {
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(hover ? Theme.ink : Theme.ink3)
                                .accessibilityHidden(true)
                        }
                    }
                    .background(hover ? Theme.ink.opacity(0.04) : .clear,
                                in: RoundedRectangle(cornerRadius: Theme.r2, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 }
                .help(collapsed ? "Show this day. Option-click: all days" : "Hide this day. Option-click: all days")
                .accessibilityValue(collapsed ? "Closed, \(calls)" : "Open")
                .contextMenu { menu }
            } else {
                DayStamp(day: day)
            }
            if collapsed {
                Button(action: toggle) {
                    HStack(spacing: Theme.s2 - 2) {
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        Text(calls).font(Theme.meta).monospacedDigit()
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Theme.ink3)
                    .padding(.horizontal, Theme.s2 + 2).frame(maxHeight: .infinity)
                    // The open call is inside this day.
                    .background(holdsSelection ? Theme.ink.opacity(0.07) : hover ? Theme.ink.opacity(0.04) : .clear,
                                in: RoundedRectangle(cornerRadius: Theme.r2, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 }
                .contextMenu { menu }
                // The date button already says this.
                .accessibilityHidden(true)
            } else {
                VStack(alignment: .leading, spacing: 2, content: rows)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var menu: some View {
        Button("Collapse All Days") { setAll(true) }
        Button("Expand All Days") { setAll(false) }
    }
}
