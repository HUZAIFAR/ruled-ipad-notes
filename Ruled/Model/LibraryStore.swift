import CryptoKit
import Foundation
import ImageIO
import os
import PDFKit
import PencilKit
import UIKit

/// The parts of a note stored in separate files.
enum NoteLayer: String, CaseIterable, Hashable {
    case drawing, stickies, textBoxes, images, tapes, audio

    /// For messages, e.g. "Some of this note's sticky notes couldn't be read".
    var label: String {
        switch self {
        case .drawing: return "handwriting"
        case .stickies: return "sticky notes"
        case .textBoxes: return "text boxes"
        case .images: return "images"
        case .tapes: return "study tape"
        case .audio: return "recordings"
        }
    }
}

/// Owns the folder tree, note metadata and the ink files on disk.
///
/// Layout inside the app's Documents folder:
///
///     RuledLibrary/
///       library.json            folders + note metadata
///       saving-<id>.json        only while a page edit is being saved (see `SaveJournal`)
///       Notes/<id>.drawing      PencilKit ink, one file per note
///       PDFs/<id>.pdf           optional imported PDF background per note
///       Stickies/<id>.json      optional collapsible Post-It notes per note
///       TextBoxes/<id>.json     optional typed text boxes per note
///       Images/<id>/            optional inserted photos/diagrams per note
///       Tapes/<id>.json         optional Active Recall study tape strips per note
///       Audio/<id>/             optional lecture/voice recordings per note
///       Thumbnails/<id>.png     first-page preview for the library grid
///       recently-deleted.json   deleted folders + notes, once there are any
final class LibraryStore: ObservableObject {
    @Published private(set) var index = LibraryIndex() {
        didSet {
            indexVersion &+= 1
            refreshNoteIDs()
        }
    }
    /// Changes with every change of `index`.
    private(set) var indexVersion = 0
    /// What was deleted and can still be restored, newest first, along with
    /// anything still being deleted for good (see `recentlyDeleted`).
    @Published private(set) var deletedEntries: [DeletedEntry] = [] {
        didSet { refreshDeletedIDs() }
    }
    /// Bumped whenever a note's thumbnail file is rewritten.
    @Published private(set) var thumbnailVersions: [UUID: Int] = [:]
    /// True when library.json couldn't be read this launch, or is gone while
    /// notes' files are here. The library then shows as empty and nothing is
    /// written to library.json, so the real file is never replaced by the
    /// empty one, until the user has it repaired (see `repairLibrary`).
    @Published private(set) var libraryLoadFailed = false
    /// The copy of the unreadable library.json kept beside it, if one was made.
    @Published private(set) var libraryBackupName: String?
    /// What a repair of the library did, for the UI to show and clear.
    @Published var repairNotice: String?
    /// The most recent save that didn't reach disk (disk full, permissions…),
    /// for the UI to show. Set on the main thread; the UI clears it to nil
    /// once shown.
    @Published var lastSaveError: SaveFailure?

    /// A save that failed.
    struct SaveFailure: Identifiable, Equatable {
        let id = UUID()
        /// The note it belonged to, or nil for library.json itself.
        let noteID: UUID?
        /// What wasn't saved, e.g. "handwriting" or "library".
        let what: String
        let message: String
        /// The changes are still held by the store, which keeps trying to
        /// write them (see `failingParts`).
        var isRetried = false

        var description: String {
            "Ruled couldn’t save the \(what): \(message)"
                + (isRetried ? " Your changes are kept, and Ruled tries again while it’s running." : "")
        }
    }

    /// Parts of notes whose last save failed. Their contents are kept in
    /// memory, shown when the note is opened again, and written again until
    /// that works. Main thread.
    @Published private(set) var failingParts: [UUID: NoteParts] = [:]

    let rootURL: URL
    let notesURL: URL
    let pdfsURL: URL
    let stickiesURL: URL
    let textBoxesURL: URL
    let imagesURL: URL
    let tapesURL: URL
    let audioURL: URL
    let thumbnailsURL: URL
    private var indexURL: URL { rootURL.appendingPathComponent("library.json") }
    /// Serial queue for every write to the library's files. It only ever
    /// writes bytes that are ready, as the main thread sometimes waits for it.
    private let ioQueue = DispatchQueue(label: "ruled.library.io", qos: .userInitiated)
    private static let ioQueueKey = DispatchSpecificKey<Bool>()
    /// Serial queue for the saves of open notes. Each save is encoded here
    /// (a long note's ink takes a while) and then written on the io queue
    /// before the next one starts, so a save knows how the last one went.
    private let saveQueue = DispatchQueue(label: "ruled.library.save", qos: .userInitiated,
                                          autoreleaseFrequency: .workItem)
    /// Heavy one-off jobs (PDF import, merge, duplicate) run here, so the io
    /// queue only ever holds short writes.
    private let workQueue = DispatchQueue(label: "ruled.library.work", qos: .userInitiated)

