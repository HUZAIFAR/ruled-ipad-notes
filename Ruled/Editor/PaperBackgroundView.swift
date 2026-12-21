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
///
/// Sharpness: a page bitmap is rendered at most at about the pixel density
/// the screen needs at the fitted zoom (2× on an iPad in portrait, 3× at
/// most), so a zoomed-in screen doesn't cost 27 MB per page. Zoomed in beyond
/// that, once the view stops moving, a *detail* bitmap of just the visible
/// part of each page (plus a margin) is rendered at the density the screen
/// needs and laid over the page, so text stays crisp up to 5× zoom.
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

    /// When the scroll offset, zoom or viewport size last changed.
    private var lastMotion: CFTimeInterval = 0
    private var lastViewportSize: CGSize = .zero
    /// The detail bitmap wanted for each visible page (note page index).
    private var detailWanted: [Int: DetailSpec] = [:]
    /// Detail bitmaps were let go (memory warning, background; see
    /// `dropDetail`): none are planned until the view moves, the app comes
    /// back to the foreground or `detailRecovery` passes.
    private var detailHeld = false
    private var inBackground = false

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
    /// Detail bitmaps render once the view has been still this long.
    static let detailDelay: CFTimeInterval = 0.1
    /// Detail bitmaps come back this long after the last memory warning.
    static let detailRecovery: CFTimeInterval = 8
    /// Heavy pages first render at a scale that takes about a second; once
    /// the view has been still this long and nothing else waits, they render
    /// as sharp as other pages (which can take several seconds).
    static let heavyDelay: CFTimeInterval = 0.5
    /// Scales (pixels per point) a page bitmap can have, sharpest first.
    static let scaleLadder: [CGFloat] = [3, 2.5, 2, 1.75, 1.5, 1.25, 1, 0.75, 0.5]
    /// Scales the whole-page bitmap is rendered at for the current zoom.
    static let baseLadder: [CGFloat] = [1, 1.5, 2, 2.5, 3]
    /// Scales detail bitmaps are rendered at (each a multiple of 0.25 so a
    /// region on an 8-point grid is a whole number of pixels), about 10%
    /// apart: just past a step the part of a page on screen alone is up to
    /// 1.27 screens of pixels at the next one (1.56 with steps 25% apart),
    /// which leaves room for a margin within `detailScreens`.
    static let detailLadder: [CGFloat] = [2, 2.25, 2.5, 2.75, 3, 3.25, 3.5, 3.75, 4, 4.5, 5, 5.5, 6, 6.5, 7, 7.5,
                                          8, 9, 10, 11, 12, 13, 14, 15, 16]
    /// Most pixels a detail bitmap may have, in screens (a screen's worth is
    /// 22 MB on a 13-inch iPad, 13 MB on an iPad mini). It was 2.5: 57 MB
    /// per visible page on a 13-inch iPad. At 1.5 the margin left for pans
    /// was 4–7% of a screen, and 24–28 of 48 small pans (4–12% of a
    /// screen) rendered the detail again, ~300 ms each for a dense page on
    /// an M4; at 2 none did.
    static let detailScreens: CGFloat = 2
    /// Cache keys of detail bitmaps start with this.
    private static let detailPrefix = "detail:"
    /// A bitmap may be stretched this much before a sharper one is needed.
    static let magnificationTolerance: CGFloat = 1.1
    /// The sharpest whole-page bitmap: 3× (27 MB a page), 2.5× on iPads with
    /// less than 6 GB of memory.
    static let maxBaseScale: CGFloat = ProcessInfo.processInfo.physicalMemory < 6 << 30 ? 2.5 : 3

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = PaperRenderer.deskColor
        isUserInteractionEnabled = false
        // Page layers run past the viewport (a zoomed-in page is several
        // screens tall); without clipping they would cover the toolbar.
        clipsToBounds = true
        renderQueue.onImageReady = { [weak self] key in
            guard let self else { return }
            if self.detailHeld, key.hasPrefix(Self.detailPrefix) {
                // Was rendering when detail bitmaps were let go.
                self.renderQueue.cache.removeObject(forKey: key)
            }
            self.planSignature = []
            self.layoutPages()
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didReceiveMemoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(willEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        // Bitmap scales depend on the screen's (the view may be laid out
        // before it is in a window, or move to another screen).
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: PaperBackgroundView, _) in
            view.layoutPages()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func didReceiveMemoryWarning() {
        dropDetail()
        // Zoomed in, the page is blurred until then, and writing doesn't move
        // the view: bring detail back once warnings have stopped.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.detailRecovery) { [weak self] in
            guard let self, self.detailHeld, !self.inBackground,
                  CACurrentMediaTime() - self.renderQueue.lastMemoryWarning > Self.detailRecovery - 0.5 else { return }
            self.detailHeld = false
            self.planSignature = []
            self.layoutPages()
        }
    }

    @objc private func didEnterBackground() {
        inBackground = true
        dropDetail()
    }

    @objc private func willEnterForeground() {
        inBackground = false
        detailHeld = false
        planSignature = []
        layoutPages()
    }

    /// Lets every detail bitmap go: they are the biggest bitmaps there are,
    /// pinned while shown, and the page bitmaps under them still show the
    /// page (a little blurred). They render again once the view moves or
    /// the app is back in the foreground; rendering them again at once
    /// after a memory warning would only take back what it freed.
    private func dropDetail() {
        detailHeld = true
        for slot in slots.values { slot.clearDetail() }
        detailWanted = [:]
        renderQueue.cache.removeObjects { $0.hasPrefix(Self.detailPrefix) }
        planSignature = []
        layoutPages()
    }

    /// Matches the canvas's scroll position and zoom.
    func update(contentOrigin: CGPoint, zoomScale: CGFloat, pageCount: Int,
                style: PaperStyle, paperColor: PaperColor = .white,
                pdfBackdrop: PDFBackdrop? = nil, pdfPageMap: [Int?]? = nil) {
        if contentOrigin != self.contentOrigin || zoomScale != self.zoomScale || bounds.size != lastViewportSize {
            lastMotion = CACurrentMediaTime()
            lastViewportSize = bounds.size
            if !inBackground { detailHeld = false }
        }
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

    /// Whether a page should show a PDF page that can't be had: the PDF file is
    /// gone or damaged, or doesn't have that page.
    private func isMissing(page: Int) -> Bool {
        guard let map = pdfPageMap, page >= 0, page < map.count, let pdfPageIndex = map[page] else { return false }
        guard let pdfBackdrop else { return true }
        return pdfPageIndex < 0 || pdfPageIndex >= pdfBackdrop.pageCount || pdfBackdrop.isUnavailable(pdfPageIndex)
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
            pinShownBitmaps()
            return
        }

        let z = zoomScale
        let bucket = baseScale()
        let detailOn = !detailHeld && detailScale(base: bucket) != nil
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
                var entry = bestEntry(for: pdfPageIndex, scale: bucket)
                if entry == nil, let key = slot.imageKey, key.hasPrefix("\(pdfPageIndex)@"), let current = slot.image {
                    // The cache was emptied (memory warning, background) but the
                    // page still shows this bitmap: put it back, don't render again.
                    renderQueue.cache.setObject(current, forKey: key, cost: current.bytesPerRow * current.height)
                    entry = (current, key)
                }
                // White until the page has rendered (PDF pages are white under transparent areas).
                changed = slot.show(entry?.image, key: entry?.key, background: UIColor.white.cgColor)
            case .paper:
                if paper == nil { paper = .some(paperImage(scale: paperScale())) }
                changed = slot.show(paper ?? nil, key: nil, background: paperColor.uiColor.cgColor)
            }
            if changed { contentChanges += 1 }
            slot.showMissing(isMissing(page: page), zoomScale: z, screenScale: screenScale)
        }
        planRenders(visible: visible)

        // Detail after planning, so a plan that picks a detail bitmap already
        // in the cache shows it at once.
        var replaced: [String] = []
        for page in visible {
            guard let slot = slots[page] else { continue }
            if detailOn {
                if let shown = slot.detailSpec, shown.source != detailSource(of: content(ofPage: page)) {
                    replaced.append(shown.key)
                    slot.clearDetail()
                }
                // Keep showing an older detail bitmap until the wanted one is ready.
                if let want = detailWanted[page], want.key != slot.detailSpec?.key,
                   let image = renderQueue.cache.object(forKey: want.key) {
                    if let old = slot.detailSpec?.key { replaced.append(old) }
                    slot.showDetail(image, spec: want)
                    contentChanges += 1
                }
                slot.placeDetail(zoomScale: z)
            } else {
                slot.clearDetail()
            }
        }
        // A replaced detail bitmap goes at once rather than waiting in the
        // cache (up to two screens of pixels), unless another page shows it.
        if !replaced.isEmpty {
            let shown = Set(slots.values.compactMap { $0.detailSpec?.key })
            for key in replaced where !shown.contains(key) { renderQueue.cache.removeObject(forKey: key) }
        }
        pinShownBitmaps()
    }

    private var pinnedKeys: Set<String> = []

    /// Keeps the bitmaps on screen in the cache (see `PageBitmapCache`).
    private func pinShownBitmaps() {
        var keys = Set<String>()
        for slot in slots.values {
            if let key = slot.imageKey { keys.insert(key) }
            if let key = slot.detailSpec?.key { keys.insert(key) }
        }
        if slots.keys.contains(where: { content(ofPage: $0) == .paper }) {
            if let paper = lastPaper { keys.insert(paper.key) }
        } else {
            lastPaper = nil // the cache alone decides whether to keep it
        }
        guard keys != pinnedKeys else { return }
        pinnedKeys = keys
        renderQueue.cache.setPinned(keys)
    }

    /// Layers for one page: two translucent edges peeking out below and to
    /// the sides (the page's soft lift off the desk) and the page itself.
    private final class PageSlot {
        private let far = CALayer()
        private let near = CALayer()
        private let page = CALayer()
        /// Sharp bitmap of part of the page, over `page` (zoomed in only).
        private let detail = CALayer()
        private(set) var image: CGImage?
        /// Cache key of `image` (PDF pages only).
        private(set) var imageKey: String?
        private var background: CGColor?
        private(set) var detailSpec: DetailSpec?
        /// Says that the page's PDF can't be shown (see `showMissing`).
        private var missing: CATextLayer?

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
            detail.actions = Self.noActions
            detail.contentsGravity = .resize
            detail.isHidden = true
            page.addSublayer(detail)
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
        func show(_ image: CGImage?, key: String?, background: CGColor) -> Bool {
            if self.background == nil || self.background != background {
                self.background = background
                page.backgroundColor = background
            }
            imageKey = key
            guard image !== self.image else { return false }
            self.image = image
            page.contents = image
            return true
        }

        /// Shows or hides a line of text saying the PDF page can't be opened,
        /// so a blank page isn't taken for lost work. It scales with the page.
        func showMissing(_ show: Bool, zoomScale z: CGFloat, screenScale: CGFloat) {
            guard show else {
                missing?.removeFromSuperlayer()
                missing = nil
                return
            }
            let text = missing ?? CATextLayer()
            if missing == nil {
                text.actions = PageSlot.noActions.merging(["transform": NSNull(), "contentsScale": NSNull()]) { a, _ in a }
                text.string = "This page of the PDF can’t be opened.\nYour writing on it is safe."
                text.font = UIFont.systemFont(ofSize: 24, weight: .medium)
                text.fontSize = 24
                text.foregroundColor = UIColor(white: 0.45, alpha: 1).cgColor
                text.alignmentMode = .center
                text.isWrapped = true
                text.bounds = CGRect(x: 0, y: 0, width: PageLayout.pageSize.width - 80, height: 64)
                page.addSublayer(text)
                missing = text
            }
            text.contentsScale = min(4, max(1, (z * screenScale).rounded(.up)))
            text.setAffineTransform(CGAffineTransform(scaleX: z, y: z))
            text.position = CGPoint(x: page.bounds.midX, y: page.bounds.height * 0.12)
        }

        func showDetail(_ image: CGImage, spec: DetailSpec) {
            detailSpec = spec
            detail.contents = image
            detail.isHidden = false
        }

        /// Places the detail bitmap over its part of the page for this zoom.
        func placeDetail(zoomScale z: CGFloat) {
            guard let region = detailSpec?.region else { return }
            let frame = CGRect(x: region.minX * z, y: region.minY * z, width: region.width * z, height: region.height * z)
            if detail.frame != frame { detail.frame = frame }
        }

        func clearDetail() {
            guard detailSpec != nil else { return }
            detailSpec = nil
            detail.contents = nil
            detail.isHidden = true
        }

        /// Hides the layers and lets go of the bitmaps, so cache purges free them.
        func clear() {
            setHidden(true)
            image = nil
            imageKey = nil
            page.contents = nil
            clearDetail()
            showMissing(false, zoomScale: 1, screenScale: 1)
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

    private var screenScale: CGFloat { max(1, traitCollection.displayScale) }

    /// Scale of the whole-page bitmaps for the current zoom: the pixels per
    /// point the screen needs (allowing `magnificationTolerance`), but never
    /// more than it needs at the fitted zoom, nor `maxBaseScale`.
    private func baseScale() -> CGFloat {
        func step(_ needed: CGFloat) -> CGFloat {
            Self.baseLadder.first { $0 * Self.magnificationTolerance >= needed } ?? Self.baseLadder.last!
        }
        let fit = bounds.width / PageLayout.canvasWidth
        let cap = min(step(fit * screenScale), Self.maxBaseScale)
        return min(step(zoomScale * screenScale), cap)
    }

    /// Scale of the paper bitmap: exactly the pixels per point the screen
    /// needs, up to what it needs at the fitted zoom or `baseScale`, whichever
    /// is more, and `maxBaseScale` (detail bitmaps take over a little above
    /// `baseScale`). Paper takes milliseconds to
    /// draw, and a bitmap from `baseLadder` was stretched up to 10%, which
    /// blurred the rules at the fitted zoom (2× for the 2.13 an 11-inch
    /// iPad Pro needs in portrait). A new one is only rendered once the
    /// view is still (see `planRenders`), not for every frame of a pinch.
    private func paperScale() -> CGFloat {
        let fit = bounds.width / PageLayout.canvasWidth
        return min(zoomScale * screenScale, max(fit * screenScale, baseScale()), Self.maxBaseScale)
    }

    /// Scale for detail bitmaps, or nil while the page bitmaps are sharp enough.
    private func detailScale(base: CGFloat) -> CGFloat? {
        let needed = zoomScale * screenScale
        guard needed > base * Self.magnificationTolerance else { return nil }
        return Self.detailLadder.first { $0 >= needed } ?? Self.detailLadder.last!
    }

    /// A detail bitmap: `region` of a page (page-local points) at `scale`.
    struct DetailSpec: Equatable {
        let key: String
        /// What it shows (see `detailSource(of:)`).
        let source: String
        let region: CGRect
        let scale: CGFloat
    }

    /// Identifies what a page's detail bitmap shows, so one made for other
    /// content (pages inserted or moved, paper style changed) is never reused.
    private func detailSource(of content: PageContent) -> String {
        switch content {
        case .pdf(let pdfPageIndex): return "pdf:\(pdfPageIndex)"
        case .paper: return "paper:\(style.rawValue):\(paperColor.rawValue):\(paperLineWidth())"
        }
    }

    /// The part of a page on screen, in page-local points.
    private func visibleRegion(ofPage page: Int) -> CGRect {
        let z = zoomScale
        let viewport = CGRect(x: contentOrigin.x / z, y: contentOrigin.y / z,
                              width: bounds.width / z, height: bounds.height / z)
        let rect = PageLayout.pageRect(page)
        return viewport.intersection(rect).offsetBy(dx: -rect.minX, dy: -rect.minY)
    }

    /// The region of a page to render in detail: what is on screen plus as
    /// much margin as fits in `detailScreens` (up to a quarter screen each
    /// way, so short pans stay sharp), on an 8-point grid. (A region in use
    /// is kept while it covers the screen; see `planRenders`.)
    private func detailRegion(ofPage page: Int, scale: CGFloat) -> CGRect? {
        let visible = visibleRegion(ofPage: page)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        let pageBounds = CGRect(origin: .zero, size: PageLayout.pageSize)
        let screen = CGSize(width: bounds.width / zoomScale, height: bounds.height / zoomScale)
        let maxPixels = bounds.width * bounds.height * screenScale * screenScale * Self.detailScreens
        let grid: CGFloat = 8
        var region = visible
        for margin in stride(from: 0.25, through: 0, by: -0.01) as StrideThrough<CGFloat> {
            let grown = visible.insetBy(dx: -screen.width * margin, dy: -screen.height * margin)
            let snapped = CGRect(x: (grown.minX / grid).rounded(.down) * grid,
                                 y: (grown.minY / grid).rounded(.down) * grid,
                                 width: 0, height: 0)
            region = CGRect(x: snapped.minX, y: snapped.minY,
                            width: (grown.maxX / grid).rounded(.up) * grid - snapped.minX,
                            height: (grown.maxY / grid).rounded(.up) * grid - snapped.minY)
                .intersection(pageBounds)
            if region.width * region.height * scale * scale <= maxPixels { break }
        }
        return region
    }

    private static func key(_ pdfPageIndex: Int, _ scale: CGFloat) -> String {
        "\(pdfPageIndex)@\(scale)"
    }

    /// The cached bitmap of a PDF page at `scale`, or failing that the
    /// closest sharper one, or failing that the closest blurrier one.
    func bestImage(for pdfPageIndex: Int, scale: CGFloat) -> CGImage? {
        bestEntry(for: pdfPageIndex, scale: scale)?.image
    }

    private func bestEntry(for pdfPageIndex: Int, scale: CGFloat) -> (image: CGImage, key: String)? {
        let cache = renderQueue.cache
        let exactKey = Self.key(pdfPageIndex, scale)
        if let exact = cache.object(forKey: exactKey) { return (exact, exactKey) }
        for candidate in Self.scaleLadder.reversed() where candidate > scale {
            let key = Self.key(pdfPageIndex, candidate)
            if let image = cache.peek(key) { return (image, key) }
        }
        for candidate in Self.scaleLadder where candidate < scale {
            let key = Self.key(pdfPageIndex, candidate)
            if let image = cache.peek(key) { return (image, key) }
        }
        return nil
    }

    /// Whether a cached bitmap of the page is at least `scale` and at most
    /// twice that (sharp enough, and not wastefully big to keep showing).
    private func hasSharpImage(for pdfPageIndex: Int, scale: CGFloat) -> Bool {
        Self.scaleLadder.contains { candidate in
            candidate >= scale && candidate <= scale * 2.05
                && renderQueue.cache.contains(Self.key(pdfPageIndex, candidate))
        }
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
    private var lastPaper: (key: String, style: PaperStyle, color: PaperColor, image: CGImage)? {
        didSet {
            // Every paper page shows the new one from this layout pass on:
            // let the old one go now rather than leave a 10–25 MB bitmap
            // for each zoom the view stopped at.
            if let old = oldValue?.key, let new = lastPaper?.key, old != new { renderQueue.cache.removeObject(forKey: old) }
        }
    }

    /// The paper bitmap for the current style, colour and zoom, shared by
    /// every paper page. Plain paper needs none (the layer's colour is the
    /// paper). The first one renders right away so a note never opens blank;
    /// later ones (after zooming) render off the main thread meanwhile
    /// showing the previous one.
    private func paperImage(scale: CGFloat) -> CGImage? {
        guard style != .blank else { return nil }
        let key = paperKey(scale: scale)
        if let image = renderQueue.cache.object(forKey: key) {
            if lastPaper?.key != key { lastPaper = (key, style, paperColor, image) }
            return image
        }
        if let last = lastPaper, last.key == key {
            // Emptied from the cache (memory warning, background) while still on screen.
            renderQueue.cache.setObject(last.image, forKey: key, cost: last.image.bytesPerRow * last.image.height)
            return last.image
        }
        if let last = lastPaper, last.style == style, last.color == paperColor {
            return last.image
        }
        // Tried once (until memory is freed), not on every scroll frame.
        guard !renderQueue.hasFailed(key),
              let image = Self.renderPaper(style: style, color: paperColor, scale: scale, lineWidth: paperLineWidth()) else {
            renderQueue.markFailed(key)
            return nil
        }
        renderQueue.cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        lastPaper = (key, style, paperColor, image)
        return image
    }

    private static func renderPaper(style: PaperStyle, color: PaperColor, scale: CGFloat, lineWidth: CGFloat) -> CGImage? {
        PageBitmap.render(region: CGRect(origin: .zero, size: PageLayout.pageSize), scale: scale,
                          background: color.uiColor) { ctx in
            PaperRenderer.drawPaper(in: ctx, style: style, color: color, lineWidth: lineWidth)
        }
    }

    // MARK: Render planning

    /// Tells the render queue what the screen needs now, most important
    /// first: the paper bitmap for this zoom; a quick preview of each visible
    /// PDF page that has nothing to show; sharp bitmaps of the visible pages
    /// nearest the middle of the screen; once the view is still, detail
    /// bitmaps of what is on screen (zoomed in only); and once scrolling
    /// pauses, the pages just above and below.
    private func planRenders(visible: ClosedRange<Int>?) {
        // Nothing in the background: the cache was just trimmed so the
        // suspended app stays small (`willEnterForeground` plans again).
        guard !inBackground else {
            detailWanted = [:]
            renderQueue.setWanted([])
            return
        }
        let now = CACurrentMediaTime()
        let bucket = baseScale()
        let detail = detailHeld ? nil : detailScale(base: bucket)
        let still = now - lastMotion >= Self.detailDelay
        let idle = now - lastMotion >= Self.heavyDelay
        let contents = visible.map { range in range.map { content(ofPage: $0) } } ?? []
        let paperAt = paperScale()
        let paperWanted = paperKey(scale: paperAt)
        let paperMissing = style != .blank && contents.contains(.paper) && !renderQueue.cache.contains(paperWanted)
        // While zooming, the exact paper scale doesn't matter, only that a new
        // bitmap will be needed (so that a check is planned for when the view
        // is still).
        let signature: [AnyHashable] = [visible?.lowerBound ?? -1, visible?.upperBound ?? -1, bucket,
                                        still ? paperAt : 0, paperMissing,
                                        bounds.width, bounds.height,
                                        detail ?? 0, still, idle, style, paperColor, paperLineWidth(),
                                        pdfBackdrop.map(ObjectIdentifier.init),
                                        contents.map { content -> Int in
                                            if case .pdf(let index) = content { return index }
                                            return -1
                                        }]
        guard signature != planSignature else { return }
        planSignature = signature

        guard let visible else {
            visibleSince = [:]
            detailWanted = [:]
            renderQueue.setWanted([])
            return
        }
        var since: [Int: CFTimeInterval] = [:]
        for page in visible { since[page] = visibleSince[page] ?? now }
        if since.count != visibleSince.count || since.keys.contains(where: { visibleSince[$0] == nil }) {
            visibleChanged = now
        }
        visibleSince = since

        var paperJobs: [PageRenderQueue.Job] = []
        var previews: [PageRenderQueue.Job] = []
        var sharp: [PageRenderQueue.Job] = []
        var heavySharp: [PageRenderQueue.Job] = []
        var details: [PageRenderQueue.Job] = []
        var prefetch: [PageRenderQueue.Job] = []
        /// Heavy pages at full sharpness, only when idle.
        var upgrades: [PageRenderQueue.Job] = []
        var nextCheck = CFTimeInterval.infinity
        let (style, color, lineWidth) = (style, paperColor, paperLineWidth())

        if paperMissing {
            if still || lastPaper.map({ $0.style != style || $0.color != color }) ?? true {
                paperJobs.append(PageRenderQueue.Job(key: paperWanted, lane: .preview) {
                    Self.renderPaper(style: style, color: color, scale: paperAt, lineWidth: lineWidth)
                })
            } else {
                // Zooming: keep showing the paper there is until the view is still.
                nextCheck = min(nextCheck, lastMotion + Self.detailDelay)
            }
        }

        let backdrop = pdfBackdrop
        func sharpJob(_ pdfPageIndex: Int, capped: Bool = true, lane: PageRenderQueue.Lane = .full) -> PageRenderQueue.Job? {
            guard let backdrop, pdfPageIndex >= 0, pdfPageIndex < backdrop.pageCount,
                  !backdrop.isUnavailable(pdfPageIndex) else { return nil }
            let affordable = capped ? backdrop.affordableScale(for: pdfPageIndex, desired: bucket) : bucket
            let scale = Self.scaleLadder.first { $0 <= affordable } ?? PDFBackdrop.previewScale
            guard !hasSharpImage(for: pdfPageIndex, scale: scale) else { return nil }
            // One render at an affordable scale per heavy page; sharper waits
            // for the idle upgrade. (Each render measures the page again and
            // fixed costs make bigger renders cheaper per pixel, so the
            // affordable scale crept up: 0.75, 1.25, 1.75, then 2.)
            if scale < bucket, Self.scaleLadder.contains(where: { candidate in
                candidate > PDFBackdrop.previewScale && renderQueue.cache.contains(Self.key(pdfPageIndex, candidate))
            }) {
                return nil
            }
            return PageRenderQueue.Job(key: Self.key(pdfPageIndex, scale), lane: lane) { [weak backdrop] in
                backdrop?.renderBitmap(pdfPageIndex: pdfPageIndex, scale: scale, lane: lane)
            }
        }

        let centerY = (contentOrigin.y + bounds.height / 2) / zoomScale
        let ordered = visible.sorted {
            abs(PageLayout.pageRect($0).midY - centerY) < abs(PageLayout.pageRect($1).midY - centerY)
        }
        var wantedDetail: [Int: DetailSpec] = [:]
        for page in ordered {
            let content = content(ofPage: page)
            if case .pdf(let pdfPageIndex) = content, let job = sharpJob(pdfPageIndex), let backdrop {
                var waitForPreview = false
                if bestImage(for: pdfPageIndex, scale: bucket) == nil {
                    let scale = PDFBackdrop.previewScale
                    let key = Self.key(pdfPageIndex, scale)
                    previews.append(PageRenderQueue.Job(key: key, lane: .preview) { [weak backdrop] in
                        backdrop?.renderBitmap(pdfPageIndex: pdfPageIndex, scale: scale, lane: .preview)
                    })
                    // The preview (milliseconds for ordinary pages) shows
                    // whether the page is heavy before its sharp render starts.
                    waitForPreview = backdrop.renderCost(of: pdfPageIndex) == nil && !renderQueue.hasFailed(key)
                }
                let shownAt = since[page] ?? now
                if waitForPreview {
                    // Planned again when the preview lands.
                } else if now - shownAt < Self.settleDelay {
                    nextCheck = min(nextCheck, shownAt + Self.settleDelay)
                } else if backdrop.isHeavy(pdfPageIndex) {
                    heavySharp.append(job)
                } else {
                    sharp.append(job)
                }
            }
            if case .pdf(let pdfPageIndex) = content, let backdrop, backdrop.isHeavy(pdfPageIndex) {
                if idle {
                    if let job = sharpJob(pdfPageIndex, capped: false, lane: .heavy) { upgrades.append(job) }
                } else {
                    nextCheck = min(nextCheck, lastMotion + Self.heavyDelay)
                }
            }

            guard let detail else { continue }
            guard still else {
                // Keep what the page shows; decide once the view is still.
                if let current = slots[page]?.detailSpec, current.source == detailSource(of: content) {
                    wantedDetail[page] = current
                }
                nextCheck = min(nextCheck, lastMotion + Self.detailDelay)
                continue
            }
            if let current = slots[page]?.detailSpec, current.scale == detail,
               current.source == detailSource(of: content),
               current.region.contains(visibleRegion(ofPage: page).insetBy(dx: 0.5, dy: 0.5)) {
                wantedDetail[page] = current
                continue
            }
            let scale = detail
            if case .pdf(let pdfPageIndex) = content, let backdrop {
                // Heavy pages get detail only when idle: zoomed-in parts of them
                // cost even more per pixel (8.8 s for the poster page at 5×).
                let heavy = backdrop.isHeavy(pdfPageIndex)
                guard pdfPageIndex >= 0, pdfPageIndex < backdrop.pageCount,
                      backdrop.renderCost(of: pdfPageIndex) != nil, !heavy || idle,
                      let region = detailRegion(ofPage: page, scale: scale) else { continue }
                let spec = DetailSpec(key: "\(Self.detailPrefix)\(pdfPageIndex)@\(scale)@\(region.minX),\(region.minY),\(region.width),\(region.height)",
                                      source: detailSource(of: content), region: region, scale: scale)
                wantedDetail[page] = spec
                if !renderQueue.cache.contains(spec.key) {
                    let lane: PageRenderQueue.Lane = heavy ? .heavy : .full
                    let job = PageRenderQueue.Job(key: spec.key, lane: lane) { [weak backdrop] in
                        backdrop?.renderBitmap(pdfPageIndex: pdfPageIndex, scale: scale, region: region, lane: lane)
                    }
                    if heavy { upgrades.append(job) } else { details.append(job) }
                }
            } else if case .paper = content, style != .blank, let region = detailRegion(ofPage: page, scale: scale) {
                let spec = DetailSpec(key: "\(Self.detailPrefix)\(paperKey(scale: scale))@\(region.minX),\(region.minY),\(region.width),\(region.height)",
                                      source: detailSource(of: content), region: region, scale: scale)
                wantedDetail[page] = spec
                if !renderQueue.cache.contains(spec.key) {
                    paperJobs.append(PageRenderQueue.Job(key: spec.key, lane: .preview) {
                        PageBitmap.render(region: region, scale: scale, background: color.uiColor) { ctx in
                            PaperRenderer.drawPaper(in: ctx, style: style, color: color, lineWidth: lineWidth)
                        }
                    })
                }
            }
        }
        detailWanted = wantedDetail

        // Nothing ahead of need for a while after a memory warning, nor when
        // the cache couldn't hold both neighbours besides the bitmaps on
        // screen (zoomed in, detail bitmaps can be most of it). Without room
        // they would evict each other and render again and again.
        let pageBytes = Int(PageLayout.pageSize.width * PageLayout.pageSize.height * bucket * bucket) * 4
        let cache = renderQueue.cache
        if backdrop != nil, now - renderQueue.lastMemoryWarning > 10, cache.limit >= cache.pinnedCost + 2 * pageBytes {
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
        renderQueue.setWanted(paperJobs + previews + sharp + heavySharp + details + prefetch + upgrades)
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
            self.layoutPages()
        }
    }
}
