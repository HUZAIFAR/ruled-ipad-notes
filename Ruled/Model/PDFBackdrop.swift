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
/// crisply under PencilKit ink.
///
/// Memory: a `CGPDFDocument` keeps every image stream it has decoded until it
/// is released, so a scanned or photo PDF grew by ~2 MB per page visited and
/// never shrank while the note was open. The document is therefore reopened
/// every few renders (opening costs 1–4 ms), and dropped together with the
/// bitmap cache on a memory warning or when the app goes to the background.
final class PDFBackdrop {
    let url: URL
    let pageCount: Int

    /// Reopen the document after this many page renders…
    static let reopenEvery = 12
    /// …or when the next page is this far from the last one rendered.
    static let reopenJump = 24

    /// Guarded by `documentLock`; nil until the next render needs it.
    private var document: CGPDFDocument?
    private var rendersSinceOpen = 0
    private var lastRenderedPage = -1
    private let documentLock = NSLock()

    /// Cached rendered bitmaps keyed by "\(pdfPageIndex)@\(scaleBucket)",
    /// limited by bytes (see `PageBitmapCache`).
    let cache = PageBitmapCache<UIImage>()
    private let inFlightLock = NSLock()
    private let renderQueue = DispatchQueue(label: "ruled.pdf.render", qos: .userInitiated)
    private var inFlight = Set<String>()

    init?(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path),
              let doc = CGPDFDocument(url as CFURL),
              doc.isUnlocked,
              doc.numberOfPages > 0 else {
            return nil
        }
        self.document = doc
        self.pageCount = doc.numberOfPages
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didReceiveMemoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Returns a cached bitmap for `pdfPageIndex` at approximately `scale`,
    /// or triggers an async render and returns nil until ready (caller can
    /// fall back to direct vector draw or a lower-res cached image).
    func cachedImage(for pdfPageIndex: Int, scale: CGFloat, onReady: @escaping () -> Void) -> UIImage? {
        guard pdfPageIndex >= 0, pdfPageIndex < pageCount else { return nil }
        // Quantize scale into clean buckets so tiny pinch deltas reuse the cache.
        let bucket: CGFloat
        if scale <= 1.15 { bucket = 1.0 }
        else if scale <= 1.75 { bucket = 1.5 }
        else if scale <= 2.5 { bucket = 2.0 }
        else { bucket = 3.0 }

        let key = "\(pdfPageIndex)@\(bucket)"
        if let exact = cache.object(forKey: key) {
            return exact
        }

        // Kick off async render for the desired bucket if not already running.
        inFlightLock.lock()
        let shouldStart = inFlight.insert(key).inserted
        inFlightLock.unlock()
        if shouldStart {
            renderQueue.async { [weak self] in
                guard let self else { return }
                let image = self.renderImage(for: pdfPageIndex, scale: bucket)
                if let image {
                    let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
                    self.cache.setObject(image, forKey: key, cost: cost)
                }
                self.inFlightLock.lock()
                self.inFlight.remove(key)
                self.inFlightLock.unlock()
                DispatchQueue.main.async(execute: onReady)
            }
        }

        // While the desired bucket renders, return any other cached resolution for instant display.
        for fallback in [1.5, 2.0, 1.0, 3.0] where fallback != bucket {
            if let hit = cache.peek("\(pdfPageIndex)@\(fallback)") {
                return hit
            }
        }
        return nil
    }

    func drawPage(_ pdfPageIndex: Int, in ctx: CGContext, target: CGRect = CGRect(origin: .zero, size: PageLayout.pageSize)) {
        documentLock.lock()
        defer { documentLock.unlock() }
        if rendersSinceOpen >= Self.reopenEvery
            || (lastRenderedPage >= 0 && abs(pdfPageIndex - lastRenderedPage) > Self.reopenJump) {
            document = nil
        }
        if document == nil {
            document = CGPDFDocument(url as CFURL)
            rendersSinceOpen = 0
        }
        rendersSinceOpen += 1
        lastRenderedPage = pdfPageIndex
        guard let page = document?.page(at: pdfPageIndex + 1) else { return }
        Self.draw(page, in: ctx, target: target)
    }

    /// Releases the document (and with it every image it decoded); the next render reopens it.
    func closeDocument() {
        documentLock.lock()
        document = nil
        documentLock.unlock()
    }

    @objc private func didReceiveMemoryWarning() {
        cache.purgeAndShrink()
        renderQueue.async { [weak self] in self?.closeDocument() }
    }

    @objc private func didEnterBackground() {
        // Keep about the pages on screen so coming back doesn't flash white.
        cache.trim(toCost: PageBitmapCache<UIImage>.megabytes(32))
        renderQueue.async { [weak self] in self?.closeDocument() }
    }

    private func renderImage(for pdfPageIndex: Int, scale: CGFloat) -> UIImage? {
        let size = PageLayout.pageSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { rendererCtx in
            let cg = rendererCtx.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            drawPage(pdfPageIndex, in: cg, target: CGRect(origin: .zero, size: size))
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

    /// Draws one 0-based PDF page directly from `url` into a flipped UIKit `CGContext`.
    static func drawDirect(pageIndex: Int, from url: URL, in ctx: CGContext,
                           target: CGRect = CGRect(origin: .zero, size: PageLayout.pageSize)) {
        guard let doc = CGPDFDocument(url as CFURL),
              let page = doc.page(at: pageIndex + 1) else {
            return
        }
        draw(page, in: ctx, target: target)
    }

    /// Draws a `CGPDFPage` aspect-fit and centered into `target`, assuming a flipped
    /// UIKit coordinate system (`(0,0)` top-left, `+y` downward).
    static func draw(_ page: CGPDFPage, in ctx: CGContext, target: CGRect) {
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
        let localRect = CGRect(origin: .zero, size: dest.size)
        let transform = page.getDrawingTransform(boxType, rect: localRect, rotate: 0, preserveAspectRatio: true)
        ctx.concatenate(transform)
        ctx.interpolationQuality = .high
        ctx.drawPDFPage(page)
        ctx.restoreGState()
    }
}