    init(rootURL: URL? = nil) {
        ioQueue.setSpecific(key: Self.ioQueueKey, value: true)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.rootURL = rootURL ?? docs.appendingPathComponent("RuledLibrary", isDirectory: true)
        notesURL = self.rootURL.appendingPathComponent("Notes", isDirectory: true)
        pdfsURL = self.rootURL.appendingPathComponent("PDFs", isDirectory: true)
        stickiesURL = self.rootURL.appendingPathComponent("Stickies", isDirectory: true)
        textBoxesURL = self.rootURL.appendingPathComponent("TextBoxes", isDirectory: true)
        imagesURL = self.rootURL.appendingPathComponent("Images", isDirectory: true)
        tapesURL = self.rootURL.appendingPathComponent("Tapes", isDirectory: true)
        audioURL = self.rootURL.appendingPathComponent("Audio", isDirectory: true)
        thumbnailsURL = self.rootURL.appendingPathComponent("Thumbnails", isDirectory: true)
        for dir in [self.rootURL, notesURL, pdfsURL, stickiesURL, textBoxesURL, imagesURL, tapesURL, audioURL, thumbnailsURL] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        load()
        refreshNoteIDs()
        loadDeletedList()
        checkForMissingNotes()
        let loaded = index
        libraryFile.withLock { $0.index = loaded }
        finishInterruptedSaves()
        if loadedCleanly {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.quarantineOrphanedFiles()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.tidyRecentlyDeleted() }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            self?.tidyRecentlyDeleted()
        })
        // Saves that failed are tried once more before the app may be
        // suspended, and when it is back (there may be room by then).
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.saveRetries = 0
                self?.retryFailedSaves()
            })
        }
    }

    private var observers: [NSObjectProtocol] = []
    /// library.json existed and every entry in it was read: the only state in
    /// which a file can be called an orphan.
    private var loadedCleanly = false

    // MARK: Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            // A genuine first launch, unless notes are here: an empty library
            // saved now would leave them out for good.
            libraryLoadFailed = !idsWithFiles().isEmpty
            return
        }
        do {
            let data = try Data(contentsOf: indexURL)
            let damage = DecodingDamage()
            let decoder = JSONDecoder()
            decoder.userInfo[DecodingDamage.key] = damage
            index = try decoder.decode(LibraryIndex.self, from: data)
            loadedCleanly = index.droppedEntryCount == 0 && damage.count == 0 && !index.notesListMissing
            if index.droppedEntryCount > 0 || damage.count > 0 {
                // Unreadable entries are kept verbatim and written back on save,
                // but damaged fields are saved as their defaults: keep a copy of
                // the file as it was before anything is saved over it. With no
                // copy, nothing may be. Entries kept as they are lose nothing on
                // a save, so one copy of them is enough, however often it changes.
                let earlier = libraryCopies().first
                let losesNothing = damage.count == 0 && index.droppedEntryCount == index.unreadableEntryCount
                let backup = losesNothing ? earlier ?? backUpLibraryFile() : backUpLibraryFile()
                libraryBackupName = backup
                if backup == nil { libraryLoadFailed = true }
                if index.droppedEntryCount > 0, earlier == nil {
                    let count = index.droppedEntryCount
                    repairNotice = "\(count) \(count == 1 ? "entry" : "entries") in the list of your folders and notes couldn’t be read, so something may be missing here. Nothing was deleted."
                }
                logLine("Ruled: \(index.droppedEntryCount) library entries and \(damage.count) fields could not be read; kept \(index.unreadableEntryCount) entries as they are and saved a copy to \(backup ?? "nowhere")")
            }
            // Only in memory, until something else is saved.
            index.refileLostItems()
        } catch {
            // Never write over a library we couldn't read: keep a uniquely named
            // copy beside it, and save nothing to library.json this session.
            libraryLoadFailed = true
            libraryBackupName = backUpLibraryFile()
            logLine("Ruled: library.json could not be read (\(error)); saved a copy to \(libraryBackupName ?? "nowhere"); library changes won't be saved until relaunch")
        }
    }

    /// Copies kept of damaged library.json files, by name.
    private func libraryCopies() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? [])
            .filter { $0.hasPrefix("library-unreadable-") && $0.hasSuffix(".json") }
            .sorted()
    }

    /// Copies library.json to a file beside it named after its content
    /// (`library-unreadable-<fingerprint>.json`) and returns that name. When
    /// a copy with the same bytes already exists (from an earlier launch,
    /// under any `library-unreadable-` name) no new one is made, so a file
    /// that stays damaged doesn't leave a new copy on every launch.
    private func backUpLibraryFile() -> String? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: indexURL) else {
            // The bytes can't be read: try a plain, timestamped file copy.
            let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6))"
            let backup = rootURL.appendingPathComponent("library-unreadable-\(stamp).json")
            do {
                try fm.copyItem(at: indexURL, to: backup)
                return backup.lastPathComponent
            } catch {
                logLine("Ruled: couldn't copy library.json aside (\(error))")
                return nil
            }
        }
        let backup = rootURL.appendingPathComponent("library-unreadable-\(Self.fingerprint(data)).json")
        if fm.fileExists(atPath: backup.path) { return backup.lastPathComponent }
        // Copies made by earlier versions are named by time: compare bytes.
        for name in libraryCopies() {
            let url = rootURL.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            if size == data.count, (try? Data(contentsOf: url)) == data { return name }
        }
        do {
            try data.write(to: backup, options: .atomic)
            return backup.lastPathComponent
        } catch {
            logLine("Ruled: couldn't copy library.json aside (\(error))")
            return nil
        }
    }

    /// Blocks until every save made so far has been written (or has failed:
    /// see `failingParts`). This can take as long as encoding a long note:
    /// not for the main thread. Don't call it on the save or io queue.
    func waitForPendingWrites() {
        dispatchPrecondition(condition: .notOnQueue(.main))
        dispatchPrecondition(condition: .notOnQueue(saveQueue))
        dispatchPrecondition(condition: .notOnQueue(ioQueue))
        saveQueue.sync {}
        ioQueue.sync {}
    }

    /// Runs `read` once every write queued on the io queue so far is done.
    /// Reads directly when already on the io queue.
    private func afterPendingWrites<T>(_ read: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.ioQueueKey) == true { return read() }
        return ioQueue.sync(execute: read)
    }

    /// Everything the editor shows for a note: its files, and over them any
    /// changes that haven't reached them yet.
    struct NoteContents {
        var drawing: PKDrawing
        var stickies: [StickyNote]
        var textBoxes: [PageTextBox]
        var images: [PageImage]
        var tapes: [TapeStrip]
        /// Pictures whose files aren't written yet, by file name.
        var unwrittenPictures: [String: UIImage]
        /// Layers whose files couldn't be read (they come back empty and are
        /// not saved over this session; see `unreadableLayers`).
        var unreadable: Set<NoteLayer>
    }

    /// Reads a note's ink and overlays. Never waits for a save under way:
    /// what it is still writing is taken from memory, so a note closed and
    /// quickly reopened is never older than its last save.
    func loadNoteContents(for id: UUID) -> NoteContents {
        // Before the files: a save that lands in between is then in both.
        let unsaved = unsavedChanges(of: id)
        let drawing = unsaved?.drawing ?? readDrawing(at: drawingURL(for: id), of: id)
        let stickies = unsaved?.stickies ?? readList(StickyNote.self, .stickies, at: stickiesURL(for: id), of: id)
        let textBoxes = unsaved?.textBoxes ?? readList(PageTextBox.self, .textBoxes, at: textBoxesURL(for: id), of: id)
        let images = unsaved?.images ?? readList(PageImage.self, .images, at: imagesIndexURL(for: id), of: id)
        let tapes = unsaved?.tapes ?? readList(TapeStrip.self, .tapes, at: tapesURL(for: id), of: id)
        let pictures = (unsaved?.imageFiles ?? [:]).compactMapValues { file -> UIImage? in
            switch file {
            case .picture(let image): return image
            case .encoded(let data): return UIImage(data: data)
            case .copy: return nil
            }
        }
        return NoteContents(drawing: drawing, stickies: stickies, textBoxes: textBoxes, images: images, tapes: tapes,
                            unwrittenPictures: pictures, unreadable: unreadableLayers(for: id))
    }

    // MARK: Background protection

    private struct PendingWork {
        var count = 0
        var task: UIBackgroundTaskIdentifier = .invalid
    }
    private let pendingWork = OSAllocatedUnfairLock(initialState: PendingWork())

    /// Runs `work` on the io queue. While any queued work remains the app
    /// holds a background task, so being sent to the background (and then
    /// suspended) can't drop the last edit before it reaches disk.
    private func enqueue(_ work: @escaping () -> Void) {
        beginWork()
        ioQueue.async { [self] in
            work()
            endWork()
        }
    }

    /// Counts one piece of pending disk work, starting a background task if
    /// none is held. Pair every call with `endWork()`.
    private func beginWork() {
        let needsTask = pendingWork.withLock { state -> Bool in
            state.count += 1
            return state.task == .invalid
        }
        guard needsTask else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "Ruled saving notes") { [weak self] in
            self?.backgroundTimeExpired()
        }
        guard task != .invalid else { return }
        let kept = pendingWork.withLock { state -> Bool in
            guard state.task == .invalid, state.count > 0 else { return false }
            state.task = task
            return true
        }
        if !kept { UIApplication.shared.endBackgroundTask(task) }
    }

    /// Marks one piece of disk work done; ends the background task when none is left.
    private func endWork() {
        let finished = pendingWork.withLock { state -> UIBackgroundTaskIdentifier in
            state.count = max(0, state.count - 1)
            guard state.count == 0 else { return .invalid }
            let task = state.task
            state.task = .invalid
            return task
        }
        if finished != .invalid { UIApplication.shared.endBackgroundTask(finished) }
    }

    /// The system is about to suspend the app: end the task (it must be
    /// ended, or the app is killed). Work still queued resumes on return.
    private func backgroundTimeExpired() {
        let task = pendingWork.withLock { state -> UIBackgroundTaskIdentifier in
            let task = state.task
            state.task = .invalid
            return task
        }
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        NSLog("Ruled: background time ran out with saves still queued")
    }

    private func persist() {
        guard !libraryLoadFailed else {
            NSLog("Ruled: not saving library.json: it couldn't be read at launch")
            return
        }
        libraryFile.withLock { file in
            file.index = index
            file.isBehind = true
        }
        enqueue { [self] in writeLibraryFile() }
    }

    /// What library.json should hold, and whether the file is behind it.
    private struct LibraryFile {
        var index = LibraryIndex()
        var isBehind = false
        /// The last write of it failed.
        var hasFailed = false
    }
    private let libraryFile = OSAllocatedUnfairLock(initialState: LibraryFile())

    /// Writes library.json as it should be by now, if the file is behind. A
    /// note whose new pages have to wait for its ink is written with the
    /// pages that fit the ink on disk. Returns what went wrong, if anything.
    /// Io queue only.
    @discardableResult
    private func writeLibraryFile() -> Error? {
        let pending = libraryFile.withLock { file -> LibraryIndex? in
            guard file.isBehind else { return nil }
            file.isBehind = false
            return file.index
        }
        guard var pending else { return nil }
        // Read after the index: `save` sets it first, so an index with new
        // pages is never written without this.
        let pagesOnDisk = unsavedNotes.withLockUnchecked { $0.pagesOnDisk }
        if !pagesOnDisk.isEmpty {
            for i in pending.notes.indices {
                if let pages = pagesOnDisk[pending.notes[i].id] { pending.notes[i].pages = pages }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(pending).write(to: indexURL, options: .atomic)
            libraryFile.withLock { $0.hasFailed = false }
            saveWorked(of: "library", for: nil)
            return nil
        } catch {
            libraryFile.withLock { file in
                file.isBehind = true
                file.hasFailed = true
            }
            reportSaveFailure(of: "library", for: nil, error)
            DispatchQueue.main.async { [weak self] in self?.scheduleSaveRetry() }
            return error
        }
    }

    // MARK: Queries

    func folder(_ id: UUID?) -> Folder? {
        guard let id else { return nil }
        return index.folders.first { $0.id == id }
    }

    func note(_ id: UUID) -> NoteMeta? {
        index.notes.first { $0.id == id }
    }

    func folders(in parentID: UUID?, sort: LibrarySort = .name) -> [Folder] {
        let items = index.folders.filter { $0.parentID == parentID }
        switch sort {
        case .name: return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .modified: return items.sorted { $0.modified > $1.modified }
        case .created: return items.sorted { $0.created > $1.created }
        }
    }

    func notes(in folderID: UUID?, sort: LibrarySort = .modified) -> [NoteMeta] {
        let items = index.notes.filter { $0.folderID == folderID }
        switch sort {
        case .name: return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .modified: return items.sorted { $0.modified > $1.modified }
        case .created: return items.sorted { $0.created > $1.created }
        }
    }

    func itemCount(in folderID: UUID) -> Int {
        index.folders.filter { $0.parentID == folderID }.count + index.notes.filter { $0.folderID == folderID }.count
    }

    /// Ancestors from the root down to (and including) the folder (cycle-safe).
    func path(to folderID: UUID?) -> [Folder] {
        var result: [Folder] = []
        var visited = Set<UUID>()
        var current = folder(folderID)
        while let f = current, visited.insert(f.id).inserted {
            result.insert(f, at: 0)
            current = folder(f.parentID)
        }
        return result
    }

    /// Folders and notes anywhere in the library whose name matches, ignoring case and accents.
    func search(_ query: String) -> (folders: [Folder], notes: [NoteMeta]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return ([], []) }
        let folders = index.folders.filter { $0.name.localizedStandardContains(q) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let notes = index.notes.filter { $0.title.localizedStandardContains(q) }
            .sorted { $0.modified > $1.modified }
        return (folders, notes)
    }

    /// Where a folder's contents live, for example "Notes › Physics".
    func locationName(of folderID: UUID?) -> String {
        (["Notes"] + path(to: folderID).map(\.name)).joined(separator: " › ")
    }

    func descendantFolderIDs(of id: UUID) -> Set<UUID> {
        var result: Set<UUID> = []
        var queue = [id]
        while let next = queue.popLast() {
            for child in index.folders where child.parentID == next && !result.contains(child.id) {
                result.insert(child.id)
                queue.append(child.id)
            }
        }
        return result
    }

    /// Notes inside a folder and all of its subfolders.
    func noteCount(inTreeOf id: UUID) -> Int {
        let ids = descendantFolderIDs(of: id).union([id])
        return index.notes.filter { $0.folderID.map(ids.contains) ?? false }.count
    }

    // MARK: Folders

    @discardableResult
    func createFolder(name: String, in parentID: UUID?) -> Folder {
        let parentID = existing(parentID)
        let folder = Folder(name: cleaned(name, fallback: "New Folder"), parentID: parentID)
        index.folders.append(folder)
        touchFolder(parentID)
        persist()
        return folder
    }

    func renameFolder(_ id: UUID, to name: String) {
        guard let i = index.folders.firstIndex(where: { $0.id == id }) else { return }
        index.folders[i].name = cleaned(name, fallback: index.folders[i].name)
        index.folders[i].modified = Date()
        persist()
    }

    func canMove(folder id: UUID, to parentID: UUID?) -> Bool {
        guard let parentID else { return true }
        return parentID != id && !descendantFolderIDs(of: id).contains(parentID)
    }

    func moveFolder(_ id: UUID, to parentID: UUID?) {
        let parentID = existing(parentID)
        guard canMove(folder: id, to: parentID),
              let i = index.folders.firstIndex(where: { $0.id == id }) else { return }
        index.folders[i].parentID = parentID
        index.folders[i].modified = Date()
        touchFolder(parentID)
        persist()
    }

    /// Moves the folder, every subfolder and every note inside them to
    /// Recently Deleted.
    func deleteFolder(_ id: UUID) {
        deleteItems(notes: [], folders: [id])
    }

    // MARK: Notes

    @discardableResult
    func createNote(title: String = "Untitled", in folderID: UUID?, style: PaperStyle = .lined) -> NoteMeta {
        let folderID = existing(folderID)
        let note = NoteMeta(title: cleaned(title, fallback: "Untitled"), folderID: folderID, pageCount: 1, paperStyle: style)
        index.notes.append(note)
        touchFolder(folderID)
        persist()
        return note
    }

    func renameNote(_ id: UUID, to title: String) {
        guard let i = index.notes.firstIndex(where: { $0.id == id }) else { return }
        index.notes[i].title = cleaned(title, fallback: index.notes[i].title)
        index.notes[i].modified = Date()
        persist()
    }

    func setPaperStyle(_ style: PaperStyle, for id: UUID) {
        guard let i = index.notes.firstIndex(where: { $0.id == id }), index.notes[i].paperStyle != style else { return }
        index.notes[i].paperStyle = style
        index.notes[i].modified = Date()
        persist()
    }

    func setPaperColor(_ color: PaperColor, for id: UUID) {
        guard let i = index.notes.firstIndex(where: { $0.id == id }), index.notes[i].paperColor != color else { return }
        index.notes[i].paperColor = color
        index.notes[i].modified = Date()
        persist()
    }

    func setBookmarkedPages(_ bookmarks: Set<Int>, for id: UUID) {
        guard var pages = note(id)?.pages, pages.bookmarks != bookmarks else { return }
        pages.bookmarks = bookmarks
        save(NoteSave(pages: pages), for: id)
    }

    func moveNote(_ id: UUID, to folderID: UUID?) {
        let folderID = existing(folderID)
        guard let i = index.notes.firstIndex(where: { $0.id == id }) else { return }
        index.notes[i].folderID = folderID
        touchFolder(folderID)
        persist()
    }

    /// Moves the note to Recently Deleted.
    func deleteNote(_ id: UUID) {
        deleteItems(notes: [id], folders: [])
    }

    /// Copies all files on disk BEFORE listing the duplicate note so opening it
    /// immediately never loads an empty note and overwrites it.
    func duplicateNote(_ id: UUID) {
        guard let original = note(id) else { return }
        var copy = original
        copy.id = UUID()
        copy.sourceID = nil // never leak imported sourceID onto a duplicate
        copy.title = original.title + " copy"
        copy.created = Date()
        copy.modified = Date()
        var pairs = [(drawingURL(for: id), drawingURL(for: copy.id)),
                     (thumbnailURL(for: id), thumbnailURL(for: copy.id)),
                     (stickiesURL(for: id), stickiesURL(for: copy.id)),
                     (textBoxesURL(for: id), textBoxesURL(for: copy.id)),
                     (imagesFolderURL(for: id), imagesFolderURL(for: copy.id)),
                     (tapesURL(for: id), tapesURL(for: copy.id)),
                     (audioFolderURL(for: id), audioFolderURL(for: copy.id))]
        if original.hasPDF {
            pairs.append((pdfURL(for: id), pdfURL(for: copy.id)))
        }
        // Copying a big PDF or recordings takes a while: do it on the work
        // queue, after the original's queued saves, so the io queue (which
        // the editor waits on) stays free.
        beginCreating(copy.id)
        beginWork()
        workQueue.async { [self] in
            defer { endWork() }
            waitForPendingWrites()
            guard unsavedChanges(of: id) == nil else {
                // Its files are behind what the note shows.
                endCreating(copy.id)
                let failure = SaveFailure(noteID: id, what: "duplicate",
                                          message: "The note’s last changes haven’t been saved yet.")
                DispatchQueue.main.async { [weak self] in self?.show(failure) }
                return
            }
            let fm = FileManager.default
            var copied: [URL] = []
            for (from, to) in pairs where fm.fileExists(atPath: from.path) {
                do {
                    try fm.copyItem(at: from, to: to)
                    copied.append(to)
                } catch {
                    // A partial copy is never listed: remove what was copied.
                    for url in copied { try? fm.removeItem(at: url) }
                    try? fm.removeItem(at: to)
                    endCreating(copy.id)
                    logLine("Ruled: couldn't duplicate a note (\(error))")
                    let failure = SaveFailure(noteID: id, what: "duplicate", message: Self.reason(error))
                    DispatchQueue.main.async { [weak self] in self?.show(failure) }
                    return
                }
            }
            DispatchQueue.main.async { [self] in
                copy.folderID = existing(copy.folderID)
                index.notes.append(copy)
                endCreating(copy.id)
                touchFolder(copy.folderID)
                persist()
                thumbnailVersions[copy.id, default: 0] += 1
            }
        }
    }

    // MARK: Several at once

    /// Which of these notes and folders a move into `folderID` (nil: the top
    /// level) would file there. Not a folder that would land in itself or in
    /// one of its own subfolders, not what is already there, and not what is
    /// inside a folder that does move (it goes along with that folder).
    /// Nothing if the destination folder is gone.
    func itemsToMove(notes noteIDs: [UUID], folders folderIDs: [UUID], to folderID: UUID?) -> (notes: Set<UUID>, folders: Set<UUID>) {
        guard folderID == nil || folder(folderID) != nil else { return ([], []) }
        // Only folders that do move take along what is inside them: one that
        // is already there leaves the items picked inside it to move alone.
        let going = Set(folderIDs.filter { id in
            folder(id).map { $0.parentID != folderID && canMove(folder: id, to: folderID) } ?? false
        })
        func goesAlong(_ parent: UUID?) -> Bool {
            var visited = Set<UUID>()
            var current = parent
            while let id = current, visited.insert(id).inserted {
                if going.contains(id) { return true }
                current = folder(id)?.parentID
            }
            return false
        }
        let folders = going.filter { !goesAlong(folder($0)?.parentID) }
        let notes = noteIDs.filter { id in
            note(id).map { $0.folderID != folderID && !goesAlong($0.folderID) } ?? false
        }
        return (Set(notes), folders)
    }

    /// Moves notes and folders into `folderID` (nil: the top level) with one
    /// save, as `itemsToMove` says. Returns how many items moved.
    @discardableResult
    func moveItems(notes noteIDs: [UUID], folders folderIDs: [UUID], to folderID: UUID?) -> Int {
        let moving = itemsToMove(notes: noteIDs, folders: folderIDs, to: folderID)
        let now = Date()
        var updated = index
        for i in updated.folders.indices where moving.folders.contains(updated.folders[i].id) {
            updated.folders[i].parentID = folderID
            updated.folders[i].modified = now
        }
        for i in updated.notes.indices where moving.notes.contains(updated.notes[i].id) {
            updated.notes[i].folderID = folderID
        }
        let moved = moving.notes.count + moving.folders.count
        guard moved > 0 else { return 0 }
        index = updated
        touchFolder(folderID)
        persist()
        return moved
    }

    /// Notes and folders that `deleteItems` would delete: the notes given,
    /// plus each folder with all its subfolders and every note inside them.
    func itemsToDelete(notes noteIDs: [UUID], folders folderIDs: [UUID]) -> (notes: Set<UUID>, folders: Set<UUID>) {
        var folders = Set<UUID>()
        for id in folderIDs where folder(id) != nil {
            folders.insert(id)
            folders.formUnion(descendantFolderIDs(of: id))
        }
        let given = Set(noteIDs)
        let notes = index.notes.filter { given.contains($0.id) || ($0.folderID.map(folders.contains) ?? false) }
        return (Set(notes.map(\.id)), folders)
    }

    // MARK: Merging

    enum MergeError: LocalizedError {
        case tooManyPages(Int)
        /// Fewer than two of the chosen notes are still in the library.
        case notesMissing
        /// Part of this note (a layer, or its PDF background) couldn't be
        /// read, so the merge would leave it out.
        case unreadable(String)
        /// The merged note's files couldn't be written.
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .tooManyPages(let pages):
                return "Together these notes have \(pages) pages; a note can have at most \(PageLayout.maxPages)."
            case .notesMissing:
                return "Some of these notes are no longer in the library."
            case .unreadable(let title):
                return "Part of “\(title)” couldn’t be read, so it can’t be merged without losing it."
            case .writeFailed(let reason):
                return "The merged note couldn’t be saved: \(reason)"
            }
        }
    }

    /// One source note, read in full for a merge.
    private struct MergeSource {
        let meta: NoteMeta
        let drawing: PKDrawing
        let stickies: [StickyNote]
        let textBoxes: [PageTextBox]
        let images: [PageImage]
        let tapes: [TapeStrip]
        let recordings: [AudioRecording]
        /// The note's PDF page map, when it has a PDF background.
        let pdfMap: [Int?]?

        /// Pages this note takes in the merge: through its last page with
        /// ink, an overlay, a bookmark or a PDF page. Trailing blank paper
        /// pages (the editor always keeps one) are left out so notes follow
        /// each other without gaps; every PDF page is kept. At least one.
        var span: Int {
            var last = -1
            let bounds = drawing.bounds
            if !bounds.isNull, !bounds.isEmpty { last = PageLayout.pageIndex(atY: bounds.maxY) }
            for item in stickies { last = max(last, item.pageIndex) }
            for item in textBoxes { last = max(last, item.pageIndex) }
            for item in images { last = max(last, item.pageIndex) }
            for item in tapes { last = max(last, item.pageIndex) }
            for page in meta.bookmarkedPages { last = max(last, page) }
            if let pdfMap, let lastPDF = pdfMap.lastIndex(where: { $0 != nil }) { last = max(last, lastPDF) }
            return max(1, last + 1)
        }
    }

    /// What a merge wrote, to be listed.
    private struct MergedNote {
        let pageCount: Int
        let pdfPageMap: [Int?]?
        let bookmarks: Set<Int>
    }

    /// Makes a new note holding the given notes one after another, in that
    /// order, each starting on a fresh page, with everything they hold: ink,
    /// PDF pages (combined into one new PDF), sticky notes, text boxes,
    /// images, tape, bookmarks and recordings (files copied under new
    /// names). The originals are left as they are. The new note goes in
    /// `folderID` with the first note's paper style and colour.
    ///
    /// The work runs off the main thread; the note is listed only once all
    /// its files are written. `completion` is always called, on main.
    func mergeNotes(_ ids: [UUID], title: String, in folderID: UUID?,
                    completion: @escaping (Result<NoteMeta, MergeError>) -> Void) {
        let sources = ids.compactMap { note($0) }
        guard sources.count >= 2, let first = sources.first else {
            DispatchQueue.main.async { completion(.failure(.notesMissing)) }
            return
        }
        let folderID = existing(folderID)
        let newID = UUID()
        let mergedTitle = cleaned(title, fallback: first.title)

        beginCreating(newID)
        beginWork()
        workQueue.async { [self] in
            defer { endWork() }
            let outcome: Result<MergedNote, MergeError>
            do {
                outcome = .success(try writeMergedNote(newID, from: sources))
            } catch let error as MergeError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.writeFailed(error.localizedDescription))
            }
            switch outcome {
            case .failure(let error):
                removeMergeLeftovers(newID)
                endCreating(newID)
                DispatchQueue.main.async { completion(.failure(error)) }
            case .success(let merged):
                DispatchQueue.main.async { [self] in
                    var note = NoteMeta(id: newID, title: mergedTitle, folderID: existing(folderID),
                                        pageCount: merged.pageCount, paperStyle: first.paperStyle,
                                        paperColor: first.paperColor, hasPDF: merged.pdfPageMap != nil,
                                        pdfPageMap: merged.pdfPageMap)
                    note.bookmarkedPages = merged.bookmarks
                    index.notes.append(note)
                    endCreating(newID)
                    touchFolder(note.folderID)
                    persist()
                    thumbnailVersions[newID, default: 0] += 1
                    completion(.success(note))
                }
            }
        }
    }

    /// Reads the sources and writes every file of the merged note `newID`.
    /// Runs on the work queue; throws `MergeError`.
    private func writeMergedNote(_ newID: UUID, from notes: [NoteMeta]) throws -> MergedNote {
        // Saves still on their way to the sources land first.
        waitForPendingWrites()
        let sources = try notes.map { meta -> MergeSource in
            let id = meta.id
            let source = MergeSource(meta: meta,
                                     drawing: loadDrawing(for: id),
                                     stickies: loadStickies(for: id),
                                     textBoxes: loadTextBoxes(for: id),
                                     images: loadPageImages(for: id),
                                     tapes: loadTapes(for: id),
                                     recordings: loadAudioRecordings(for: id),
                                     pdfMap: meta.hasPDF ? meta.pdfPageMap : nil)
            // A part that couldn't be read would silently be missing from the merge.
            guard unreadableLayers(for: id).isEmpty else { throw MergeError.unreadable(meta.title) }
            return source
        }
        let total = sources.reduce(0) { $0 + $1.span }
        guard total <= PageLayout.maxPages else { throw MergeError.tooManyPages(total) }

        let fm = FileManager.default
        let imagesFolder = imagesFolderURL(for: newID)
        let audioFolder = audioFolderURL(for: newID)
        var drawing = PKDrawing()
        var stickies: [StickyNote] = []
        var textBoxes: [PageTextBox] = []
        var images: [PageImage] = []
        var tapes: [TapeStrip] = []
        var recordings: [AudioRecording] = []
        var bookmarks = Set<Int>()
        var pdfMap: [Int?] = []
        var mergedPDF = MergedPDF()

        /// Copies a source's image or recording file under a fresh name;
        /// nil when the source file is missing (the original can't show it either).
        func copyFile(_ name: String, from folder: URL, to destFolder: URL) throws -> String? {
            guard let source = safeChildURL(in: folder, fileName: name),
                  fm.fileExists(atPath: source.path) else { return nil }
            let ext = source.pathExtension
            let fresh = UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
            try fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destFolder.appendingPathComponent(fresh))
            return fresh
        }

        let recordedNotes = sources.filter { !$0.recordings.isEmpty }.count
        var offset = 0
        for source in sources {
            let id = source.meta.id
            let span = source.span
            func page(_ index: Int) -> Int { offset + max(0, index) }

            drawing.append(source.drawing.transformed(
                using: CGAffineTransform(translationX: 0, y: CGFloat(offset) * PageLayout.pageStride)))
            stickies += source.stickies.map { var item = $0; item.id = UUID(); item.pageIndex = page($0.pageIndex); return item }
            textBoxes += source.textBoxes.map { var item = $0; item.id = UUID(); item.pageIndex = page($0.pageIndex); return item }
            tapes += source.tapes.map { var item = $0; item.id = UUID(); item.pageIndex = page($0.pageIndex); return item }
            bookmarks.formUnion(source.meta.bookmarkedPages.map(page))
            for item in source.images {
                guard let fresh = try copyFile(item.fileName, from: imagesFolderURL(for: id), to: imagesFolder) else { continue }
                var copy = item
                copy.id = UUID()
                copy.pageIndex = page(item.pageIndex)
                copy.fileName = fresh
                images.append(copy)
            }
            // A note merged with its own duplicate has the same lectures twice.
            var lectures: [UUID: UUID] = [:]
            for item in source.recordings {
                guard let fresh = try copyFile(item.fileName, from: audioFolderURL(for: id), to: audioFolder) else { continue }
                var copy = item
                copy.id = UUID()
                copy.fileName = fresh
                // Most notes have a "Recording 1": say whose this was.
                if recordedNotes > 1 { copy.title = "\(source.meta.title): \(item.title)" }
                if let lecture = item.lectureID {
                    copy.lectureID = lectures[lecture] ?? UUID()
                    lectures[lecture] = copy.lectureID
                }
                recordings.append(copy)
            }

            // Only the PDF pages the note shows go into the merged PDF (in
            // their order in its own PDF, once each, so pages the user removed
            // stay out); the note's page map is rewritten to point at them.
            var mergedPage: [Int: Int] = [:]
            if let map = source.pdfMap, map.contains(where: { $0 != nil }) {
                // A PDF background that can't be opened would silently become
                // plain paper in the merge.
                let shown = Set(map.prefix(span).compactMap { $0 }).sorted()
                guard let added = mergedPDF.add(shown, from: pdfURL(for: id)) else {
                    throw MergeError.unreadable(source.meta.title)
                }
                mergedPage = added
            }
            for p in 0..<span {
                if let map = source.pdfMap, p < map.count, let entry = map[p], let merged = mergedPage[entry] {
                    pdfMap.append(merged)
                } else {
                    pdfMap.append(nil)
                }
            }
            offset += span
        }

        recordings.sort { $0.created > $1.created } // newest first, as in any note
        // Every file is on disk before the note is listed, so it can never
        // be opened (and saved over) while still incomplete.
        do {
            try drawing.dataRepresentation().write(to: drawingURL(for: newID), options: .atomic)
            try writeList(stickies, to: stickiesURL(for: newID))
            try writeList(textBoxes, to: textBoxesURL(for: newID))
            try writeList(images, to: imagesIndexURL(for: newID))
            try writeList(tapes, to: tapesURL(for: newID))
            try writeList(recordings, to: audioIndexURL(for: newID))
        } catch {
            throw MergeError.writeFailed(error.localizedDescription)
        }
        let hasPDF = mergedPDF.pageCount > 0
        if hasPDF, (try? mergedPDF.write(to: pdfURL(for: newID))) == nil {
            throw MergeError.writeFailed("the combined PDF couldn’t be written.")
        }

        let first = sources[0].meta
        var background: UIImage?
        if hasPDF, let firstPage = pdfMap.first ?? nil,
           let page = CGPDFDocument(pdfURL(for: newID) as CFURL)?.page(at: firstPage + 1) {
            background = Self.renderThumbnailBackground(page, of: pdfURL(for: newID), paperColor: first.paperColor)
        }
        let photos = images.filter { $0.pageIndex == 0 }.compactMap { item -> (PageImage, UIImage)? in
            Self.thumbnailPhoto(at: imagesFolder.appendingPathComponent(item.fileName)).map { (item, $0) }
        }
        let thumbnail = Self.renderThumbnail(for: drawing, style: first.paperStyle, paperColor: first.paperColor,
                                             background: background,
                                             stickies: stickies.filter { $0.pageIndex == 0 },
                                             textBoxes: textBoxes.filter { $0.pageIndex == 0 },
                                             images: photos,
                                             tapes: tapes.filter { $0.pageIndex == 0 })
        if let png = thumbnail.pngData() {
            try? png.write(to: thumbnailURL(for: newID), options: .atomic)
        }
        // The editor keeps a blank page after the last one; the PDF page map
        // covers it too (as paper), so the map and page count agree.
        let pageCount = min(PageLayout.maxPages, total + 1)
        while pdfMap.count < pageCount { pdfMap.append(nil) }
        return MergedNote(pageCount: pageCount,
                          pdfPageMap: hasPDF ? pdfMap : nil,
                          bookmarks: bookmarks)
    }

    /// Removes whatever a failed merge wrote for `id`.
    private func removeMergeLeftovers(_ id: UUID) {
        for url in [drawingURL(for: id), pdfURL(for: id), stickiesURL(for: id), textBoxesURL(for: id),
                    imagesFolderURL(for: id), tapesURL(for: id), audioFolderURL(for: id), thumbnailURL(for: id)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Ink, PDF & Stickies

    func drawingURL(for id: UUID) -> URL { notesURL.appendingPathComponent("\(id.uuidString).drawing") }
    func pdfURL(for id: UUID) -> URL { pdfsURL.appendingPathComponent("\(id.uuidString).pdf") }
    func stickiesURL(for id: UUID) -> URL { stickiesURL.appendingPathComponent("\(id.uuidString).json") }
    func textBoxesURL(for id: UUID) -> URL { textBoxesURL.appendingPathComponent("\(id.uuidString).json") }
    func imagesFolderURL(for id: UUID) -> URL { imagesURL.appendingPathComponent(id.uuidString, isDirectory: true) }
    func imagesIndexURL(for id: UUID) -> URL { imagesFolderURL(for: id).appendingPathComponent("images.json") }
    func tapesURL(for id: UUID) -> URL { tapesURL.appendingPathComponent("\(id.uuidString).json") }
    func audioFolderURL(for id: UUID) -> URL { audioURL.appendingPathComponent(id.uuidString, isDirectory: true) }
    func audioIndexURL(for id: UUID) -> URL { audioFolderURL(for: id).appendingPathComponent("audio.json") }
    func thumbnailURL(for id: UUID) -> URL { thumbnailsURL.appendingPathComponent("\(id.uuidString).png") }

    enum PDFImportError: LocalizedError {
        case unreadable
        case encrypted
        case tooManyPages(Int)
        /// There wasn't room on the device for the copy.
        case diskFull
        /// The PDF opened but couldn't be copied into the library.
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable: return "This PDF couldn’t be opened."
            case .encrypted: return "Password-protected PDFs aren’t supported yet."
            case .tooManyPages(let count):
                return "This PDF has \(count) pages; a note can hold up to \(PageLayout.maxPages) pages."
            case .diskFull: return "There isn’t enough free space on this iPad to import this PDF."
            case .copyFailed(let reason): return "This PDF couldn’t be copied into Ruled: \(reason)"
            }
        }
    }

    /// Copies a user-picked PDF into `RuledLibrary/PDFs/` and creates a new note
    /// backed by its pages (one note page per PDF page). The copy, checks and
    /// thumbnail run on the work queue, so saves aren't held up behind a big
    /// PDF; only the listing happens on main. `completion` is called on main.
    func importPDF(from sourceURL: URL, title: String? = nil, in folderID: UUID?,
                   completion: @escaping (Result<NoteMeta, PDFImportError>) -> Void) {
        let folderID = existing(folderID)
        let newID = UUID()
        let destURL = pdfURL(for: newID)
        let thumbURL = thumbnailURL(for: newID)
        let fallbackTitle = sourceURL.deletingPathExtension().lastPathComponent
        let chosenTitle = cleaned(title ?? fallbackTitle, fallback: "Imported PDF")

        beginCreating(newID)
        beginWork()
        workQueue.async { [self] in
            defer { endWork() }
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
            func fail(_ error: PDFImportError) {
                endCreating(newID)
                DispatchQueue.main.async { completion(.failure(error)) }
            }

            // One open answers everything: readable, locked, page count.
            guard let document = CGPDFDocument(sourceURL as CFURL) else { return fail(.unreadable) }
            guard document.isUnlocked else { return fail(.encrypted) }
            let pages = document.numberOfPages
            guard pages > 0 else { return fail(.unreadable) }
            guard pages <= PageLayout.maxPages else { return fail(.tooManyPages(pages)) }
            do {
                // `newID` is fresh, so there is never a file to replace.
                try FileManager.default.copyItem(at: sourceURL, to: destURL)
            } catch {
                try? FileManager.default.removeItem(at: destURL) // no partial copy left behind
                logLine("Ruled: couldn't copy an imported PDF (\(error))")
                return fail(Self.isOutOfSpace(error) ? .diskFull : .copyFailed(error.localizedDescription))
            }
            PDFExtras.markPagesFill(destURL)
            let background = document.page(at: 1).map { Self.renderThumbnailBackground($0, of: destURL, paperColor: .white) }
            if let png = Self.renderThumbnail(for: PKDrawing(), style: .blank, paperColor: .white,
                                              background: background).pngData() {
                try? png.write(to: thumbURL, options: .atomic)
            }
            let pageMap: [Int?] = (0..<pages).map { Optional($0) }
            DispatchQueue.main.async { [self] in
                let note = NoteMeta(id: newID, title: chosenTitle, folderID: existing(folderID),
                                    pageCount: pages, paperStyle: .blank, paperColor: .white,
                                    hasPDF: true, pdfPageMap: pageMap)
                index.notes.append(note)
                endCreating(newID)
                touchFolder(note.folderID)
                persist()
                thumbnailVersions[newID, default: 0] += 1
                completion(.success(note))
            }
        }
    }

    /// True when a write failed for lack of space.
    private static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isOutOfSpace(underlying) }
        return false
    }

    func loadStickies(for id: UUID) -> [StickyNote] {
        unsavedChanges(of: id)?.stickies
            ?? readList(StickyNote.self, .stickies, at: stickiesURL(for: id), of: id)
    }

    func loadTextBoxes(for id: UUID) -> [PageTextBox] {
        unsavedChanges(of: id)?.textBoxes
            ?? readList(PageTextBox.self, .textBoxes, at: textBoxesURL(for: id), of: id)
    }

    func loadPageImages(for id: UUID) -> [PageImage] {
        unsavedChanges(of: id)?.images
            ?? readList(PageImage.self, .images, at: imagesIndexURL(for: id), of: id)
    }

    private func safeChildURL(in folder: URL, fileName: String) -> URL? {
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              fileName == (fileName as NSString).lastPathComponent,
              !fileName.contains("/"),
              !fileName.contains("\\") else { return nil }
        return folder.appendingPathComponent(fileName)
    }

    /// Normalizes EXIF imageOrientation and bounds huge camera photos before PNG encoding.
    private static func normalizedPNGData(from image: UIImage, maxDimension: CGFloat = 2048) -> Data? {
        let size = image.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let needsScale = longest > maxDimension
        let needsRotate = image.imageOrientation != .up
        if !needsScale && !needsRotate {
            return image.pngData()
        }
        let scale = needsScale ? maxDimension / longest : 1.0
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return rendered.pngData()
    }

    func deletePageImageFile(_ fileName: String, for id: UUID) {
        // While images.json is unreadable, any image file may be one it lists.
        guard !isUnreadable(.images, of: id),
              let fileURL = safeChildURL(in: imagesFolderURL(for: id), fileName: fileName) else { return }
        beginWork()
        saveQueue.async { [self] in // after the note's saves
            // While one of those is still to land, the image list on disk may
            // name the file, or a page's copy of it may not be made yet. A
            // file left over costs only space.
            if !hasUnsavedChanges(id) { ioQueue.sync { try? FileManager.default.removeItem(at: fileURL) } }
            endWork()
        }
    }

    func loadTapes(for id: UUID) -> [TapeStrip] {
        unsavedChanges(of: id)?.tapes
            ?? readList(TapeStrip.self, .tapes, at: tapesURL(for: id), of: id)
    }

    /// Whether the note has recordings, for the library card's badge. Checks
    /// the disk once per note, then answers from memory; saves and loads keep
    /// the answer current.
    func hasAudio(for id: UUID) -> Bool {
        if let known = audioPresence.withLock({ $0[id] }) { return known }
        if !audioFoldersListed {
            // The first search can ask about every note at once: most have no
            // folder of recordings, which one look at the folders tells.
            audioFoldersListed = true
            if let names = try? FileManager.default.contentsOfDirectory(atPath: audioURL.path) {
                let without = Set(index.notes.map(\.id)).subtracting(names.compactMap(UUID.init))
                audioPresence.withLock { presence in
                    for note in without where presence[note] == nil { presence[note] = false }
                }
                if without.contains(id) { return audioPresence.withLock { $0[id] ?? false } }
            }
        }
        let exists = FileManager.default.fileExists(atPath: audioIndexURL(for: id).path)
        audioPresence.withLock { $0[id] = exists }
        return exists
    }

    /// Whether `hasAudio(for:)` has looked at the folders. Main thread.
    private var audioFoldersListed = false
    /// Known answers for `hasAudio(for:)`.
    private let audioPresence = OSAllocatedUnfairLock(initialState: [UUID: Bool]())

    func loadAudioRecordings(for id: UUID) -> [AudioRecording] {
        let items = afterPendingWrites { readList(AudioRecording.self, .audio, at: audioIndexURL(for: id), of: id) }
        // An audio.json that couldn't be (fully) read still counts.
        let present = !items.isEmpty || FileManager.default.fileExists(atPath: audioIndexURL(for: id).path)
        audioPresence.withLock { $0[id] = present }
        return items
    }

    /// `completion` works as in `saveDrawing`. `reportsFailure` is false when
    /// trying a failed save again, so one full disk raises one alert.
    func saveAudioRecordings(_ items: [AudioRecording], for id: UUID, reportsFailure: Bool = true,
                             completion: ((Bool) -> Void)? = nil) {
        guard mayWrite(.audio, of: id) else {
            completion?(true)
            return
        }
        audioPresence.withLock { $0[id] = !items.isEmpty }
        let url = audioIndexURL(for: id)
        enqueue { [self] in
            var saved = true
            if !isUnreadable(.audio, of: id) {
                do {
                    try writeList(items, to: url)
                } catch {
                    saved = false
                    if reportsFailure { reportSaveFailure(of: NoteLayer.audio.label, for: id, error) }
                }
            }
            if let completion {
                DispatchQueue.main.async { completion(saved) }
            }
        }
    }

    func deleteAudioFile(_ fileName: String, for id: UUID) {
        // While audio.json is unreadable, any recording may be one it lists.
        guard !isUnreadable(.audio, of: id),
              let fileURL = safeChildURL(in: audioFolderURL(for: id), fileName: fileName) else { return }
        enqueue {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func loadDrawing(for id: UUID) -> PKDrawing {
        unsavedChanges(of: id)?.drawing
            ?? readDrawing(at: drawingURL(for: id), of: id)
    }

    // MARK: Saving open notes
    //
    // The editor hands over what changed; from then on the changes are the
    // store's. They are served to whoever loads the note, written on the
    // save queue, and when that fails (disk full, say) kept and written again
    // with the note's next save, after a while, and when the app comes back
    // to the front, whether or not the note is still open.

    /// Changes to notes that aren't on disk yet.
    private struct UnsavedNotes {
        /// Not started, or failed.
        var waiting: [UUID: NoteSave] = [:]
        /// Being encoded or written now.
        var writing: [UUID: NoteSave] = [:]
        /// For notes with new pages in one of those: the pages that fit the
        /// ink on disk, which library.json keeps until the new ink is there.
        /// With pages ahead of the ink, every later page of a PDF note would
        /// show its writing over the wrong PDF page.
        var pagesOnDisk: [UUID: NotePages] = [:]
    }
    private let unsavedNotes = OSAllocatedUnfairLock(uncheckedState: UnsavedNotes())

    /// A note's changes that aren't on disk yet, if any. Safe from any thread.
    private func unsavedChanges(of id: UUID) -> NoteSave? {
        unsavedNotes.withLockUnchecked { notes in
            guard let writing = notes.writing[id] else { return notes.waiting[id] }
            return notes.waiting[id]?.over(writing) ?? writing
        }
    }

    /// Saves changes to a note, off the main thread. Call on the main thread.
    func save(_ changes: NoteSave, for id: UUID) {
        // Never write files for a note that has been deleted.
        guard let i = index.notes.firstIndex(where: { $0.id == id }) else { return }
        // Nor over a layer whose file couldn't be read this session.
        var changes = changes
        let unreadable = unreadableLayers(for: id)
        changes.remove(NoteParts(unreadable))
        if unreadable.contains(.drawing) { changes.cardInk = nil }
        unsavedNotes.withLockUnchecked { notes in
            // Before the index has the new pages, so no write of library.json can miss it.
            if changes.pages != nil, notes.pagesOnDisk[id] == nil { notes.pagesOnDisk[id] = index.notes[i].pages }
            notes.waiting[id] = notes.waiting[id].map(changes.over) ?? changes
        }
        // One assignment: each one makes every view of the library look again.
        var updated = index
        if let pages = changes.pages { updated.notes[i].pages = pages }
        if let edited = changes.edited {
            updated.notes[i].modified = edited
            if let folder = updated.folders.firstIndex(where: { $0.id == updated.notes[i].folderID }) {
                updated.folders[folder].modified = edited
            }
        }
        let changed = updated.notes[i] != index.notes[i]
        if changed { index = updated }
        libraryFile.withLock { file in
            file.index = index
            if changed, !libraryLoadFailed { file.isBehind = true }
        }
        startSave(of: id)
    }

    /// Whether a note has changes that aren't on disk yet.
    func hasUnsavedChanges(_ id: UUID) -> Bool {
        unsavedChanges(of: id) != nil
    }

    /// Writes what a note still has unsaved, now, and then says on the main
    /// thread whether everything is on disk.
    func finishSaving(_ id: UUID, done: @escaping (_ saved: Bool) -> Void) {
        startSave(of: id)
        saveQueue.async { [self] in
            DispatchQueue.main.async { done(!self.hasUnsavedChanges(id)) }
        }
    }

    /// Writes a note's waiting changes, and then library.json if it is behind.
    private func startSave(of id: UUID) {
        beginWork()
        saveQueue.async { [self] in
            runSave(of: id)
            endWork()
        }
    }

    private func runSave(of id: UUID) {
        let taken = unsavedNotes.withLockUnchecked { notes -> NoteSave? in
            let taken = notes.waiting.removeValue(forKey: id)
            notes.writing[id] = taken
            return taken
        }
        guard var changes = taken else {
            // An earlier save took them along.
            ioQueue.sync { _ = writeLibraryFile() }
            return
        }
        let encoded = encode(&changes, of: id)
        let outcome = ioQueue.sync { () -> SaveOutcome in
            let outcome = write(encoded, of: id)
            writeLibraryFile()
            return outcome
        }

        // What failed stays, for the next try.
        changes.remove(changes.parts.subtracting(outcome.failed))
        changes.imageFiles = changes.imageFiles.filter { outcome.unwrittenFiles.contains($0.key) }
        unsavedNotes.withLockUnchecked { notes in
            notes.writing[id] = nil
            if !changes.parts.isEmpty, noteExists(id) {
                notes.waiting[id] = notes.waiting[id]?.over(changes) ?? changes
            }
            if notes.waiting[id] == nil { notes.pagesOnDisk[id] = nil }
        }
        // The card is drawn from what is on disk, so only once the ink is.
        if let ink = changes.cardInk, changes.drawing == nil {
            queueThumbnail(of: id, ink: ink, inkUnchanged: encoded.ink == nil)
        }
        let failed = changes.parts
        DispatchQueue.main.async { [weak self] in self?.saveEnded(of: id, failed: failed, outcome.error) }
    }

    /// A save's files, ready to be written.
    private struct EncodedSave {
        var ink: FileContents?
        var pages: NotePages?
        var lists: [(layer: NoteLayer, part: NoteParts, url: URL, contents: Result<FileContents, Error>)] = []
        var imageFiles: [String: NoteSave.ImageFile] = [:]
        /// See `NoteSave.isLinked`; false when there is only one part.
        var isLinked = false
        var parts: NoteParts = []
    }

    private struct SaveOutcome {
        var failed: NoteParts = []
        /// Image files that couldn't be written.
        var unwrittenFiles: Set<String> = []
        /// Why the first failure happened.
        var error: Error?

        mutating func fail(_ parts: NoteParts, _ reason: Error) {
            failed.formUnion(parts)
            if error == nil { error = reason }
        }
    }

    /// Turns a save into bytes. Encoded ink and pictures are put back into
    /// `changes`, so that trying again doesn't encode them again.
    private func encode(_ changes: inout NoteSave, of id: UUID) -> EncodedSave {
        var encoded = EncodedSave()
        if let drawing = changes.drawing {
            let data = changes.encodedInk ?? drawing.dataRepresentation()
            changes.encodedInk = data
            inkSizes.withLock { $0[id] = data.count }
            encoded.ink = FileContents(data)
        }
        encoded.pages = changes.pages
        func add<T: Encodable & FiniteForSaving>(_ items: [T]?, _ layer: NoteLayer, _ url: URL) {
            guard let items else { return }
            encoded.lists.append((layer, NoteParts([layer]), url, Result { try FileContents(list: items) }))
        }
        add(changes.stickies, .stickies, stickiesURL(for: id))
        add(changes.textBoxes, .textBoxes, textBoxesURL(for: id))
        add(changes.images, .images, imagesIndexURL(for: id))
        add(changes.tapes, .tapes, tapesURL(for: id))
        for (name, file) in changes.imageFiles {
            guard case .picture(let image) = file else { continue }
            let png = Self.normalizedPNGData(from: image)
            if png == nil { NSLog("Ruled: couldn't encode an inserted image") } // nothing to try again
            changes.imageFiles[name] = png.map(NoteSave.ImageFile.encoded)
        }
        encoded.imageFiles = changes.imageFiles
        encoded.parts = changes.parts
        encoded.isLinked = changes.isLinked && (encoded.lists.count + (encoded.ink == nil ? 0 : 1)
                                                + (encoded.pages == nil ? 0 : 1)) > 1
        return encoded
    }

    /// Writes one save's files; its pages reach library.json with the next
    /// `writeLibraryFile`. Io queue only.
    private func write(_ save: EncodedSave, of id: UUID) -> SaveOutcome {
        var outcome = SaveOutcome()
        // Deleted meanwhile: its files must not come back.
        guard noteExists(id) else {
            openJournals[id] = nil
            return outcome
        }
        if let journal = openJournals[id] {
            // An earlier linked save stopped halfway. Its journal only fits
            // the ink on disk now, so it is finished before that changes.
            do {
                try finish(journal)
            } catch {
                outcome.fail(save.parts, error)
                outcome.unwrittenFiles = Set(save.imageFiles.keys)
                return outcome
            }
        }
        writeImageFiles(save.imageFiles, of: id, &outcome)
        if save.isLinked {
            if outcome.failed.isEmpty {
                writeLinked(save, of: id, &outcome)
            } else {
                outcome.failed = save.parts
            }
            return outcome
        }
        if let ink = save.ink {
            do {
                try write(ink, to: drawingURL(for: id))
            } catch {
                outcome.fail([.ink, .pages], error)
            }
        }
        if let pages = save.pages, !outcome.failed.contains(.pages) { pagesLanded(pages, of: id) }
        // The image list waits for the files it names.
        for list in save.lists where !outcome.failed.contains(list.part) {
            do {
                try write(list.contents.get(), to: list.url)
            } catch {
                outcome.fail(list.part, error)
            }
        }
        return outcome
    }

    /// The ink that `pages` belong to is on disk: library.json may have them.
    private func pagesLanded(_ pages: NotePages, of id: UUID) {
        let old = unsavedNotes.withLockUnchecked { notes in
            defer { notes.pagesOnDisk[id] = pages }
            return notes.pagesOnDisk[id]
        }
        if old != pages, !libraryLoadFailed { libraryFile.withLock { $0.isBehind = true } }
    }

    // MARK: Linked saves

    /// Journals whose ink is on disk but not all of the rest (io queue only).
    private var openJournals: [UUID: SaveJournal] = [:]

    private func journalURL(for id: UUID) -> URL {
        rootURL.appendingPathComponent("saving-\(id.uuidString).json")
    }

    /// Writes parts that belong together so that a kill at any moment leaves
    /// all of them or, after the next launch, none: first a journal of
    /// everything small, then the ink, whose arrival decides (without new ink
    /// the journal's does), then the rest, and last the journal goes.
    private func writeLinked(_ save: EncodedSave, of id: UUID, _ outcome: inout SaveOutcome) {
        var landed: NoteParts = []
        do {
            // The journal says what library.json holds now, so it has to.
            if libraryFile.withLock({ $0.hasFailed }), let error = writeLibraryFile() { throw error }
            var journal = SaveJournal(note: id, ink: save.ink?.fingerprint, layers: [])
            if let pages = save.pages {
                journal.pages = pages
                journal.pagesBefore = unsavedNotes.withLockUnchecked { $0.pagesOnDisk[id] }
            }
            for list in save.lists {
                let contents = try list.contents.get()
                journal.layers.append(.init(layer: list.layer.rawValue, before: try Self.fingerprint(of: list.url),
                                            after: contents.fingerprint, contents: contents.data))
            }
            try JSONEncoder().encode(journal).write(to: journalURL(for: id), options: .atomic)
            if let ink = save.ink {
                do {
                    try write(ink, to: drawingURL(for: id))
                } catch {
                    try? FileManager.default.removeItem(at: journalURL(for: id))
                    throw error
                }
                landed = .ink
            }
            openJournals[id] = journal
            if let pages = save.pages { pagesLanded(pages, of: id) }
            try finish(journal)
        } catch {
            outcome.fail(save.parts.subtracting(landed), error)
        }
    }

    /// Writes what a journal's save still has to, and removes the journal. A
    /// file that is neither as it was before the save nor as the save leaves
    /// it was written by something else since, and is left alone.
    private func finish(_ journal: SaveJournal) throws {
        for entry in journal.layers {
            guard let url = NoteLayer(rawValue: entry.layer).flatMap({ listURL($0, of: journal.note) }) else { continue }
            let now = try Self.fingerprint(of: url)
            if now == entry.before, now != entry.after { try write(FileContents(entry.contents), to: url) }
        }
        if let error = writeLibraryFile() { throw error }
        guard isOnlyInDeletedList(journal.note) else {
            do {
                try FileManager.default.removeItem(at: journalURL(for: journal.note))
            } catch where Self.isMissingFile(error) {}
            openJournals[journal.note] = nil
            return
        }
        // The note was deleted meanwhile, so its pages are in
        // recently-deleted.json, which the main thread writes: the journal
        // goes once they are there.
        openJournals[journal.note] = nil
        DispatchQueue.main.async { [self] in
            guard (try? writeDeletedList(deletedEntries)) != nil else { return }
            enqueue { [self] in
                guard openJournals[journal.note] == nil else { return }
                try? FileManager.default.removeItem(at: journalURL(for: journal.note))
            }
        }
    }

    /// Whether a note is in Recently Deleted and not in the library. Safe from any thread.
    private func isOnlyInDeletedList(_ id: UUID) -> Bool {
        !noteIDs.withLock { $0.contains(id) } && deletedIDs.withLock { $0.all.contains(id) }
    }

    private func listURL(_ layer: NoteLayer, of id: UUID) -> URL? {
        switch layer {
        case .stickies: return stickiesURL(for: id)
        case .textBoxes: return textBoxesURL(for: id)
        case .images: return imagesIndexURL(for: id)
        case .tapes: return tapesURL(for: id)
        case .drawing, .audio: return nil
        }
    }

    /// At launch: finishes linked saves that a kill cut short after the ink,
    /// and drops the journals of those that never got that far. Does nothing
    /// when there is no journal, as after every save that ended.
    private func finishInterruptedSaves() {
        guard !libraryLoadFailed else { return }
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: rootURL.path)) ?? []
        where name.hasPrefix("saving-") && name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: rootURL.appendingPathComponent(name)),
                  let journal = try? JSONDecoder().decode(SaveJournal.self, from: data),
                  journalURL(for: journal.note).lastPathComponent == name else {
                logLine("Ruled: \(name) couldn't be read; left it in place")
                continue
            }
            let id = journal.note
            guard let i = index.notes.firstIndex(where: { $0.id == id }) else {
                if deletedEntries.contains(where: { $0.notes.contains { $0.id == id } }) {
                    finishInterruptedSave(ofDeletedNote: journal)
                } else if loadedCleanly, !deletedIDs.withLock({ $0.isIncomplete }) {
                    try? fm.removeItem(at: journalURL(for: id)) // the note was deleted for good
                }
                continue
            }
            do {
                if let ink = journal.ink, try Self.fingerprint(of: drawingURL(for: id)) != ink {
                    try fm.removeItem(at: journalURL(for: id))
                    continue
                }
                openJournals[id] = journal
                if let pages = journal.pages, let before = journal.pagesBefore,
                   index.notes[i].pageCount == before.count, index.notes[i].pdfPageMap == before.pdfPageMap {
                    index.notes[i].pages = pages
                    libraryFile.withLock { file in
                        file.index = index
                        file.isBehind = true
                    }
                }
                try finish(journal)
                NSLog("Ruled: finished a note's save that was cut short")
            } catch {
                logLine("Ruled: couldn't finish a note's interrupted save yet (\(error))")
                guard openJournals[id] != nil else { continue }
                // Show the note as it should be, and keep trying.
                var rest = NoteSave()
                func list<T: Decodable>(_ layer: NoteLayer) -> [T]? {
                    guard let entry = journal.layers.first(where: { $0.layer == layer.rawValue }) else { return nil }
                    guard let data = entry.contents else { return [] }
                    return try? JSONDecoder().decode(LossyArray<T>.self, from: data).elements
                }
                rest.stickies = list(.stickies)
                rest.textBoxes = list(.textBoxes)
                rest.images = list(.images)
                rest.tapes = list(.tapes)
                rest.pages = index.notes[i].pages
                unsavedNotes.withLockUnchecked { $0.waiting[id] = rest }
                failingParts[id] = rest.parts
                scheduleSaveRetry()
            }
        }
    }

    /// The same for a note that went to Recently Deleted during such a save,
    /// so that it comes back whole. If this can't be done now, the journal
    /// stays for the note's next save or the next launch.
    private func finishInterruptedSave(ofDeletedNote journal: SaveJournal) {
        /// Gives the deleted note the pages that go with the ink on disk.
        func change(_ old: NotePages?, to new: NotePages?) throws {
            guard let old, let new else { return }
            var entries = deletedEntries
            for i in entries.indices {
                for n in entries[i].notes.indices
                where entries[i].notes[n].id == journal.note && entries[i].notes[n].pages == old {
                    entries[i].notes[n].pages = new
                }
            }
            guard entries != deletedEntries else { return }
            try writeDeletedList(entries)
            deletedEntries = entries
        }
        do {
            if let ink = journal.ink, try Self.fingerprint(of: drawingURL(for: journal.note)) != ink {
                try change(journal.pages, to: journal.pagesBefore) // the new ink never landed
                try FileManager.default.removeItem(at: journalURL(for: journal.note))
                return
            }
            try change(journal.pagesBefore, to: journal.pages)
            openJournals[journal.note] = journal
            try finish(journal)
        } catch {
            logLine("Ruled: couldn't finish a deleted note's interrupted save yet (\(error))")
        }
    }

    /// Fingerprint of a file as it is on disk; empty when there is none.
    private static func fingerprint(of url: URL) throws -> Data {
        do {
            return FileContents(try Data(contentsOf: url)).fingerprint
        } catch where isMissingFile(error) {
            return Data()
        }
    }

    /// Writes inserted pictures and copies of image files. A copy waits for
    /// its original when that is still to be written; one whose original is
    /// gone can never be made, so it isn't tried again.
    private func writeImageFiles(_ files: [String: NoteSave.ImageFile], of id: UUID, _ outcome: inout SaveOutcome) {
        guard !files.isEmpty else { return }
        let fm = FileManager.default
        let folder = imagesFolderURL(for: id)
        var left = files
        var wroteOne = true
        while wroteOne {
            wroteOne = false
            for (name, file) in left where !outcome.unwrittenFiles.contains(name) {
                guard let url = safeChildURL(in: folder, fileName: name) else {
                    left[name] = nil
                    continue
                }
                do {
                    switch file {
                    case .picture:
                        break // couldn't be encoded
                    case .encoded(let data):
                        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                        try data.write(to: url, options: .atomic)
                    case .copy(let original):
                        if left[original] != nil { continue }
                        guard let source = safeChildURL(in: folder, fileName: original),
                              fm.fileExists(atPath: source.path) else {
                            NSLog("Ruled: a page's image has no file to copy")
                            break
                        }
                        try? fm.removeItem(at: url)
                        try fm.copyItem(at: source, to: url)
                    }
                    left[name] = nil
                    wroteOne = true
                } catch {
                    outcome.unwrittenFiles.insert(name)
                    outcome.fail(.images, error)
                }
            }
        }
        outcome.unwrittenFiles.formUnion(left.keys)
    }

    /// A save of a note has finished: `failed` are its parts still not on disk.
    private func saveEnded(of id: UUID, failed: NoteParts, _ error: Error?) {
        let before = failingParts[id] ?? []
        let failed = noteExists(id) ? failed : []
        // Its pages in recently-deleted.json waited for its ink (see `writeDeletedList`).
        if isOnlyInDeletedList(id) { try? writeDeletedList(deletedEntries) }
        if failed != before { failingParts[id] = failed.isEmpty ? nil : failed }
        guard !failed.isEmpty else {
            if failingParts.isEmpty { saveRetries = 0 }
            return
        }
        logLine("Ruled: couldn't save the \(failed.label) of a note (\(error.map { "\($0)" } ?? "write failed"))")
        // Each part is told once per run of failures.
        let new = failed.subtracting(before)
        if !new.isEmpty {
            show(SaveFailure(noteID: id, what: new.label, message: Self.reason(error), isRetried: true))
        }
        scheduleSaveRetry()
    }

    private static let saveRetryDelays: [TimeInterval] = [2, 5, 15, 30, 60, 120, 300]
    private var saveRetry: DispatchWorkItem?
    /// Tries since saving last worked, for the delay.
    private var saveRetries = 0

    private func scheduleSaveRetry() {
        guard saveRetry == nil else { return }
        let delay = Self.saveRetryDelays[min(saveRetries, Self.saveRetryDelays.count - 1)]
        saveRetries += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.saveRetry = nil
            if UIApplication.shared.applicationState == .background {
                self.scheduleSaveRetry() // tried on the way there, and again on the way back
            } else {
                self.retryFailedSaves()
            }
        }
        saveRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Tries everything that couldn't be written again, now. Main thread.
    func retryFailedSaves() {
        for id in failingParts.keys { startSave(of: id) }
        if libraryFile.withLock({ $0.isBehind }) { enqueue { [self] in writeLibraryFile() } }
    }

    // MARK: Thumbnails

    /// Thumbnails render here, off the io queue, so the editor never waits on them.
    private let thumbnailQueue = DispatchQueue(label: "ruled.library.thumbnails", qos: .utility)
    /// What each note's thumbnail last showed this session (thumbnail queue only).
    private var thumbnailInputs: [UUID: ThumbnailInputs] = [:]
    /// Each note's first-page ink fingerprint from its last job, with the
    /// ink's bounds as a check, so overlay-only changes don't walk
    /// every stroke again (thumbnail queue only).
    private var inkSignatures: [UUID: (bounds: CGRect, signature: Int)] = [:]
    /// Rendered first pages of notes' PDFs, so autosaves don't reopen the PDF.
    private let pdfBackgrounds: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 6
        return cache
    }()
    /// Downsampled copies of page images drawn on thumbnails.
    private static let thumbnailPhotos: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 24
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                cache.removeAllObjects()
            }
        }
        return cache
    }()

    private struct ThumbnailJob {
        let id: UUID
        let drawing: PKDrawing
        let style: PaperStyle
        let paperColor: PaperColor
        let pdfURL: URL?
        let pdfPageIndex: Int?
        let url: URL
        /// The ink is the one of the note's last job.
        let inkUnchanged: Bool
    }

    /// Has a note's thumbnail drawn again, from `ink` and the overlays on disk.
    private func queueThumbnail(of id: UUID, ink: PKDrawing, inkUnchanged: Bool) {
        guard let note = libraryFile.withLock({ file in file.index.notes.first { $0.id == id } }) else { return }
        let job = ThumbnailJob(id: id, drawing: ink, style: note.paperStyle, paperColor: note.paperColor,
                               pdfURL: note.hasPDF ? pdfURL(for: id) : nil,
                               pdfPageIndex: note.pdfPageMap?.first ?? nil,
                               url: thumbnailURL(for: id), inkUnchanged: inkUnchanged)
        beginWork()
        thumbnailQueue.async { [self] in
            refreshThumbnail(job)
            endWork()
        }
    }

    /// Everything that decides how a thumbnail looks.
    private struct ThumbnailInputs: Equatable {
        var ink: Int
        var style: PaperStyle
        var paperColor: PaperColor
        var pdfPageIndex: Int?
        var stickies: [StickyNote]
        var textBoxes: [PageTextBox]
        var images: [PageImage]
        var tapes: [TapeStrip]
    }

    /// Re-renders a note's thumbnail when page 0 could look different from
    /// last time. Runs on the thumbnail queue.
    private func refreshThumbnail(_ job: ThumbnailJob) {
        let id = job.id
        // The job was queued once its save had landed, overlays included.
        let overlays = (stickies: Self.quietList(StickyNote.self, at: stickiesURL(for: id)),
                        textBoxes: Self.quietList(PageTextBox.self, at: textBoxesURL(for: id)),
                        images: Self.quietList(PageImage.self, at: imagesIndexURL(for: id)),
                        tapes: Self.quietList(TapeStrip.self, at: tapesURL(for: id)))
        let ink: Int
        let bounds = job.drawing.bounds
        if job.inkUnchanged, let cached = inkSignatures[id], cached.bounds == bounds {
            ink = cached.signature
        } else {
            ink = Self.pageZeroInkSignature(job.drawing)
            inkSignatures[id] = (bounds, ink)
        }
        let inputs = ThumbnailInputs(ink: ink,
                                     style: job.style, paperColor: job.paperColor,
                                     pdfPageIndex: job.pdfURL == nil ? nil : job.pdfPageIndex,
                                     stickies: overlays.stickies.filter { $0.pageIndex == 0 },
                                     textBoxes: overlays.textBoxes.filter { $0.pageIndex == 0 },
                                     images: overlays.images.filter { $0.pageIndex == 0 },
                                     tapes: overlays.tapes.filter { $0.pageIndex == 0 })
        if thumbnailInputs[id] == inputs, FileManager.default.fileExists(atPath: job.url.path) { return }

        var background: UIImage?
        if let pdfURL = job.pdfURL, let page = inputs.pdfPageIndex {
            let key = "\(id.uuidString)-\(page)-\(job.paperColor.rawValue)" as NSString
            background = pdfBackgrounds.object(forKey: key)
            if background == nil, let doc = CGPDFDocument(pdfURL as CFURL), let pdfPage = doc.page(at: page + 1) {
                let rendered = Self.renderThumbnailBackground(pdfPage, of: pdfURL, paperColor: job.paperColor)
                pdfBackgrounds.setObject(rendered, forKey: key)
                background = rendered
            }
        }
        let folder = imagesFolderURL(for: id)
        let photos = inputs.images.compactMap { item -> (PageImage, UIImage)? in
            guard let url = safeChildURL(in: folder, fileName: item.fileName),
                  let photo = Self.thumbnailPhoto(at: url) else { return nil }
            return (item, photo)
        }
        let image = Self.renderThumbnail(for: job.drawing, style: job.style, paperColor: job.paperColor,
                                         background: background, stickies: inputs.stickies,
                                         textBoxes: inputs.textBoxes, images: photos, tapes: inputs.tapes)
        guard let png = image.pngData() else { return }
        do {
            // A note deleted meanwhile gets no thumbnail back: its files are
            // removed on the io queue, so the check and the write go there too.
            let isKept = try ioQueue.sync {
                guard noteExists(id) else { return false }
                try png.write(to: job.url, options: .atomic)
                return true
            }
            guard isKept else { return }
        } catch {
            logLine("Ruled: couldn't save a thumbnail (\(error))")
            return
        }
        thumbnailInputs[id] = inputs
        DispatchQueue.main.async { [weak self] in
            ThumbnailCache.shared.invalidate(id)
            self?.thumbnailVersions[id, default: 0] += 1
        }
    }

    /// A cheap fingerprint of the ink on page 0, so a save that only changed
    /// other pages doesn't re-render the thumbnail.
    private static func pageZeroInkSignature(_ drawing: PKDrawing) -> Int {
        let page = PageLayout.pageRect(0)
        var hasher = Hasher()
        for stroke in drawing.strokes {
            let bounds = stroke.renderBounds
            guard bounds.intersects(page) else { continue }
            hasher.combine(bounds.origin.x)
            hasher.combine(bounds.origin.y)
            hasher.combine(bounds.size.width)
            hasher.combine(bounds.size.height)
            hasher.combine(stroke.ink.inkType.rawValue)
            hasher.combine(stroke.ink.color.cgColor.components ?? [])
            let t = stroke.transform
            hasher.combine([t.a, t.b, t.c, t.d, t.tx, t.ty])
            hasher.combine(stroke.path.count)
            hasher.combine(stroke.path.creationDate)
            if let mask = stroke.mask {
                let m = mask.bounds
                hasher.combine([m.origin.x, m.origin.y, m.size.width, m.size.height])
            }
        }
        return hasher.finalize()
    }

    /// Reads a list file for drawing only: no copies, no marking unreadable.
    private static func quietList<T: Decodable>(_ type: T.Type, at url: URL) -> [T] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode(LossyArray<T>.self, from: data).elements) ?? []
    }

    /// A page image shrunk for a thumbnail, decoded without loading the full photo.
    private static func thumbnailPhoto(at url: URL) -> UIImage? {
        let key = url.path as NSString
        if let hit = thumbnailPhotos.object(forKey: key) { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        thumbnailPhotos.setObject(image, forKey: key)
        return image
    }

    private static let thumbnailWidth: CGFloat = 280
    private static var thumbnailScale: CGFloat { thumbnailWidth / PageLayout.pageSize.width }
    private static var thumbnailSize: CGSize {
        CGSize(width: thumbnailWidth, height: PageLayout.pageSize.height * thumbnailScale)
    }

    /// A PDF page on the note's paper colour, at thumbnail size, to be passed
    /// to `renderThumbnail` as its background.
    static func renderThumbnailBackground(_ page: CGPDFPage, of url: URL, paperColor: PaperColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        format.preferredRange = .standard // 8 bits: 16 take twice the room and don't show here
        return UIGraphicsImageRenderer(size: thumbnailSize, format: format).image { ctx in
            ctx.cgContext.scaleBy(x: thumbnailScale, y: thumbnailScale)
            ctx.cgContext.setFillColor(paperColor.uiColor.cgColor)
            ctx.cgContext.fill(CGRect(origin: .zero, size: PageLayout.pageSize))
            PDFBackdrop.draw(page, in: ctx.cgContext, target: CGRect(origin: .zero, size: PageLayout.pageSize),
                             extras: PDFExtras(url: url))
        }
    }

    /// Page 0 about 280pt wide: the paper (or `background`, a PDF page from
    /// `renderThumbnailBackground`), then images, ink, text boxes, tape and
    /// sticky notes, stacked as the export stacks them.
    static func renderThumbnail(for drawing: PKDrawing, style: PaperStyle,
                                paperColor: PaperColor = .white,
                                background: UIImage? = nil,
                                stickies: [StickyNote] = [],
                                textBoxes: [PageTextBox] = [],
                                images: [(PageImage, UIImage)] = [],
                                tapes: [TapeStrip] = []) -> UIImage {
        let scale = thumbnailScale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        format.preferredRange = .standard // 8 bits: 16 take twice the room and don't show here
        let page = PageLayout.pageRect(0)
        let pageBounds = CGRect(origin: .zero, size: PageLayout.pageSize)
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: page, scale: scale * 2)
        }
        return UIGraphicsImageRenderer(size: thumbnailSize, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.scaleBy(x: scale, y: scale)
            if let background {
                background.draw(in: pageBounds)
            } else {
                PaperRenderer.drawPaper(in: cg, style: style, color: paperColor, lineWidth: 1.5)
            }
            for (item, photo) in images {
                photo.draw(in: CGRect(x: item.x, y: item.y, width: item.width, height: item.height))
            }
            ink?.draw(in: pageBounds)
            for box in textBoxes { box.drawInExportContext(cg) }
            for tape in tapes { tape.drawInExportContext(cg) }
            for sticky in stickies { sticky.drawInExportContext(cg) }
        }
    }

    // MARK: Import

    /// A folder with this name directly inside `parentID`, so a second import
    /// fills the folders the first one made instead of making copies.
    func childFolder(named name: String, in parentID: UUID?) -> Folder? {
        let name = cleaned(name, fallback: "")
        return index.folders.first { $0.parentID == parentID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    /// Ids, from the app they came from, of notes imported before.
    var importedSourceIDs: Set<String> {
        Set(index.notes.compactMap(\.sourceID))
    }

    /// Writes an imported note's ink and thumbnail, then lists it, keeping the
    /// dates it had. Call off the main thread (never on the io queue); the
    /// listing happens on main. Like a merge, the note is listed only once
    /// its ink is on disk, so it can never be opened (and saved over) while
    /// still empty; if the ink can't be written, nothing is listed and the
    /// error is thrown.
    func addImportedNote(title: String, drawing: PKDrawing, pageCount: Int, style: PaperStyle,
                         created: Date?, modified: Date?, sourceID: String?, in folderID: UUID?) throws {
        dispatchPrecondition(condition: .notOnQueue(.main))
        dispatchPrecondition(condition: .notOnQueue(ioQueue))
        let id = UUID()
        beginCreating(id)
        defer { endCreating(id) } // listed (or nothing written) by the time this returns
        beginWork()
        defer { endWork() }
        do {
            try drawing.dataRepresentation().write(to: drawingURL(for: id), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: drawingURL(for: id))
            throw error
        }
        if let png = Self.renderThumbnail(for: drawing, style: style).pngData() {
            try? png.write(to: thumbnailURL(for: id), options: .atomic)
        }
        DispatchQueue.main.sync {
            let created = created ?? Date()
            let note = NoteMeta(id: id, title: cleaned(title, fallback: "Untitled"), folderID: existing(folderID),
                                created: created, modified: max(created, modified ?? created),
                                pageCount: min(PageLayout.maxPages, max(1, pageCount)),
                                paperStyle: style, sourceID: sourceID)
            index.notes.append(note)
            persist()
            thumbnailVersions[id, default: 0] += 1
        }
    }

    // MARK: Layer files

    private struct LayerState {
        /// Layers whose files exist but couldn't be read this session, with
        /// whether a copy of the file was kept.
        var unreadable: [UUID: [NoteLayer: Bool]] = [:]
        /// Copies made this session of files whose bytes couldn't be read,
        /// by the file's path (copies of readable bytes are found by name).
        var copiedAside: [String: String] = [:]
    }
    private let layerState = OSAllocatedUnfairLock(initialState: LayerState())
    private let noteIDs = OSAllocatedUnfairLock(initialState: Set<UUID>())

    private func refreshNoteIDs() {
        let ids = Set(index.notes.map(\.id))
        noteIDs.withLock { $0 = ids }
    }

    /// Whether the note is in the library or in Recently Deleted: a save still
    /// on its way when a note is deleted lands, so restoring it loses nothing.
    /// False once it is being deleted for good. Safe from any thread.
    private func noteExists(_ id: UUID) -> Bool {
        noteIDs.withLock { $0.contains(id) } || deletedIDs.withLock { $0.restorable.contains(id) }
    }

    /// Notes in `deletedEntries`, for other threads.
    private struct DeletedIDs {
        var all = Set<UUID>()
        /// Not being deleted for good.
        var restorable = Set<UUID>()
        /// Some of recently-deleted.json couldn't be read, so it may hold notes not in `all`.
        var isIncomplete = false
    }
    private let deletedIDs = OSAllocatedUnfairLock(initialState: DeletedIDs())

    private func refreshDeletedIDs() {
        let all = Set(deletedEntries.flatMap { $0.notes.map(\.id) })
        let restorable = Set(deletedEntries.filter { !$0.purging }.flatMap { $0.notes.map(\.id) })
        deletedIDs.withLock { ids in
            ids.all = all
            ids.restorable = restorable
        }
    }
    /// Entries of recently-deleted.json this version couldn't read.
    private var unreadableDeletedEntries: [JSONValue] = []
    /// recently-deleted.json is there but couldn't be read or copied, so
    /// nothing may be written over it, and so nothing can be deleted.
    private var deletedListLocked = false

    /// Layers of a note whose files exist but couldn't be read this session
    /// (they loaded as empty). Saves to them are refused until the app is
    /// relaunched, so the file is never replaced; a copy of it was kept
    /// beside it as `<file>.unreadable-<fingerprint>`. The editor should
    /// tell the user. Safe from any thread.
    func unreadableLayers(for id: UUID) -> Set<NoteLayer> {
        layerState.withLock { Set(($0.unreadable[id] ?? [:]).keys) }
    }

    /// The unreadable layers of a note of which no copy could be kept: saving
    /// over them can't be allowed (see `allowSavingOverUnreadableLayer`), so
    /// they stay read-only. Safe from any thread.
    func unreadableLayersWithoutCopy(for id: UUID) -> Set<NoteLayer> {
        layerState.withLock { state in
            Set((state.unreadable[id] ?? [:]).filter { !$0.value }.keys)
        }
    }

    /// Lets an unreadable layer be saved again, for when the user chooses to
    /// start that part of the note over. Only allowed when a copy of the
    /// unreadable file was kept; returns whether saving is now allowed.
    @discardableResult
    func allowSavingOverUnreadableLayer(_ layer: NoteLayer, for id: UUID) -> Bool {
        layerState.withLock { state in
            guard let copied = state.unreadable[id]?[layer] else { return true }
            guard copied else { return false }
            state.unreadable[id]?[layer] = nil
            return true
        }
    }

    private func isUnreadable(_ layer: NoteLayer, of id: UUID) -> Bool {
        layerState.withLock { $0.unreadable[id]?[layer] != nil }
    }

    /// Whether `layer` of note `id` may be written: the note is still in the
    /// library (so a deleted note's files are never recreated) and the
    /// layer's file wasn't unreadable this session.
    private func mayWrite(_ layer: NoteLayer, of id: UUID) -> Bool {
        guard noteExists(id) else { return false }
        guard !isUnreadable(layer, of: id) else {
            logLine("Ruled: not saving a note's \(layer.label): its file couldn't be read this session")
            return false
        }
        return true
    }

    /// Reads one of a note's list files. A missing file is an empty list. A
    /// file that exists but can't be read is copied aside and its layer
    /// marked unreadable, so it is never saved over this session. When only
    /// some entries can't be read, the rest load and a copy is kept, since
    /// the next save leaves those entries out.
    private func readList<T: Decodable>(_ type: T.Type, _ layer: NoteLayer, at url: URL, of id: UUID) -> [T] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if !Self.isMissingFile(error) { layerUnreadable(layer, of: id, at: url, data: nil, error: error) }
            return []
        }
        do {
            let decoder = JSONDecoder()
            let damage = DecodingDamage()
            decoder.userInfo[DecodingDamage.key] = damage
            let list = try decoder.decode(LossyArray<T>.self, from: data)
            if list.dropped + damage.count > 0 {
                // The next save leaves the damaged entries out, so it may only
                // happen once a copy of them is safe beside the file.
                if let copy = copyAside(url, data: data) {
                    logLine("Ruled: \(list.dropped + damage.count) of a note's \(layer.label) couldn't be read; kept a copy (\(copy))")
                } else {
                    layerState.withLock { state in
                        state.unreadable[id, default: [:]][layer] = state.unreadable[id]?[layer] ?? false
                    }
                    logLine("Ruled: \(list.dropped + damage.count) of a note's \(layer.label) couldn't be read and no copy could be kept; not saving it until relaunch")
                }
            }
            return list.elements
        } catch {
            layerUnreadable(layer, of: id, at: url, data: data, error: error)
            return []
        }
    }

    /// Reads a note's ink; see `readList` for what happens when it can't be read.
    private func readDrawing(at url: URL, of id: UUID) -> PKDrawing {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if !Self.isMissingFile(error) { layerUnreadable(.drawing, of: id, at: url, data: nil, error: error) }
            return PKDrawing()
        }
        do {
            let drawing = try PKDrawing(data: data)
            inkSizes.withLock { $0[id] = data.count }
            return drawing
        } catch {
            layerUnreadable(.drawing, of: id, at: url, data: data, error: error)
            return PKDrawing()
        }
    }

    /// Bytes of each note's ink when it was last read or encoded this session.
    private let inkSizes = OSAllocatedUnfairLock(initialState: [UUID: Int]())

    /// How much a save of the note's ink writes, for spacing the saves.
    func inkSize(of id: UUID) -> Int {
        inkSizes.withLock { $0[id] ?? 0 }
    }

    private func layerUnreadable(_ layer: NoteLayer, of id: UUID, at url: URL, data: Data?, error: Error) {
        let copy = copyAside(url, data: data)
        layerState.withLock { state in
            let kept = state.unreadable[id]?[layer] ?? false
            state.unreadable[id, default: [:]][layer] = kept || copy != nil
        }
        logLine("Ruled: a note's \(layer.label) couldn't be read (\(error)); kept a copy (\(copy ?? "none")); not saving it until relaunch")
    }

    /// Keeps a copy of a file that couldn't be fully read beside it, named
    /// `<file>.unreadable-<fingerprint of its bytes>`, once per distinct
    /// content (an earlier launch's copy counts). When the bytes themselves
    /// couldn't be read, tries a timestamped file copy, once per session.
    /// Returns the copy's name, or nil when no copy exists.
    @discardableResult
    private func copyAside(_ url: URL, data: Data?) -> String? {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        if let data {
            let copy = folder.appendingPathComponent(url.lastPathComponent + ".unreadable-" + Self.fingerprint(data))
            if fm.fileExists(atPath: copy.path) { return copy.lastPathComponent }
            do {
                try data.write(to: copy, options: .atomic)
                return copy.lastPathComponent
            } catch {
                logLine("Ruled: couldn't keep a copy of an unreadable file (\(error))")
                return nil
            }
        }
        if let earlier = layerState.withLock({ $0.copiedAside[url.path] }) { return earlier }
        let copy = folder.appendingPathComponent(url.lastPathComponent + ".unreadable-\(Int(Date().timeIntervalSince1970))")
        do {
            try fm.copyItem(at: url, to: copy)
            layerState.withLock { $0.copiedAside[url.path] = copy.lastPathComponent }
            return copy.lastPathComponent
        } catch {
            logLine("Ruled: couldn't keep a copy of an unreadable file (\(error))")
            return nil
        }
    }

    private static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// True for "there is no such file", as opposed to a file that exists
    /// but couldn't be read.
    private static func isMissingFile(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isMissingFile(underlying) }
        return false
    }

    /// Queues a write of one of a note's list files (an empty list removes
    /// the file), unless the note is gone or the layer was unreadable.
    /// `completion`, if given, is called on the main thread once the write has
    /// finished: `false` when it failed (also published as `lastSaveError`).
    /// A deleted note or an unreadable layer counts as nothing to retry.
    private func saveList<T: Encodable & FiniteForSaving>(_ items: [T], _ layer: NoteLayer, to url: URL, of id: UUID,
                                                          completion: ((Bool) -> Void)? = nil) {
        guard mayWrite(layer, of: id) else {
            completion?(true)
            return
        }
        enqueue { [self] in
            var saved = true
            if !isUnreadable(layer, of: id) {
                do {
                    try writeList(items, to: url)
                    saveWorked(of: layer.label, for: id)
                } catch {
                    saved = false
                    reportSaveFailure(of: layer.label, for: id, error)
                }
            }
            if let completion {
                DispatchQueue.main.async { completion(saved) }
            }
        }
    }

    /// What a file should hold.
    private struct FileContents {
        /// Nil when there should be no file.
        let data: Data?
        let fingerprint: Data

        init(_ data: Data?) {
            self.data = data
            fingerprint = data.map { Data(SHA256.hash(data: $0)) } ?? Data()
        }

        /// A list file: none for an empty list. Numbers are made finite
        /// first, since one NaN would fail the whole encode.
        init<T: Encodable & FiniteForSaving>(list items: [T]) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            self.init(items.isEmpty ? nil : try encoder.encode(items.map { $0.finiteForSaving() }))
        }
    }

    private func writeList<T: Encodable & FiniteForSaving>(_ items: [T], to url: URL) throws {
        try write(FileContents(list: items), to: url)
    }

    /// Writes a note's file now, or removes it when there should be none. A
    /// write identical to the last one that succeeded for the same file is
    /// skipped while the file is still there. Call on the io queue or a worker.
    private func write(_ contents: FileContents, to url: URL) throws {
        let fm = FileManager.default
        let path = url.path
        guard let data = contents.data else {
            lastWritten.withLock { $0[path] = nil }
            do {
                try fm.removeItem(at: url)
            } catch where Self.isMissingFile(error) {}
            return
        }
        if lastWritten.withLock({ $0[path] }) == contents.fingerprint, fm.fileExists(atPath: path) { return }
        lastWritten.withLock { $0[path] = nil }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        lastWritten.withLock { $0[path] = contents.fingerprint }
    }

    /// Fingerprint of the last successful write of each note file this session.
    private let lastWritten = OSAllocatedUnfairLock(initialState: [String: Data]())

    // MARK: Orphaned files

    /// Notes whose files are being written before they are listed (import,
    /// merge, duplicate): their files are never orphans.
    private let creating = OSAllocatedUnfairLock(initialState: Set<UUID>())

    private func beginCreating(_ id: UUID) { creating.withLock { _ = $0.insert(id) } }
    private func endCreating(_ id: UUID) { creating.withLock { _ = $0.remove(id) } }

    /// At most this many notes' files are ever moved aside in one launch;
    /// more than that suggests a library.json that lost notes, not leftovers.
    private static let maxOrphanedNotesToMove = 3

    /// Moves files left behind for notes that are no longer in the library
    /// (a delete cut short by a kill, a late save from an old build) out of
    /// the way, into `Recovered/<date>/<note id>/<Notes|PDFs|…>/`, laid out
    /// like the library so they can be put back by hand. Nothing is ever
    /// deleted. Runs once, off the main thread, and does nothing at all
    /// unless library.json was read in full, has a non-empty `notes` list,
    /// no copy of an unreadable library.json is around, and at most
    /// `maxOrphanedNotesToMove` notes' files would move. Only names that are
    /// exactly `<note id>.<ext>` (or a `<note id>` folder) in the library's
    /// own folders are touched, never the `.unreadable-*` copies, and a file
    /// moves only if, right then, its note is neither listed nor being
    /// created. Image files no longer used by a listed note's images.json
    /// are left alone (undo may bring them back).
    private func quarantineOrphanedFiles() {
        guard loadedCleanly, !libraryLoadFailed else { return }
        guard !noteIDs.withLock({ $0.isEmpty }) else { return }
        let fm = FileManager.default
        // A library.json that couldn't be read once (older builds then saved
        // an empty one over it) may be the only record of notes still on
        // disk: while any such copy is around, nothing is an orphan.
        let rootNames = (try? fm.contentsOfDirectory(atPath: rootURL.path)) ?? []
        guard !rootNames.contains(where: { $0.hasPrefix("library-unreadable-") }) else {
            NSLog("Ruled: leaving unlisted note files alone: an earlier library.json couldn't be read")
            return
        }
        // Nor while Recently Deleted may hold notes that can't be told from orphans.
        guard !deletedIDs.withLock({ $0.isIncomplete }),
              !rootNames.contains(where: { $0.hasPrefix(Self.unreadableDeletedPrefix) }) else { return }
        func isOrphan(_ id: UUID) -> Bool {
            !noteExists(id) && !creating.withLock { $0.contains(id) } && !deletedIDs.withLock { $0.all.contains(id) }
        }

        var found: [UUID: [URL]] = [:]
        let files: [(folder: URL, ext: String)] = [(notesURL, "drawing"), (pdfsURL, "pdf"), (stickiesURL, "json"),
                                                   (textBoxesURL, "json"), (tapesURL, "json"), (thumbnailsURL, "png")]
        for (folder, ext) in files {
            for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      url.lastPathComponent == "\(id.uuidString).\(ext)", isOrphan(id) else { continue }
                found[id, default: []].append(url)
            }
        }
        for folder in [imagesURL, audioURL] {
            for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] {
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                      let id = UUID(uuidString: url.lastPathComponent),
                      url.lastPathComponent == id.uuidString, isOrphan(id) else { continue }
                found[id, default: []].append(url)
            }
        }
        guard !found.isEmpty else { return }
        guard found.count <= Self.maxOrphanedNotesToMove else {
            logLine("Ruled: files of \(found.count) notes aren't in the library; leaving them where they are")
            return
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let batch = rootURL.appendingPathComponent("Recovered", isDirectory: true)
            .appendingPathComponent(formatter.string(from: Date()), isDirectory: true)
        for (id, urls) in found {
            var moved = 0
            for url in urls where isOrphan(id) {
                // Recovered/<date>/<id>/Notes/<id>.drawing, …/Images/<id>/, …
                let kind = url.deletingLastPathComponent().lastPathComponent
                let destFolder = batch.appendingPathComponent(id.uuidString, isDirectory: true)
                    .appendingPathComponent(kind, isDirectory: true)
                do {
                    try fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
                    try fm.moveItem(at: url, to: destFolder.appendingPathComponent(url.lastPathComponent))
                    moved += 1
                } catch {
                    logLine("Ruled: couldn't move an unlisted note's file aside (\(error)); left it in place")
                }
            }
            if moved > 0 {
                logLine("Ruled: note \(id.uuidString) isn't in the library; moved its \(moved) files to Recovered/\(batch.lastPathComponent)/\(id.uuidString)")
            }
        }
    }

    /// What failed and has been told, until a save of it works: a run of
    /// failures is told once, without hiding another file's.
    private let failuresTold = OSAllocatedUnfairLock(initialState: Set<String>())

    private static func failureKey(_ what: String, _ noteID: UUID?) -> String {
        "\(noteID?.uuidString ?? "") \(what)"
    }

    private func saveWorked(of what: String, for noteID: UUID?) {
        failuresTold.withLock { _ = $0.remove(Self.failureKey(what, noteID)) }
    }

    /// Logs a failed save and publishes it as `lastSaveError`, once until a
    /// save of the same thing works. For everything but the parts of an open
    /// note, which `saveEnded` looks after.
    private func reportSaveFailure(of what: String, for noteID: UUID?, _ error: Error?) {
        logLine("Ruled: couldn't save the \(what)\(noteID == nil ? "" : " of a note") (\(error.map { "\($0)" } ?? "write failed"))")
        guard failuresTold.withLock({ $0.insert(Self.failureKey(what, noteID)).inserted }) else { return }
        let failure = SaveFailure(noteID: noteID, what: what, message: Self.reason(error))
        DispatchQueue.main.async { [weak self] in self?.show(failure) }
    }

    private static func reason(_ error: Error?) -> String {
        error?.localizedDescription ?? "The file couldn’t be written."
    }

    private func show(_ failure: SaveFailure) {
        // library.json usually fails along with a note, for the same reason:
        // the note's failure is the one to tell.
        if failure.noteID == nil, lastSaveError != nil { return }
        lastSaveError = failure
    }

    // MARK: Helpers

    /// A folder id, or the top level if that folder has been deleted: nothing
    /// new may be filed under a folder that no longer exists, where it could
    /// never be browsed to.
    private func existing(_ id: UUID?) -> UUID? {
        folder(id)?.id
    }

    private func touchFolder(_ id: UUID?) {
        guard let id, let i = index.folders.firstIndex(where: { $0.id == id }) else { return }
        index.folders[i].modified = Date()
    }

    /// Removes everything kept for these notes. Only for `finishPurging`,
    /// once library.json on disk no longer lists them.
    private func removeFiles(for ids: [UUID]) {
        NoteViewState.forget(ids)
        layerState.withLock { state in
            for id in ids { state.unreadable[id] = nil }
        }
        unsavedNotes.withLockUnchecked { notes in
            for id in ids {
                notes.waiting[id] = nil
                notes.pagesOnDisk[id] = nil
            }
        }
        for id in ids where failingParts[id] != nil { failingParts[id] = nil }
        thumbnailQueue.async { [self] in
            for id in ids {
                thumbnailInputs[id] = nil
                inkSignatures[id] = nil
            }
        }
        audioPresence.withLock { presence in
            for id in ids { presence[id] = nil }
        }
        let writtenPaths = Set(ids.flatMap { [drawingURL(for: $0), stickiesURL(for: $0), textBoxesURL(for: $0), imagesIndexURL(for: $0),
                                          tapesURL(for: $0), audioIndexURL(for: $0)].map(\.path) })
        lastWritten.withLock { written in
            for path in writtenPaths { written[path] = nil }
        }
        for id in ids {
            ThumbnailCache.shared.invalidate(id)
            thumbnailVersions.removeValue(forKey: id)
        }
        let urls = ids.flatMap { [drawingURL(for: $0), pdfURL(for: $0), stickiesURL(for: $0),
                                  textBoxesURL(for: $0), imagesFolderURL(for: $0),
                                  tapesURL(for: $0), audioFolderURL(for: $0), thumbnailURL(for: $0),
                                  journalURL(for: $0)] }
        // A duplicate or merge already under way may still be copying these
        // notes' files on the work queue: remove them only after it (the
        // queue is serial), and then through the io queue: a save writes
        // there too, and only while its note is still listed, so none
        // recreates a file afterwards.
        beginWork()
        workQueue.async { [self] in
            enqueue {
                for url in urls { try? FileManager.default.removeItem(at: url) }
            }
            endWork()
        }
    }

    private func cleaned(_ name: String, fallback: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}

