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
    @State private var book = FolderBook()
    /// Set while the folders file is there but can't be read.
    @State private var folderProblem: String?
    @State private var prompt: FolderPrompt?
    @State private var folderName = ""
    @State private var removing: FolderBook.Folder?
    /// The auto-add question after a move; nothing but Yes turns it on.
    @State private var asking: (entry: MeetingEntry, folder: FolderBook.Folder)?
    /// The row of the folder column a dragged Meeting is over.
    @State private var dropTarget: String?
    @State private var query = ""
    @State private var place = FolderBook.Place.all
    @FocusState private var searchFocused: Bool
    @State private var range = DateFilter.all
    @AppStorage("collapsedDays", store: AppModel.shared.settings.defaults) private var collapsed = CollapsedDays()

    private enum FolderPrompt {
        case new(moving: MeetingEntry?)
        case rename(FolderBook.Folder)
    }

    private var notesFolder: URL { model.settings.load().notesFolder }
    private var selected: MeetingEntry? { entries.first { $0.id == model.selection } }

    var body: some View {
        // A narrow window has no room for three columns: the list's title then picks the folder.
        GeometryReader { window in
            let wide = window.size.width >= 880
            HStack(spacing: 0) {
                if wide {
                    folderColumn.frame(width: 188).background(Theme.sidebar)
                    Theme.line.frame(width: 1)
                }
                listColumn(wide: wide).frame(width: 272)
                Theme.line.frame(width: 1)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
            }
            .ignoresSafeArea()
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
        .onChange(of: ListScope(place: place, range: range, searching: searching, book: book)) { keepSelectionInList() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .confirmationDialog("Delete “\(deleting?.title ?? "")”?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }) {
            Button("Move to Trash", role: .destructive) { if let entry = deleting { perform { try model.store.delete(entry) } } }
        } message: {
            Text("It goes to Trash.")
        }
        .alert(problem ?? "", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {}
    }

    // MARK: Folder column

    private var folderColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    folderItem(.all, "All calls", "line.3.horizontal")
                    folderItem(.noFolder, "No folder", "tray")
                    Color.clear.frame(height: Theme.s3)
                    ForEach(sortedFolders) { folder in
                        folderItem(.folder(folder.id), folder.name, "folder", menu: folder)
                            .contextMenu { folderMenu(folder) }
                    }
                }
                .padding(.horizontal, Theme.s2)
            }
            Button { ask(.new(moving: nil)) } label: {
                Label("New folder", systemImage: "plus").font(Theme.ui).foregroundStyle(Theme.ink2)
                    .padding(.horizontal, Theme.s2).frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(folderProblem != nil)
            .padding(Theme.s2)
        }
        .padding(.top, 44)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.folders")
    }

    private var sortedFolders: [FolderBook.Folder] { book.sections([]).folders.map(\.folder) }

    private func folderItem(_ item: FolderBook.Place, _ name: String, _ symbol: String, menu: FolderBook.Folder? = nil) -> some View {
        let on = !searching && place == item
        let key = String(describing: item)
        let count = book.meetings(in: item, of: entries).count
        let button = Button { show(item) } label: {
            FolderItem(name: name, symbol: symbol, count: count, on: on, hasMenu: menu != nil)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        // Over the row, not in it: a menu inside a button's label gets no clicks.
        .overlay(alignment: .trailing) {
            if let menu {
                HStack(spacing: Theme.s2) {
                    Menu { folderMenu(menu) } label: {
                        Image(systemName: "ellipsis").foregroundStyle(Theme.ink2)
                            .frame(width: FolderItem.menuWidth, height: 30).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("Rename or remove").accessibilityLabel("Actions for folder \(name)")
                    Text("\(count)").font(Theme.meta).monospacedDigit().hidden()
                }
                .padding(.trailing, Theme.s2)
            }
        }
        .overlay { DropRing(on: dropTarget == key) }
        // "All calls" takes no drop: it says nothing about a folder.
        return Group {
            switch item {
            case .all: button
            case .noFolder: button.onDrop(of: [MeetingDrag.type], isTargeted: targeted(key)) { drop($0, into: nil) }
            case let .folder(id): button.onDrop(of: [MeetingDrag.type], isTargeted: targeted(key)) { drop($0, into: id) }
            }
        }
    }

    @ViewBuilder private func folderMenu(_ folder: FolderBook.Folder) -> some View {
        Button("Rename Folder…") { ask(.rename(folder)) }
        ForEach(autoChoices(folder.id, book.meetings(in: .folder(folder.id), of: entries)), id: \.self) { name in
            Toggle("Auto-add “\(name)” calls", isOn: Binding { book.autoAdds(name, to: folder.id) } set: { on in
                changeFolders { $0.setAutoAdd(on, name: name, folder: folder.id, among: entries) }
            })
        }
        Divider()
        Button("Remove Folder…") { removing = folder }
    }

    private func show(_ item: FolderBook.Place) {
        query = ""
        place = item
        listFocused = true
    }

    // MARK: Call list

    private var shown: [MeetingEntry] { range.apply(unfiltered) }
    private var unfiltered: [MeetingEntry] { book.meetings(in: place, query: query, of: entries) }
    /// The calls with a row on screen. Search results are never hidden by a closed day.
    private var rows: [MeetingEntry] { searching ? shown : collapsed.visible(shown) }
    private var searching: Bool { !query.allSatisfy(\.isWhitespace) }

    private var placeName: String {
        if searching { return "Results" }
        return switch place {
        case .all: "All calls"
        case .noFolder: "No folder"
        case let .folder(id): book.folder(id)?.name ?? "All calls"
        }
    }

    private func listColumn(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                if wide {
                    Text(placeName).font(Theme.heading).foregroundStyle(Theme.ink).lineLimit(1).accessibilityAddTraits(.isHeader)
                } else {
                    Menu(placeName) {
                        Button("All calls") { show(.all) }
                        Button("No folder") { show(.noFolder) }
                        Divider()
                        ForEach(sortedFolders) { folder in Button(folder.name) { show(.folder(folder.id)) } }
                        Button("New Folder…") { ask(.new(moving: nil)) }.disabled(folderProblem != nil)
                        // No folder column here, so the open folder's own actions are in this menu.
                        if !searching, case let .folder(id) = place, let folder = book.folder(id) {
                            Divider()
                            folderMenu(folder)
                        }
                    }
                    .menuStyle(.borderlessButton).font(Theme.heading).fixedSize()
                }
                Spacer()
                if !entries.isEmpty { Text("\(shown.count)").font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink3) }
            }
            // Without the folder column the title sits under the window buttons.
            .padding(.horizontal, Theme.s4).padding(.top, wide ? Theme.s4 : 44).padding(.bottom, Theme.s3)
            .alert(askTitle, isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }) {
                Button("Yes, Always") {
                    if let asked = asking {
                        changeFolders { $0.setAutoAdd(true, name: asked.entry.title, folder: asked.folder.id, among: entries) }
                    }
                }
                Button("No, Only This One", role: .cancel) {}
            }
            searchRow
            if let folderProblem {
                Text(folderProblem).font(Theme.caption).foregroundStyle(Theme.attention).textSelection(.enabled)
                    .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s2)
            }
            if !searching, case let .folder(id) = place, !book.autoNames(in: id).isEmpty {
                Text("Auto-adds \(book.autoNames(in: id).joined(separator: ", "))")
                    .font(Theme.meta).foregroundStyle(Theme.ink3).lineLimit(2)
                    .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s2)
            }
            callList(wide: wide)
        }
        .background(Theme.sidebar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.list")
        .alert(promptTitle, isPresented: Binding { prompt != nil } set: { if !$0 { prompt = nil } }) {
            TextField("Folder name", text: $folderName)
            Button("Save") { savePrompt() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove the folder “\(removing?.name ?? "")”?",
                            isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }) {
            Button("Remove Folder") {
                if let folder = removing {
                    if place == .folder(folder.id) { place = .all }
                    changeFolders { $0.remove(folder: folder.id) }
                }
            }
        } message: {
            Text("Only the grouping is removed. Its calls and files stay.")
        }
    }

    private func callList(wide: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.s2) {
                    ForEach(FolderBook.days(shown), id: \.day) { group in
                        DayGroup(day: group.day, count: group.meetings.count,
                                 collapsed: !searching && collapsed.contains(group.day), canCollapse: !searching,
                                 holdsSelection: group.meetings.contains { $0.id == model.selection },
                                 toggle: { toggle(group.day) }, setAll: { setAll($0) }) {
                            ForEach(group.meetings) { row($0) }
                        }
                    }
                }
                .padding(.horizontal, Theme.s2).padding(.bottom, Theme.s4)
                .animation(Theme.gentle, value: entries)
                .animation(Theme.gentle, value: book)
                // A new list when a title or a folder choice changes: the lazy list otherwise keeps showing old
                // rows (old title, old menu).
                .id(ListIdentity(book: book, titles: entries.map(\.title), query: query, place: place, range: range))
            }
            // A Meeting picked from elsewhere (a notification, the first one on opening) must be on screen.
            // `selected`, not the selection: a new recording is selected before the list has it.
            .onChange(of: selected?.id, initial: true) { _, id in
                reveal(id)
                // The lazy list may not have made the row yet: its day first.
                if let day = entries.first(where: { $0.id == id }).map({ Calendar.current.startOfDay(for: $0.date) }) {
                    proxy.scrollTo(day)
                }
                DispatchQueue.main.async { withAnimation(Theme.snappy) { proxy.scrollTo(id) } }
            }
            .onChange(of: entries.isEmpty) { reveal(model.selection) }
            // A call picked from search results stays on screen when the search is cleared.
            .onChange(of: searching) { _, on in
                if !on, shown.contains(where: { $0.id == model.selection }) { reveal(model.selection) }
            }
        }
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            if direction == .up || direction == .down {
                step(direction == .up ? -1 : 1)
            } else if !searching, let entry = shown.first(where: { $0.id == model.selection }) {
                // Left closes the selected call's day, Right opens it.
                collapsed.set(direction == .left, [entry.date])
            }
        }
        .onKeyPress(.escape) {
            guard searching else { return .ignored }
            query = ""
            return .handled
        }
        .onKeyPress(.return) { selectedRow.map { beginRename($0) } != nil ? .handled : .ignored }
        .onDeleteCommand { if let entry = selectedRow, !entry.isBusy { deleting = entry } }
        .overlay(alignment: .top) {
            if shown.isEmpty {
                VStack(spacing: Theme.s3) {
                    Text(emptyText(wide: wide)).font(Theme.meta).foregroundStyle(Theme.ink3).multilineTextAlignment(.center)
                    if hiddenByDate {
                        Button("Show All Time") { range = .all }.buttonStyle(PillButtonStyle(filled: false))
                    }
                }
                .padding(Theme.s5)
            }
        }
    }

    /// The date filter is why the list is empty.
    private var hiddenByDate: Bool { range != .all && shown.isEmpty && !unfiltered.isEmpty }

    private func emptyText(wide: Bool) -> String {
        if entries.isEmpty { return "Your calls will appear here." }
        if hiddenByDate {
            let when = range.label.lowercased()
            if searching { return "No call or folder named “\(query)” \(when)." }
            return switch place {
            case .all: "No calls \(when)."
            case .noFolder: "No calls without a folder \(when)."
            case .folder: "No calls in “\(placeName)” \(when)."
            }
        }
        if searching { return "No call or folder is named “\(query)”." }
        if place == .noFolder { return "Every call is in a folder." }
        return wide ? "No calls here yet. Drag a call onto this folder." : "No calls here yet.\n\nIn All calls, right-click a call."
    }

    /// A newly selected Meeting that the list doesn't show (a new recording, a notification) brings up "All calls",
    /// without the date filter if that hides it, and opens its day.
    private func reveal(_ id: String?) {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        if !shown.contains(where: { $0.id == id }) {
            query = ""
            place = .all
            if range.apply([entry]).isEmpty { range = .all }
        }
        if !searching, collapsed.contains(entry.date) { collapsed.set(false, [entry.date]) }
    }

    /// What decides which calls the list holds, apart from the calls themselves and the words of a search.
    private struct ListScope: Equatable {
        let place: FolderBook.Place
        let range: DateFilter
        let searching: Bool
        let book: FolderBook
    }

    /// The right side never shows a call that isn't in the list. Typing a search doesn't switch calls.
    private func keepSelectionInList() {
        guard !searching else { return }
        let next = CallList.selection(model.selection, entries: entries, in: shown, visible: rows)
        guard next != model.selection else { return }
        renaming = nil
        model.selection = next
    }

    /// The selected Meeting, only while its row is on screen: keys don't act on a hidden row.
    private var selectedRow: MeetingEntry? { rows.first { $0.id == model.selection } }

    private func toggle(_ day: Date) {
        if NSEvent.modifierFlags.contains(.option) { return setAll(!collapsed.contains(day)) }
        withAnimation(Theme.snappy) { collapsed.set(!collapsed.contains(day), [day]) }
    }

    private func setAll(_ closed: Bool) {
        withAnimation(Theme.snappy) { collapsed.set(closed, shown.map(\.date)) }
    }

    private struct ListIdentity: Hashable {
        let book: FolderBook
        let titles: [String]
        let query: String
        let place: FolderBook.Place
        let range: DateFilter
    }

    /// Search, then the date filter.
    private var searchRow: some View {
        HStack(spacing: Theme.s1) {
            searchField
            DateFilterControl(range: $range)
        }
        .padding(.horizontal, Theme.s3).padding(.bottom, Theme.s2)
    }

    private var searchField: some View {
        HStack(spacing: Theme.s2) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3).accessibilityHidden(true)
            TextField(range == .all ? "Search names and folders" : "Search", text: $query)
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
        .padding(.horizontal, Theme.s2).padding(.vertical, Theme.s2 - 2)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.r1, style: .continuous))
        .background { Button("Find") { searchFocused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
    }

    /// The row above (-1) or below (1) the selected one.
    private func step(_ by: Int) {
        guard let next = CallList.step(from: model.selection, by: by, in: shown, visible: rows) else { return }
        // Typing goes on in the search field while the arrows move the selection.
        if searchFocused { withAnimation(Theme.snappy) { model.selection = next.id } } else { select(next) }
    }

    // MARK: Folders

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

    private func row(_ entry: MeetingEntry) -> some View {
        // In one folder's list the folder's name says nothing new.
        let folder = searching || place == .all ? book.folder(of: entry)?.name : nil
        return MeetingRow(entry: entry, folder: folder, selected: entry.id == model.selection, focused: listFocused, hover: hovered == entry.id)
            .id(entry.id)
            .onDrag { MeetingDrag.provider(entry.id) }
            .onHover { inside in if inside { hovered = entry.id } else if hovered == entry.id { hovered = nil } }
            .onTapGesture { select(entry) }
            .contextMenu { actions(entry) }
            .accessibilityAction { select(entry) }
            .transition(Theme.rise)
    }

    private func select(_ entry: MeetingEntry) {
        listFocused = true
        if renaming != entry.id { renaming = nil }
        withAnimation(Theme.snappy) { model.selection = entry.id }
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
            Text("Select a call").font(Theme.ui).foregroundStyle(Theme.ink3)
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
            // The first row on screen, so picking it opens no closed day.
            model.selection = rows.first?.id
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
    /// The folder's name, where the list mixes folders.
    var folder: String?
    let selected: Bool
    let focused: Bool
    let hover: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.title).font(Theme.uiStrong).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.tail)
            HStack(spacing: Theme.s1) {
                Text(entry.date.formatted(.dateTime.hour().minute())).fixedSize()
                // The status takes the length's place: both don't fit.
                if entry.state.label == nil, let minutes = entry.minutes { Text("·").foregroundStyle(Theme.ink3).accessibilityHidden(true); Text("\(minutes) min").fixedSize() }
                Spacer(minLength: Theme.s1)
                if entry.state.label != nil {
                    StateBadge(state: entry.state).fixedSize().layoutPriority(1)
                } else if let folder {
                    Text(folder).foregroundStyle(Theme.ink3)
                }
            }
            .font(Theme.meta).monospacedDigit().foregroundStyle(Theme.ink2).lineLimit(1)
        }
        .padding(.horizontal, Theme.s2 + 2).padding(.vertical, Theme.s2 - 1)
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
            Label("Name calls after your calendar events?", systemImage: "calendar").foregroundStyle(Theme.ink2)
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
                   detail: "The recording ended without Stop, so the end of this call may be missing.") { EmptyView() }
        case .processing where file != nil:
            Notice(tint: Theme.accent, symbol: "circle.dotted.circle", title: "Processing",
                   detail: "This text is replaced when Processing finishes.") { EmptyView() }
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
                Text("Recording. The call's text appears here after you stop.").font(Theme.ui).foregroundStyle(Theme.ink2)
                if recording {
                    Button("Stop Recording", action: stop).buttonStyle(PillButtonStyle(tint: Theme.recording)).padding(.top, Theme.s2)
                }
            case .processing:
                ProcessingBar(running: true).frame(width: 160).padding(.bottom, Theme.s2)
                Text("Processing").font(Theme.display).foregroundStyle(Theme.ink)
                Text("Transcribing the Mic and System tracks. The call's text appears here when it's ready.")
                    .font(Theme.ui).foregroundStyle(Theme.ink2)
            case .needsAttention:
                Text("No text yet. Retry picks up where Processing stopped.").font(Theme.ui).foregroundStyle(Theme.ink3)
            default:
                Text("This call's file isn't in your notes folder.").font(Theme.ui).foregroundStyle(Theme.ink3)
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
            .help("Copy the call's text").accessibilityLabel(copied ? "Copied" : "Copy the call's text")
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(entry.meetingFile == nil)
            Button { entry.meetingFile.map { _ = NSWorkspace.shared.open($0) } } label: { Image(systemName: "square.and.pencil") }
                .help("Open in Editor").accessibilityLabel("Open in Editor")
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(entry.meetingFile == nil)
            Button { entry.meetingFile.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) } } label: { Image(systemName: "arrow.up.right.square") }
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
            Text("No calls yet").font(Theme.display).foregroundStyle(Theme.ink)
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
                Text("One audio file becomes a new call.").font(Theme.ui).foregroundStyle(Theme.ink2)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
