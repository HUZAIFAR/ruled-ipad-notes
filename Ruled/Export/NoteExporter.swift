import PencilKit
import UIKit

/// Lets the UI stop an export that is under way: give the same token to the
/// exporter and to a Cancel button. The exporter checks it between pages,
/// chunks and notes, removes what it has written and throws
/// `CancellationError`.
final class ExportCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var plainPaper = false

    /// Set when the note's PDF background couldn't be opened and the export
    /// went on plain paper instead, for the UI to say so before sharing.
    var withoutBackground: Bool {
        get { lock.lock(); defer { lock.unlock() }; return plainPaper }
        set { lock.lock(); defer { lock.unlock() }; plainPaper = newValue }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Throws `CancellationError` once `cancel()` has been called.
    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}

/// The strokes on each page of a drawing, sorted out once instead of going
/// through the whole note for every page. A page drawn from its own strokes
/// looks the same and takes about half the time in a long note.
struct PageInk {
    private var pages: [Int: [PKStroke]] = [:]

    init(_ drawing: PKDrawing) {
        for stroke in drawing.strokes {
            // A little more than its bounds, so no edge of it can be missed.
            let bounds = stroke.renderBounds.insetBy(dx: -8, dy: -8)
            let first = PageLayout.pageIndex(atY: bounds.minY)
            let last = min(PageLayout.pageIndex(atY: bounds.maxY), PageLayout.maxPages - 1)
            // Ink past the last page a note can have isn't exported (and an
            // empty range would crash).
            guard first <= last else { continue }
            for page in first...last where bounds.intersects(PageLayout.pageRect(page)) {
                pages[page, default: []].append(stroke)
            }
        }
    }

    /// The page's ink at `scale` pixels per point, or nil if it has none.
    func image(ofPage page: Int, scale: CGFloat) -> UIImage? {
        guard let strokes = pages[page] else { return nil }
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = PKDrawing(strokes: strokes).image(from: PageLayout.pageRect(page), scale: scale)
        }
        return image
    }

    func isEmpty(page: Int) -> Bool { pages[page] == nil }
}

/// One drawing's `PageInk`, made when the first of its pages is drawn, off the
/// main thread, and kept for the others.
final class SharedPageInk: @unchecked Sendable {
    private let lock = NSLock()
    private var made: PageInk?

    func of(_ drawing: PKDrawing) -> PageInk {
        lock.lock(); defer { lock.unlock() }
        if let made { return made }
        let ink = PageInk(drawing)
        made = ink
        return ink
    }
}

/// Turns notes into PDFs or PNGs, and whole folders into a folder of PDFs (or a ZIP).
/// Pages are rendered one at a time so even a 500-page note stays light on memory.
enum NoteExporter {
    /// A4 width in PDF points; the page height follows the note's A4 proportions.
    static let pdfPageWidth: CGFloat = 595.28
    static let inkScale: CGFloat = 3 // ~270 dpi ink in the PDF
    static let pngScale: CGFloat = 2 // 1488 × 2104 px per page
    /// PNG export draws the background into bitmaps, which makes the PDF
    /// document decode and keep every image (~3.4 MB per scanned page).
    static let pngPagesPerOpen = 8

