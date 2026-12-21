import CoreGraphics
import Foundation
import PDFKit
import UIKit

/// One entry from an imported PDF's built-in table of contents (outline).
struct PDFOutlineEntry: Identifiable, Hashable {
    let id = UUID()
    let title: String
    /// 0-based index inside the original PDF file.
    let pdfPageIndex: Int
    let depth: Int
}

/// Loads and renders pages of a note's imported PDF background.
///
/// Rendering happens aspect-fit inside `PageLayout.pageSize` (744 × 1052),
/// handling PDF crop boxes, transparent backgrounds, and page rotation angles
/// (0°, 90°, 180°, 270°) so lecture slides, US Letter, and A4 PDFs all align
/// crisply under PencilKit ink. (In notes from before `PDFExtras.fills`, pages
/// smaller than that are drawn at their own size.)
///
/// Bitmaps are rendered by `PageRenderQueue` on its lanes; this class only
/// owns the documents. Each lane gets its own `CGPDFDocument` so two pages can
/// render at once without sharing one (CGPDFDocument isn't safe to draw from
/// two threads).
///
/// Memory: a `CGPDFDocument` keeps every image stream it has decoded until it
/// is released, so a scanned or photo PDF grew by ~2 MB per page visited and
/// never shrank while the note was open. Documents are therefore reopened
/// every few renders (opening costs 1–4 ms), and dropped on a memory warning
/// or when the app goes to the background.
final class PDFBackdrop {
    let url: URL
    let pageCount: Int

    /// Reopen a document after this many page renders…
    static let reopenEvery = 12
    /// …or when the next page is this far from the last one it rendered.
    static let reopenJump = 24
    /// Pixels per point of the quick preview shown while the sharp bitmap renders.
    static let previewScale: CGFloat = 0.5
    /// Longest a whole-page render of a heavy page may be expected to take;
    /// heavy pages render at a lower scale (a 5000 pt poster page took 2.9 s
    /// at 2×).
    static let renderTimeBudget: Double = 1.0
    /// Whole-page renders costing more than this many milliseconds per
    /// megapixel mark a page as heavy. At 1× and above ordinary pages cost
    /// 10–50 (photos, dense vector art, fixed costs included) and the
    /// poster page 900–1,500. At the 0.5× preview a page's fixed costs
    /// (decoding a photo) dominate: photo pages cost 120–160 per megapixel
    /// there on an M4, and would pass 300 on an iPad a little over twice as
    /// slow. So a preview is judged as if it had rendered a whole page at 1×
    /// (see `Cost`): the poster page still counts as heavy (~860), photo
    /// pages (~30) don't, even on an iPad several times slower.
    static let heavyCostPerMegapixel: Double = 300

    /// One document per render lane, each used by one thread at a time.
    private final class DocumentHandle {
        let lock = NSLock()
        var document: CGPDFDocument? { didSet { extras = nil } }
        /// Goes with `document`.
        var extras: PDFExtras?
        var rendersSinceOpen = 0
        var lastPage = -1
    }

    /// What a whole-page render of a page cost.
    private struct Cost {
        /// Milliseconds per megapixel.
        let perMegapixel: Double
        /// The time spread over at least a whole page at 1×: more pixels
        /// never render faster, so a page this costs more than
        /// `heavyCostPerMegapixel` is heavy at 1× and above too, whatever
        /// the scale it was measured at.
        let perMegapixelAtOneOrMore: Double
        /// Measured at 1× or more (not from a preview).
        let sharp: Bool
    }

    private let handles = PageRenderQueue.Lane.allCases.map { _ in DocumentHandle() }
    /// The last measured whole-page render cost per page; one measured at 1×
    /// or more is never replaced by a preview's.
    private var costs: [Int: Cost] = [:]
    /// Pages the PDF lists but doesn't have (its page tree counts more
    /// pages than it holds), and whether the file couldn't be opened again
    /// (moved, deleted or damaged since). Both are forgotten when the
    /// documents are closed (memory warning, background), so the next
    /// render tries again; until then nothing is rendered for them, and an
    /// unreadable file isn't reopened for every job (a damaged file took 2 s
    /// per attempt).
    private var missingPages = Set<Int>()
    private var openFailed = false
    private let costLock = NSLock()

