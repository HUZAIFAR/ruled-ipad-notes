import QuartzCore
import UIKit

/// Sits behind the (transparent) canvas, outside PencilKit's own view tree, and
/// covers the visible viewport.
///
/// Each visible page is a few Core Animation layers showing a cached bitmap —
/// a rendered PDF page, or the paper pattern drawn once by `PaperRenderer` and
/// shared by every paper page — moved to follow the canvas's scroll offset and
/// zoom. Nothing is drawn per frame: scrolling costs the main thread a few
/// layer-frame changes and the GPU composites the pages. (Redrawing the whole
/// screen on the CPU every scroll frame took 30–40 ms a frame on PDFs.)
///
/// Bitmaps render off the main thread through `PageRenderQueue`, the pages
/// nearest the middle of the screen first.
final class PaperBackgroundView: UIView {
    private(set) var zoomScale: CGFloat = 1
    /// The canvas's content offset (its bounds origin), in zoomed points.
    private(set) var contentOrigin: CGPoint = .zero
    private(set) var pageCount: Int = 1
    private(set) var style: PaperStyle = .lined
    private(set) var paperColor: PaperColor = .white
    private(set) var pdfBackdrop: PDFBackdrop?
    private(set) var pdfPageMap: [Int?]?

    /// Renders page bitmaps off the main thread, visible pages first.
    let renderQueue = PageRenderQueue()
    /// How many times a page layer was given a different bitmap (for measuring).
    private(set) var contentChanges = 0

    /// Layers of the pages on screen, by note page index, and spare ones.
    private var slots: [Int: PageSlot] = [:]
    private var spareSlots: [PageSlot] = []

    /// When each visible page (note page index) came on screen.
    private var visibleSince: [Int: CFTimeInterval] = [:]
    /// When the set of visible pages last changed.
    private var visibleChanged: CFTimeInterval = 0
    private var replanAt: CFTimeInterval = .infinity
    /// What the last render plan was made for; planning again is only needed
    /// when this changes, a bitmap arrives, or a settle delay passes.
    private var planSignature: [AnyHashable] = []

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
        renderQueue.onImageReady = { [weak self] _ in
            guard let self else { return }
            self.planSignature = []
            self.layoutPages()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Matches the canvas's scroll position and zoom.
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
        layoutPages()
    }

    // MARK: Page layers

    /// What a page shows.
    private enum PageContent: Equatable {
        /// A PDF page (0-based index in the PDF).
        case pdf(Int)
        /// The note's paper.
        case paper
    }

    private func content(ofPage page: Int) -> PageContent {
        if let map = pdfPageMap, page >= 0, page < map.count, let pdfPageIndex = map[page], pdfBackdrop != nil {
            return .pdf(pdfPageIndex)
        }
        return .paper
    }

    /// Positions a layer set over each visible page and gives it the best
    /// bitmap there is. Cheap enough for every scroll frame: frames change,
    /// bitmaps only when a page comes on screen or a sharper one is ready.
    private func layoutPages() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let visible = visiblePages()
        for (page, slot) in slots where visible?.contains(page) != true {
            slot.clear()
            spareSlots.append(slot)
            slots[page] = nil
        }
        guard let visible else {
            planRenders(visible: nil)
            return
        }

