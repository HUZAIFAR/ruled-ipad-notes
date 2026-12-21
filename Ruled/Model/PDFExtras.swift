import CoreGraphics
import PDFKit
import UIKit

/// What drawing a note's PDF needs besides its `CGPDFPage`s. Use one from one
/// thread at a time, and let it go with the document it belongs to.
///
/// - The annotations already in it (highlights, comments, shapes, filled-in
///   form fields), which `CGContext.drawPDFPage` leaves out. PDFKit draws
///   them; it opens the file a second time (and keeps what it decodes), so
///   that only happens for a page that has some.
/// - Whether its pages fill the note page. Pages smaller than the note page
///   (US Letter, A4) used to be drawn at their own size inside a white frame.
///   Notes made then have writing placed over them like that, so it stays that
///   way for them. A PDF imported since is marked, in the file: the mark goes
///   wherever the file does, and other readers and older versions ignore it.
final class PDFExtras {
    private let url: URL
    private var document: PDFDocument?
    private var openFailed = false
    /// Whether the whole file is marked (read when first asked for).
    private lazy var fileFills = Self.isMarked(url)

    init(url: URL) {
        self.url = url
    }

    // MARK: Filling the note page

    /// A comment after the end of the PDF.
    private static let mark = Data("\n%RuledPagesFill\n".utf8)
    /// The same for one page, in its dictionary: a merged note can have pages
    /// of both kinds.
    static let pageMark = "RuledPageFills"

    /// Whether the page is scaled up to fill the note page.
    func fills(_ page: CGPDFPage) -> Bool {
        if fileFills { return true }
        var marked: CGPDFBoolean = 0
        guard let dictionary = page.dictionary,
              CGPDFDictionaryGetBoolean(dictionary, Self.pageMark, &marked) else { return false }
        return marked != 0
    }

    /// Marks a PDF just made for a new note, before anything is written on
    /// it. If it can't be marked, or wouldn't open any more, it is left as it was.
    @discardableResult
    static func markPagesFill(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url), let size = try? handle.seekToEnd() else { return false }
        defer { try? handle.close() }
        let pages = CGPDFDocument(url as CFURL)?.numberOfPages
        do {
            try handle.write(contentsOf: mark)
            if let pages, pages > 0, CGPDFDocument(url as CFURL)?.numberOfPages == pages { return true }
        } catch {}
        try? handle.truncate(atOffset: size)
        return false
    }

    /// Copies a note's PDF to share it, as it was imported.
    static func copyUnmarked(_ url: URL, to destination: URL) throws {
        try FileManager.default.copyItem(at: url, to: destination)
        guard isMarked(destination) else { return }
        let handle = try FileHandle(forUpdating: destination)
        defer { try? handle.close() }
        try handle.truncate(atOffset: handle.seekToEnd() - UInt64(mark.count))
    }

    private static func isMarked(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > UInt64(mark.count),
              (try? handle.seek(toOffset: size - UInt64(mark.count))) != nil else { return false }
        return (try? handle.readToEnd()) == mark
    }

    // MARK: Annotations

    /// Links are left out (viewers show a box around some, but it isn't part
    /// of the page), and so are comment pop-ups, which are closed.
    private static let skipped: Set<String> = ["Link", "Popup"]
    /// Annotation flags: Hidden and NoView.
    private static let hiddenFlags = 1 << 1 | 1 << 5

    /// Draws the page's annotations. `ctx` is in page space, as it is for
    /// `drawPDFPage`.
    func drawAnnotations(of page: CGPDFPage, box: CGPDFBox, in ctx: CGContext) {
        guard Self.hasAnnotations(page), let page = kitPage(page.pageNumber - 1) else { return }
        let box: PDFDisplayBox = box == .cropBox ? .cropBox : .mediaBox
        ctx.saveGState()
        // PDFKit applies the page's rotation and the corner of its box to
        // each annotation itself; `ctx` already has both.
        ctx.concatenate(page.transform(for: box).inverted())
        UIGraphicsPushContext(ctx)
        for annotation in page.annotations {
            let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
            guard flags & Self.hiddenFlags == 0, !Self.skipped.contains(annotation.type ?? "") else { continue }
            ctx.saveGState()
            annotation.draw(with: box, in: ctx)
            ctx.restoreGState()
        }
        UIGraphicsPopContext()
        ctx.restoreGState()
    }

    private func kitPage(_ index: Int) -> PDFPage? {
        if document == nil, !openFailed {
            document = PDFDocument(url: url)
            openFailed = document == nil
        }
        return document?.page(at: index)
    }

    /// Whether the page has annotations that show, without opening the file again.
    private static func hasAnnotations(_ page: CGPDFPage) -> Bool {
        var annotations: CGPDFArrayRef?
        guard let dictionary = page.dictionary,
              CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { return false }
        for i in 0..<CGPDFArrayGetCount(annotations) {
            var annotation: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(annotations, i, &annotation), let annotation else { continue }
            var flags: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(annotation, "F", &flags)
            var subtype: UnsafePointer<CChar>?
            guard flags & hiddenFlags == 0, CGPDFDictionaryGetName(annotation, "Subtype", &subtype), let subtype,
                  !skipped.contains(String(cString: subtype)) else { continue }
            return true
        }
        return false
    }
}
