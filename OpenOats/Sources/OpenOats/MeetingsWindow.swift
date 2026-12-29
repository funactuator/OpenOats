import AppKit
import OatsCore
import SwiftUI

/// The window: the meeting list on the left, the rendered Meeting file on the right. Drop an audio file to import it.
struct MeetingsWindow: View {
    @ObservedObject var model: AppModel
    @StateObject private var loader = MeetingListLoader()
    private var entries: [MeetingEntry] { loader.entries }
    @State private var renaming: MeetingEntry.ID?
    @State private var deleting: MeetingEntry?
    @State private var problem: String?
    @State private var dropping = false
    @FocusState private var listFocused: Bool
    // One hovered row for the whole list: a row's own hover flag stays on when the list moves under a still cursor.
    @State private var hovered: String?
    @State private var openFolders: Set<String> = []
    @State private var book = FolderBook()
    /// Set while the folders file is there but can't be read.
    @State private var folderProblem: String?
    @State private var prompt: FolderPrompt?
    @State private var folderName = ""
    @State private var removing: FolderBook.Folder?
    /// The auto-add question after a move; nothing but Yes turns it on.
    @State private var asking: (entry: MeetingEntry, folder: FolderBook.Folder)?
    /// The folder row or day heading a dragged Meeting is over.
    @State private var dropTarget: String?
    @State private var query = ""
    @State private var foldersHidden = false
    @FocusState private var searchFocused: Bool

    private enum FolderPrompt {
        case new(moving: MeetingEntry?)
        case rename(FolderBook.Folder)
    }