/// Logs a line that may hold file paths or other outside text. Passed to
/// NSLog as its format, a "%" in it would be read as a conversion and could
/// crash.
private func logLine(_ line: String) {
    NSLog("%@", line)
}

// MARK: - Recently Deleted

// Two files change when something is deleted or restored, and the app can be
// stopped between them. The rule that makes every such moment safe: what
// library.json lists is in the library, whatever recently-deleted.json says.
// So a delete writes recently-deleted.json first, a restore writes it last,
// and a note's files are only ever removed while its entry says so.
extension LibraryStore {
    private var deletedListURL: URL { rootURL.appendingPathComponent("recently-deleted.json") }
    fileprivate static let unreadableDeletedPrefix = "recently-deleted-unreadable-"

    /// What can be restored, newest first.
    var recentlyDeleted: [DeletedEntry] {
        let listed = Set(index.notes.map(\.id)).union(index.folders.map(\.id))
        return deletedEntries.filter { entry in
            !entry.purging && entry.rootID.map { !listed.contains($0) } ?? false
        }
    }

    /// Reads recently-deleted.json, if there is one. Writes nothing unless
    /// the app was stopped halfway through a delete or a restore.
    private func loadDeletedList() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: deletedListURL.path) else { return }
        let data: Data
        do {
            data = try Data(contentsOf: deletedListURL)
        } catch {
            NSLog("%@", "Ruled: recently-deleted.json could not be read (\(error))")
            deletedListLocked = true
            deletedIDs.withLock { $0.isIncomplete = true }
            return
        }
        do {
            let list = try JSONDecoder().decode(DeletedList.self, from: data)
            unreadableDeletedEntries = list.unreadable
            if !list.unreadable.isEmpty { deletedIDs.withLock { $0.isIncomplete = true } }
            guard !libraryLoadFailed else {
                deletedEntries = list.entries
                return
            }
            let listed = Set(index.notes.map(\.id)).union(index.folders.map(\.id))
            let entries = list.entries.flatMap { $0.without(listed: listed) }
            deletedEntries = entries
            if entries != list.entries { try? writeDeletedList(entries) }
        } catch {
            NSLog("%@", "Ruled: recently-deleted.json could not be read (\(error))")
            deletedIDs.withLock { $0.isIncomplete = true }
            let copy = rootURL.appendingPathComponent(Self.unreadableDeletedPrefix + Self.fingerprint(data) + ".json")
            if !fm.fileExists(atPath: copy.path), (try? data.write(to: copy, options: .atomic)) == nil {
                deletedListLocked = true
            }
        }
    }

    /// Writes recently-deleted.json, or removes it when there is nothing in
    /// it. On the main thread, as a delete may only go on once it is written.
    private func writeDeletedList(_ entries: [DeletedEntry]) throws {
        guard !deletedListLocked else { throw CocoaError(.fileReadCorruptFile) }
        guard !entries.isEmpty || !unreadableDeletedEntries.isEmpty else {
            do {
                try FileManager.default.removeItem(at: deletedListURL)
            } catch where Self.isMissingFile(error) {}
            return
        }
        // As in library.json, new pages wait for the ink they belong to.
        var entries = entries
        let pagesOnDisk = unsavedNotes.withLockUnchecked { $0.pagesOnDisk }
        if !pagesOnDisk.isEmpty {
            for i in entries.indices {
                for n in entries[i].notes.indices {
                    if let pages = pagesOnDisk[entries[i].notes[n].id] { entries[i].notes[n].pages = pages }
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(DeletedList(entries: entries, unreadable: unreadableDeletedEntries))
            .write(to: deletedListURL, options: .atomic)
    }

    /// Moves notes and folders (each with everything inside it) to Recently
    /// Deleted. Deletes nothing, and returns false, if that can't be saved.
    @discardableResult
    func deleteItems(notes noteIDs: [UUID], folders folderIDs: [UUID]) -> Bool {
        guard !libraryLoadFailed else { return false }
        let doomed = itemsToDelete(notes: noteIDs, folders: folderIDs)
        guard !doomed.notes.isEmpty || !doomed.folders.isEmpty else { return true }

        // Never earlier than the last change made here: with a clock that is
        // behind, its 30 days would be over as soon as the clock is put right.
        let latest = (index.notes.map(\.modified) + index.folders.map(\.modified)).max() ?? .distantPast
        let now = max(Date(), latest)
        var entries: [DeletedEntry] = []
        var taken = Set<UUID>()
        func take(_ folder: Folder) {
            let inside = descendantFolderIDs(of: folder.id).subtracting(taken).subtracting([folder.id])
            let ids = inside.union([folder.id])
            taken.formUnion(ids)
            entries.append(DeletedEntry(deleted: now,
                                        folders: [folder] + index.folders.filter { inside.contains($0.id) },
                                        notes: index.notes.filter { $0.folderID.map(ids.contains) ?? false }))
        }
        // A folder inside another one that goes too comes back with that one.
        let folders = index.folders.filter { doomed.folders.contains($0.id) }
        for folder in folders where !(folder.parentID.map(doomed.folders.contains) ?? false) { take(folder) }
        // Only damaged folders, each inside the other, are left by now.
        for folder in folders where !taken.contains(folder.id) { take(folder) }
        for note in index.notes where doomed.notes.contains(note.id) && !(note.folderID.map(taken.contains) ?? false) {
            entries.append(DeletedEntry(deleted: now, notes: [note]))
        }

        // An entry of something restored a moment ago may still be around.
        let kept = deletedEntries.flatMap { $0.without(listed: doomed.notes.union(doomed.folders)) }
        do {
            try writeDeletedList(entries + kept)
        } catch {
            reportSaveFailure(of: "change, so nothing was deleted", for: nil, error)
            return false
        }
        deletedEntries = entries + kept
        var updated = index
        updated.folders.removeAll { doomed.folders.contains($0.id) }
        updated.notes.removeAll { doomed.notes.contains($0.id) }
        index = updated
        persist()
        return true
    }

    /// Puts entries of Recently Deleted back where they were, or at the top
    /// level if the folder they were in is gone.
    func restoreDeleted(_ ids: Set<UUID>) {
        guard !libraryLoadFailed else { return }
        let entries = recentlyDeleted.filter { ids.contains($0.id) }
        guard !entries.isEmpty else { return }
        var updated = index
        // Every folder first, so a note goes back into a folder restored with it.
        let folders = entries.flatMap(\.folders)
        let known = Set((updated.folders + folders).map(\.id))
        func home(_ id: UUID?) -> UUID? { id.flatMap { known.contains($0) ? $0 : nil } }
        for var folder in folders {
            folder.parentID = home(folder.parentID)
            updated.folders.append(folder)
        }
        for var note in entries.flatMap(\.notes) {
            note.folderID = home(note.folderID)
            updated.notes.append(note)
        }
        index = updated
        persist()
        // The entries go only once library.json on disk has everything back.
        let back = Set(folders.map(\.id) + entries.flatMap { $0.notes.map(\.id) })
        enqueue { [self] in
            guard let listed = listedOnDisk(), back.isSubset(of: listed) else { return }
            DispatchQueue.main.async { [self] in
                // Unless it was deleted again meanwhile.
                let here = back.intersection(index.notes.map(\.id) + index.folders.map(\.id))
                setDeletedEntries(deletedEntries.flatMap { $0.without(listed: here) })
            }
        }
    }

    /// Deletes entries of Recently Deleted for good, with their files.
    func deleteForGood(_ ids: Set<UUID>) {
        guard !libraryLoadFailed else { return }
        let ids = Set(recentlyDeleted.map(\.id)).intersection(ids)
        guard !ids.isEmpty else { return }
        var entries = deletedEntries
        for i in entries.indices where ids.contains(entries[i].id) { entries[i].purging = true }
        do {
            do {
                try writeDeletedList(entries)
            } catch {
                // On a full disk, their thumbnails make the room this needs.
                for note in entries.filter(\.purging).flatMap(\.notes) {
                    try? FileManager.default.removeItem(at: thumbnailURL(for: note.id))
                }
                try writeDeletedList(entries)
            }
        } catch {
            reportSaveFailure(of: "change, so nothing was deleted", for: nil, error)
            return
        }
        deletedEntries = entries
        finishPurging()
    }

    /// Removes the files of entries being deleted for good, then the entries.
    /// Leaves an entry for later unless library.json was read back from disk
    /// and doesn't list any of its notes.
    private func finishPurging() {
        guard !libraryLoadFailed, deletedEntries.contains(where: \.purging) else { return }
        enqueue { [self] in
            guard let listed = listedOnDisk() else { return }
            DispatchQueue.main.async { [self] in
                let entries = deletedEntries.filter { entry in
                    entry.purging && entry.notes.allSatisfy { !listed.contains($0.id) && note($0.id) == nil }
                }
                guard !entries.isEmpty else { return }
                let notes = entries.flatMap { $0.notes.map(\.id) }
                let done = Set(entries.map(\.id))
                removeFiles(for: notes)
                beginWork()
                workQueue.async { [self] in // after the files, which go this way too
                    enqueue { [self] in
                        removeUnreadableCopies(of: Set(notes))
                        DispatchQueue.main.async { [self] in
                            setDeletedEntries(deletedEntries.filter { !done.contains($0.id) })
                        }
                    }
                    endWork()
                }
            }
        }
    }

    /// Finishes what was being deleted for good, and starts on what has been
    /// in Recently Deleted for its 30 days. Main thread.
    private func tidyRecentlyDeleted() {
        guard !libraryLoadFailed, !deletedEntries.isEmpty else { return }
        var entries = deletedEntries
        let now = Date()
        for i in entries.indices where !entries[i].purging {
            if entries[i].isOver(now: now) { entries[i].purging = true }
        }
        if entries != deletedEntries {
            guard (try? writeDeletedList(entries)) != nil else { return }
            deletedEntries = entries
        }
        finishPurging()
    }

    /// Drops entries that are done. If this can't be written they are still
    /// in the file, where they do no harm: the next launch drops them.
    private func setDeletedEntries(_ left: [DeletedEntry]) {
        guard left != deletedEntries else { return }
        deletedEntries = left
        try? writeDeletedList(left)
    }

    /// The ids library.json lists right now, or nil if it can't be read in
    /// full. Io queue only, so everything saved before is in it.
    private func listedOnDisk() -> Set<UUID>? {
        dispatchPrecondition(condition: .onQueue(ioQueue))
        guard let data = try? Data(contentsOf: indexURL) else { return nil }
        return (try? JSONDecoder().decode(ListedIDs.self, from: data))?.all
    }

    /// Removes what else is named after these notes: copies of files that
    /// couldn't be read (`<note id>.<ext>.unreadable-…`) and what a write cut
    /// short by a kill left behind.
    private func removeUnreadableCopies(of ids: Set<UUID>) {
        let fm = FileManager.default
        for folder in [notesURL, stickiesURL, textBoxesURL, tapesURL] {
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.dropFirst(36).first == "." {
                guard let id = UUID(uuidString: String(name.prefix(36))), ids.contains(id) else { continue }
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }
}

// MARK: - Repairing the library

extension LibraryStore {
    /// Notes with anything of their own on disk. A thumbnail alone isn't.
    private func idsWithFiles() -> Set<UUID> {
        let fm = FileManager.default
        var ids = Set<UUID>()
        for folder in [notesURL, pdfsURL, stickiesURL, textBoxesURL, tapesURL, imagesURL, audioURL] {
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
                if let id = UUID(uuidString: (name as NSString).deletingPathExtension) { ids.insert(id) }
            }
        }
        return ids
    }

    /// When entries of library.json couldn't be read and there are notes on
    /// disk that nothing lists, those entries were theirs: have it repaired.
    private func checkForMissingNotes() {
        guard !libraryLoadFailed, index.droppedEntryCount > 0 else { return }
        let known = Set(index.notes.map(\.id)).union(deletedIDs.withLock { $0.all })
        if !idsWithFiles().isSubset(of: known) { libraryLoadFailed = true }
    }

    /// Puts together a new library.json when the old one couldn't be read:
    /// from what can still be read of it, then of the copies kept of earlier
    /// damaged ones, then from the notes' own files. Notes that only have
    /// files left go to a Recovered Notes folder, without their names. The
    /// damaged file is kept beside the new one. Main thread.
    func repairLibrary() {
        guard libraryLoadFailed else { return }
        let fm = FileManager.default
        var sources: [Data] = []
        if fm.fileExists(atPath: indexURL.path) {
            do {
                try keepDamagedLibraryFile()
            } catch {
                repairNotice = "The damaged list couldn’t be kept, so nothing was changed: \(error.localizedDescription)"
                return
            }
            if let data = try? Data(contentsOf: indexURL) { sources.append(data) }
        }
        let copies = ((try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("library-unreadable-") }
            .map { (url: $0, date: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
            .sorted { $0.date > $1.date }

        let deleted = deletedIDs.withLock { $0.all }
        var rebuilt = sources.first.map(LibrarySalvage.read) ?? LibraryIndex()
        var listed = Set(rebuilt.notes.map(\.id))
        var missing = idsWithFiles().subtracting(listed).subtracting(deleted)
        for copy in copies where !missing.isEmpty {
            guard let data = try? Data(contentsOf: copy.url) else { continue }
            // An older list also names notes deleted since: only take those
            // that still have files, and the folders they are in.
            let older = LibrarySalvage.read(data)
            let found = older.notes.filter { missing.contains($0.id) }
            rebuilt.notes += found
            missing.subtract(found.map(\.id))
            let folders = Dictionary(older.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var known = Set(rebuilt.folders.map(\.id))
            for note in found {
                var next = note.folderID
                while let id = next, let folder = folders[id], known.insert(id).inserted {
                    rebuilt.folders.append(folder)
                    next = folder.parentID
                }
            }
        }
        if !missing.isEmpty {
            let folder = Folder(name: "Recovered Notes")
            rebuilt.folders.append(folder)
            let notes = missing.map { recoveredNote($0, in: folder.id) }.sorted { $0.modified < $1.modified }
            for (i, var note) in notes.enumerated() {
                note.title = "Recovered Note \(i + 1)"
                rebuilt.notes.append(note)
            }
        }
        rebuilt.refileLostItems()

        index = rebuilt
        libraryLoadFailed = false
        persist()
        listed = Set(rebuilt.notes.map(\.id)).union(rebuilt.folders.map(\.id))
        setDeletedEntries(deletedEntries.flatMap { $0.without(listed: listed) })

        let named = rebuilt.notes.count - missing.count
        var notice = "\(named) note\(named == 1 ? " is" : "s are") back"
            + (rebuilt.folders.isEmpty ? "." : ", with \(rebuilt.folders.count) folder\(rebuilt.folders.count == 1 ? "" : "s").")
        if !missing.isEmpty {
            notice += " The names of \(missing.count) more \(missing.count == 1 ? "was" : "were") lost: look in the Recovered Notes folder."
        }
        repairNotice = notice
    }

    /// Makes sure an exact copy of library.json is beside it before it is
    /// replaced. If its bytes can't be read to compare, the file itself is
    /// renamed instead.
    private func keepDamagedLibraryFile() throws {
        if let data = try? Data(contentsOf: indexURL) {
            guard let name = backUpLibraryFile(),
                  try Data(contentsOf: rootURL.appendingPathComponent(name)) == data else {
                throw CocoaError(.fileWriteUnknown)
            }
        } else {
            let name = "library-unreadable-\(Int(Date().timeIntervalSince1970))-original.json"
            try FileManager.default.moveItem(at: indexURL, to: rootURL.appendingPathComponent(name))
        }
    }

    /// An entry for a note known only by its files. The editor works out the
    /// pages its ink needs when it opens it.
    private func recoveredNote(_ id: UUID, in folderID: UUID) -> NoteMeta {
        let pdf = CGPDFDocument(pdfURL(for: id) as CFURL)
        let pages = min(PageLayout.maxPages, max(1, pdf?.numberOfPages ?? 1))
        let files = [drawingURL(for: id), pdfURL(for: id), stickiesURL(for: id), textBoxesURL(for: id), tapesURL(for: id)]
            .compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let modified = files.compactMap { $0[.modificationDate] as? Date }.max() ?? Date()
        let created = files.compactMap { $0[.creationDate] as? Date }.min() ?? modified
        return NoteMeta(id: id, title: "Recovered Note", folderID: folderID, created: min(created, modified),
                        modified: modified, pageCount: pages, paperStyle: pdf == nil ? .lined : .blank,
                        hasPDF: pdf != nil, pdfPageMap: pdf == nil ? nil : (0..<pages).map { Optional($0) })
    }
}

/// Bounded in-memory cache for library thumbnails. Use `load(for:url:)`
/// from the library grid: it decodes PNGs off the main thread.
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()
    private let decodeQueue = DispatchQueue(label: "ruled.thumbnails.decode", qos: .userInitiated,
                                            attributes: .concurrent)
    /// Bumped by `invalidate`, so a decode that started before a thumbnail
    /// was rewritten never puts the old picture back in the cache.
    private let generations = OSAllocatedUnfairLock(initialState: [UUID: Int]())
    private var memoryWarning: NSObjectProtocol?

    init() {
        cache.countLimit = 150
        cache.totalCostLimit = 48 * 1024 * 1024 // ~100 decoded 560×792 thumbnails
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
        }
    }

    /// The cached thumbnail, if any, without touching the disk.
    func cachedImage(for id: UUID) -> UIImage? {
        cache.object(forKey: id.uuidString as NSString)
    }

    /// The cached thumbnail, or reads it from disk on the calling thread.
    /// Prefer `load(for:url:)` on the main thread.
    func image(for id: UUID, url: URL) -> UIImage? {
        if let hit = cachedImage(for: id) { return hit }
        let generation = currentGeneration(of: id)
        guard let image = Self.decode(url) else { return nil }
        store(image, for: id, generation: generation)
        return image
    }

    /// The cached thumbnail at once, or decodes the PNG off the main thread
    /// (fully, so drawing it doesn't decode on main either).
    func load(for id: UUID, url: URL) async -> UIImage? {
        if let hit = cachedImage(for: id) { return hit }
        return await withCheckedContinuation { continuation in
            load(for: id, url: url, queue: nil) { continuation.resume(returning: $0) }
        }
    }

    /// Callback form of `load(for:url:)`; `completion` runs on `queue`
    /// (main by default; nil means the decoding queue).
    func load(for id: UUID, url: URL, queue: DispatchQueue? = .main,
              completion: @escaping (UIImage?) -> Void) {
        if let hit = cachedImage(for: id) {
            if let queue { queue.async { completion(hit) } } else { completion(hit) }
            return
        }
        let generation = currentGeneration(of: id)
        decodeQueue.async { [self] in
            let image = Self.decode(url)
            if let image { store(image, for: id, generation: generation) }
            if let queue { queue.async { completion(image) } } else { completion(image) }
        }
    }

    func invalidate(_ id: UUID) {
        generations.withLock { generations in
            generations[id, default: 0] += 1
            cache.removeObject(forKey: id.uuidString as NSString)
        }
    }

    private func currentGeneration(of id: UUID) -> Int {
        generations.withLock { $0[id] ?? 0 }
    }

    private func store(_ image: UIImage, for id: UUID, generation: Int) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        let cost = Int(pixels.isFinite ? pixels * 4 : 0)
        generations.withLock { generations in
            guard (generations[id] ?? 0) == generation else { return } // rewritten meanwhile
            cache.setObject(image, forKey: id.uuidString as NSString, cost: cost)
        }
    }

    private static func decode(_ url: URL) -> UIImage? {
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        return image.preparingForDisplay() ?? image
    }
}