    init?(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path),
              let doc = CGPDFDocument(url as CFURL),
              doc.isUnlocked,
              doc.numberOfPages > 0 else {
            return nil
        }
        self.pageCount = doc.numberOfPages
        handles[0].document = doc
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(closeDocuments),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(closeDocuments),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Renders `region` (page-local `PageLayout` points, default the whole
    /// page) of a PDF page at `scale` pixels per point, on the calling thread.
    /// Call it from `lane`'s thread only.
    func renderBitmap(pdfPageIndex: Int, scale: CGFloat,
                      region: CGRect = CGRect(origin: .zero, size: PageLayout.pageSize),
                      lane: PageRenderQueue.Lane) -> CGImage? {
        guard pdfPageIndex >= 0, pdfPageIndex < pageCount, !isUnavailable(pdfPageIndex) else { return nil }
        let handle = handles[lane.rawValue]
        handle.lock.lock()
        defer { handle.lock.unlock() }
        if handle.rendersSinceOpen >= Self.reopenEvery
            || (handle.lastPage >= 0 && abs(pdfPageIndex - handle.lastPage) > Self.reopenJump) {
            handle.document = nil
        }
        if handle.document == nil {
            handle.document = CGPDFDocument(url as CFURL)
            handle.rendersSinceOpen = 0
            if handle.document == nil {
                costLock.lock()
                openFailed = true
                costLock.unlock()
                return nil
            }
        }
        handle.rendersSinceOpen += 1
        handle.lastPage = pdfPageIndex
        guard let page = handle.document?.page(at: pdfPageIndex + 1) else {
            costLock.lock()
            missingPages.insert(pdfPageIndex)
            costLock.unlock()
            return nil
        }
        let extras = handle.extras ?? PDFExtras(url: url)
        handle.extras = extras
        let start = CACurrentMediaTime()
        let image = PageBitmap.render(region: region, scale: scale) { ctx in
            Self.draw(page, in: ctx, target: CGRect(origin: .zero, size: PageLayout.pageSize), extras: extras)
        }
        // Remember what whole pages cost, to spot heavy ones. (Rendering a
        // zoomed-in part of a page costs far more per pixel: every path is
        // still processed and curves are flattened finer.)
        let megapixels = Double(region.width * region.height * scale * scale) / 1_000_000
        if region.size == PageLayout.pageSize, megapixels > 0 {
            let milliseconds = (CACurrentMediaTime() - start) * 1000
            let pageAtOne = Double(PageLayout.pageSize.width * PageLayout.pageSize.height) / 1_000_000
            let cost = Cost(perMegapixel: milliseconds / megapixels,
                            perMegapixelAtOneOrMore: milliseconds / max(megapixels, pageAtOne),
                            sharp: scale >= 1)
            costLock.lock()
            if cost.sharp || costs[pdfPageIndex]?.sharp != true { costs[pdfPageIndex] = cost }
            costLock.unlock()
        }
        return image
    }

    private func cost(of pdfPageIndex: Int) -> Cost? {
        costLock.lock()
        defer { costLock.unlock() }
        return costs[pdfPageIndex]
    }

    /// What a whole-page render of the page cost (see `costs`), in
    /// milliseconds per megapixel, or nil if it hasn't rendered yet.
    func renderCost(of pdfPageIndex: Int) -> Double? {
        cost(of: pdfPageIndex)?.perMegapixel
    }

    /// Whether the page can't be rendered for now: the PDF doesn't have it,
    /// or the file couldn't be opened again (see `missingPages`).
    func isUnavailable(_ pdfPageIndex: Int) -> Bool {
        costLock.lock()
        defer { costLock.unlock() }
        return openFailed || missingPages.contains(pdfPageIndex)
    }

    func isHeavy(_ pdfPageIndex: Int) -> Bool {
        (cost(of: pdfPageIndex)?.perMegapixelAtOneOrMore ?? 0) > Self.heavyCostPerMegapixel
    }

    /// Highest scale (pixels per point) at which a whole-page render of a
    /// heavy page should fit in `renderTimeBudget`; `desired` for other pages.
    /// (Judged from a preview, that is the preview's own cost per
    /// megapixel: on the safe side, as fixed costs make it the highest.)
    func affordableScale(for pdfPageIndex: Int, desired: CGFloat) -> CGFloat {
        guard isHeavy(pdfPageIndex), let cost = renderCost(of: pdfPageIndex) else { return desired }
        let maxMegapixels = Self.renderTimeBudget * 1000 / cost
        let pageArea = Double(PageLayout.pageSize.width * PageLayout.pageSize.height)
        return min(desired, CGFloat((maxMegapixels * 1_000_000 / pageArea).squareRoot()))
    }

    /// Releases the documents (and with them every image they decoded); the
    /// next render reopens them, and tries pages that failed again.
    @objc func closeDocuments() {
        // Off the main thread: a lane in the middle of a render keeps its
        // document until that render finishes.
        let handles = handles
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for handle in handles {
                handle.lock.lock()
                handle.document = nil
                handle.lock.unlock()
            }
            guard let self else { return }
            self.costLock.lock()
            self.missingPages.removeAll()
            self.openFailed = false
            self.costLock.unlock()
        }
    }

