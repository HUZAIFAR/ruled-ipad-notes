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
    /// None after a page of an imported PDF, though: signing the last page of a
    /// form shouldn't make it longer, and that page came back when deleted.
    static func pagesNeeded(for drawingBounds: CGRect, pdfPageMap: [Int?]? = nil) -> Int {
        guard !drawingBounds.isNull, !drawingBounds.isEmpty else { return 1 }
        let lastInkPage = pageIndex(atY: drawingBounds.maxY)
        if let pdfPageMap, lastInkPage < pdfPageMap.count, pdfPageMap[lastInkPage] != nil {
            return min(maxPages, lastInkPage + 1)
        }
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
    static let dotColor = UIColor(red: 0.620, green: 0.665, blue: 0.735, alpha: 1)
    static let edgeColor = UIColor(white: 0, alpha: 0.10)

    /// Draws one page in page-local coordinates: (0, 0) is the page's top-left
    /// corner and one unit is one `PageLayout` point.
    static func drawPaper(in ctx: CGContext, style: PaperStyle, color: PaperColor = .white, lineWidth: CGFloat = 1) {
        let size = PageLayout.pageSize
        ctx.setFillColor(color.uiColor.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))

        let lineTint: UIColor
        let marginTint: UIColor
        switch color {
        case .white:
            lineTint = ruleColor
            marginTint = marginColor
        case .cream:
            lineTint = UIColor(red: 0.835, green: 0.805, blue: 0.745, alpha: 1)
            marginTint = UIColor(red: 0.895, green: 0.640, blue: 0.600, alpha: 1)
        case .yellow:
            lineTint = UIColor(red: 0.805, green: 0.805, blue: 0.665, alpha: 1)
            marginTint = UIColor(red: 0.880, green: 0.600, blue: 0.560, alpha: 1)
        }

        switch style {
        case .blank:
            break

        case .lined:
            ctx.setLineWidth(lineWidth)
            ctx.setStrokeColor(lineTint.cgColor)
            var y = PageLayout.firstLineY
            let lastY = size.height - PageLayout.bottomPadding
            while y <= lastY {
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: size.width, y: y))
                y += PageLayout.lineSpacing
            }
            ctx.strokePath()

            ctx.setStrokeColor(marginTint.cgColor)
            ctx.move(to: CGPoint(x: PageLayout.marginLineX, y: 0))
            ctx.addLine(to: CGPoint(x: PageLayout.marginLineX, y: size.height))
            ctx.strokePath()

        case .grid:
            let step = PageLayout.gridSpacing
            // Centre the grid so the leftover space is split evenly at the edges.
            let startX = (size.width - (size.width / step).rounded(.down) * step) / 2
            let startY = (size.height - (size.height / step).rounded(.down) * step) / 2
            ctx.setLineWidth(lineWidth * 0.8)
            ctx.setStrokeColor((color == .white ? gridColor : lineTint).cgColor)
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

        case .dotted:
            let step = PageLayout.gridSpacing
            let startX = (size.width - (size.width / step).rounded(.down) * step) / 2
            let startY = (size.height - (size.height / step).rounded(.down) * step) / 2
            let radius = max(1.1, lineWidth * 1.15)
            ctx.setFillColor((color == .white ? dotColor : lineTint).cgColor)
            var y = startY == 0 ? step : startY
            while y < size.height {
                var x = startX == 0 ? step : startX
                while x < size.width {
                    ctx.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                    x += step
                }
                y += step
            }

        case .cornell:
            let headerY: CGFloat = 104
            let summaryY: CGFloat = size.height - 176
            let cueX: CGFloat = 216

            // Ruled lines inside the notes body (right of cue column, above summary).
            ctx.setLineWidth(lineWidth)
            ctx.setStrokeColor(lineTint.cgColor)
            var y = headerY + PageLayout.lineSpacing
            while y <= summaryY - 12 {
                ctx.move(to: CGPoint(x: cueX, y: y))
                ctx.addLine(to: CGPoint(x: size.width, y: y))
                y += PageLayout.lineSpacing
            }
            ctx.strokePath()

            // Light lines in summary box.
            ctx.setStrokeColor(lineTint.withAlphaComponent(0.6).cgColor)
            var sy = summaryY + PageLayout.lineSpacing
            while sy <= size.height - 24 {
                ctx.move(to: CGPoint(x: 24, y: sy))
                ctx.addLine(to: CGPoint(x: size.width - 24, y: sy))
                sy += PageLayout.lineSpacing
            }
            ctx.strokePath()

            // Cornell divider lines.
            ctx.setLineWidth(max(1.4, lineWidth * 1.4))
            ctx.setStrokeColor(marginTint.cgColor)
            ctx.move(to: CGPoint(x: 0, y: headerY))
            ctx.addLine(to: CGPoint(x: size.width, y: headerY))
            ctx.move(to: CGPoint(x: 0, y: summaryY))
            ctx.addLine(to: CGPoint(x: size.width, y: summaryY))
            ctx.move(to: CGPoint(x: cueX, y: headerY))
            ctx.addLine(to: CGPoint(x: cueX, y: summaryY))
            ctx.strokePath()

            // Subtle section labels.
            UIGraphicsPushContext(ctx)
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: UIColor(white: 0.48, alpha: 0.7),
            ]
            ("CUES / QUESTIONS" as NSString).draw(at: CGPoint(x: 20, y: headerY + 8), withAttributes: labelAttrs)
            ("NOTES" as NSString).draw(at: CGPoint(x: cueX + 16, y: headerY + 8), withAttributes: labelAttrs)
            ("SUMMARY" as NSString).draw(at: CGPoint(x: 20, y: summaryY + 8), withAttributes: labelAttrs)
            UIGraphicsPopContext()
        }
    }
}
