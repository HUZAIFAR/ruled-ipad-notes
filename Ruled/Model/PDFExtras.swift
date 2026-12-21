import CoreGraphics
import PDFKit
import UIKit

/// What `CGContext.drawPDFPage` leaves out of a note's PDF: the annotations
/// already in it (highlights, comments, shapes, filled-in form fields). They
/// are drawn by PDFKit, which opens the file a second time, so that only
/// happens for a page that has some. Use one from one thread at a time, and
/// let it go with the document it belongs to (PDFKit keeps what it decodes).
final class PDFExtras {
    private let url: URL
    private var document: PDFDocument?
    private var openFailed = false

    init(url: URL) {
        self.url = url
    }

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
