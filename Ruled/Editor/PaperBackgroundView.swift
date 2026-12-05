import UIKit

/// Sits behind the ink inside the canvas scroll view and always covers exactly
/// the visible viewport. It redraws the pages that are on screen for the current
/// scroll offset and zoom, so lines stay crisp at any zoom and memory stays at
/// one screen's worth no matter how many pages the note has.
final class PaperBackgroundView: UIView {
    var zoomScale: CGFloat = 1
    var pageCount: Int = 1
    var style: PaperStyle = .lined

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = PaperRenderer.deskColor
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Follows the scroll view's visible bounds (its frame origin is the
    /// content offset) and redraws.
    func update(viewport: CGRect, zoomScale: CGFloat, pageCount: Int, style: PaperStyle) {
        self.zoomScale = zoomScale
        self.pageCount = pageCount
        self.style = style
        if frame != viewport { frame = viewport }
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), zoomScale > 0 else { return }
        let z = zoomScale
        let origin = frame.origin
        let visibleTop = origin.y / z
        let visibleBottom = (origin.y + bounds.height) / z

        let first = PageLayout.pageIndex(atY: visibleTop - PageLayout.pageStride)
        let last = min(pageCount - 1, PageLayout.pageIndex(atY: visibleBottom))
        guard first <= last else { return }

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
            PaperRenderer.drawPaper(in: ctx, style: style, lineWidth: max(0.6 / z, 1))
            ctx.restoreGState()
        }
    }
}