    // MARK: Static helpers (thumbnails, export, Live)

    /// Extracts the PDF's built-in Table of Contents / outline entries (if any), cycle-safe.
    static func outlineEntries(of url: URL) -> [PDFOutlineEntry] {
        guard let doc = PDFDocument(url: url), let root = doc.outlineRoot else { return [] }
        var result: [PDFOutlineEntry] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: PDFOutline, depth: Int) {
            guard depth <= 12, visited.insert(ObjectIdentifier(node)).inserted else { return }
            if depth > 0, let label = node.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                let page = node.destination?.page ?? (node.action as? PDFActionGoTo)?.destination.page
                if let page {
                    let idx = doc.index(for: page)
                    if idx != NSNotFound && idx >= 0 {
                        result.append(PDFOutlineEntry(title: label, pdfPageIndex: idx, depth: min(depth - 1, 5)))
                    }
                }
            }
            for i in 0..<node.numberOfChildren {
                if let child = node.child(at: i) {
                    walk(child, depth: depth + 1)
                }
            }
        }
        walk(root, depth: 0)
        return result
    }

    /// Returns the number of pages in the PDF at `url`, or 0 if unreadable/encrypted.
    static func pageCount(of url: URL) -> Int {
        guard let doc = CGPDFDocument(url as CFURL) else { return 0 }
        return doc.isUnlocked ? doc.numberOfPages : 0
    }

    /// Returns whether the PDF at `url` requires a password.
    static func isEncrypted(_ url: URL) -> Bool {
        guard let doc = CGPDFDocument(url as CFURL) else { return false }
        return !doc.isUnlocked
    }

    /// Opens the PDF at `url` once for `body`; nil if it can't be opened or
    /// is locked. For a few pages at a time: a document keeps every image it
    /// decodes until released (use `PageReader` to walk many pages).
    static func withDocument<T>(url: URL, _ body: (CGPDFDocument) throws -> T) rethrows -> T? {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked else { return nil }
        return try body(document)
    }

    /// Hands out the pages of a PDF in turn for one long job (export, a
    /// strip of thumbnails, Live), reopening the document every
    /// `reopenEvery` pages so the images it decoded are let go as it goes.
    /// Exporting the 150-page photo PDF with one document peaked at 540 MB;
    /// reopened every 10 pages, at 159 MB. Use it from one thread at a time.
    final class PageReader {
        let url: URL
        let pageCount: Int
        private let reopenEvery: Int
        private var document: CGPDFDocument? { didSet { extras = PDFExtras(url: url) } }
        /// What goes with `document`, to pass to `PDFBackdrop.draw`.
        private(set) var extras: PDFExtras
        private var pagesSinceOpen = 0

        init?(url: URL, reopenEvery: Int = 10) {
            guard let document = CGPDFDocument(url as CFURL), document.isUnlocked, document.numberOfPages > 0 else {
                return nil
            }
            self.url = url
            self.pageCount = document.numberOfPages
            self.reopenEvery = max(1, reopenEvery)
            self.extras = PDFExtras(url: url)
            self.document = document
        }

        /// The file couldn't be opened again (moved, deleted or damaged
        /// since it was first opened).
        struct Unavailable: Error {}

        /// Set once reopening failed; the reader doesn't try again (a
        /// damaged file took 2 s per attempt).
        private(set) var isUnavailable = false

        /// The 0-based page, or nil if there's no such page (the PDF may
        /// list pages it doesn't have); throws `Unavailable` if the document
        /// had to be opened again and couldn't be.
        func requirePage(at pageIndex: Int) throws -> CGPDFPage? {
            guard pageIndex >= 0, pageIndex < pageCount else { return nil }
            guard !isUnavailable else { throw Unavailable() }
            if pagesSinceOpen >= reopenEvery || document == nil {
                document = nil // release the old one (and its decoded images) first
                document = CGPDFDocument(url as CFURL)
                pagesSinceOpen = 0
                guard let document, document.isUnlocked else {
                    self.document = nil
                    isUnavailable = true
                    throw Unavailable()
                }
            }
            pagesSinceOpen += 1
            return document?.page(at: pageIndex + 1)
        }

        /// The 0-based page, or nil if there's no such page or the document
        /// couldn't be opened again.
        func page(at pageIndex: Int) -> CGPDFPage? {
            (try? requirePage(at: pageIndex)) ?? nil
        }

        /// Draws a 0-based page like `PDFBackdrop.draw(_:in:target:)`; returns
        /// false if there's no such page.
        @discardableResult
        func draw(pageIndex: Int, in ctx: CGContext,
                  target: CGRect = CGRect(origin: .zero, size: PageLayout.pageSize)) -> Bool {
            guard let page = page(at: pageIndex) else { return false }
            PDFBackdrop.draw(page, in: ctx, target: target, extras: extras)
            return true
        }
    }

    /// Draws one 0-based PDF page directly from `url` into a flipped UIKit `CGContext`.
    static func drawDirect(pageIndex: Int, from url: URL, in ctx: CGContext,
                           target: CGRect = CGRect(origin: .zero, size: PageLayout.pageSize)) {
        guard let doc = CGPDFDocument(url as CFURL),
              let page = doc.page(at: pageIndex + 1) else {
            return
        }
        draw(page, in: ctx, target: target, extras: PDFExtras(url: url))
    }

    /// Draws a `CGPDFPage` aspect-fit and centered into `target`, assuming a flipped
    /// UIKit coordinate system (`(0,0)` top-left, `+y` downward). Pass the
    /// `extras` made for the same file, or the page's annotations are missing
    /// and a page that should fill `target` may not.
    static func draw(_ page: CGPDFPage, in ctx: CGContext, target: CGRect, extras: PDFExtras? = nil) {
        var boxType: CGPDFBox = .cropBox
        var box = page.getBoxRect(.cropBox)
        if box.isEmpty || box.isNull {
            boxType = .mediaBox
            box = page.getBoxRect(.mediaBox)
        }
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return }

        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let rotated = rotation == 90 || rotation == 270
        let dispW = rotated ? box.height : box.width
        let dispH = rotated ? box.width : box.height

        let fit = min(target.width / dispW, target.height / dispH)
        let drawW = dispW * fit
        let drawH = dispH * fit
        let dest = CGRect(x: target.minX + (target.width - drawW) / 2,
                          y: target.minY + (target.height - drawH) / 2,
                          width: drawW,
                          height: drawH)

        ctx.saveGState()
        // White page background so transparent PDFs don't show paper lines/desk through them.
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(dest)
        ctx.clip(to: dest)

        // Flip local destination rect to PDF bottom-left coordinates.
        ctx.translateBy(x: dest.minX, y: dest.maxY)
        ctx.scaleBy(x: 1, y: -1)
        var localRect = CGRect(origin: .zero, size: dest.size)
        if fit > 1, extras?.fills(page) == true {
            // `getDrawingTransform` never scales a page up, so that is done here.
            ctx.scaleBy(x: fit, y: fit)
            localRect.size = CGSize(width: dispW, height: dispH)
        }
        let transform = page.getDrawingTransform(boxType, rect: localRect, rotate: 0, preserveAspectRatio: true)
        ctx.concatenate(transform)
        ctx.interpolationQuality = .high
        ctx.drawPDFPage(page)
        extras?.drawAnnotations(of: page, box: boxType, in: ctx)
        ctx.restoreGState()
    }
}