    private var notesFolder: URL { model.settings.load().notesFolder }
    private var selected: MeetingEntry? { entries.first { $0.id == model.selection } }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 296)
            Theme.line.frame(width: 1)
            detail.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
        }
        .background(Theme.sidebar)
        .ignoresSafeArea()
        .frame(minWidth: 680, minHeight: 440)
        .overlay { if dropping { DropTarget().transition(Theme.reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98))) } }
        .dropDestination(for: URL.self) { urls, _ in importAudio(urls) } isTargeted: { targeted in
            withAnimation(Theme.snappy) { dropping = targeted }
        }
        .onAppear {
            loader.didApply = { ensureSelection($0) }
            refresh()
            listFocused = true
        }
        .onReceive(model.objectWillChange) { _ in
            let store = model.store, folder = notesFolder
            loader.modelChanged({ [model] in Self.inputs(model) }) { [store, folder] in store.entries(notesFolder: folder) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .confirmationDialog("Delete this Meeting?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }) {
            Button("Delete", role: .destructive) { if let entry = deleting { perform { try model.store.delete(entry) } } }
        } message: {
            Text("The Meeting file and its audio are deleted.")
        }
        .alert(problem ?? "", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {}
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Meetings").font(Theme.heading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                Spacer()
                if !entries.isEmpty { Text("\(entries.count)").font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink3) }
                Button { ask(.new(moving: nil)) } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.plain).foregroundStyle(Theme.ink2).disabled(folderProblem != nil)
                    .help("New folder…").accessibilityLabel("New folder")
            }
            .padding(.horizontal, Theme.s5).padding(.top, 44).padding(.bottom, Theme.s3)
            .alert(askTitle, isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }) {
                Button("Yes, Always") {
                    if let asked = asking {
                        changeFolders { $0.setAutoAdd(true, name: asked.entry.title, folder: asked.folder.id, among: entries) }
                    }
                }
                Button("No, Only This One", role: .cancel) {}
            }
            searchField
            if let folderProblem {
                Text(folderProblem).font(Theme.caption).foregroundStyle(Theme.attention).textSelection(.enabled)
                    .padding(.horizontal, Theme.s5).padding(.bottom, Theme.s2)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2, pinnedViews: .sectionHeaders) {
                        let sections = book.sections(searching ? [] : entries)
                        if searching {
                            ForEach(results, id: \.meeting.id) { row($0.meeting, recent: false, folder: $0.folder ?? "No folder") }
                        } else if !sections.folders.isEmpty {
                            Section {
                                if !foldersHidden {
                                    ForEach(sections.folders, id: \.folder.id) { userFolder($0.folder, $0.meetings) }
                                }
                                Theme.line.frame(height: 1).padding(.horizontal, Theme.s3).padding(.vertical, Theme.s3)
                            } header: { foldersHeader }
                        }
                        ForEach(Self.days(CallFolders.items(sections.rest)), id: \.0) { day, items, recent in
                            Section {
                                ForEach(items) { item in
                                    switch item {
                                    case let .meeting(entry): row(entry, recent: recent)
                                    case let .folder(key, name, meetings): folder(key, name, meetings)
                                    }
                                }
                            } header: {
                                sectionHeader(day)
                                    .overlay { DropRing(on: dropTarget == day) }
                                    .onDrop(of: [MeetingDrag.type], isTargeted: targeted(day)) { drop($0, into: nil) }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.s3).padding(.bottom, Theme.s4)
                    .animation(Theme.gentle, value: entries)
                    .animation(Theme.gentle, value: book)
                    // A new list when a title or a folder choice changes: the lazy list otherwise keeps showing old
                    // rows (old title, old menu) for Meetings in a folder.
                    .id(ListIdentity(book: book, titles: entries.map(\.title), query: query))
                }
                // A Meeting picked from elsewhere (a notification, the first one on opening) must be on screen.
                .onChange(of: model.selection, initial: true) { _, id in
                    openFolder(of: id)
                    withAnimation(Theme.snappy) { proxy.scrollTo(id) }
                }
                .onChange(of: entries.isEmpty) { openFolder(of: model.selection) }
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                if direction == .up || direction == .down { step(direction == .up ? -1 : 1) }
            }
            .onKeyPress(.escape) {
                guard searching else { return .ignored }
                query = ""
                return .handled
            }
            .onKeyPress(.return) { selected.map { beginRename($0) } != nil ? .handled : .ignored }
            .onDeleteCommand { if let entry = selected, !entry.isBusy { deleting = entry } }
            .overlay {
                if searching, !entries.isEmpty, results.isEmpty {
                    Text("No Meeting or folder name matches.").font(Theme.meta).foregroundStyle(Theme.ink3).padding(Theme.s5)
                }
                if entries.isEmpty {
                    Text("Your Meetings will appear here.").font(Theme.meta).foregroundStyle(Theme.ink3).padding(Theme.s5)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.list")
        .alert(promptTitle, isPresented: Binding { prompt != nil } set: { if !$0 { prompt = nil } }) {
            TextField("Folder name", text: $folderName)
            Button("Save") { savePrompt() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove the folder “\(removing?.name ?? "")”?",
                            isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }) {
            Button("Remove Folder") { if let folder = removing { changeFolders { $0.remove(folder: folder.id) } } }
        } message: {
            Text("Only the grouping is removed. Its Meetings and files stay.")
        }
    }

    private struct ListIdentity: Hashable {
        let book: FolderBook
        let titles: [String]
        let query: String
    }

    // MARK: Search

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var results: [(meeting: MeetingEntry, folder: String?)] { book.search(query, in: entries) }

    private var searchField: some View {
        HStack(spacing: Theme.s2) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3).accessibilityHidden(true)
            TextField("Search names and folders", text: $query)
                .textFieldStyle(.plain).font(Theme.ui).foregroundStyle(Theme.ink)
                .focused($searchFocused)
                .onKeyPress(.upArrow) { step(-1); return .handled }
                .onKeyPress(.downArrow) { step(1); return .handled }
                .onExitCommand { query = ""; listFocused = true }
                .accessibilityIdentifier("meetings.search")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Theme.ink3).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.s3).padding(.vertical, Theme.s2 - 2)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.r1, style: .continuous))
        .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s2)
        .background { Button("Find") { searchFocused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
    }

    /// The row above (-1) or below (1) the selected one.
    private func step(_ by: Int) {
        let rows: [MeetingEntry]
        if searching {
            rows = results.map(\.meeting)
        } else {
            let sections = book.sections(entries)
            rows = sections.folders.flatMap { !foldersHidden && openFolders.contains(Self.openKey($0.folder)) ? $0.meetings : [] }
                + CallFolders.visible(CallFolders.items(sections.rest), open: openFolders)
        }
        let next = rows.firstIndex { $0.id == model.selection }.map { $0 + by } ?? 0
        guard rows.indices.contains(next) else { return }
        // Typing goes on in the search field while the arrows move the selection.
        if searchFocused { withAnimation(Theme.snappy) { model.selection = rows[next].id } } else { select(rows[next]) }
    }

    private var foldersHeader: some View {
        Button { withAnimation(Theme.snappy) { foldersHidden.toggle() } } label: {
            HStack(spacing: Theme.s1) {
                sectionHeader("Folders")
                Image(systemName: foldersHidden ? "chevron.right" : "chevron.down").font(Theme.meta).foregroundStyle(Theme.ink3)
                    .padding(.trailing, Theme.s3).padding(.top, Theme.s2)
            }
            .background(Theme.sidebar)
        }
        .buttonStyle(.plain)
        .accessibilityValue(foldersHidden ? "closed" : "open")
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(Theme.eyebrow).textCase(.uppercase).tracking(0.6).foregroundStyle(Theme.ink3)
            .padding(.horizontal, Theme.s3).padding(.top, Theme.s3).padding(.bottom, Theme.s1 + 2)
            .frame(maxWidth: .infinity, alignment: .leading).background(Theme.sidebar)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Folders

    private static func openKey(_ folder: FolderBook.Folder) -> String { "user:\(folder.id)" }

    @ViewBuilder private func userFolder(_ folder: FolderBook.Folder, _ meetings: [MeetingEntry]) -> some View {
        let key = Self.openKey(folder)
        let open = openFolders.contains(key)
        FolderRow(name: folder.name, count: meetings.count, open: open) { toggleOpen(key) }
            .overlay { DropRing(on: dropTarget == key) }
            .onDrop(of: [MeetingDrag.type], isTargeted: targeted(key)) { drop($0, into: folder.id) }
            .contextMenu {
                Button("Rename Folder…") { ask(.rename(folder)) }
                ForEach(autoChoices(folder.id, meetings), id: \.self) { name in
                    Toggle("Auto-add “\(name)” calls", isOn: Binding { book.autoAdds(name, to: folder.id) } set: { on in
                        changeFolders { $0.setAutoAdd(on, name: name, folder: folder.id, among: entries) }
                    })
                }
                Divider()
                Button("Remove Folder…") { removing = folder }
            }
        if open {
            AutoAddNote(names: book.autoNames(in: folder.id))
            ForEach(meetings) { row($0, recent: false).padding(.leading, Theme.s4) }
        }
    }

    @ViewBuilder private func folderActions(_ entry: MeetingEntry) -> some View {
        let current = book.folder(of: entry)
        Menu("Move to Folder") {
            ForEach(book.sections([]).folders.map(\.folder)) { folder in
                Toggle(folder.name, isOn: Binding { current?.id == folder.id } set: { _ in move(entry, to: folder.id) })
            }
            if !book.folders.isEmpty { Divider() }
            Button("New Folder…") { ask(.new(moving: entry)) }
            if current != nil { Button("Remove from Folder") { takeOut(entry) } }
        }
        .disabled(folderProblem != nil)
        if let current, !FolderBook.isGeneric(entry) {
            Toggle("Auto-add “\(entry.title)” calls to “\(current.name)”",
                   isOn: Binding { book.autoAdds(entry.title, to: current.id) } set: { on in
                       changeFolders { $0.setAutoAdd(on, name: entry.title, folder: current.id, among: entries) }
                   })
        }
    }

    private func move(_ entry: MeetingEntry, to id: String) {
        guard book.folder(of: entry)?.id != id else { return }
        changeFolders { $0.move(entry, to: id) }
        openFolders.insert("user:\(id)")
        askAutoAdd(entry, id)
    }

    /// On the next turn: a second pop-up can't open while the first one is closing.
    private func askAutoAdd(_ entry: MeetingEntry, _ id: String) {
        DispatchQueue.main.async {
            guard book.folder(of: entry)?.id == id, book.asks(entry, to: id), let folder = book.folder(id) else { return }
            asking = (entry, folder)
        }
    }

    private var askTitle: String {
        "Also put calls named “\(asking?.entry.title ?? "")” in “\(asking?.folder.name ?? "")” from now on?"
    }

    /// The names the folder menu can turn auto-add on or off for.
    private func autoChoices(_ id: String, _ meetings: [MeetingEntry]) -> [String] {
        var seen = Set<String>()
        return (book.autoNames(in: id) + meetings.filter { !FolderBook.isGeneric($0) }.map(\.title))
            .filter { seen.insert(CallFolders.key($0)).inserted }
    }

    private func takeOut(_ entry: MeetingEntry) {
        changeFolders { $0.takeOut(entry, among: entries) }
    }

    /// A row dropped on a folder (`id`) or on a day heading (nil: out of its folder).
    private func drop(_ providers: [NSItemProvider], into id: String?) -> Bool {
        guard folderProblem == nil, let provider = providers.first else { return false }
        _ = provider.loadDataRepresentation(forTypeIdentifier: MeetingDrag.type.identifier) { data, _ in
            guard let data, let meeting = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                guard let entry = entries.first(where: { $0.id == meeting }) else { return }
                if let id { move(entry, to: id) } else if book.folder(of: entry) != nil { takeOut(entry) }
            }
        }
        return true
    }

    private func targeted(_ key: String) -> Binding<Bool> {
        Binding { dropTarget == key } set: { on in
            if on { dropTarget = key } else if dropTarget == key { dropTarget = nil }
        }
    }

    private var promptTitle: String {
        if case .rename = prompt { "Rename folder" } else { "New folder" }
    }

    private func ask(_ next: FolderPrompt) {
        if case let .rename(folder) = next { folderName = folder.name } else { folderName = "" }
        prompt = next
    }

    private func savePrompt() {
        let name = folderName
        switch prompt {
        case let .new(entry):
            var id: String?
            changeFolders { book in
                let made = try book.create(name)
                if let entry { book.move(entry, to: made) }
                id = made
            }
            if let entry, let id {
                openFolders.insert("user:\(id)")
                askAutoAdd(entry, id)
            }
        case let .rename(folder):
            changeFolders { try $0.rename(folder: folder.id, to: name) }
        case nil: break
        }
    }

    private func changeFolders(_ change: (inout FolderBook) throws -> Void) {
        do {
            book = try FolderFile(store: model.store).update(change)
            folderProblem = nil
        } catch {
            problem = error.localizedDescription
            loadFolders()
        }
    }

    /// A file that can't be read shows no folders, so every Meeting is in the list.
    private func loadFolders() {
        do {
            book = try FolderFile(store: model.store).load()
            folderProblem = nil
        } catch {
            book = FolderBook()
            folderProblem = error.localizedDescription
        }
    }

    private func toggleOpen(_ key: String) {
        withAnimation(Theme.snappy) { if openFolders.contains(key) { openFolders.remove(key) } else { openFolders.insert(key) } }
    }

    private func row(_ entry: MeetingEntry, recent: Bool, folder: String? = nil) -> some View {
        MeetingRow(entry: entry, folder: folder, recent: recent, selected: entry.id == model.selection, focused: listFocused, hover: hovered == entry.id)
            .id(entry.id)
            .onDrag { MeetingDrag.provider(entry.id) }
            .onHover { inside in if inside { hovered = entry.id } else if hovered == entry.id { hovered = nil } }
            .onTapGesture { select(entry) }
            .contextMenu { actions(entry) }
            .accessibilityAction { select(entry) }
            .transition(Theme.rise)
    }

    /// The Meetings of one name: a header that opens and closes, and their rows with full dates.
    @ViewBuilder private func folder(_ key: String, _ name: String, _ meetings: [MeetingEntry]) -> some View {
        let open = openFolders.contains(key)
        FolderRow(name: name, count: meetings.count, open: open, sameName: true) { toggleOpen(key) }
        if open {
            ForEach(meetings) { row($0, recent: false).padding(.leading, Theme.s4) }
        }
    }

    private func openFolder(of id: String?) {
        if let entry = entries.first(where: { $0.id == id }), let folder = book.folder(of: entry) {
            foldersHidden = false
            openFolders.insert(Self.openKey(folder))
        }
        for case let .folder(key, _, meetings) in CallFolders.items(book.sections(entries).rest) where meetings.contains(where: { $0.id == id }) {
            openFolders.insert(key)
        }
    }

    private func select(_ entry: MeetingEntry) {
        listFocused = true
        if renaming != entry.id { renaming = nil }
        withAnimation(Theme.snappy) { model.selection = entry.id }
    }

    /// Rows grouped under Today, Yesterday, a weekday of the last week (`recent`: rows show only the time), or the month.
    static func days(_ items: [CallFolders.Item]) -> [(String, [CallFolders.Item], Bool)] {
        let calendar = Calendar.current
        let weekAgo = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -6, to: .now)!)
        var groups: [(String, [CallFolders.Item], Bool)] = []
        for item in items {
            let date = item.date, recent = date >= weekAgo
            let day = calendar.isDateInToday(date) ? "Today" : calendar.isDateInYesterday(date) ? "Yesterday"
                : recent ? date.formatted(.dateTime.weekday(.wide)) : date.formatted(.dateTime.month(.wide).year())
            if groups.last?.0 == day { groups[groups.count - 1].1.append(item) } else { groups.append((day, [item], recent)) }
        }
        return groups
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if entries.isEmpty {
            EmptyMeetings(hotkey: Hotkey.saved?.label, start: model.recorder == nil && !model.starting ? { model.start() } : nil)
        } else if let entry = selected {
            MeetingDetail(
                entry: entry, recording: model.recorder?.folder.id == entry.id, renaming: renaming == entry.id,
                rename: { title in
                    guard renaming == entry.id else { return }
                    renaming = nil
                    guard let title, title != entry.title else { return }
                    perform {
                        // A rename must not move the Meeting out of its folder.
                        if folderProblem == nil, book.folder(of: entry) != nil { changeFolders { $0.keep([entry]) } }
                        let id = try model.store.rename(entry, to: title)
                        if id != entry.id {
                            if folderProblem == nil { changeFolders { $0.meetingRenamed(from: entry.id, to: id) } }
                            model.selection = id
                        }
                        model.syncDrive() // the Drive copy takes the new name
                    }
                },
                retry: { retry(entry) }, stop: { model.stop() }
            ) { actions(entry) }
            .id(entry.id)
            .transition(.opacity)
        } else {
            Text("Select a Meeting").font(Theme.ui).foregroundStyle(Theme.ink3)
        }
    }

    @ViewBuilder private func actions(_ entry: MeetingEntry) -> some View {
        let file = entry.meetingFile
        let audio = entry.audioFiles
        let busy = entry.isBusy
        Button("Rename…") { beginRename(entry) }.disabled(busy)
        Button("Copy") { Self.copy(file) }.disabled(file == nil)
        Button("Open in Editor") { file.map { _ = NSWorkspace.shared.open($0) } }.disabled(file == nil)
        Button("Show in Finder") { file.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }.disabled(file == nil)
        Button("Show Audio in Finder") { NSWorkspace.shared.activateFileViewerSelecting(audio) }.disabled(audio.isEmpty)
        Divider()
        folderActions(entry)
        Divider()
        if case .needsAttention = entry.state { Button("Retry") { retry(entry) } }
        Button("Re-process") { perform { try model.reprocess(entry) } }.disabled(entry.folder == nil || audio.isEmpty || busy)
        Divider()
        Button("Delete…", role: .destructive) { deleting = entry }.disabled(busy)
    }

    private func beginRename(_ entry: MeetingEntry) {
        guard !entry.isBusy else { return }
        model.selection = entry.id
        renaming = entry.id
    }

    /// What of the app model can change the list: recording, Processing and queued Meetings. Picking a row doesn't.
    private static func inputs(_ model: AppModel) -> MeetingListLoader.Inputs {
        .init(recorder: model.recorder?.folder.id, starting: model.starting, startedAt: model.startedAt,
              queue: model.queue.map(\.id), processing: model.processingID)
    }

    private func refresh() {
        loadFolders()
        let store = model.store, folder = notesFolder
        loader.refresh(Self.inputs(model)) { store.entries(notesFolder: folder) }
    }

    private func ensureSelection(_ fresh: [MeetingEntry]) {
        if model.selection == nil || !fresh.contains(where: { $0.id == model.selection }) {
            model.selection = fresh.first?.id
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { problem = error.localizedDescription }
        refresh()
    }

    private func retry(_ entry: MeetingEntry) {
        if let folder = entry.folder { model.enqueue(folder) }
        refresh()
    }

    @discardableResult static func copy(_ file: URL?) -> Bool {
        guard let file, let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    private func importAudio(_ urls: [URL]) -> Bool {
        perform { try model.importAudio(urls) }
        return problem == nil
    }
}

struct MeetingRow: View {
    let entry: MeetingEntry
    /// Shown in search results.
    var folder: String?
    let recent: Bool
    let selected: Bool
    let focused: Bool
    let hover: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.title).font(Theme.uiStrong).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.tail)
            HStack(spacing: Theme.s1 + 2) {
                Text(entry.date.formatted(recent ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated).hour().minute())).fixedSize()
                if let minutes = entry.minutes { Text("·").foregroundStyle(Theme.ink3).accessibilityHidden(true); Text("\(minutes) min").fixedSize() }
                Spacer(minLength: 0)
                StateBadge(state: entry.state).fixedSize().layoutPriority(1)
            }
            .font(Theme.meta).foregroundStyle(Theme.ink2).lineLimit(1)
            if let folder {
                Label(folder, systemImage: "folder").font(Theme.caption).foregroundStyle(Theme.ink3).lineLimit(1)
            }
            if case .needsAttention(let reason) = entry.state {
                Text(reason).font(Theme.meta).foregroundStyle(Theme.ink2).lineLimit(2).padding(.top, 1)
            }
        }
        .padding(.horizontal, Theme.s3).padding(.vertical, Theme.s2 + 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selected {
                // Each row draws its own highlight, so it fades between rows. A highlight shared across rows
                // (matchedGeometryEffect) could be left on the old row when the window opens on a notification.
                RoundedRectangle(cornerRadius: Theme.r2, style: .continuous)
                    .fill(focused ? Theme.accent.opacity(0.14) : Theme.ink.opacity(0.07))
            } else if hover {
                RoundedRectangle(cornerRadius: Theme.r2, style: .continuous).fill(Theme.ink.opacity(0.04))
            }
        }
        .contentShape(Rectangle())
        .animation(Theme.fade, value: hover)
        .animation(Theme.gentle, value: entry.state)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The state beside a row's time: a glyph and a word, never colour alone. Nothing for a finished Meeting.
