import UIKit

/// Sits behind the (transparent) canvas, outside PencilKit's own view tree, and
/// covers the visible viewport. It redraws the pages that are on screen for the
/// current scroll offset and zoom, so lines stay crisp at any zoom and memory
/// stays at one screen's worth no matter how many pages the note has.
///
/// For PDF-backed notes, pages mapped to a PDF page render asynchronously via
/// `PDFBackdrop`'s bitmap cache so scrolling stays smooth while staying sharp
/// as you pinch to zoom.
final class PaperBackgroundView: UIView {
    var zoomScale: CGFloat = 1
    /// The canvas's content offset (its bounds origin), in zoomed points.
    var contentOrigin: CGPoint = .zero
    var pageCount: Int = 1
    var style: PaperStyle = .lined
    var paperColor: PaperColor = .white
    var pdfBackdrop: PDFBackdrop?
    var pdfPageMap: [Int?]?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = PaperRenderer.deskColor
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Matches the canvas's scroll position and zoom, then redraws.
    func update(contentOrigin: CGPoint, zoomScale: CGFloat, pageCount: Int,
                style: PaperStyle, paperColor: PaperColor = .white,
                pdfBackdrop: PDFBackdrop? = nil, pdfPageMap: [Int?]? = nil) {
        self.contentOrigin = contentOrigin
        self.zoomScale = zoomScale
        self.pageCount = pageCount
        self.style = style
        self.paperColor = paperColor
        self.pdfBackdrop = pdfBackdrop
        self.pdfPageMap = pdfPageMap
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), zoomScale > 0 else { return }
        let z = zoomScale
        let origin = contentOrigin
        let visibleTop = origin.y / z
        let visibleBottom = (origin.y + bounds.height) / z

        let first = PageLayout.pageIndex(atY: visibleTop - PageLayout.pageStride)
        let last = min(pageCount - 1, PageLayout.pageIndex(atY: visibleBottom))
        guard first <= last else { return }

        let displayScale = z * max(1, traitCollection.displayScale)
        let pageRectLocal = CGRect(origin: .zero, size: PageLayout.pageSize)

        for index in first...last {
            let page = PageLayout.pageRect(index)
            let onScreen = CGRect(x: page.minX * z - origin.x,
                                  y: page.minY * z - origin.y,
                                  width: page.width * z,
                                  height: page.height * z)
            guard onScreen.intersects(rect.insetBy(dx: -4, dy: -4)) else { continue }

            // Soft edge so the page lifts off the desk (no blur: this runs every scroll frame).
            ctx.setFillColor(PaperRenderer.edgeColor.cgColor)
            ctx.fill(onScreen.insetBy(dx: -0.75, dy: -0.75).offsetBy(dx: 0, dy: 0.75))
            ctx.setFillColor(UIColor(white: 0, alpha: 0.04).cgColor)
            ctx.fill(onScreen.insetBy(dx: -1.5, dy: -1.5).offsetBy(dx: 0, dy: 2))

            ctx.saveGState()
            ctx.clip(to: onScreen)
            ctx.translateBy(x: onScreen.minX, y: onScreen.minY)
            ctx.scaleBy(x: z, y: z)

            if let backdrop = pdfBackdrop,
               let map = pdfPageMap, index >= 0, index < map.count,
               let pdfPageIndex = map[index] {
                ctx.setFillColor(paperColor.uiColor.cgColor)
                ctx.fill(pageRectLocal)
                if let image = backdrop.cachedImage(for: pdfPageIndex, scale: displayScale, onReady: { [weak self] in
                    self?.setNeedsDisplay()
                }) {
                    image.draw(in: pageRectLocal)
                } else {
                    // Instant white placeholder while async render finishes (avoids scroll hitch).
                    ctx.setFillColor(UIColor.white.cgColor)
                    ctx.fill(pageRectLocal)
                }
            } else {
                PaperRenderer.drawPaper(in: ctx, style: style, color: paperColor, lineWidth: max(0.6 / z, 1))
            }

            ctx.restoreGState()
        }
    }
}
