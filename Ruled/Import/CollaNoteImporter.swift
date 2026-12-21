import Foundation
import os
import UniformTypeIdentifiers

/// Brings CollaNote notes into the library: pick the CollaNote folder (or any
/// folders or `.cnote` notes inside it) and every note comes across as ink,
/// filed in folders with the same names and nesting.
///
/// Notes imported before (matched by CollaNote's own note id) are skipped, and
/// folders that already exist are filled rather than copied, so importing the
/// same folder again only adds what is new.
final class CollaNoteImporter: ObservableObject {
    struct Summary {
        var imported = 0
        var skipped = 0
        var failed: [String] = []
        /// Imported notes that were written on a PDF, which isn't brought across.
        var onPDF: [String] = []
        var folders = 0
        /// Imported notes with pages that couldn't be read in full, and how
        /// many pages that is.
        var partial: [String] = []
        var partialPages = 0
        /// Imported notes that had more pages than a note can have.
        var shortened: [String] = []
        /// The user stopped it before the end.
        var stopped = false

        /// What to tell the user about notes that came across incomplete.
        var incompleteLines: [String] {
            func names(_ all: [String]) -> String { all.prefix(5).joined(separator: ", ") + (all.count > 5 ? "…" : "") }
            var lines: [String] = []
            if stopped { lines.append("It was stopped before the end. Import the same folder again to add the rest.") }
            if !partial.isEmpty {
                lines.append("\(partialPages == 1 ? "1 page" : "\(partialPages) pages") couldn’t be read in full, in: \(names(partial))")
            }
            if !shortened.isEmpty {
                lines.append("Only the first \(PageLayout.maxPages) pages came across of: \(names(shortened))")
            }
            return lines
        }
    }

    @Published private(set) var job: LibraryExporter.Job?
    @Published var summary: Summary?
    private let isStopping = OSAllocatedUnfairLock(initialState: false)

    /// What the file picker offers: folders, plus CollaNote notes on their own.
    static var pickerTypes: [UTType] {
        [.folder, UTType(filenameExtension: "cnote") ?? .item]
    }

    func start(_ urls: [URL], into folderID: UUID?, store: LibraryStore) {
        guard job == nil, !urls.isEmpty else { return }
        job = LibraryExporter.Job(title: "Importing from CollaNote", detail: "Looking for notes…", progress: 0)
        isStopping.withLock { $0 = false }
        let isStopping = isStopping
        let known = store.importedSourceIDs
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }

            var summary = Summary()
            var known = known
            let plan = urls.flatMap { Self.plan($0, path: []) }
            for (i, item) in plan.enumerated() {
                if isStopping.withLock({ $0 }) {
                    summary.stopped = true
                    break
                }
                DispatchQueue.main.async {
                    self?.job?.progress = Double(i) / Double(max(1, plan.count))
                    self?.job?.detail = item.url.deletingPathExtension().lastPathComponent
                }
                autoreleasepool {
                    do {
                        let note = try CollaNoteReader.read(item.url)
                        if let id = note.sourceID, known.contains(id) {
                            summary.skipped += 1
                            return
                        }
                        let parent = DispatchQueue.main.sync {
                            Self.folder(for: item.path, under: folderID, store: store, made: &summary.folders)
                        }
                        let pages = max(note.pageCount, PageLayout.pagesNeeded(for: note.drawing.bounds) - 1)
                        try store.addImportedNote(title: note.name, drawing: note.drawing, pageCount: pages,
                                              style: note.paper, created: note.created, modified: note.modified,
                                              sourceID: note.sourceID, in: parent)
                        if let id = note.sourceID { known.insert(id) }
                        summary.imported += 1
                        if note.pdfPageCount > 0 { summary.onPDF.append(note.name) }
                        if note.unreadPageCount > 0 {
                            summary.partial.append(note.name)
                            summary.partialPages += note.unreadPageCount
                        }
                        if note.droppedPageCount > 0 { summary.shortened.append(note.name) }
                    } catch {
                        summary.failed.append(item.url.deletingPathExtension().lastPathComponent)
                    }
                }
            }
            DispatchQueue.main.async {
                self?.job = nil
                // Stopped before anything happened: there is nothing to tell.
                self?.summary = summary.stopped && summary.imported + summary.skipped + summary.failed.count == 0 ? nil : summary
            }
        }
    }

    /// Stops after the note being read. The notes imported so far stay.
    func cancel() {
        isStopping.withLock { $0 = true }
        job?.detail = "Cancelling…"
    }

    // MARK: Walking the picked folders

    private struct Item {
        let url: URL
        /// Folder names from the picked folder down to the note's folder.
        let path: [String]
    }

    /// Every `.cnote` at or below `url`. A `.cnote` folder is a note, never
    /// looked inside; folders with no notes anywhere below are left out.
    private static func plan(_ url: URL, path: [String], visited: inout Set<String>, depth: Int = 0) -> [Item] {
        guard depth < 32 else { return [] }
        let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard vals?.isSymbolicLink != true else { return [] }
        let canonical = url.standardizedFileURL.path
        guard visited.insert(canonical).inserted else { return [] }
        if isNote(url) { return [Item(url: url, path: path)] }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        let folderPath = path + [url.lastPathComponent]
        let children = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        return children
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .flatMap { plan($0, path: folderPath, visited: &visited, depth: depth + 1) }
    }

    private static func plan(_ url: URL, path: [String]) -> [Item] {
        var visited = Set<String>()
        return plan(url, path: path, visited: &visited)
    }

    private static func isNote(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "cnote"
    }

    /// The library folder for `path`, made where missing. Main thread only.
    private static func folder(for path: [String], under root: UUID?, store: LibraryStore, made: inout Int) -> UUID? {
        var parent = root
        for name in path {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = store.childFolder(named: trimmed, in: parent) {
                parent = existing.id
            } else {
                parent = store.createFolder(name: trimmed, in: parent).id
                made += 1
            }
        }
        return parent
    }
}