struct StateBadge: View {
    let state: MeetingEntry.State

    var body: some View {
        if let label = state.label {
            Label {
                Text(label)
            } icon: {
                if state == .recording { Circle().fill(state.color).frame(width: 6, height: 6) } else { Image(systemName: state.symbol) }
            }
            .labelStyle(Tight())
            .font(Theme.meta.weight(.medium)).foregroundStyle(state.color)
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
    }

    private struct Tight: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: Theme.s1) { configuration.icon.imageScale(.small); configuration.title }
        }
    }
}

extension MeetingEntry.State {
    var label: String? {
        switch self {
        case .recording: "Recording"
        case .processing: "Processing"
        case .needsAttention: "Needs attention"
        case .interrupted: "Interrupted"
        case .done: nil
        }
    }

    var symbol: String {
        switch self {
        case .processing: "circle.dotted.circle"
        case .needsAttention: "exclamationmark.triangle.fill"
        default: "bolt.horizontal.circle"
        }
    }

    var color: Color {
        switch self {
        case .recording: Theme.recording
        case .processing: Theme.accent
        case .needsAttention: Theme.attention
        case .interrupted: Theme.interrupted
        case .done: Theme.ink2
        }
    }
}

struct MeetingDetail<Actions: View>: View {
    let entry: MeetingEntry
    let recording: Bool
    let renaming: Bool
    let rename: (String?) -> Void
    let retry: () -> Void
    let stop: () -> Void
    @ViewBuilder let actions: () -> Actions
    /// The Meeting file, read once per file and state change rather than on every render.
    @State private var file: MeetingFileView?
    @StateObject private var player = MeetingPlayer()
    @State private var draft = ""
    @State private var copied = false
    @FocusState private var titleFocused: Bool
    @ObservedObject private var settings = SettingsModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.bottom, Theme.s5)
                if showsCalendarTip { calendarTip.padding(.bottom, Theme.s5).transition(.opacity) }
                banner
                if var file {
                    let _ = file.seek = player.ready ? { player.play(from: $0) } : nil
                    file.equatable().transition(.opacity)
                } else {
                    placeholder.frame(maxWidth: .infinity).padding(.top, Theme.s7).transition(.opacity)
                }
            }
            .frame(maxWidth: Theme.measure, alignment: .leading)
            .padding(.horizontal, Theme.s6).padding(.top, 72).padding(.bottom, Theme.s8)
            .frame(maxWidth: .infinity)
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06)], startPoint: .top, endPoint: .bottom)
            .padding(.top, -4))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if player.ready { PlayerBar(player: player, spaceToggles: !renaming) }
        }
        .overlay(alignment: .topTrailing) { toolbar.padding(.top, Theme.s3).padding(.trailing, Theme.s4) }
        .animation(Theme.gentle, value: entry.state)
        .animation(Theme.gentle, value: file == nil)
        .task(id: entry) {
            file = entry.meetingFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map { MeetingFileView(markdown: $0, title: entry.title) }
        }
        .task(id: entry) { await player.load(entry.playableAudio) }
        .onDisappear { player.unload() }
        // A closed window keeps its views alive, so stop playback here.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            let window = note.object as? NSWindow
            if window?.identifier?.rawValue.hasPrefix(AppActions.mainWindowID) == true || window?.title == "OpenOats" { player.pause() }
        }
        .onChange(of: renaming, initial: true) { _, on in
            guard on else { return }
            draft = entry.title
            DispatchQueue.main.async { titleFocused = true }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HStack(spacing: Theme.s2) {
                Text(entry.date.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute()))
                if let minutes = entry.minutes { Text("·").accessibilityHidden(true); Text("\(minutes) min") }
            }
            .font(Theme.meta).foregroundStyle(Theme.ink2)
            if renaming {
                TextField("Title", text: $draft)
                    .textFieldStyle(.plain).font(Theme.title).foregroundStyle(Theme.ink)
                    .focused($titleFocused)
                    .onSubmit { rename(draft) }
                    .onExitCommand { rename(nil) }
                    .onChange(of: titleFocused) { _, focused in if !focused { rename(draft) } }
                    .overlay(alignment: .bottom) { Capsule().fill(Theme.accent).frame(height: 2).offset(y: 4) }
            } else {
                Text(entry.title).font(Theme.title).foregroundStyle(Theme.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    /// Offered once, on a finished Meeting, until the user turns calendar titles on or says Not Now.
    private var showsCalendarTip: Bool {
        settings.settings.titleFromCalendar == nil && !settings.calendarDenied && entry.state == .done && entry.folder != nil && !renaming
    }

    private var calendarTip: some View {
        HStack(spacing: Theme.s3) {
            Label("Name Meetings after your calendar events?", systemImage: "calendar").foregroundStyle(Theme.ink2)
            Button("Turn On") { withAnimation(Theme.gentle) { settings.setCalendarTitles(true) } }
                .foregroundStyle(Theme.accent).fontWeight(.medium)
            Button("Not Now") { withAnimation(Theme.gentle) { settings.setCalendarTitles(false) } }
                .foregroundStyle(Theme.ink3)
        }
        .font(Theme.meta)
        .buttonStyle(.plain)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.calendarTip")
    }

    @ViewBuilder private var banner: some View {
        switch entry.state {
        case .needsAttention(let reason):
            Notice(tint: Theme.attention, symbol: "exclamationmark.triangle.fill", title: "Needs attention", detail: reason) {
                Button("Retry", action: retry).buttonStyle(PillButtonStyle(tint: Theme.attention))
            }
        case .interrupted:
            Notice(tint: Theme.interrupted, symbol: "bolt.horizontal.circle", title: "Interrupted",
                   detail: "The recording ended without Stop, so the end of this Meeting may be missing.") { EmptyView() }
        case .processing where file != nil:
            Notice(tint: Theme.accent, symbol: "circle.dotted.circle", title: "Processing",
                   detail: "This Meeting file is replaced when Processing finishes.") { EmptyView() }
        default: EmptyView()
        }
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: Theme.s3) {
            switch entry.state {
            case .recording:
                Circle().fill(Theme.recording).frame(width: 12, height: 12)
                    .background(Circle().fill(Theme.recording.opacity(0.15)).frame(width: 32, height: 32))
                    .padding(.bottom, Theme.s2)
                Text(entry.date, style: .timer).font(Theme.clock).foregroundStyle(Theme.ink)
                Text("Recording. The Meeting file appears here after you stop.").font(Theme.ui).foregroundStyle(Theme.ink2)
                if recording {
                    Button("Stop Recording", action: stop).buttonStyle(PillButtonStyle(tint: Theme.recording)).padding(.top, Theme.s2)
                }
            case .processing:
                ProcessingBar(running: true).frame(width: 160).padding(.bottom, Theme.s2)
                Text("Processing").font(Theme.display).foregroundStyle(Theme.ink)
                Text("Transcribing the Mic and System tracks. The Meeting file appears here when it's ready.")
                    .font(Theme.ui).foregroundStyle(Theme.ink2)
            case .needsAttention:
                Text("No Meeting file yet. Retry picks up where Processing stopped.").font(Theme.ui).foregroundStyle(Theme.ink3)
            default:
                Text("The Meeting file isn't in your notes folder.").font(Theme.ui).foregroundStyle(Theme.ink3)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            Button {
                copyFile()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").contentTransition(.symbolEffect(.replace))
            }
            .help("Copy the Meeting file").accessibilityLabel(copied ? "Copied" : "Copy the Meeting file")
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(entry.meetingFile == nil)
            Button { entry.meetingFile.map { _ = NSWorkspace.shared.open($0) } } label: { Image(systemName: "square.and.pencil") }
                .help("Open in Editor").accessibilityLabel("Open in Editor")
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(entry.meetingFile == nil)
            Button { entry.meetingFile.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) } } label: { Image(systemName: "folder") }
                .help("Show in Finder").accessibilityLabel("Show in Finder")
                .disabled(entry.meetingFile == nil)
            Menu { actions() } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .help("More actions").accessibilityLabel("More actions")
        }
        .buttonStyle(QuietButtonStyle(square: true))
        .foregroundStyle(Theme.ink2)
    }

    private func copyFile() {
        guard MeetingsWindow.copy(entry.meetingFile) else { return }
        withAnimation(Theme.lively) { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(Theme.gentle) { copied = false }
        }
    }
}

