import SwiftUI
import UniformTypeIdentifiers

struct OpenNote: Identifiable, Equatable {
    let id: UUID
}

/// Root of the app: a folder browser with notes opened full screen.
struct LibraryRootView: View {
    @EnvironmentObject private var store: LibraryStore
    @StateObject private var exporter = LibraryExporter()
    @StateObject private var importer = CollaNoteImporter()
    @State private var path: [UUID] = []
    @State private var openNote: OpenNote?
    /// Where you were, kept per scene so a relaunch can come back to it: the
    /// folder ids of `path` (comma separated) and the open note's id.
    @SceneStorage("library.folderPath") private var storedPath = ""
    @SceneStorage("library.openNote") private var storedNote = ""
    @State private var restored = false
    /// The note reopened at launch, until it is closed or the app has been in
    /// the background with it. Still set at the next launch, it may be what
    /// stopped the app, so it isn't opened again by itself.
    @AppStorage("library.reopenedNote") private var reopenedNote = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var libraryWarningShown = false

    var body: some View {
        NavigationStack(path: $path) {
            FolderView(folderID: nil, openNote: $openNote, exporter: exporter, importer: importer)
                .navigationDestination(for: UUID.self) { id in
                    FolderView(folderID: id, openNote: $openNote, exporter: exporter, importer: importer)
                }
        }
        // The progress cards below only stop touches: VoiceOver and a
        // keyboard could still change the library under them.
        .disabled(exporter.job != nil || importer.job != nil)
        .accessibilityHidden(exporter.job != nil || importer.job != nil)
        // Search can delete the folder you are standing in, or one above it:
        // step back out to the nearest folder that still exists.
        .onChange(of: store.index.folders.map(\.id)) { _, ids in
            if let gone = path.firstIndex(where: { !ids.contains($0) }) {
                path.removeSubrange(gone...)
            }
        }
        // It can also move one of them: Back then leads through the folders
        // it is in now. A folder opened from a search has other folders
        // behind it, and keeps them.
        .onChange(of: parents) { old, new in
            guard let last = path.last else { return }
            let steps = zip([nil] + path.map(Optional.some), path)
            if steps.allSatisfy({ old[$1] == .some($0) }), steps.contains(where: { new[$1] != .some($0) }) {
                path = store.path(to: last).map(\.id)
            }
        }
        .overlay {
            if let job = exporter.job {
                ZStack {
                    Color.black.opacity(0.15).ignoresSafeArea()
                    ExportProgressCard(job: job, onCancel: exporter.cancel)
                        .accessibilityAddTraits(.isModal)
                }
                .transition(.opacity)
            }
        }
        .overlay {
            if let job = importer.job {
                ZStack {
                    Color.black.opacity(0.15).ignoresSafeArea()
                    ExportProgressCard(job: job, onCancel: importer.cancel)
                        .accessibilityAddTraits(.isModal)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: exporter.job == nil)
        .animation(.easeInOut(duration: 0.2), value: importer.job == nil)
        .alert(importer.summary.map(Self.importTitle) ?? "", isPresented: Binding(
            get: { importer.summary != nil }, set: { if !$0 { importer.summary = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importer.summary.map(Self.importMessage) ?? "")
        }
        // A library that couldn't be read is never saved over (the store
        // refuses), so say so, and keep new notes from being made into it.
        .alert("Your library couldn’t be read", isPresented: Binding(
            get: { store.libraryLoadFailed && !libraryWarningShown },
            set: { if !$0 { libraryWarningShown = true } })) {
            Button("Repair Library") { store.repairLibrary() }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text(Self.libraryWarning)
        }
        .alert("Your Library", isPresented: Binding(
            get: { store.repairNotice != nil }, set: { if !$0 { store.repairNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.repairNotice ?? "")
        }
        .onChange(of: store.libraryLoadFailed) { _, failed in
            // Not the note: it would open over the alert saying what came back.
            if !failed { restorePlace(reopeningNote: false) }
        }
        // A save that didn't reach disk. Shown here once the editor is closed;
        // the editor shows its own note's failures while it is open.
        .alert("Couldn’t save", isPresented: Binding(
            get: { store.lastSaveError != nil && openNote == nil },
            set: { if !$0 { store.lastSaveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.lastSaveError?.description ?? "")
        }
        .alert("Not everything was exported", isPresented: Binding(
            get: { exporter.notice != nil },
            // The buttons decide; the binding only reports dismissal, so it
            // must not clear the pending export before "Share Anyway" runs.
            set: { _ in })) {
            Button("Don’t Share", role: .cancel) { exporter.finishAfterNotice(share: false) }
            Button("Share Anyway") { exporter.finishAfterNotice(share: true) }
        } message: {
            Text(exporter.notice ?? "")
        }
        .alert("Couldn't export", isPresented: Binding(get: { exporter.errorMessage != nil },
                                                      set: { if !$0 { exporter.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exporter.errorMessage ?? "")
        }
        .fullScreenCover(item: $openNote) { request in
            if let note = store.note(request.id) {
                NoteEditorView(note: note, store: store)
            } else {
                MissingNoteView { openNote = nil }
            }
        }
        .onAppear { restorePlace() }
        .onChange(of: path) { _, new in
            if restored { storedPath = new.map(\.uuidString).joined(separator: ",") }
        }
        .onChange(of: openNote) { _, new in
            if restored { storedNote = new?.id.uuidString ?? "" }
            if new?.id.uuidString != reopenedNote { reopenedNote = "" }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { reopenedNote = "" }
        }
    }

    static let libraryWarning = "The list of your folders and notes is damaged. The notes themselves haven’t been touched, so don’t delete Ruled. "
        + "Repair Library brings back every folder and note that can still be read, and keeps the damaged list too."

    /// The folder each folder is in.
    private var parents: [UUID: UUID?] {
        Dictionary(store.index.folders.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
    }

    /// Reopens the folder and note from last time, skipping anything deleted since.
    private func restorePlace(reopeningNote: Bool = true) {
        // With nothing listed there is nowhere to go, and the place must not
        // be forgotten: it is restored once the library is repaired.
        guard !restored, !store.libraryLoadFailed else { return }
        // Stop at the first folder that is gone: the ones below it went with it.
        var folders: [UUID] = []
        for part in storedPath.split(separator: ",") {
            guard let id = UUID(uuidString: String(part)), store.folder(id) != nil else { break }
            folders.append(id)
        }
        path = folders
        if reopeningNote, let id = UUID(uuidString: storedNote), store.note(id) != nil, storedNote != reopenedNote {
            openNote = OpenNote(id: id)
        }
        reopenedNote = openNote?.id.uuidString ?? ""
        restored = true
        storedPath = folders.map(\.uuidString).joined(separator: ",")
        storedNote = openNote?.id.uuidString ?? ""
    }
}

/// In place of the notes when library.json couldn't be read.
private struct LibraryUnreadableView: View {
    let repair: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Your Library Couldn’t Be Read", systemImage: "exclamationmark.triangle")
        } description: {
            Text(LibraryRootView.libraryWarning)
        } actions: {
            Button("Repair Library", action: repair)
                .buttonStyle(.borderedProminent)
        }
    }
}

/// Shown if the note behind the open cover was deleted: a way back out.
private struct MissingNoteView: View {
    let onClose: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Note Not Found", systemImage: "doc.questionmark")
        } description: {
            Text("This note is no longer in your library.")
        } actions: {
            Button("Back to Library", action: onClose)
                .buttonStyle(.borderedProminent)
        }
    }
}

/// Everything the grid derives from the library index.
private struct DerivedLibrary {
    var searching = false
    var folders: [Folder] = []
    var notes: [NoteMeta] = []
    var itemCounts: [UUID: Int] = [:]
    var audioNotes: Set<UUID> = []
    /// Folders with a note somewhere inside them.
    var foldersWithNotes: Set<UUID> = []
}

/// Memoises `DerivedLibrary`. Reference type on purpose: filling it during a
/// render must not invalidate the view. It works things out again only when
/// the index has changed. While `frozen` (a note is open over the library) it
/// keeps serving the last result, and recomputes when the note closes.
private final class DerivedCache {
    private struct Key: Equatable {
        var folderID: UUID?
        var sort: LibrarySort
        var query: String
    }
    private var key: Key?
    private var version = 0
    private var wasFrozen = false
    private(set) var cached = DerivedLibrary()

    func value(folderID: UUID?, sort: LibrarySort, query: String, frozen: Bool,
               store: LibraryStore) -> DerivedLibrary {
        let newKey = Key(folderID: folderID, sort: sort, query: query)
        // A note that was open may have got its first recording, which the
        // index doesn't tell.
        let isCurrent = frozen || (version == store.indexVersion && !wasFrozen)
        wasFrozen = frozen
        if isCurrent, key == newKey { return cached }

        var result = DerivedLibrary()
        result.searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if result.searching {
            let found = store.search(query)
            result.folders = found.folders
            result.notes = found.notes
        } else {
            result.folders = store.folders(in: folderID, sort: sort)
            result.notes = store.notes(in: folderID, sort: sort)
        }
        // One pass over the index instead of one per folder card.
        for folder in store.index.folders { if let p = folder.parentID { result.itemCounts[p, default: 0] += 1 } }
        for note in store.index.notes { if let f = note.folderID { result.itemCounts[f, default: 0] += 1 } }
        let parents = Dictionary(store.index.folders.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        for note in store.index.notes {
            var next = note.folderID
            while let id = next, result.foldersWithNotes.insert(id).inserted { next = parents[id] ?? nil }
        }
        result.audioNotes = Set(result.notes.filter { store.hasAudio(for: $0.id) }.map(\.id))

        key = newKey
        version = store.indexVersion
        cached = result
        return result
    }
}

private enum LibraryItem: Identifiable, Equatable {
    case folder(Folder)
    case note(NoteMeta)

    var id: UUID {
        switch self {
        case .folder(let f): return f.id
        case .note(let n): return n.id
        }
    }

    var name: String {
        switch self {
        case .folder(let f): return f.name
        case .note(let n): return n.title
        }
    }

    var isNote: Bool {
        if case .note = self { return true }
        return false
    }

    /// The folder it is in (nil: the top level).
    var parentID: UUID? {
        switch self {
        case .folder(let f): return f.parentID
        case .note(let n): return n.folderID
        }
    }
}

/// Items to pick a new folder for in the Move sheet.
private struct MoveRequest: Identifiable {
    let id = UUID()
    let items: [LibraryItem]
}

/// Selected items waiting for the user to confirm their deletion, with the
/// words the alert shows, worked out when Delete was tapped.
private struct BulkDelete {
    let notes: [UUID]
    let folders: [UUID]
    let title: String
    let message: String
}

extension LibraryRootView {
    static func importTitle(_ s: CollaNoteImporter.Summary) -> String {
        if s.imported == 0 && s.failed.isEmpty {
            return s.skipped > 0 ? "Already Imported" : "No CollaNote Notes Found"
        }
        return s.imported == 1 ? "Imported 1 Note" : "Imported \(s.imported) Notes"
    }

    static func importMessage(_ s: CollaNoteImporter.Summary) -> String {
        var lines: [String] = []
        if s.imported == 0 && s.skipped == 0 && s.failed.isEmpty {
            lines.append("Pick the CollaNote folder in On My \(ThisDevice.name), or folders or notes inside it.")
        }
        if s.folders > 0 { lines.append(s.folders == 1 ? "1 folder was made." : "\(s.folders) folders were made.") }
        if s.skipped > 0 {
            lines.append(s.skipped == 1 ? "1 note was already here and was skipped."
                         : "\(s.skipped) notes were already here and were skipped.")
        }
        if !s.onPDF.isEmpty {
            lines.append("\(s.onPDF.count) \(s.onPDF.count == 1 ? "note was" : "notes were") written on a PDF. "
                         + "The handwriting came across, but the PDF pages didn’t.")
        }
        if !s.failed.isEmpty {
            let names = s.failed.prefix(5).joined(separator: ", ") + (s.failed.count > 5 ? "…" : "")
            lines.append("Couldn’t read \(s.failed.count): \(names)")
        }
        return (lines + s.incompleteLines).joined(separator: "\n\n")
    }
}

struct FolderView: View {
    let folderID: UUID?
    @Binding var openNote: OpenNote?
    @EnvironmentObject private var store: LibraryStore
    /// Only called, not watched: watching them would redraw the whole folder
    /// on every step of their progress.
    let exporter: LibraryExporter
    let importer: CollaNoteImporter
    /// What the file picker is open for. One `fileImporter` serves both:
    /// SwiftUI only honours a single importer per view.
    private enum ImportKind { case collaNote, pdf }
    @State private var importKind: ImportKind = .pdf
    @State private var showImporter = false
    /// The name for the note an imported PDF makes; empty: the file's name.
    @State private var importTitle = ""
    @State private var pdfImportError: String?
    @State private var pdfImporting = false
    /// The session each note is shared with, for the badge on its card. Only
    /// this part of the Live service is watched: watching all of it would
    /// redraw the library on every sync while you write in a note.
    @State private var sharedSessions: [String: ClaudeSession] = [:]
    @AppStorage("library.sort") private var sort: LibrarySort = .modified

    /// Searches the whole library, whichever folder this is.
    @State private var query = ""
    @State private var showNewNote = false
    /// What the New Note popup asked for; done once the popup has closed.
    private enum AfterSheet { case open(UUID), importPDF(title: String) }
    @State private var afterSheet: AfterSheet?

    @State private var newFolderPrompt = false
    @State private var newFolderName = ""
    @State private var renameTarget: LibraryItem?
    @State private var renameText = ""
    @State private var deleteTarget: LibraryItem?
    @State private var moveRequest: MoveRequest?

    /// Select mode: tapping a card ticks it (notes and folders alike), to
    /// move or delete several at once.
    @State private var selecting = false
    @State private var selection: Set<UUID> = []
    @State private var bulkDelete: BulkDelete?
    @State private var showRecentlyDeleted = false
    /// Selected notes waiting for the user to confirm duplicating so many.
    @State private var duplicateRequest: [UUID] = []
    private static let copiesWithoutAsking = 3

    /// Merge mode: tapping a note adds it to (or takes it out of) the merge,
    /// and the notes merge in the order they were tapped.
    @State private var merging = false
    @State private var mergeSelection: [UUID] = []
    @State private var mergeNamePrompt = false
    @State private var mergeName = ""
    @State private var mergeInProgress = false
    @State private var mergeError: String?

    /// Sorted lists and counts for the grid. Kept between renders so the
    /// autosaves of an open note don't redo them behind the editor.
    @State private var derivedCache = DerivedCache()

    @State private var fold: CGRect?

    @Environment(\.horizontalSizeClass) private var widthClass

    /// Tighter in a narrow window, where two cards still fit side by side at 320 pt.
    private var grid: (padding: CGFloat, minimum: CGFloat, spacing: CGFloat) {
        widthClass == .compact ? (20, 131, 18) : (28, 150, 26)
    }

    private var columns: [GridItem] {
        guard let fold else {
            return [GridItem(.adaptive(minimum: grid.minimum, maximum: 210), spacing: grid.spacing, alignment: .top)]
        }
        return FoldLayout.columns(beside: fold, padding: grid.padding, minimum: grid.minimum, maximum: 210, spacing: grid.spacing)
    }

    var body: some View {
        // Until a damaged library is repaired nothing is saved to its list, so
        // what could still be read of it isn't shown: a page added to one of
        // those notes would leave its writing and its pages out of step.
        let derived = store.libraryLoadFailed ? DerivedLibrary()
            : derivedCache.value(folderID: folderID, sort: sort, query: query,
                                 frozen: openNote != nil, store: store)
        withSheets(withEditAlerts(withImportAlerts(withToolbar(derived, grid(derived)))))
    }

    // The screen is built in steps, as one long chain is more than the
    // compiler can type-check.

    /// The cards, and the search field over them.
    private func grid(_ derived: DerivedLibrary) -> some View {
        let searching = derived.searching
        let folders = derived.folders
        let notes = derived.notes

        return ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 30) {
                if !searching {
                    // Stays in merge mode, dimmed, so the notes don't shift
                    // under your finger as the mode starts.
                    NewNoteCard { createNote() }
                        .disabled(merging || selecting || store.libraryLoadFailed)
                        .opacity(merging || selecting || store.libraryLoadFailed ? 0.4 : 1)
                }

                ForEach(folders) { folder in
                    LibraryDropZone(destination: folder.id, accepts: canDragAndDrop, store: store,
                                    perform: moveDropped) { targeted in
                        let card = FolderCard(folder: folder, itemCount: derived.itemCounts[folder.id] ?? 0,
                                              location: searching ? store.locationName(of: folder.parentID) : nil,
                                              dropTargeted: targeted)
                        if selecting {
                            // Ticks the folder instead of opening it.
                            Button { toggleSelection(folder.id) } label: {
                                card.overlay(alignment: .topTrailing) {
                                    SelectionBadge(selected: selection.contains(folder.id))
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection.contains(folder.id) ? .isSelected : [])
                        } else {
                            NavigationLink(value: folder.id) { card }
                                .buttonStyle(.plain)
                        }
                    }
                    .disabled(merging)
                    .opacity(merging ? 0.4 : 1)
                    .libraryDraggable(canDragAndDrop) {
                        dragItems(for: .folder(folder.id), folders: folders, notes: notes)
                    }
                    .contextMenu { if !merging && !selecting { contextMenu(for: .folder(folder)) } }
                    .accessibilityActions { if !merging && !selecting { moveAction(for: .folder(folder)) } }
                }

                ForEach(notes) { note in
                    Button {
                        if merging {
                            toggleMerge(note.id)
                        } else if selecting {
                            toggleSelection(note.id)
                        } else {
                            openNote = OpenNote(id: note.id)
                        }
                    } label: {
                        NoteCard(note: note, version: store.thumbnailVersions[note.id] ?? 0,
                                 thumbnailURL: store.thumbnailURL(for: note.id),
                                 location: searching ? store.locationName(of: note.folderID) : nil,
                                 sharedWith: sharedSessions[note.id.uuidString]?.title,
                                 sharedProvider: sharedSessions[note.id.uuidString]?.provider,
                                 hasAudio: derived.audioNotes.contains(note.id),
                                 showsCreated: sort == .created && !searching)
                        .overlay(alignment: .topTrailing) {
                            if merging {
                                MergeBadge(position: mergeSelection.firstIndex(of: note.id).map { $0 + 1 })
                            } else if selecting {
                                SelectionBadge(selected: selection.contains(note.id))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(mergePositionLabel(note.id))
                    .accessibilityAddTraits(selecting && selection.contains(note.id) ? .isSelected : [])
                    .libraryDraggable(canDragAndDrop) {
                        dragItems(for: .note(note.id), folders: folders, notes: notes)
                    }
                    .contextMenu { if !merging && !selecting { contextMenu(for: .note(note)) } }
                    .accessibilityActions { if !merging && !selecting { moveAction(for: .note(note)) } }
                }
            }
            .padding(.horizontal, grid.padding)
            .padding(.top, 12)
            // Beside a fold the columns are measured from the leading edge; a
            // grid narrower than the screen would be centred.
            .frame(maxWidth: .infinity, alignment: fold == nil ? .center : .leading)
            .readsFold(into: $fold)
            .safeAreaInset(edge: .top, spacing: 0) {
                if merging || selecting {
                    Text(merging
                         ? (mergeSelection.isEmpty
                            ? "Tap notes in the order you want them merged, or Select All."
                            : mergeHint(shown: notes))
                         : "Tap notes and folders to select them. Drag a selected one onto a folder to move them all.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, grid.padding)
                        .padding(.top, 8)
                }
            }
            .padding(.bottom, 40)

            if folders.isEmpty && notes.isEmpty {
                if store.libraryLoadFailed {
                    LibraryUnreadableView(repair: store.repairLibrary)
                } else {
                    Text(searching ? "No folders or notes match “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”."
                         : folderID == nil ? "Tap New Note to start writing, or make a folder to organize." : "This folder is empty.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
        }
        // While a card is dragged inside a folder, the folders above it
        // appear at the top to drop on. Floats over the grid so nothing
        // shifts under the finger.
        .overlay(alignment: .top) {
            if let folderID, !searching {
                MoveOutBar(folderID: folderID, accepts: canDragAndDrop, store: store, perform: moveDropped)
            }
        }
        .onDrop(of: [.ruledLibraryItem], delegate: LibraryDragPresence())
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search folders and notes")
        .modifier(KeepToolbarWhileSearching())
        // While a merge or PDF import runs, nothing under the progress card
        // (cards, search, back, VoiceOver) can start another change.
        .disabled(busy)
        .accessibilityHidden(busy)
        .navigationBarBackButtonHidden(busy)
        .onReceive(LiveShareService.shared.$noteSessions) { sessions in
            if sessions != sharedSessions { sharedSessions = sessions }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(store.folder(folderID)?.name ?? "Notes")
        .navigationBarTitleDisplayMode(folderID == nil ? .large : .inline)
    }

    /// The buttons at the top and, while selecting, at the bottom.
    private func withToolbar(_ derived: DerivedLibrary, _ content: some View) -> some View {
        let folders = derived.folders
        let notes = derived.notes

        return content
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Group {
                    if merging {
                        let allPicked = !notes.isEmpty && notes.allSatisfy { mergeSelection.contains($0.id) }
                        Button(allPicked ? "Deselect All" : "Select All") {
                            if allPicked {
                                mergeSelection = []
                            } else {
                                // Notes already picked keep their places; the rest
                                // follow in the order the library shows them.
                                mergeSelection += notes.map(\.id).filter { !mergeSelection.contains($0) }
                            }
                        }
                        .disabled(notes.isEmpty)

                        Button("Cancel") { endMerge() }

                        Button {
                            mergeName = defaultMergeName()
                            mergeNamePrompt = true
                        } label: {
                            Text(mergeSelection.count >= 2 ? "Merge \(mergeSelection.count)" : "Merge").bold()
                        }
                        .disabled(mergeSelection.count < 2 || mergeInProgress)
                    } else if selecting {
                        let shown = folders.map(\.id) + notes.map(\.id)
                        let allPicked = !shown.isEmpty && shown.allSatisfy(selection.contains)
                        Button(allPicked ? "Deselect All" : "Select All") {
                            if allPicked { selection.subtract(shown) } else { selection.formUnion(shown) }
                        }
                        .disabled(shown.isEmpty)

                        Button { endSelecting() } label: { Text("Done").bold() }
                    } else {
                        Button("Select") { startSelecting() }
                            .disabled(folders.isEmpty && notes.isEmpty)
                            .accessibilityHint("Pick notes and folders to move or delete several at once.")

                        Menu {
                            Picker("Sort By", selection: $sort) {
                                ForEach(LibrarySort.allCases) { Text($0.label).tag($0) }
                            }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                        }
                        .accessibilityLabel("Sort")

                        Menu {
                            shareFolderButtons(folderID)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .disabled(!hasNotes(in: folderID))
                        .accessibilityLabel(folderID == nil ? "Share all notes" : "Share this folder")

                        Menu {
                            Button { beginImport(.pdf) } label: {
                                Label("Import PDF", systemImage: "doc.badge.plus")
                            }
                            Button { beginImport(.collaNote) } label: {
                                Label("Import from CollaNote", systemImage: "tray.and.arrow.down")
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .accessibilityLabel("Import")

                        Button {
                            endSelecting()
                            mergeSelection = []
                            merging = true
                        } label: {
                            Image(systemName: "arrow.triangle.merge")
                        }
                        .disabled(store.index.notes.count < 2)
                        .accessibilityLabel("Merge Notes")

                        Button {
                            newFolderName = ""
                            newFolderPrompt = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .accessibilityLabel("New Folder")

                        Button { createNote() } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("New Note")
                    }
                    }
                    // Nothing made now would be saved into a library that couldn't be read.
                    .disabled(busy || store.libraryLoadFailed)
                }

                if folderID == nil, !merging, !selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button { showRecentlyDeleted = true } label: {
                                Label("Recently Deleted", systemImage: "trash")
                            }
                            .disabled(busy || store.libraryLoadFailed)
                            Divider()
                            Link(destination: RuledLinks.privacyPolicy) {
                                Label("Privacy Policy", systemImage: "hand.raised")
                            }
                            Link(destination: RuledLinks.support) {
                                Label("Help & Support", systemImage: "questionmark.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("More")
                    }
                }

                if selecting {
                    ToolbarItemGroup(placement: .bottomBar) {
                        let picked = selectedItems(folders: folders, notes: notes)
                        let pickedNotes = picked.filter(\.isNote).map(\.id)
                        Group {
                            Button("Duplicate") { confirmDuplicate(pickedNotes) }
                                .disabled(pickedNotes.isEmpty)
                                .accessibilityHint("Makes a copy of each selected note.")
                            Spacer()
                            Text(Self.selectionSummary(picked))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Spacer()
                            Button("Move…") { moveRequest = MoveRequest(items: picked) }
                                .disabled(picked.isEmpty)
                            Button("Delete", role: .destructive) { confirmDelete(picked) }
                                .tint(.red)
                                .disabled(picked.isEmpty)
                        }
                        // Nothing changed now would be saved into a library that couldn't be read.
                        .disabled(busy || store.libraryLoadFailed)
                    }
                }
            }
            // A new search shows other items: don't act on ticks that are out of sight.
            .onChange(of: query) { _, _ in selection = [] }
            .overlay {
                if busy {
                    ZStack {
                        Color.black.opacity(0.15).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView()
                            Text(mergeInProgress ? "Merging notes…" : "Importing PDF…")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 22)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .transition(.opacity)
                    .accessibilityElement(children: .combine)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: busy)
    }

    /// Merging, and importing PDFs and CollaNote notes.
    private func withImportAlerts(_ content: some View) -> some View {
        content
            .alert("Merge \(mergeSelection.count) Notes", isPresented: $mergeNamePrompt) {
                TextField("Name", text: $mergeName)
                Button("Cancel", role: .cancel) {}
                Button("Merge") { performMerge() }
            } message: {
                Text("A new note is made with the notes one after another. The originals are kept.")
            }
            .alert("Couldn’t Merge", isPresented: Binding(get: { mergeError != nil }, set: { if !$0 { mergeError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(mergeError ?? "")
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importKind == .pdf ? [.pdf] : CollaNoteImporter.pickerTypes,
                          allowsMultipleSelection: importKind == .collaNote) { result in
                guard case .success(let urls) = result else { return }
                switch importKind {
                case .collaNote:
                    importer.start(urls, into: folderID, store: store)
                case .pdf:
                    guard let url = urls.first else { return }
                    pdfImporting = true
                    store.importPDF(from: url, title: importTitle.isEmpty ? nil : importTitle, in: folderID) { outcome in
                        pdfImporting = false
                        switch outcome {
                        case .success(let note):
                            openNote = OpenNote(id: note.id)
                        case .failure(let error):
                            pdfImportError = error.localizedDescription
                        }
                    }
                }
            }
            .alert("Couldn’t Import PDF", isPresented: Binding(get: { pdfImportError != nil },
                                                               set: { if !$0 { pdfImportError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(pdfImportError ?? "")
            }
    }

    /// New folders, renaming and deleting.
    private func withEditAlerts(_ content: some View) -> some View {
        content
            .alert("New Folder", isPresented: $newFolderPrompt) {
                TextField("Folder name", text: $newFolderName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { store.createFolder(name: newFolderName, in: folderID) }
            }
            .alert("Rename", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
                TextField("Name", text: $renameText)
                Button("Cancel", role: .cancel) { renameTarget = nil }
                Button("Save") {
                    switch renameTarget {
                    case .folder(let f): store.renameFolder(f.id, to: renameText)
                    case .note(let n): store.renameNote(n.id, to: renameText)
                    case nil: break
                    }
                    renameTarget = nil
                }
            }
            .alert(deleteTitle, isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })) {
                Button("Cancel", role: .cancel) { deleteTarget = nil }
                Button("Delete", role: .destructive) {
                    switch deleteTarget {
                    case .folder(let f): store.deleteFolder(f.id)
                    case .note(let n): store.deleteNote(n.id)
                    case nil: break
                    }
                    deleteTarget = nil
                }
            } message: {
                Text(deleteMessage)
            }
            .alert(bulkDelete?.title ?? "", isPresented: Binding(get: { bulkDelete != nil },
                                                                 set: { if !$0 { bulkDelete = nil } })) {
                Button("Cancel", role: .cancel) { bulkDelete = nil }
                Button("Delete", role: .destructive) {
                    if let request = bulkDelete, !busy, !store.libraryLoadFailed {
                        withAnimation(.snappy) { _ = store.deleteItems(notes: request.notes, folders: request.folders) }
                        endSelecting()
                    }
                    bulkDelete = nil
                }
            } message: {
                Text(bulkDelete?.message ?? "")
            }
    }

    /// Everything that opens over the folder.
    private func withSheets(_ content: some View) -> some View {
        content
            .modifier(DuplicateAlert(notes: $duplicateRequest, duplicate: duplicate))
            .sheet(isPresented: $showRecentlyDeleted) { RecentlyDeletedView() }
            .sheet(item: $moveRequest) { request in
                MoveSheet(items: request.items) {
                    if selecting { endSelecting() }
                }
            }
            .sheet(isPresented: $showNewNote, onDismiss: {
                guard let action = afterSheet else { return }
                afterSheet = nil
                switch action {
                case .open(let id): openNote = OpenNote(id: id)
                case .importPDF(let title): beginImport(.pdf, title: title)
                }
            }) {
                NewNoteSheet(
                    onCreate: { style, color, title in
                        let created = store.createNote(title: title, in: folderID, style: style)
                        store.setPaperColor(color, for: created.id)
                        afterSheet = .open(created.id)
                    },
                    onImportPDF: { afterSheet = .importPDF(title: $0) }
                )
            }
    }

    /// A merge or PDF import is running: block the library until it finishes.
    private var busy: Bool { mergeInProgress || pdfImporting }

    /// Cards can be dragged onto folders to move them, except while merging,
    /// while a merge or import runs, or when the library couldn't be read
    /// (nothing would be saved).
    private var canDragAndDrop: Bool { !merging && !busy && !store.libraryLoadFailed }

    /// Moves what was dropped on a folder (nil: the top level).
    private func moveDropped(_ items: [LibraryDragItem], to destination: UUID?) {
        guard canDragAndDrop else { return }
        let notes = items.filter { $0.kind == .note }.map(\.id)
        let folders = items.filter { $0.kind == .folder }.map(\.id)
        var moved = 0
        withAnimation(.snappy) {
            moved = store.moveItems(notes: notes, folders: folders, to: destination)
        }
        guard moved > 0 else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        // Moved out of sight: they are no longer ticked here.
        selection.subtract(items.map(\.id))
    }

    private func createNote() {
        showNewNote = true
    }

    private func beginImport(_ kind: ImportKind, title: String = "") {
        importKind = kind
        importTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        showImporter = true
    }

    // MARK: Select

    private func startSelecting() {
        endMerge()
        selection = []
        selecting = true
    }

    private func endSelecting() {
        selecting = false
        selection = []
    }

    private func toggleSelection(_ id: UUID) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    /// The ticked items on screen, folders first, in the grid's order.
    private func selectedItems(folders: [Folder], notes: [NoteMeta]) -> [LibraryItem] {
        folders.filter { selection.contains($0.id) }.map(LibraryItem.folder)
            + notes.filter { selection.contains($0.id) }.map(LibraryItem.note)
    }

    /// What dragging a card moves: in select mode, dragging a ticked card
    /// takes every ticked item on screen along.
    private func dragItems(for item: LibraryDragItem, folders: [Folder], notes: [NoteMeta]) -> [LibraryDragItem] {
        guard selecting, selection.contains(item.id) else { return [item] }
        return selectedItems(folders: folders, notes: notes).map { picked in
            switch picked {
            case .folder(let f): return .folder(f.id)
            case .note(let n): return .note(n.id)
            }
        }
    }

    /// "2 notes, 1 folder", for the bar at the bottom.
    fileprivate static func selectionSummary(_ items: [LibraryItem]) -> String {
        let notes = items.filter(\.isNote).count
        let folders = items.count - notes
        guard !items.isEmpty else { return "None selected" }
        return [count(notes, "note"), count(folders, "folder")].compactMap { $0 }.joined(separator: ", ")
    }

    private static func count(_ n: Int, _ noun: String) -> String? {
        n == 0 ? nil : "\(n) \(noun)\(n == 1 ? "" : "s")"
    }

    /// Asks first when there are many: a slip after Select All would fill
    /// the library with copies.
    private func confirmDuplicate(_ noteIDs: [UUID]) {
        if noteIDs.count > Self.copiesWithoutAsking { duplicateRequest = noteIDs } else { duplicate(noteIDs) }
    }

    private func duplicate(_ noteIDs: [UUID]) {
        guard !busy, !store.libraryLoadFailed else { return }
        for id in noteIDs { store.duplicateNote(id) }
        endSelecting()
    }

    /// Asks before deleting, saying exactly what goes: the ticked items, and
    /// how many notes inside the ticked folders go with them.
    private func confirmDelete(_ items: [LibraryItem]) {
        let noteIDs = items.filter(\.isNote).map(\.id)
        let folderIDs = items.filter { !$0.isNote }.map(\.id)
        let doomed = store.itemsToDelete(notes: noteIDs, folders: folderIDs)
        let inside = doomed.notes.subtracting(noteIDs).count
        let title: String
        if items.count == 1, let only = items.first {
            title = "Delete “\(only.name)”?"
        } else {
            title = "Delete " + [Self.count(noteIDs.count, "note"), Self.count(folderIDs.count, "folder")]
                .compactMap { $0 }.joined(separator: " and ") + "?"
        }
        let subject: String
        if !folderIDs.isEmpty {
            let it = folderIDs.count == 1 ? "it" : "them"
            let folders = folderIDs.count == 1 ? "The folder" : "The folders"
            subject = "\(folders) and everything inside \(it)"
                + (inside > 0 ? " (\(Self.count(inside, "note") ?? ""))" : "")
                + (noteIDs.isEmpty ? "" : ", and the selected notes,")
        } else {
            subject = noteIDs.count == 1 ? "The note" : "The notes"
        }
        let goes = folderIDs.isEmpty && noteIDs.count == 1 ? "goes" : "go"
        let message = "\(subject) \(goes) to Recently Deleted for \(DeletedEntry.daysKept) days."
        bulkDelete = BulkDelete(notes: noteIDs, folders: folderIDs, title: title, message: message)
    }

    // MARK: Merge

    private func toggleMerge(_ id: UUID) {
        if let i = mergeSelection.firstIndex(of: id) {
            mergeSelection.remove(at: i)
        } else {
            mergeSelection.append(id)
        }
    }

    /// Counts the picked notes that a search, or leaving it, has put out of
    /// sight, as they are merged too.
    private func mergeHint(shown: [NoteMeta]) -> String {
        let hidden = Set(mergeSelection).subtracting(shown.map(\.id)).count
        return "\(mergeSelection.count) selected" + (hidden == 0 ? "" : ", \(hidden) of them not shown here")
            + ". They merge in the numbered order, each starting on a new page."
    }

    private func mergePositionLabel(_ id: UUID) -> String {
        guard merging else { return "" }
        guard let i = mergeSelection.firstIndex(of: id) else { return "Not selected" }
        return "Selected, number \(i + 1)"
    }

    private func defaultMergeName() -> String {
        let titles = mergeSelection.compactMap { store.note($0)?.title }
        guard let first = titles.first else { return "Merged" }
        return titles.count == 2 ? "\(first) + \(titles[1])" : "\(first) + \(titles.count - 1) more"
    }

    private func endMerge() {
        merging = false
        mergeSelection = []
    }

    private func performMerge() {
        // A selected note may have been deleted since it was picked.
        mergeSelection.removeAll { store.note($0) == nil }
        guard !mergeInProgress else { return }
        guard mergeSelection.count >= 2 else {
            mergeError = "Pick at least two notes to merge."
            return
        }
        mergeInProgress = true
        store.mergeNotes(mergeSelection, title: mergeName, in: folderID) { result in
            mergeInProgress = false
            switch result {
            case .success(let note):
                endMerge()
                openNote = OpenNote(id: note.id)
            case .failure(.tooManyPages(let pages)):
                mergeError = "Together these notes have \(pages) pages; a note can have at most \(PageLayout.maxPages). Merge fewer notes."
            case .failure(let error):
                mergeError = error.localizedDescription
            }
        }
    }

    private func hasNotes(in folderID: UUID?) -> Bool {
        guard let folderID else { return !store.index.notes.isEmpty }
        return derivedCache.cached.foldersWithNotes.contains(folderID)
    }

    @ViewBuilder
    private func shareFolderButtons(_ id: UUID?) -> some View {
        Section(id == nil ? "Share all notes as PDFs" : "Share folder as PDFs") {
            Button { exporter.shareFolder(id, format: .folder, store: store) } label: {
                Label("Folder", systemImage: "folder")
            }
            Button { exporter.shareFolder(id, format: .zip, store: store) } label: {
                Label("ZIP File", systemImage: "doc.zipper")
            }
        }
    }

    @ViewBuilder
    private func contextMenu(for item: LibraryItem) -> some View {
        Button {
            renameText = item.name
            renameTarget = item
        } label: { Label("Rename", systemImage: "pencil") }

        Button { moveRequest = MoveRequest(items: [item]) } label: { Label("Move…", systemImage: "folder") }

        switch item {
        case .note(let n):
            Button { store.duplicateNote(n.id) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
            Button { exporter.shareNote(n, store: store) } label: { Label("Share PDF", systemImage: "square.and.arrow.up") }
        case .folder(let f):
            Menu {
                shareFolderButtons(f.id)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .disabled(!hasNotes(in: f.id))
        }

        Divider()
        Button(role: .destructive) { deleteTarget = item } label: { Label("Delete", systemImage: "trash") }
    }

    /// The Move sheet as a VoiceOver action, for those who can't drag a card
    /// or open its context menu.
    private func moveAction(for item: LibraryItem) -> some View {
        Button("Move…") { moveRequest = MoveRequest(items: [item]) }
    }

    private var deleteTitle: String {
        guard let deleteTarget else { return "Delete" }
        return "Delete “\(deleteTarget.name)”?"
    }

    private var deleteMessage: String {
        switch deleteTarget {
        case .folder(let f):
            let count = store.noteCount(inTreeOf: f.id)
            return "The folder and everything inside it\(count == 0 ? "" : " (\(count) note\(count == 1 ? "" : "s"))") go to Recently Deleted for \(DeletedEntry.daysKept) days."
        case .note:
            return "The note goes to Recently Deleted for \(DeletedEntry.daysKept) days."
        case nil:
            return ""
        }
    }
}

/// Keeps the top bar (Select, and Select All / Done in select mode) on
/// screen while the search field is active, so search results can be
/// selected too. iPadOS 17.0 hides it, as before.
private struct KeepToolbarWhileSearching: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.1, *) {
            content.searchPresentationToolbarBehavior(.avoidHidingContent)
        } else {
            content
        }
    }
}

/// Asks before duplicating `notes`; shown while there are any.
private struct DuplicateAlert: ViewModifier {
    @Binding var notes: [UUID]
    let duplicate: ([UUID]) -> Void

    func body(content: Content) -> some View {
        content.alert("Duplicate \(notes.count) Notes?",
                      isPresented: Binding(get: { !notes.isEmpty }, set: { if !$0 { notes = [] } })) {
            Button("Cancel", role: .cancel) { notes = [] }
            Button("Duplicate") {
                duplicate(notes)
                notes = []
            }
        } message: {
            Text("A copy of each selected note is made beside it.")
        }
    }
}

// MARK: - Move

private struct MoveSheet: View {
    let items: [LibraryItem]
    /// Called after the items have moved.
    var onMoved: () -> Void = {}
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id: UUID?
        let name: String
        let depth: Int
        var rowID: String { id?.uuidString ?? "root" }
    }

    var body: some View {
        NavigationStack {
            List(rows, id: \.rowID) { row in
                let enabled = canMove(to: row.id)
                Button {
                    move(to: row.id)
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: row.id == nil ? "tray.full" : "folder.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(row.name)
                        Spacer()
                        if currentParents == [row.id] {
                            Text("Current").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, CGFloat(row.depth) * 22)
                }
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.4)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var rows: [Row] {
        var result = [Row(id: nil, name: "Notes", depth: 0)]
        var visited = Set<UUID>()
        func walk(_ parent: UUID?, depth: Int) {
            for folder in store.folders(in: parent) {
                guard visited.insert(folder.id).inserted else { continue }
                result.append(Row(id: folder.id, name: folder.name, depth: depth))
                walk(folder.id, depth: depth + 1)
            }
        }
        walk(nil, depth: 1)
        return result
    }

    private var title: String {
        if items.count == 1, let only = items.first { return "Move “\(only.name)”" }
        return "Move \(items.count) Items"
    }

    /// The folders the items are in now.
    private var currentParents: Set<UUID?> { Set(items.map(\.parentID)) }

    /// A folder can't go into itself or one of its subfolders, so neither
    /// can a selection holding it; and somewhere everything already is
    /// isn't a move.
    private func canMove(to target: UUID?) -> Bool {
        guard currentParents != [target] else { return false }
        return items.allSatisfy { item in
            guard case .folder(let f) = item else { return true }
            return store.canMove(folder: f.id, to: target)
        }
    }

    private func move(to target: UUID?) {
        let notes = items.filter(\.isNote).map(\.id)
        let folders = items.filter { !$0.isNote }.map(\.id)
        withAnimation(.snappy) {
            _ = store.moveItems(notes: notes, folders: folders, to: target)
        }
        onMoved()
    }
}
