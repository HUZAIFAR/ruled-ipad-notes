import UIKit

/// Fixed logical layout of a note. All drawing coordinates live in this space,
/// independent of screen size, zoom or rotation, so ink never shifts.
///
/// Pages are stacked vertically on a "desk":
///
///     ┌───────────── canvasWidth ─────────────┐
///     │ sideMargin ┌── pageSize.width ──┐     │
///     │            │      page 0        │     │
///     │            └────────────────────┘     │  pageGap
///     │            ┌────────────────────┐     │
///     │            │      page 1        │     │
enum PageLayout {
    /// A4 proportions at a width that matches the iPad mini's portrait screen,
    /// so one page fills the screen at the default zoom.
    static let pageSize = CGSize(width: 744, height: 1052)
    static let sideMargin: CGFloat = 20
    static let topMargin: CGFloat = 20
    static let pageGap: CGFloat = 20
    static let maxPages = 500

    static var canvasWidth: CGFloat { pageSize.width + sideMargin * 2 }
    static var pageStride: CGFloat { pageSize.height + pageGap }

    static func pageRect(_ index: Int) -> CGRect {
        CGRect(x: sideMargin,
               y: topMargin + CGFloat(index) * pageStride,
               width: pageSize.width,
               height: pageSize.height)
    }

    static func contentHeight(pageCount: Int) -> CGFloat {
        topMargin + CGFloat(max(1, pageCount)) * pageStride
    }

    /// Index of the page whose slot (page plus the gap below it) contains `y`.
    /// A position PencilKit can't place (a stroke with no bounds) counts as the
    /// first page; converting it to an Int would crash.
    static func pageIndex(atY y: CGFloat) -> Int {
        let slot = floor((y - topMargin) / pageStride)
        guard slot.isFinite else { return 0 }
        return Int(min(max(0, slot), CGFloat(Int32.max)))
    }

    /// Smallest page count that still holds every stroke, plus one blank page
    /// after the last page with ink so there is always room to keep writing.
    static func pagesNeeded(for drawingBounds: CGRect) -> Int {
        guard !drawingBounds.isNull, !drawingBounds.isEmpty else { return 1 }
        let lastInkPage = pageIndex(atY: drawingBounds.maxY)
        return min(maxPages, lastInkPage + 2)
    }

    // MARK: Ruling

    static let firstLineY: CGFloat = 104
    static let lineSpacing: CGFloat = 32
    static let bottomPadding: CGFloat = 48
    static let marginLineX: CGFloat = 76
    /// Grid squares: 24 units is about 6.8 mm on an A4 page.
    static let gridSpacing: CGFloat = 24
}

/// Draws the paper. Shared by the on-screen background and the PDF/PNG
/// exporters so what you export is exactly what you see.
enum PaperRenderer {
    static let deskColor = UIColor(red: 0.925, green: 0.929, blue: 0.941, alpha: 1)
    static let paperColor = UIColor.white
    static let ruleColor = UIColor(red: 0.776, green: 0.843, blue: 0.925, alpha: 1)
    static let marginColor = UIColor(red: 0.949, green: 0.690, blue: 0.690, alpha: 1)
    static let gridColor = UIColor(red: 0.765, green: 0.835, blue: 0.925, alpha: 1)
    static let edgeColor = UIColor(white: 0, alpha: 0.10)

    /// Draws one page in page-local coordinates: (0, 0) is the page's top-left
    /// corner and one unit is one `PageLayout` point.
    static func drawPaper(in ctx: CGContext, style: PaperStyle, lineWidth: CGFloat = 1) {
        let size = PageLayout.pageSize
        ctx.setFillColor(paperColor.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))

        switch style {
        case .blank:
            break

        case .lined:
            ctx.setLineWidth(lineWidth)
            ctx.setStrokeColor(ruleColor.cgColor)
            var y = PageLayout.firstLineY
            let lastY = size.height - PageLayout.bottomPadding
            while y <= lastY {
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: size.width, y: y))
                y += PageLayout.lineSpacing
            }
            ctx.strokePath()

            ctx.setStrokeColor(marginColor.cgColor)
            ctx.move(to: CGPoint(x: PageLayout.marginLineX, y: 0))
            ctx.addLine(to: CGPoint(x: PageLayout.marginLineX, y: size.height))
            ctx.strokePath()

        case .grid:
            let step = PageLayout.gridSpacing
            // Centre the grid so the leftover space is split evenly at the edges.
            let startX = (size.width - (size.width / step).rounded(.down) * step) / 2
            let startY = (size.height - (size.height / step).rounded(.down) * step) / 2
            ctx.setLineWidth(lineWidth * 0.8)
            ctx.setStrokeColor(gridColor.cgColor)
            var x = startX == 0 ? step : startX
            while x < size.width {
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y = startY == 0 ? step : startY
            while y < size.height {
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            ctx.strokePath()
        }
    }
}