        let z = zoomScale
        let bucket = pageBucket()
        var paper: CGImage??
        for page in visible {
            let slot: PageSlot
            if let existing = slots[page] {
                slot = existing
            } else {
                slot = spareSlots.popLast() ?? PageSlot(in: layer)
                slots[page] = slot
            }
            let rect = PageLayout.pageRect(page)
            slot.place(CGRect(x: rect.minX * z - contentOrigin.x,
                              y: rect.minY * z - contentOrigin.y,
                              width: rect.width * z,
                              height: rect.height * z))
            let changed: Bool
            switch content(ofPage: page) {
            case .pdf(let pdfPageIndex):
                // White until the page has rendered (PDF pages are white under transparent areas).
                changed = slot.show(bestImage(for: pdfPageIndex, scale: bucket), background: UIColor.white.cgColor)
            case .paper:
                if paper == nil { paper = .some(paperImage(scale: bucket)) }
                changed = slot.show(paper ?? nil, background: paperColor.uiColor.cgColor)
            }
            if changed { contentChanges += 1 }
        }
        planRenders(visible: visible)
    }

    /// Layers for one page: two translucent edges peeking out below and to
    /// the sides (the page's soft lift off the desk) and the page itself.
    private final class PageSlot {
        private let far = CALayer()
        private let near = CALayer()
        private let page = CALayer()
        private var image: CGImage?
        private var background: CGColor?

        private static let noActions: [String: CAAction] = [
            "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "contents": NSNull(),
            "hidden": NSNull(), "backgroundColor": NSNull(), "sublayers": NSNull(),
        ]

        init(in parent: CALayer) {
            // Same look as the old full-rect fills behind the page, drawn as
            // borders: only the part outside the opaque page ever showed.
            far.borderColor = UIColor(white: 0, alpha: 0.04).cgColor
            far.borderWidth = 3.5
            near.borderColor = PaperRenderer.edgeColor.cgColor
            near.borderWidth = 1.5
            page.contentsGravity = .resize
            for layer in [far, near, page] {
                layer.actions = Self.noActions
                parent.addSublayer(layer)
            }
        }

        func place(_ onScreen: CGRect) {
            setHidden(false)
            if page.frame != onScreen {
                page.frame = onScreen
                near.frame = onScreen.insetBy(dx: -0.75, dy: -0.75).offsetBy(dx: 0, dy: 0.75)
                far.frame = onScreen.insetBy(dx: -1.5, dy: -1.5).offsetBy(dx: 0, dy: 2)
            }
        }

        /// Shows `image` (or just `background` while there is none); returns
        /// whether the bitmap changed.
        @discardableResult
        func show(_ image: CGImage?, background: CGColor) -> Bool {
            if self.background == nil || self.background != background {
                self.background = background
                page.backgroundColor = background
            }
            guard image !== self.image else { return false }
            self.image = image
            page.contents = image
            return true
        }

        /// Hides the layers and lets go of the bitmap, so cache purges free it.
        func clear() {
            setHidden(true)
            image = nil
            page.contents = nil
        }

        private func setHidden(_ hidden: Bool) {
            guard page.isHidden != hidden else { return }
            far.isHidden = hidden
            near.isHidden = hidden
            page.isHidden = hidden
        }
    }

    // MARK: Bitmaps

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

    /// Lines get thicker when zoomed far out so they don't vanish (same rule
    /// as always), in steps of a tenth so pinching doesn't re-render endlessly.
    private func paperLineWidth() -> CGFloat {
        (max(0.6 / max(zoomScale, 0.01), 1) * 10).rounded() / 10
    }

    private func paperKey(scale: CGFloat) -> String {
        "paper:\(style.rawValue):\(paperColor.rawValue):\(scale):\(paperLineWidth())"
    }

    /// The last paper bitmap shown, kept while a sharper one renders.
    private var lastPaper: (style: PaperStyle, color: PaperColor, image: CGImage)?

    /// The paper bitmap for the current style, colour and zoom, shared by
    /// every paper page. Plain paper needs none (the layer's colour is the
    /// paper). The first one renders right away so a note never opens blank;
    /// later ones (after zooming) render off the main thread meanwhile
    /// showing the previous one.
    private func paperImage(scale: CGFloat) -> CGImage? {
        guard style != .blank else { return nil }
        let key = paperKey(scale: scale)
        if let image = renderQueue.cache.object(forKey: key) {
            lastPaper = (style, paperColor, image)
            return image
        }
        if let last = lastPaper, last.style == style, last.color == paperColor {
            return last.image
        }
        guard let image = Self.renderPaper(style: style, color: paperColor, scale: scale, lineWidth: paperLineWidth()) else {
            return nil
        }
        renderQueue.cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        lastPaper = (style, paperColor, image)
        return image
    }

    private static func renderPaper(style: PaperStyle, color: PaperColor, scale: CGFloat, lineWidth: CGFloat) -> CGImage? {
        PageBitmap.render(region: CGRect(origin: .zero, size: PageLayout.pageSize), scale: scale,
                          background: color.uiColor) { ctx in
            PaperRenderer.drawPaper(in: ctx, style: style, color: color, lineWidth: lineWidth)
        }
    }

    // MARK: Render planning

    /// Tells the render queue what the screen needs now: the paper bitmap for
    /// this zoom, a quick preview of each visible PDF page that has nothing
    /// to show, then sharp bitmaps of the visible pages nearest the middle of
    /// the screen first, then (once scrolling pauses) the pages just above
    /// and below.
    private func planRenders(visible: ClosedRange<Int>?) {
        let bucket = pageBucket()
        let contents = visible.map { range in range.map { content(ofPage: $0) } } ?? []
        let signature: [AnyHashable] = [visible?.lowerBound ?? -1, visible?.upperBound ?? -1, bucket,
                                        style, paperColor, paperLineWidth(), pdfBackdrop.map(ObjectIdentifier.init),
                                        contents.map { content -> Int in
                                            if case .pdf(let index) = content { return index }
                                            return -1
                                        }]
        guard signature != planSignature else { return }
        planSignature = signature

        guard let visible else {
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

        var paperJobs: [PageRenderQueue.Job] = []
        var previews: [PageRenderQueue.Job] = []
        var sharp: [PageRenderQueue.Job] = []
        var prefetch: [PageRenderQueue.Job] = []
        var nextCheck = CFTimeInterval.infinity

        if style != .blank, contents.contains(.paper) {
            let key = paperKey(scale: bucket)
            if !renderQueue.cache.contains(key) {
                let (style, color, lineWidth) = (style, paperColor, paperLineWidth())
                paperJobs.append(PageRenderQueue.Job(key: key, lane: .preview) {
                    Self.renderPaper(style: style, color: color, scale: bucket, lineWidth: lineWidth)
                })
            }
        }

        if let backdrop = pdfBackdrop {
            func sharpJob(_ pdfPageIndex: Int) -> PageRenderQueue.Job? {
                guard pdfPageIndex >= 0, pdfPageIndex < backdrop.pageCount else { return nil }
                let affordable = backdrop.affordableScale(for: pdfPageIndex, desired: bucket)
                let scale = Self.scaleLadder.first { $0 <= affordable } ?? PDFBackdrop.previewScale
                let key = Self.key(pdfPageIndex, scale)
                guard !renderQueue.cache.contains(key) else { return nil }
                return PageRenderQueue.Job(key: key, lane: .full) { [weak backdrop] in
                    backdrop?.renderBitmap(pdfPageIndex: pdfPageIndex, scale: scale, lane: .full)
                }
            }

            let centerY = (contentOrigin.y + bounds.height / 2) / zoomScale
            let ordered = visible.sorted {
                abs(PageLayout.pageRect($0).midY - centerY) < abs(PageLayout.pageRect($1).midY - centerY)
            }
            for page in ordered {
                guard case .pdf(let pdfPageIndex) = content(ofPage: page), let job = sharpJob(pdfPageIndex) else { continue }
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
                for page in [visible.upperBound + 1, visible.lowerBound - 1] where page >= 0 && page < pageCount {
                    if case .pdf(let pdfPageIndex) = content(ofPage: page), let job = sharpJob(pdfPageIndex) {
                        prefetch.append(job)
                    }
                }
            } else {
                nextCheck = min(nextCheck, visibleChanged + Self.prefetchDelay)
            }
        }
        renderQueue.setWanted(paperJobs + previews + sharp + prefetch)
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
            self.planSignature = []
            self.planRenders(visible: self.visiblePages())
        }
    }
}