/// A tinted banner above the Meeting file: Needs attention, Interrupted, Processing again.
struct Notice<Trailing: View>: View {
    let tint: Color
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: Theme.s3) {
            Image(systemName: symbol).font(Theme.ui).foregroundStyle(tint).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.uiStrong).foregroundStyle(tint)
                Text(detail).font(Theme.ui).foregroundStyle(Theme.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.s2)
            trailing()
        }
        .padding(Theme.s4)
        .card(tint, radius: Theme.r3)
        .padding(.bottom, Theme.s6)
        .accessibilityElement(children: .contain)
        .transition(Theme.rise)
    }
}

/// No Meetings yet: what to do first.
struct EmptyMeetings: View {
    let hotkey: String?
    let start: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.s4) {
            OatMark(size: 56).padding(.bottom, Theme.s2)
            Text("No Meetings yet").font(Theme.display).foregroundStyle(Theme.ink)
            Text("Start recording from the menu bar, or drop an audio file anywhere in this window to import it.")
                .font(Theme.ui).foregroundStyle(Theme.ink2).multilineTextAlignment(.center).frame(maxWidth: 320)
            if let start {
                Button("Start Recording", action: start).buttonStyle(PillButtonStyle()).padding(.top, Theme.s2)
            }
            if let hotkey {
                Text("or press \(hotkey) anywhere").font(Theme.meta).foregroundStyle(Theme.ink3)
            }
        }
        .padding(Theme.s6)
    }
}

/// Shown while a file is dragged over the window.
struct DropTarget: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            Theme.canvas.opacity(0.8)
            RoundedRectangle(cornerRadius: Theme.r3, style: .continuous)
                .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .background(RoundedRectangle(cornerRadius: Theme.r3, style: .continuous).fill(Theme.accent.opacity(0.04)))
                .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s4).padding(.top, 36)
            VStack(spacing: Theme.s3) {
                Image(systemName: "arrow.down.to.line").font(.system(size: 28, weight: .medium)).foregroundStyle(Theme.accent)
                    .frame(width: 64, height: 64).background(Circle().fill(Theme.accent.opacity(0.12)))
                Text("Drop to import").font(Theme.display).foregroundStyle(Theme.ink)
                Text("One audio file becomes a new Meeting.").font(Theme.ui).foregroundStyle(Theme.ink2)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