    struct ExportError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The note's PDF background couldn't be opened (missing, locked or
    /// damaged). Callers can export the note again without it.
    struct BackgroundUnavailable: LocalizedError {
        var errorDescription: String? { "Couldn’t open the PDF background for export." }
    }

    /// The device ran out of room, so the export couldn't be written.
    struct OutOfSpace: LocalizedError {
        var errorDescription: String? {
            "There isn’t enough free space on this device for the export. Free up some space and try again."
        }
    }

    /// The result of exporting a folder.
    struct FolderExport {
        /// The top folder.
        let url: URL
        /// Notes exported on plain paper because their PDF background couldn't be opened.
        var withoutBackground: [String] = []
        /// Notes exported with a part missing because it couldn't be read.
        var incomplete: [String] = []
        /// Notes left out because they couldn't be written.
        var skipped: [String] = []
    }

    /// Every page up to the last one containing any layer (ink, stickies, text
    /// boxes, images, or study tape). Always at least one page.
    static func exportPageCount(for drawing: PKDrawing,
                                stickies: [StickyNote] = [],
                                textBoxes: [PageTextBox] = [],
                                pageImages: [PageImage] = [],
                                tapes: [TapeStrip] = []) -> Int {
        var last = -1
        for stroke in drawing.strokes {
            last = max(last, PageLayout.pageIndex(atY: stroke.renderBounds.maxY))
        }
        for s in stickies { last = max(last, s.pageIndex) }
        for b in textBoxes { last = max(last, b.pageIndex) }
        for img in pageImages { last = max(last, img.pageIndex) }
        for t in tapes { last = max(last, t.pageIndex) }
        return min(PageLayout.maxPages, max(1, last + 1))
    }

    /// How many pages an export has: `used` (through the last page with
    /// something on it), and for a PDF note at least every page of its PDF.
    /// Blank paper after that is left out, as it is for other notes: writing
    /// on the last page of a PDF used to add a page to every export.
    static func pagesToExport(used: Int, pageCount: Int?, pdfPageMap: [Int?]?) -> Int {
        var count = max(used, 1)
        if let lastPDF = pdfPageMap?.lastIndex(where: { $0 != nil }) {
            count = max(count, lastPDF + 1)
        } else if let pageCount {
            count = max(count, pageCount)
        }
        return min(PageLayout.maxPages, count)
    }

    // MARK: Single note

    /// Writes the note as a PDF into a fresh export folder and returns its URL.
    /// If the PDF background can't be opened, the writing is still exported,
    /// on plain paper, and `cancellation.withoutBackground` says so.
    static func makePDF(drawing: PKDrawing, title: String, style: PaperStyle,
                        paperColor: PaperColor = .white,
                        pdfURL: URL? = nil, pdfPageMap: [Int?]? = nil,
                        stickies: [StickyNote] = [],
                        textBoxes: [PageTextBox] = [],
                        pageImages: [PageImage] = [],
                        imagesFolder: URL? = nil,
                        tapes: [TapeStrip] = [],
                        pageCount: Int? = nil,
                        cancellation: ExportCancellation? = nil,
                        progress: (Double) -> Void) throws -> URL {
        let folder = try freshExportFolder()
        let url = folder.appendingPathComponent(fileName(title) + ".pdf")
        do {
            let blank = drawing.strokes.isEmpty && stickies.isEmpty && textBoxes.isEmpty && pageImages.isEmpty && tapes.isEmpty
            if blank, let pdfURL, let pdfPageMap, isWholePDF(pdfURL, pdfPageMap) {
                // Nothing on it and no page moved: the imported file itself,
                // with its own page size, links and text.
                try PDFExtras.copyUnmarked(pdfURL, to: url)
                progress(1)
                return url
            }
            try ExportActivity.shared.run {
                try onPlainPaperIfNeeded(pdfURL, cancellation) { background in
                    try writePDF(drawing: drawing, title: title, style: style,
                                 paperColor: paperColor, pdfURL: background, pdfPageMap: pdfPageMap,
                                 stickies: stickies, textBoxes: textBoxes,
                                 pageImages: pageImages, imagesFolder: imagesFolder,
                                 tapes: tapes, pageCount: pageCount, to: url,
                                 cancellation: cancellation, progress: progress)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw isOutOfSpace(error) ? OutOfSpace() : error
        }
        return url
    }

    /// Whether the note shows every page of the PDF in order, and no paper
    /// page but blank ones after it.
    private static func isWholePDF(_ url: URL, _ map: [Int?]) -> Bool {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked, document.numberOfPages > 0,
              map.count >= document.numberOfPages else { return false }
        return map.enumerated().allSatisfy { page, pdfPage in
            pdfPage == (page < document.numberOfPages ? page : nil)
        }
    }

    /// Runs `write` with the PDF background, or without it if it can't be opened.
    private static func onPlainPaperIfNeeded<T>(_ pdfURL: URL?, _ cancellation: ExportCancellation?,
                                                _ write: (URL?) throws -> T) throws -> T {
        do {
            return try write(pdfURL)
        } catch let error as BackgroundUnavailable {
            // Without a token there is nobody to tell.
            guard let cancellation else { throw error }
            cancellation.withoutBackground = true
            return try write(nil)
        }
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        if error is OutOfSpace { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) { return true }
        return (ns.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutOfSpace) ?? false
    }

    /// What to throw for a PDF that was cut short while being written.
    private static func incompleteFile(at url: URL) -> Error {
        let folder = url.deletingLastPathComponent()
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
        if let free, free < 64 << 20 { return OutOfSpace() }
        return ExportError(message: "The PDF couldn’t be written completely. Try again.")
    }

    /// Writes one PNG per page into a fresh export folder, one page at a
    /// time: each page is written to disk as soon as it's drawn, and the PDF
    /// background is reopened every `pngPagesPerOpen` pages so the images it
    /// decodes don't pile up. A background that can't be opened is handled
    /// as in `makePDF`.
    static func makePNGs(drawing: PKDrawing, title: String, style: PaperStyle,
                         paperColor: PaperColor = .white,
                         pdfURL: URL? = nil, pdfPageMap: [Int?]? = nil,
                         stickies: [StickyNote] = [],
                         textBoxes: [PageTextBox] = [],
                         pageImages: [PageImage] = [],
                         imagesFolder: URL? = nil,
                         tapes: [TapeStrip] = [],
                         pageCount: Int? = nil,
                         cancellation: ExportCancellation? = nil,
                         progress: (Double) -> Void) throws -> [URL] {
        try ExportActivity.shared.run {
            try onPlainPaperIfNeeded(pdfURL, cancellation) { background in
                try writePNGs(drawing: drawing, title: title, style: style,
                              paperColor: paperColor, pdfURL: background, pdfPageMap: pdfPageMap,
                              stickies: stickies, textBoxes: textBoxes,
                              pageImages: pageImages, imagesFolder: imagesFolder,
                              tapes: tapes, pageCount: pageCount,
                              cancellation: cancellation, progress: progress)
            }
        }
    }

    private static func writePNGs(drawing: PKDrawing, title: String, style: PaperStyle,
                                  paperColor: PaperColor,
                                  pdfURL: URL?, pdfPageMap: [Int?]?,
                                  stickies: [StickyNote],
                                  textBoxes: [PageTextBox],
                                  pageImages: [PageImage],
                                  imagesFolder: URL?,
                                  tapes: [TapeStrip],
                                  pageCount: Int?,
                                  cancellation: ExportCancellation?,
                                  progress: (Double) -> Void) throws -> [URL] {
        let layerCount = exportPageCount(for: drawing, stickies: stickies, textBoxes: textBoxes,
                                         pageImages: pageImages, tapes: tapes)
        let count = pagesToExport(used: layerCount, pageCount: pageCount, pdfPageMap: pdfPageMap)
        let ink = PageInk(drawing)
        let folder = try freshExportFolder()
        let reader: PDFBackdrop.PageReader?
        if let pdfURL {
            guard let opened = PDFBackdrop.PageReader(url: pdfURL, reopenEvery: pngPagesPerOpen) else {
                try? FileManager.default.removeItem(at: folder)
                throw BackgroundUnavailable()
            }
            reader = opened
        } else {
            reader = nil
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = pngScale
        format.opaque = true
        format.preferredRange = .standard // not 16-bit wide colour: 2.6 times the file for the same page
        let renderer = UIGraphicsImageRenderer(size: PageLayout.pageSize, format: format)
        let base = fileName(title)
        var urls: [URL] = []
        do {
            for index in 0..<count {
                try cancellation?.check()
                try autoreleasepool {
                    let pdfPageIndex = (reader != nil && pdfPageMap != nil && index < pdfPageMap!.count) ? pdfPageMap![index] : nil
                    let pageStickies = stickies.filter { $0.pageIndex == index }
                    let pageTexts = textBoxes.filter { $0.pageIndex == index }
                    let imgs = pageImages.filter { $0.pageIndex == index }
                    let pageTapes = tapes.filter { $0.pageIndex == index }
                    var failure: Error?
                    let data = renderer.pngData { ctx in
                        do {
                            try drawPage(index, ink: ink, style: style, paperColor: paperColor,
                                         pdfReader: reader, pdfPageIndex: pdfPageIndex,
                                         stickies: pageStickies, textBoxes: pageTexts,
                                         pageImages: imgs, imagesFolder: imagesFolder,
                                         tapes: pageTapes,
                                         in: ctx.cgContext, inkScale: pngScale,
                                         cancellation: cancellation)
                        } catch {
                            failure = error
                        }
                    }
                    if let failure { throw failure }
                    guard !data.isEmpty else { throw ExportError(message: "Page \(index + 1) couldn’t be drawn.") }
                    let name = count == 1 ? base : "\(base) - Page \(index + 1)"
                    let url = folder.appendingPathComponent(name + ".png")
                    try data.write(to: url, options: .atomic)
                    urls.append(url)
                }
                progress(Double(index + 1) / Double(count))
            }
        } catch {
            try? FileManager.default.removeItem(at: folder) // no half an export (or one cancelled)
            throw isOutOfSpace(error) ? OutOfSpace() : error
        }
        return urls
    }

    /// Renders a note to a PDF file at `url`.
    ///
    /// A CoreGraphics PDF context keeps every image it has written (each
    /// scanned background page, each page's ink) until it is closed, so one
    /// context for a long note grows by megabytes per page. Long notes are
    /// therefore written in chunks of a few pages, each through its own
    /// context with the background PDF opened afresh, and the chunks are then
    /// joined by copying their bytes (`PDFChunkMerger`). Memory stays flat
    /// however many pages the note has (except in the one-pass fallback
    /// below). A note that fits in one chunk is that one file, exactly as a
    /// single pass would write it.
    static func writePDF(drawing: PKDrawing, title: String, style: PaperStyle,
                         paperColor: PaperColor = .white,
                         pdfURL: URL? = nil, pdfPageMap: [Int?]? = nil,
                         stickies: [StickyNote] = [],
                         textBoxes: [PageTextBox] = [],
                         pageImages: [PageImage] = [],
                         imagesFolder: URL? = nil,
                         tapes: [TapeStrip] = [],
                         pageCount: Int? = nil,
                         to url: URL, cancellation: ExportCancellation? = nil,
                         progress: (Double) -> Void = { _ in }) throws {
        let layerCount = exportPageCount(for: drawing, stickies: stickies, textBoxes: textBoxes,
                                         pageImages: pageImages, tapes: tapes)
        let count = pagesToExport(used: layerCount, pageCount: pageCount, pdfPageMap: pdfPageMap)
        let ink = PageInk(drawing)
        var chunk = pagesPerChunk(backgroundBytesPerPage: 0)
        // The background, opened afresh for every chunk (see below).
        var reader: PDFBackdrop.PageReader?
        if let pdfURL {
            guard let opened = PDFBackdrop.PageReader(url: pdfURL, reopenEvery: .max) else {
                throw BackgroundUnavailable()
            }
            reader = opened
            let bytes = (try? pdfURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            chunk = pagesPerChunk(backgroundBytesPerPage: bytes / max(1, opened.pageCount))
        }
        // Throws BackgroundUnavailable if the background can't be opened
        // again (moved, deleted or damaged since), rather than going on
        // with plain paper for the rest of the note.
        func closeBackground(reopenEvery: Int = .max) throws {
            guard let pdfURL, reader != nil else { return }
            reader = nil // let the document and the images it decoded go first
            guard let opened = PDFBackdrop.PageReader(url: pdfURL, reopenEvery: reopenEvery) else {
                throw BackgroundUnavailable()
            }
            reader = opened
        }

        func draw(_ index: Int, in cg: CGContext) throws {
            let pdfPageIndex = (pdfURL != nil && pdfPageMap != nil && index < pdfPageMap!.count) ? pdfPageMap![index] : nil
            let pageStickies = stickies.filter { $0.pageIndex == index }
            let pageTexts = textBoxes.filter { $0.pageIndex == index }
            let imgs = pageImages.filter { $0.pageIndex == index }
            let pageTapes = tapes.filter { $0.pageIndex == index }
            try drawPage(index, ink: ink, style: style, paperColor: paperColor,
                         pdfReader: reader, pdfPageIndex: pdfPageIndex,
                         stickies: pageStickies, textBoxes: pageTexts,
                         pageImages: imgs, imagesFolder: imagesFolder,
                         tapes: pageTapes,
                         in: cg, inkScale: inkScale,
                         cancellation: cancellation)
        }

        // Pages take most of the time; joining the chunks the last few percent.
        let pagesShare = count > chunk ? 0.95 : 1
        let parts = try freshPartsFolder()
        defer { try? FileManager.default.removeItem(at: parts) }
        var partURLs: [URL] = []
        var start = 0
        while start < count {
            // A chunk also ends early once memory has grown by
            // `chunkMemoryBudget`: the page estimate above is an average, and
            // a run of heavy scans or big images can be well above it.
            let partURL = parts.appendingPathComponent("part-\(partURLs.count).pdf")
            start += try writePages(start..<min(count, start + chunk), title: title, to: partURL,
                                    memoryBudget: chunkMemoryBudget,
                                    cancellation: cancellation, draw: draw) { index in
                progress(pagesShare * Double(index + 1) / Double(count))
            }
            partURLs.append(partURL)
            if start < count { try closeBackground() } // the images it decoded go with this chunk's context
        }
        if partURLs.count == 1 {
            // Fits in one chunk: that chunk is the export, as it always was.
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: partURLs[0], to: url)
            return
        }
        do {
            try PDFChunkMerger.merge(partURLs, into: url, expectedPageCount: count,
                                     checkCancelled: { try cancellation?.check() }, progress: { fraction in
                progress(pagesShare + (1 - pagesShare) * fraction)
            })
        } catch let error as PDFChunkMerger.Damaged {
            // A chunk changed on disk since it was checked: don't draw the
            // note again on a disk that is failing or full.
            NSLog("NoteExporter: %@", error.description)
            throw incompleteFile(at: url)
        } catch let error as PDFChunkMerger.Unsupported {
            // Only for a chunk the merger doesn't understand (CoreGraphics
            // isn't known to write one) or a join past 10 GB. The note is
            // drawn again through one context (the chunks may be partly
            // deleted already): an export that uses more memory beats no
            // export. That context keeps every image it writes, so memory
            // grows with the note; reopening the background every 10 pages
            // at least lets go of the images the document decodes (a
            // 150-page photo PDF peaked at 536 MB with one document, 158 MB
            // this way).
            NSLog("NoteExporter: %@; writing the PDF in one pass", error.description)
            try closeBackground(reopenEvery: 10)
            try writePages(0..<count, title: title, to: url, memoryBudget: nil,
                           cancellation: cancellation, draw: draw) { index in
                progress(Double(index + 1) / Double(count))
            }
        }
    }

    /// Pages written through one PDF context by `writePDF`. Until it closes,
    /// a context holds about three times a page's share of the background PDF
    /// (measured: ~4 MB per 1.4 MB photo page) plus ~0.5 MB of ink per page,
    /// so a chunk holds roughly 24 MB.
    static func pagesPerChunk(backgroundBytesPerPage: Int) -> Int {
        let perPage = 3 * max(0, backgroundBytesPerPage) + (512 << 10)
        return min(48, max(2, (24 << 20) / perPage))
    }

    /// How much a chunk may grow the app's memory before it ends early.
    static let chunkMemoryBudget = 48 << 20

    /// Writes `pages` of a note as one PDF file through one PDF context and
    /// returns how many it wrote: all of them, or fewer (at least one) when
    /// the app's memory has grown by more than `memoryBudget` since the
    /// first. When cancelled, stops at the next page, removes the file and
    /// throws. The file is read back before returning: on a full disk
    /// `writePDF(to:)` returns normally and leaves it cut short.
    @discardableResult
    private static func writePages(_ pages: Range<Int>, title: String, to url: URL,
                                   memoryBudget: Int?,
                                   cancellation: ExportCancellation?,
                                   draw: (Int, CGContext) throws -> Void,
                                   pageDone: (Int) -> Void) throws -> Int {
        let scale = pdfPageWidth / PageLayout.pageSize.width
        let pdfSize = CGSize(width: pdfPageWidth, height: PageLayout.pageSize.height * scale)
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: title,
            kCGPDFContextCreator as String: "Ruled",
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pdfSize), format: format)
        var cancelled = false
        var failure: Error?
        var written = 0
        let memoryAtStart = memoryBudget == nil ? 0 : memoryFootprint()
        try renderer.writePDF(to: url) { ctx in
            for index in pages {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }
                autoreleasepool {
                    ctx.beginPage()
                    let cg = ctx.cgContext
                    cg.saveGState()
                    cg.scaleBy(x: scale, y: scale)
                    do { try draw(index, cg) } catch { failure = error }
                    cg.restoreGState()
                }
                if failure != nil { break }
                written += 1
                pageDone(index)
                if let memoryBudget, memoryFootprint() - memoryAtStart > memoryBudget { break }
            }
        }
        if cancelled || failure != nil {
            try? FileManager.default.removeItem(at: url)
            throw failure ?? CancellationError()
        }
        do {
            try PDFChunkMerger.check(url, expectedPageCount: written)
        } catch let error as PDFChunkMerger.Unsupported {
            // All there, but not a file the merger reads (CoreGraphics isn't
            // known to write one). `writePDF` knows what to do.
            NSLog("NoteExporter: %@", error.description)
        } catch {
            NSLog("NoteExporter: %@", "\(error)")
            let reported = incompleteFile(at: url)
            try? FileManager.default.removeItem(at: url)
            throw reported
        }
        return written
    }

    /// The app's memory footprint in bytes (what iOS counts toward its
    /// memory limit), or 0 if it can't be read.
    private static func memoryFootprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    // MARK: Whole folders

    /// Rebuilds a library folder on disk as real folders with one PDF per note,
    /// subfolders included. `folderID == nil` exports the whole library.
    ///
    /// One bad note never sinks the rest: a note whose PDF background can't be
    /// opened is exported on plain paper, and a note that can't be written is
    /// left out; both are listed in the result so the caller can say so.
    /// `isIncomplete` is asked after a note's parts are loaded, to list notes
    /// with a part that couldn't be read. Throws only when nothing could be
    /// exported at all, when the device runs out of space, or
    /// `CancellationError` when `cancellation` is cancelled (the last two
    /// leave nothing behind). Each note is loaded, written and let go before
    /// the next.
    static func exportFolder(_ folderID: UUID?, named name: String, index: LibraryIndex,
                             loadDrawing: (UUID) -> PKDrawing,
                             pdfURL: (UUID) -> URL? = { _ in nil },
                             loadStickies: (UUID) -> [StickyNote] = { _ in [] },
                             loadTextBoxes: (UUID) -> [PageTextBox] = { _ in [] },
                             loadPageImages: (UUID) -> [PageImage] = { _ in [] },
                             imagesFolder: (UUID) -> URL? = { _ in nil },
                             loadTapes: (UUID) -> [TapeStrip] = { _ in [] },
                             isIncomplete: (UUID) -> Bool = { _ in false },
                             cancellation: ExportCancellation? = nil,
                             progress: (_ fraction: Double, _ noteTitle: String) -> Void) throws -> FolderExport {
        let container = try freshExportFolder()
        let root = container.appendingPathComponent(fileName(name), isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        var jobs: [(note: NoteMeta, url: URL)] = []
        var visitedFolders = Set<UUID>()
        func plan(_ parent: UUID?, into dir: URL) throws {
            var used = Set<String>()
            let notes = index.notes.filter { $0.folderID == parent }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            for note in notes {
                let file = uniqueName(fileName(note.title), ext: "pdf", used: &used)
                jobs.append((note, dir.appendingPathComponent(file)))
            }
            let folders = index.folders.filter { $0.parentID == parent }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for folder in folders where visitedFolders.insert(folder.id).inserted {
                let sub = dir.appendingPathComponent(uniqueName(fileName(folder.name), ext: nil, used: &used),
                                                     isDirectory: true)
                try fm.createDirectory(at: sub, withIntermediateDirectories: true)
                try plan(folder.id, into: sub)
            }
        }
        try plan(folderID, into: root)

        var result = FolderExport(url: root)
        var firstError: Error?
        var outOfSpace = false
        var cancelled = cancellation?.isCancelled == true
        for (i, job) in jobs.enumerated() where !cancelled && !outOfSpace {
            autoreleasepool {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    return
                }
                let id = job.note.id
                let drawing = loadDrawing(id)
                let pdf = job.note.hasPDF ? pdfURL(id) : nil
                let stickies = loadStickies(id)
                let textBoxes = loadTextBoxes(id)
                let imgs = loadPageImages(id)
                let imgFolder = imagesFolder(id)
                let tapes = loadTapes(id)
                if isIncomplete(id) { result.incomplete.append(job.note.title) }
                func write(background: URL?) throws {
                    try writePDF(drawing: drawing,
                                 title: job.note.title,
                                 style: job.note.paperStyle,
                                 paperColor: job.note.paperColor,
                                 pdfURL: background,
                                 pdfPageMap: job.note.pdfPageMap,
                                 stickies: stickies,
                                 textBoxes: textBoxes,
                                 pageImages: imgs,
                                 imagesFolder: imgFolder,
                                 tapes: tapes,
                                 pageCount: job.note.hasPDF ? job.note.pageCount : nil,
                                 to: job.url, cancellation: cancellation) { pageFraction in
                        progress((Double(i) + pageFraction) / Double(jobs.count), job.note.title)
                    }
                }
                do {
                    do {
                        try write(background: pdf)
                    } catch is BackgroundUnavailable {
                        try write(background: nil)
                        result.withoutBackground.append(job.note.title)
                    }
                } catch is CancellationError {
                    cancelled = true
                } catch where isOutOfSpace(error) {
                    outOfSpace = true // the notes after it wouldn't fit either
                } catch {
                    try? fm.removeItem(at: job.url) // no half-written PDF in the export
                    result.skipped.append(job.note.title)
                    firstError = firstError ?? error
                }
            }
        }
        if cancelled || cancellation?.isCancelled == true {
            try? fm.removeItem(at: container)
            throw CancellationError()
        }
        if outOfSpace {
            try? fm.removeItem(at: container)
            throw OutOfSpace()
        }
        if let firstError, !jobs.isEmpty, result.skipped.count == jobs.count { throw firstError }
        progress(1, "")
        return result
    }

    static func zip(_ folder: URL, cancellation: ExportCancellation? = nil) throws -> URL {
        let destination = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".zip")
        do {
            try ZipWriter.write(folder, to: destination, checkCancelled: { try cancellation?.check() })
            try? FileManager.default.removeItem(at: folder) // free duplicate disk space once zipped
            return destination
        } catch is ZipWriter.TooBig {
            // The system's ZIP goes past 4 GB.
        } catch {
            throw isOutOfSpace(error) ? OutOfSpace() : error
        }
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordinatorError) { zipped in
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: zipped, to: destination)
            } catch {
                copyError = error
            }
        }
        if let error = coordinatorError ?? copyError { throw error }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw ExportError(message: "The ZIP file couldn't be created.")
        }
        try? FileManager.default.removeItem(at: folder) // free duplicate disk space once zipped
        return destination
    }

    /// One page as a PNG, as the PNG export draws it (used by Live), except that
    /// study tape shows as it does on screen: covered tape is opaque, peeled-back
    /// tape a faint dashed outline. Overlays that are empty cost nothing.
    /// For several pages of one drawing, make its `PageInk` once and pass it.
    static func pagePNG(_ index: Int, of drawing: PKDrawing, style: PaperStyle,
                        paperColor: PaperColor = .white,
                        pdfURL: URL? = nil, pdfPageIndex: Int? = nil,
                        textBoxes: [PageTextBox] = [],
                        pageImages: [PageImage] = [],
                        cachedImages: [UUID: CGImage] = [:],
                        stickies: [StickyNote] = [],
                        tapes: [TapeStrip] = [],
                        ink: PageInk? = nil,
                        scale: CGFloat = pngScale) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: PageLayout.pageSize, format: format)
        let ink = ink ?? PageInk(drawing)
        let pageTexts = textBoxes.isEmpty ? [] : textBoxes.filter { $0.pageIndex == index }
        let pageImgs = pageImages.isEmpty ? [] : pageImages.filter { $0.pageIndex == index }
        let pageTapes = tapes.isEmpty ? [] : tapes.filter { $0.pageIndex == index }
        let pageStickies = stickies.isEmpty ? [] : stickies.filter { $0.pageIndex == index }
        func drawTape(_ tape: TapeStrip, in cg: CGContext) {
            guard tape.isRevealed else {
                tape.drawInExportContext(cg)
                return
            }
            cg.saveGState()
            cg.translateBy(x: tape.center.x, y: tape.center.y)
            cg.rotate(by: tape.angle)
            let strip = CGRect(x: -tape.length / 2, y: -tape.thickness / 2, width: tape.length, height: tape.thickness)
            let path = UIBezierPath(roundedRect: strip, cornerRadius: 5).cgPath
            cg.setFillColor(tape.color.uiColor.withAlphaComponent(0.10).cgColor)
            cg.addPath(path)
            cg.fillPath()
            cg.setStrokeColor(tape.color.uiColor.withAlphaComponent(0.65).cgColor)
            cg.setLineWidth(1.5)
            cg.setLineDash(phase: 0, lengths: [6, 4])
            cg.addPath(path)
            cg.strokePath()
            cg.restoreGState()
        }
        return renderer.pngData { ctx in
            if let pdfURL, let pdfPageIndex {
                ctx.cgContext.setFillColor(paperColor.uiColor.cgColor)
                ctx.cgContext.fill(CGRect(origin: .zero, size: PageLayout.pageSize))
                PDFBackdrop.drawDirect(pageIndex: pdfPageIndex, from: pdfURL, in: ctx.cgContext)
            } else {
                PaperRenderer.drawPaper(in: ctx.cgContext, style: style, color: paperColor)
            }
            if !pageImgs.isEmpty {
                UIGraphicsPushContext(ctx.cgContext)
                for img in pageImgs {
                    if let cg = cachedImages[img.id] {
                        UIImage(cgImage: cg).draw(in: CGRect(x: img.x, y: img.y, width: img.width, height: img.height))
                    }
                }
                UIGraphicsPopContext()
            }
            ink.image(ofPage: index, scale: scale)?.draw(in: CGRect(origin: .zero, size: PageLayout.pageSize))
            for box in pageTexts {
                box.drawInExportContext(ctx.cgContext)
            }
            for tape in pageTapes {
                drawTape(tape, in: ctx.cgContext)
            }
            for sticky in pageStickies {
                sticky.drawInExportContext(ctx.cgContext)
            }
        }
    }

    // MARK: Drawing

    /// Paper or PDF background first, then images, then ink, then text boxes, then tape, then sticky notes.
    /// Throws `BackgroundUnavailable` if the PDF background had to be opened
    /// again and couldn't be; a page the PDF doesn't have is drawn on paper.
    private static func drawPage(_ index: Int, ink: PageInk, style: PaperStyle,
                                 paperColor: PaperColor,
                                 pdfReader: PDFBackdrop.PageReader?, pdfPageIndex: Int?,
                                 stickies: [StickyNote],
                                 textBoxes: [PageTextBox] = [],
                                 pageImages: [PageImage] = [],
                                 imagesFolder: URL? = nil,
                                 tapes: [TapeStrip] = [],
                                 in ctx: CGContext, inkScale: CGFloat,
                                 cancellation: ExportCancellation?) throws {
        let page: CGPDFPage?
        do {
            page = try pdfPageIndex.flatMap { try pdfReader?.requirePage(at: $0) }
        } catch {
            throw BackgroundUnavailable()
        }
        if let page {
            ctx.setFillColor(paperColor.uiColor.cgColor)
            ctx.fill(CGRect(origin: .zero, size: PageLayout.pageSize))
            PDFBackdrop.draw(page, in: ctx, target: CGRect(origin: .zero, size: PageLayout.pageSize),
                             extras: pdfReader?.extras)
        } else {
            PaperRenderer.drawPaper(in: ctx, style: style, color: paperColor)
        }
        if let imagesFolder {
            for img in pageImages { img.drawInExportContext(ctx, folderURL: imagesFolder) }
        }
        if !ink.isEmpty(page: index) {
            let image = try ExportActivity.shared.drawInForeground(cancellation) {
                ink.image(ofPage: index, scale: inkScale)
            }
            image?.draw(in: CGRect(origin: .zero, size: PageLayout.pageSize))
        }
        for box in textBoxes {
            box.drawInExportContext(ctx)
        }
        for tape in tapes {
            tape.drawInExportContext(ctx)
        }
        for sticky in stickies {
            sticky.drawInExportContext(ctx)
        }
    }

    // MARK: Files

    /// Deletes an export that won't be shared (or has been): the folder made
    /// for it, with everything in it.
    static func discard(_ urls: [URL]) {
        for folder in Set(urls.map { $0.deletingLastPathComponent() })
        where folder.deletingLastPathComponent().lastPathComponent == "Exports" {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Deletes what earlier runs of the app left behind: exports that were
    /// shared, and pieces of ones that never finished. Does nothing after the
    /// first call, so it can't touch an export of this run.
    static func removeLeftovers() { _ = leftoversRemoved }

    private static let leftoversRemoved: Void = {
        let launch = Date()
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            for name in ["Exports", "ExportParts"] {
                let root = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
                let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
                for entry in entries {
                    let created = (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                    if let created, created < launch { try? fm.removeItem(at: entry) }
                }
            }
        }
    }()

    /// A fresh unique temp folder per export without wiping concurrent active share-sheet transfers.
    private static func freshExportFolder() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Prune stale export folders older than 24 hours.
        if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let cutoff = Date().addingTimeInterval(-86400)
            for entry in entries {
                if let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   date < cutoff {
                    try? fm.removeItem(at: entry)
                }
            }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A temp folder for the chunks of one PDF export or merge, outside the
    /// export folders (a folder export shares its whole folder). Chunks left
    /// behind by an export that never finished are removed after a day.
    static func freshPartsFolder() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ExportParts", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let cutoff = Date().addingTimeInterval(-86400)
            for entry in entries {
                if let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   date < cutoff {
                    try? fm.removeItem(at: entry)
                }
            }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// "Untitled", "Untitled 2", … unique within one folder, ignoring case and
    /// Unicode normalization (Macs and most drives treat "Notes" and "notes",
    /// or a precomposed "é" and "e" plus an accent, as the same name, so one
    /// note's PDF would overwrite the other's).
    private static func uniqueName(_ base: String, ext: String?, used: inout Set<String>) -> String {
        func full(_ stem: String) -> String { ext.map { "\(stem).\($0)" } ?? stem }
        func key(_ name: String) -> String {
            name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
        }
        var candidate = full(base)
        var n = 2
        while used.contains(key(candidate)) {
            candidate = full("\(base) \(n)")
            n += 1
        }
        used.insert(key(candidate))
        return candidate
    }

    static func fileName(_ title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        let cleaned = title.precomposedStringWithCanonicalMapping
            .components(separatedBy: illegal).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = cleaned.hasPrefix(".") ? "_" + cleaned.dropFirst() : cleaned
        guard !trimmed.isEmpty else { return "Untitled" }
        // Truncate safely under APFS's 255-byte filename limit (leaving room for extension/suffix).
        var result = ""
        var byteCount = 0
        for ch in trimmed {
            let len = String(ch).utf8.count
            if byteCount + len > 180 { break }
            result.append(ch)
            byteCount += len
        }
        return result.isEmpty ? "Untitled" : result
    }
}
