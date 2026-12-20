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

    /// Renders PDF pages off the main thread, visible pages first.
    let renderQueue = PageRenderQueue()
    /// When each visible page (note page index) came on screen.
    private var visibleSince: [Int: CFTimeInterval] = [:]
    /// When the set of visible pages last changed.
    private var visibleChanged: CFTimeInterval = 0
    private var replanAt: CFTimeInterval = .infinity

    /// A page must stay on screen this long before its sharp bitmap is
    /// rendered, so pages flying past during a fling or a scroll-bar drag
    /// get at most a quick preview.
    static let settleDelay: CFTimeInterval = 0.06
    /// Neighbouring pages are rendered ahead once scrolling has paused this long.
    static let prefetchDelay: CFTimeInterval = 0.15
    /// Scales (pixels per point) a page bitmap can have, sharpest first.
    static let scaleLadder: [CGFloat] = [3, 2.5, 2, 1.75, 1.5, 1.25, 1, 0.75, 0.5]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = PaperRenderer.deskColor
        isUserInteractionEnabled = false
        contentMode = .redraw
        renderQueue.onImageReady = { [weak self] _ in self?.setNeedsDisplay() }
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
        planRenders()
        setNeedsDisplay()
    }

    // MARK: Render planning

    /// Note pages that intersect the viewport.
    private func visiblePages() -> ClosedRange<Int>? {
        guard zoomScale > 0, pageCount > 0, bounds.height > 0 else { return nil }
        let top = contentOrigin.y / zoomScale
        let bottom = (contentOrigin.y + bounds.height) / zoomScale
        var first = PageLayout.pageIndex(atY: top)
        if first < pageCount, PageLayout.pageRect(first).maxY <= top { first += 1 }
        let last = min(pageCount - 1, PageLayout.pageIndex(atY: bottom))
        guard first <= last else { return nil }
        return first...last
    }

    /// Pixels per point the screen needs at the current zoom, as one of the
    /// cached bitmap scales.
    private func pageBucket() -> CGFloat {
        let scale = zoomScale * max(1, traitCollection.displayScale)
        if scale <= 1.15 { return 1.0 }
        if scale <= 1.75 { return 1.5 }
        if scale <= 2.5 { return 2.0 }
        return 3.0
    }

    private static func key(_ pdfPageIndex: Int, _ scale: CGFloat) -> String {
        "\(pdfPageIndex)@\(scale)"
    }

    /// The sharpest cached bitmap of a PDF page no sharper than `scale`, or
    /// failing that the least sharp one above it.
    func bestImage(for pdfPageIndex: Int, scale: CGFloat) -> CGImage? {
        let cache = renderQueue.cache
        if let exact = cache.object(forKey: Self.key(pdfPageIndex, scale)) { return exact }
        for candidate in Self.scaleLadder where candidate < scale {
            if let image = cache.peek(Self.key(pdfPageIndex, candidate)) { return image }
        }
        for candidate in Self.scaleLadder.reversed() where candidate > scale {
            if let image = cache.peek(Self.key(pdfPageIndex, candidate)) { return image }
        }
        return nil
    }

    /// Tells the render queue what the screen needs now: a quick preview of
    /// each visible page that has nothing to show, then sharp bitmaps of the
    /// visible pages nearest the middle of the screen first, then (once
    /// scrolling pauses) the pages just above and below.
    private func planRenders() {
        guard let backdrop = pdfBackdrop, let map = pdfPageMap, let visible = visiblePages() else {
            visibleSince = [:]
            renderQueue.setWanted([])
            return
        }
        let now = CACurrentMediaTime()
        var since: [Int: CFTimeInterval] = [:]
        for page in visible { since[page] = visibleSince[page] ?? now }
        if since.count != visibleSince.count || since.keys.contains(where: { visibleSince[$0] == nil }) {
            visibleChanged = now
        }
        visibleSince = since

        let bucket = pageBucket()
        let centerY = (contentOrigin.y + bounds.height / 2) / zoomScale
        let ordered = visible.sorted {
            abs(PageLayout.pageRect($0).midY - centerY) < abs(PageLayout.pageRect($1).midY - centerY)
        }
        var previews: [PageRenderQueue.Job] = []
        var sharp: [PageRenderQueue.Job] = []
        var prefetch: [PageRenderQueue.Job] = []
        var nextCheck = CFTimeInterval.infinity

        func sharpJob(_ pdfPageIndex: Int) -> PageRenderQueue.Job? {
            let affordable = backdrop.affordableScale(for: pdfPageIndex, desired: bucket)
            let scale = Self.scaleLadder.first { $0 <= affordable } ?? PDFBackdrop.previewScale
            let key = Self.key(pdfPageIndex, scale)
            guard !renderQueue.cache.contains(key) else { return nil }
            return PageRenderQueue.Job(key: key, lane: .full) { [weak backdrop] in
                backdrop?.renderBitmap(pdfPageIndex: pdfPageIndex, scale: scale, lane: .full)
            }
        }

        for page in ordered {
            guard page < map.count, let pdfPageIndex = map[page], let job = sharpJob(pdfPageIndex) else { continue }
            if bestImage(for: pdfPageIndex, scale: bucket) == nil {
                let scale = PDFBackdrop.previewScale
                previews.append(PageRenderQueue.Job(key: Self.key(pdfPageIndex, scale), lane: .preview) { [weak backdrop] in
                    backdrop?.renderBitmap(pdfPageIndex: pdfPageIndex, scale: scale, lane: .preview)
                })
            }
            let shownAt = since[page] ?? now
            if now - shownAt >= Self.settleDelay {
                sharp.append(job)
            } else {
                nextCheck = min(nextCheck, shownAt + Self.settleDelay)
            }
        }
        if now - visibleChanged >= Self.prefetchDelay {
            for page in [visible.upperBound + 1, visible.lowerBound - 1] where page >= 0 && page < min(pageCount, map.count) {
                if let pdfPageIndex = map[page], let job = sharpJob(pdfPageIndex) { prefetch.append(job) }
            }
        } else {
            nextCheck = min(nextCheck, visibleChanged + Self.prefetchDelay)
        }
        renderQueue.setWanted(previews + sharp + prefetch)
        if nextCheck.isFinite { scheduleReplan(at: nextCheck) }
    }

    /// Plans again at `time` (a page passing `settleDelay`, scrolling pausing
    /// for `prefetchDelay`) even if the view isn't scrolled meanwhile.
    private func scheduleReplan(at time: CFTimeInterval) {
        guard time < replanAt - 0.004 else { return }
        replanAt = time
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - CACurrentMediaTime())) { [weak self] in
            guard let self, self.replanAt == time else { return }
            self.replanAt = .infinity
            self.planRenders()
        }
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

        let bucket = pageBucket()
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
                if pdfPageIndex < backdrop.pageCount, let image = bestImage(for: pdfPageIndex, scale: bucket) {
                    UIImage(cgImage: image).draw(in: pageRectLocal)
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
