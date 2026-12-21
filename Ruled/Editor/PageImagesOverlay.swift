import ImageIO
import PencilKit
import UIKit

/// Decodes page images without ever holding a full-size photo in memory.
/// Every function is thread-safe.
enum PageImageLoader {
    /// Longest side, in pixels, of any image that is stored or kept for display.
    static let maxPixelSize: CGFloat = 2048

    /// Decodes an image file straight to a bitmap whose longest side is at most
    /// `maxPixelSize`, with EXIF orientation applied. ImageIO scales while decoding,
    /// so the full-size image is never materialized.
    static func downsampledCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return thumbnail(of: source, maxPixelSize: maxPixelSize)
    }

    static func downsampledCGImage(data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return thumbnail(of: source, maxPixelSize: maxPixelSize)
    }

    private static func thumbnail(of source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// For inserting a picked photo: decode the picker's file (from
    /// `NSItemProvider.loadFileRepresentation`) directly to an upright image no
    /// larger than 2048 px, at scale 1, without decoding the full photo first.
    static func imageForInsert(fileAt url: URL) -> UIImage? {
        downsampledCGImage(at: url, maxPixelSize: Int(maxPixelSize)).map { UIImage(cgImage: $0) }
    }

    /// Returns an upright (`.up`) image whose longest side is at most `maxPixelSize`
    /// pixels. Returns `image` itself when it already is, so this is free for
    /// images that came through `imageForInsert(fileAt:)` or from disk.
    static func normalized(_ image: UIImage, maxPixelSize: CGFloat = maxPixelSize) -> UIImage {
        let pixelW = image.cgImage.map { CGFloat($0.width) } ?? image.size.width * image.scale
        let pixelH = image.cgImage.map { CGFloat($0.height) } ?? image.size.height * image.scale
        let longest = max(pixelW, pixelH)
        guard longest.isFinite, longest > 0, image.size.width > 0, image.size.height > 0 else { return image }
        if image.imageOrientation == .up, image.cgImage != nil, longest <= maxPixelSize {
            return image
        }
        let factor = min(1, maxPixelSize / longest)
        let target = CGSize(width: max(1, (image.size.width * image.scale * factor).rounded()),
                            height: max(1, (image.size.height * image.scale * factor).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// A full-resolution image straight from the file whose pixels are decoded only
    /// when it is drawn and are not kept afterwards. Opening it is cheap (header
    /// only), so export and Live can render it off the main thread.
    static func lazyImage(at url: URL) -> CGImage? {
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, noCache),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, noCache)
    }
}

/// Renders inserted images beneath PencilKit ink so handwriting stays on top.
///
/// One `CALayer` per image on screen, positioned (not redrawn) as the canvas
/// scrolls and zooms; Core Animation scales the bitmap on the GPU. Bitmaps are
/// decoded off the main thread at a size that fits the image on screen and kept
/// in an `NSCache` that is emptied on memory warnings.
final class PageImagesDisplayView: UIView {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }
    private let folderURL: URL

    private(set) var items: [PageImage] = []

    /// Decoded display bitmaps (cost = decoded bytes).
    private let cache = NSCache<NSUUID, DecodedPageImage>()
    /// Just-inserted or duplicated images whose file may still be queued for
    /// writing. Dropped as soon as the file decodes from disk.
    private var pendingImages: [UUID: UIImage] = [:]
    private var layers: [UUID: PageImageLayer] = [:]
    private var reusableLayers: [PageImageLayer] = []
    private var inFlight: [UUID: Int] = [:]
    private var failures: [UUID: (count: Int, at: CFTimeInterval)] = [:]
    private var retryScheduled = false
    private let wanted = WantedImageIDs()
    private let decodeQueue = DispatchQueue(label: "ruled.page-images.decode", qos: .userInitiated)

    /// False when the note has no images (or they're hidden): the per-frame
    /// scroll/zoom refresh can skip this view entirely.
    var needsRedrawOnScroll: Bool { !items.isEmpty && !isHidden }

    var areHidden = false {
        didSet {
            isHidden = areHidden
            updateVisibleLayers()
        }
    }

    init(host: CanvasViewController, folderURL: URL) {
        self.host = host
        self.folderURL = folderURL
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cache.totalCostLimit = 48 * 1024 * 1024
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(releaseMemory),
                       name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        nc.addObserver(self, selector: #selector(releaseCachedBitmaps),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Items

    func setItems(_ newItems: [PageImage]) {
        let keep = Set(newItems.map(\.id))
        for old in items where !keep.contains(old.id) {
            cache.removeObject(forKey: old.id as NSUUID)
        }
        // Images came or went: try again what failed before. Not while one is
        // only dragged, or a missing file would be looked for on every frame.
        if keep != Set(items.map(\.id)) { failures = [:] }
        items = newItems
        pendingImages = pendingImages.filter { keep.contains($0.key) }
        openedFiles = openedFiles.filter { keep.contains($0.key) }
        // Now rather than when Live first asks: the first copy of a shared
        // note, or the last one if it is closed at once, would lack them.
        openSoon(newItems.filter { openedFiles[$0.id]?.fileName != $0.fileName })
        updateVisibleLayers()
    }

    /// Shows `image` for `id` right away (used when inserting or duplicating
    /// before the file is on disk). Rotated or oversized images are redrawn
    /// upright at ≤ 2048 px first, so the full-size photo is never retained.
    func cacheImage(_ image: UIImage, for id: UUID) {
        pendingImages[id] = PageImageLoader.normalized(image)
        failures[id] = nil
        updateVisibleLayers()
    }

    // MARK: Full-resolution images (Live, page duplication)
    //
    // An image read lazily from its file (decoded only when drawn, off the
    // main thread, and not kept) or, while its file is still being written,
    // the upright inserted image. Never the reduced display bitmaps.

    /// Images opened from their files, with the file each came from.
    private var openedFiles: [UUID: (fileName: String, image: CGImage)] = [:]
    private var opening: Set<UUID> = []
    private var openFailedAt: [UUID: CFTimeInterval] = [:]
    private let openQueue = DispatchQueue(label: "ruled.page-images.open", qos: .utility)
    /// Called on the main thread when images opened for `liveImages` are
    /// ready, so Live can send their pages.
    var onFullImagesOpened: (() -> Void)?

    /// Full-resolution images for Live, without opening files on the main
    /// thread: those opened already, or the inserted image while its file is
    /// still being written. The others are opened off the main thread and
    /// reported through `onFullImagesOpened`; Live leaves them out until then.
    var liveImages: [UUID: CGImage] {
        var result: [UUID: CGImage] = [:]
        var toOpen: [PageImage] = []
        for item in items {
            if let opened = openedFiles[item.id], opened.fileName == item.fileName {
                result[item.id] = opened.image
                continue
            }
            if let pending = pendingImages[item.id]?.cgImage { result[item.id] = pending }
            toOpen.append(item)
        }
        openSoon(toOpen)
        return result
    }

    /// Full-resolution images of `wanted`, opening their files now if need be
    /// (to duplicate one page's images).
    func fullResolutionImages(of wanted: [PageImage]) -> [UUID: UIImage] {
        var result: [UUID: UIImage] = [:]
        for item in wanted {
            if let opened = openedFiles[item.id], opened.fileName == item.fileName {
                result[item.id] = UIImage(cgImage: opened.image)
            } else if let url = SafeFileName.url(in: folderURL, item.fileName),
                      let cg = PageImageLoader.lazyImage(at: url) {
                result[item.id] = UIImage(cgImage: cg)
            } else if let pending = pendingImages[item.id] {
                result[item.id] = pending
            }
        }
        return result
    }

    private func openSoon(_ wanted: [PageImage]) {
        let now = CACurrentMediaTime()
        let jobs = wanted.compactMap { item -> (id: UUID, fileName: String, url: URL)? in
            // A file that wasn't there (yet) is tried again after a moment.
            guard !opening.contains(item.id), now - (openFailedAt[item.id] ?? 0) > 2,
                  let url = SafeFileName.url(in: folderURL, item.fileName) else { return nil }
            return (item.id, item.fileName, url)
        }
        guard !jobs.isEmpty else { return }
        for job in jobs { opening.insert(job.id) }
        openQueue.async { [weak self] in
            let opened = jobs.map { (id: $0.id, fileName: $0.fileName, image: PageImageLoader.lazyImage(at: $0.url)) }
            DispatchQueue.main.async { self?.finishOpening(opened) }
        }
    }

    private func finishOpening(_ opened: [(id: UUID, fileName: String, image: CGImage?)]) {
        var added = false
        for entry in opened {
            opening.remove(entry.id)
            guard let image = entry.image else {
                openFailedAt[entry.id] = CACurrentMediaTime()
                continue
            }
            openFailedAt[entry.id] = nil
            guard items.contains(where: { $0.id == entry.id && $0.fileName == entry.fileName }) else { continue }
            openedFiles[entry.id] = (entry.fileName, image)
            added = true
        }
        if added { onFullImagesOpened?() }
    }

    // MARK: Per-frame layout

    /// The canvas calls this on every scroll/zoom frame (via `refreshPaper()`).
    /// There is nothing to draw — the layers are repositioned instead — and it
    /// returns immediately when the note has no visible images.
    override func setNeedsDisplay() {
        updateVisibleLayers()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateVisibleLayers()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateVisibleLayers()
    }

    func updateVisibleLayers() {
        guard !items.isEmpty, !isHidden, window != nil, bounds.width > 0 else {
            if !layers.isEmpty { recycleAll() }
            return
        }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin
        let visible = bounds.insetBy(dx: -64, dy: -64)
        let screenScale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        var onScreen = Set<UUID>()
        var decodes: [(PageImage, Int)] = []

        for item in items {
            let page = PageLayout.pageRect(item.pageIndex)
            let rect = CGRect(x: (page.minX + item.x) * z - origin.x,
                              y: (page.minY + item.y) * z - origin.y,
                              width: item.width * z,
                              height: item.height * z)
            guard rect.intersects(visible) else { continue }
            onScreen.insert(item.id)
            let layer = layers[item.id] ?? makeLayer(for: item.id)
            if layer.frame != rect { layer.frame = rect }

            let needed = Self.pixelBucket(for: max(rect.width, rect.height) * screenScale)
            // The cache may drop a bitmap that is on screen when they don't all
            // fit; the layer still has it, so it isn't decoded over and over.
            if let entry = cache.object(forKey: item.id as NSUUID) ?? layer.shown {
                layer.show(entry)
                if entry.pixelMax < needed && !entry.isFullResolution {
                    decodes.append((item, needed))
                }
            } else {
                decodes.append((item, needed))  // a placeholder shows until it's ready
            }
        }

        for (id, layer) in layers where !onScreen.contains(id) {
            layers[id] = nil
            recycle(layer)
        }
        wanted.set(onScreen)  // before queuing, so the decode queue never skips these
        for (item, bucket) in decodes {
            requestDecode(item, bucket: bucket)
        }
    }

    /// Decode sizes are bucketed so zooming doesn't re-decode on every frame.
    private static func pixelBucket(for pixels: CGFloat) -> Int {
        var bucket = 256
        while CGFloat(bucket) < pixels && CGFloat(bucket) < PageImageLoader.maxPixelSize { bucket *= 2 }
        return min(bucket, Int(PageImageLoader.maxPixelSize))
    }

    private func makeLayer(for id: UUID) -> PageImageLayer {
        let layer = reusableLayers.popLast() ?? PageImageLayer()
        layer.contentsScale = window?.screen.scale ?? traitCollection.displayScale
        layer.showPlaceholder()
        self.layer.addSublayer(layer)
        layers[id] = layer
        return layer
    }

    private func recycle(_ layer: PageImageLayer) {
        layer.removeFromSuperlayer()
        layer.clear()
        if reusableLayers.count < 8 { reusableLayers.append(layer) }
    }

    private func recycleAll() {
        for layer in layers.values { recycle(layer) }
        layers.removeAll()
        wanted.set([])
    }

    // MARK: Decoding

    private func requestDecode(_ item: PageImage, bucket: Int, allowPending: Bool = true) {
        let id = item.id
        if let current = inFlight[id], current >= bucket { return }
        if let failure = failures[id] {
            // A file still being written gets a few spaced-out retries; a missing one gives up.
            if failure.count >= 5 || CACurrentMediaTime() - failure.at < 0.5 { return }
        }
        inFlight[id] = bucket
        let url = SafeFileName.url(in: folderURL, item.fileName)
        let pending = allowPending ? pendingImages[id] : nil
        let wanted = self.wanted
        decodeQueue.async { [weak self] in
            var image: CGImage?
            var fromDisk = false
            if wanted.contains(id) {
                if let url, let cg = PageImageLoader.downsampledCGImage(at: url, maxPixelSize: bucket) {
                    image = cg
                    fromDisk = true
                } else if let pending {
                    image = PageImageLoader.normalized(pending, maxPixelSize: CGFloat(bucket)).cgImage
                }
            }
            let skipped = !wanted.contains(id)
            DispatchQueue.main.async {
                self?.finishDecode(id: id, bucket: bucket, image: image, fromDisk: fromDisk, skipped: skipped)
            }
        }
    }

    private func finishDecode(id: UUID, bucket: Int, image: CGImage?, fromDisk: Bool, skipped: Bool) {
        if inFlight[id] == bucket { inFlight[id] = nil }
        guard items.contains(where: { $0.id == id }) else { return }
        if skipped {
            // Scrolled away before decoding started; if it's back on screen, try again.
            if layers[id] != nil { scheduleRetry() }
            return
        }
        guard let image else {
            let count = (failures[id]?.count ?? 0) + 1
            failures[id] = (count, CACurrentMediaTime())
            scheduleRetry()
            return
        }
        failures[id] = nil
        if fromDisk {
            pendingImages[id] = nil
        } else {
            schedulePendingRefresh(id)
        }
        let pixelMax = max(image.width, image.height)
        // Asked for more pixels than came back: the source has no more detail,
        // so never ask again (otherwise every zoomed frame would re-decode).
        // A pending image holds exactly what the file will hold.
        let isFull = pixelMax < bucket
        if let existing = cache.object(forKey: id as NSUUID) ?? layers[id]?.shown,
           existing.pixelMax >= pixelMax, !(fromDisk && !existing.isFromDisk) {
            if isFull { existing.isFullResolution = true }
            return
        }
        let entry = DecodedPageImage(image: image,
                                     pixelMax: pixelMax,
                                     isFullResolution: isFull,
                                     isFromDisk: fromDisk)
        cache.setObject(entry, forKey: id as NSUUID, cost: image.bytesPerRow * image.height)
        layers[id]?.show(entry)
    }

    /// A bitmap made from the in-memory inserted image is swapped for one decoded
    /// from disk once the file has been written, so the inserted image can go.
    private func schedulePendingRefresh(_ id: UUID, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.pendingImages[id] != nil,
                  let item = self.items.first(where: { $0.id == id }) else { return }
            guard let url = SafeFileName.url(in: self.folderURL, item.fileName),
                  FileManager.default.fileExists(atPath: url.path) else {
                if attempt < 10 { self.schedulePendingRefresh(id, attempt: attempt + 1) }
                return
            }
            if self.layers[id] != nil {
                let shown = (self.cache.object(forKey: id as NSUUID) ?? self.layers[id]?.shown)?.pixelMax ?? 1024
                self.requestDecode(item, bucket: Self.pixelBucket(for: CGFloat(shown)), allowPending: false)
            } else {
                self.pendingImages[id] = nil
                self.cache.removeObject(forKey: id as NSUUID)
            }
        }
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.updateVisibleLayers()
        }
    }

    // MARK: Memory

    @objc private func releaseMemory() {
        releaseCachedBitmaps()
        reusableLayers.removeAll()
        // `openedFiles` stays: it holds no pixels, and Live would send pages
        // without their images until the files were opened again.
        // The inserted image is only needed until its file exists.
        for (id, _) in pendingImages {
            if let item = items.first(where: { $0.id == id }),
               let url = SafeFileName.url(in: folderURL, item.fileName),
               FileManager.default.fileExists(atPath: url.path) {
                pendingImages[id] = nil
            }
        }
    }

    /// On-screen layers keep their bitmaps; everything else can be re-decoded.
    @objc private func releaseCachedBitmaps() {
        cache.removeAllObjects()
    }
}

/// A decoded display bitmap and how much detail it holds.
private final class DecodedPageImage {
    let image: CGImage
    let pixelMax: Int
    /// The source is no larger than this, so a bigger decode can't add detail.
    var isFullResolution: Bool
    let isFromDisk: Bool

    init(image: CGImage, pixelMax: Int, isFullResolution: Bool, isFromDisk: Bool) {
        self.image = image
        self.pixelMax = pixelMax
        self.isFullResolution = isFullResolution
        self.isFromDisk = isFromDisk
    }
}

/// One on-screen image. Implicit animations are off so scrolling never lags.
private final class PageImageLayer: CALayer {
    private(set) var shown: DecodedPageImage?

    override init() {
        super.init()
        contentsGravity = .resize
        minificationFilter = .trilinear
        masksToBounds = true
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func action(forKey event: String) -> CAAction? { nil }

    func show(_ entry: DecodedPageImage) {
        guard shown !== entry else { return }
        shown = entry
        contents = entry.image
        backgroundColor = nil
    }

    func showPlaceholder() {
        backgroundColor = UIColor(white: 0.5, alpha: 0.12).cgColor
    }

    func clear() {
        shown = nil
        contents = nil
        backgroundColor = nil
    }
}

/// The image IDs currently on screen, readable from the decode queue so work
/// for images scrolled away is skipped.
private final class WantedImageIDs {
    private let lock = NSLock()
    private var ids: Set<UUID> = []

    func set(_ newIDs: Set<UUID>) {
        lock.lock()
        if ids != newIDs { ids = newIDs }
        lock.unlock()
    }

    func contains(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.contains(id)
    }
}

/// Interactive handles shown ABOVE the canvas while arranging/resizing images.
final class PageImagesEditOverlay: UIView {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }
    private var items: [PageImage] = []
    private var handleViews: [UUID: ImageHandleView] = [:]

    var isEditing = false {
        didSet {
            isHidden = !isEditing
            layoutHandles()
        }
    }

    var onChange: (([PageImage], _ ended: Bool) -> Void)?
    /// Called when the user removes an image. If the host registers undo for
    /// deletes, it must keep the image file until the deletion can no longer be
    /// undone (e.g. sweep unreferenced files when the note closes).
    var onDelete: ((PageImage) -> Void)?
    /// Called once per finished move, resize or delete with the images before
    /// and after it and an Undo menu name, so the host can register undo.
    var onUndoableChange: ((_ before: [PageImage], _ after: [PageImage], _ actionName: String) -> Void)?

    /// Images at the start of the current drag/resize gesture.
    private var gestureBefore: [PageImage]?

    private func finishGesture(_ actionName: String) {
        defer { gestureBefore = nil }
        guard let before = gestureBefore, before != items else { return }
        onUndoableChange?(before, items, actionName)
    }

    init(host: CanvasViewController) {
        self.host = host
        super.init(frame: .zero)
        isHidden = true
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Passthrough: only intercept touches directly on an image handle.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isEditing, !isHidden, alpha > 0.01 else { return nil }
        for subview in subviews.reversed() where !subview.isHidden && subview.alpha > 0.01 {
            let local = convert(point, to: subview)
            if let hit = subview.hitTest(local, with: event) {
                return hit
            }
        }
        return nil
    }

    func setItems(_ newItems: [PageImage]) {
        items = newItems
        gestureBefore = nil
        let keep = Set(newItems.map(\.id))
        for (id, v) in handleViews where !keep.contains(id) {
            v.removeFromSuperview()
            handleViews.removeValue(forKey: id)
        }
        for item in newItems where handleViews[item.id] == nil {
            let v = ImageHandleView(id: item.id)
            v.onMove = { [weak self] id, delta, ended in self?.move(id, deltaScreen: delta, ended: ended) }
            v.onResize = { [weak self] id, delta, ended in self?.resize(id, deltaScreen: delta, ended: ended) }
            v.onDelete = { [weak self] id in self?.delete(id) }
            addSubview(v)
            handleViews[item.id] = v
        }
        layoutHandles()
    }

    func layoutHandles() {
        guard isEditing else { return }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin
        for item in items {
            guard let v = handleViews[item.id] else { continue }
            let page = PageLayout.pageRect(item.pageIndex)
            let rect = CGRect(x: (page.minX + item.x) * z - origin.x,
                              y: (page.minY + item.y) * z - origin.y,
                              width: item.width * z,
                              height: item.height * z)
            v.isHidden = !rect.intersects(bounds.insetBy(dx: -40, dy: -40))
            v.frame = rect
            v.setNeedsLayout()
        }
    }

    private func move(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if gestureBefore == nil { gestureBefore = items }
        let z = max(host.zoomScale, 0.01)
        items[i].x += deltaScreen.x / z
        items[i].y += deltaScreen.y / z
        items[i].clampToPage()
        layoutHandles()
        onChange?(items, ended)
        if ended { finishGesture("Move Image") }
    }

    private func resize(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if gestureBefore == nil { gestureBefore = items }
        let z = max(host.zoomScale, 0.01)
        let w = max(items[i].width, 1), h = max(items[i].height, 1)
        let diagSq = w * w + h * h
        let proj = ((deltaScreen.x / z) * w + (deltaScreen.y / z) * h) / max(diagSq, 1)
        var scale = max(0.05, 1.0 + proj)
        let minScale = max(PageImage.minSide / w, PageImage.minSide / h)
        let roomX = max(PageImage.minSide, PageLayout.pageSize.width - 8 - items[i].x)
        let roomY = max(PageImage.minSide, PageLayout.pageSize.height - 8 - items[i].y)
        let maxScale = min(PageImage.maxWidth / w, PageImage.maxHeight / h, roomX / w, roomY / h)
        scale = min(max(scale, minScale), max(minScale, maxScale))
        items[i].width = w * scale
        items[i].height = h * scale
        items[i].clampToPage()
        layoutHandles()
        onChange?(items, ended)
        if ended { finishGesture("Resize Image") }
    }

    private func delete(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let before = items
        let removed = items.remove(at: i)
        handleViews.removeValue(forKey: id)?.removeFromSuperview()
        if items.isEmpty {
            host.model.arrangingImages = false
        }
        onDelete?(removed)
        onChange?(items, true)
        onUndoableChange?(before, items, "Delete Image")
    }
}

private final class ImageHandleView: UIView {
    let imageID: UUID
    var onMove: ((UUID, CGPoint, _ ended: Bool) -> Void)?
    var onResize: ((UUID, CGPoint, _ ended: Bool) -> Void)?
    var onDelete: ((UUID) -> Void)?

    private let border = CAShapeLayer()
    private let deleteButton = UIButton(type: .system)
    private let resizeKnob = UIView()

    init(id: UUID) {
        self.imageID = id
        super.init(frame: .zero)
        backgroundColor = UIColor.systemBlue.withAlphaComponent(0.06)

        border.fillColor = nil
        border.strokeColor = UIColor.systemBlue.cgColor
        border.lineWidth = 2
        border.lineDashPattern = [6, 4]
        layer.addSublayer(border)

        let drag = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        drag.maximumNumberOfTouches = 1  // a pinch isn't a move
        addGestureRecognizer(drag)

        deleteButton.setImage(UIImage(systemName: "xmark.circle.fill",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)), for: .normal)
        deleteButton.tintColor = .systemRed
        deleteButton.backgroundColor = .white
        deleteButton.layer.cornerRadius = 11
        deleteButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onDelete?(self.imageID)
        }, for: .touchUpInside)
        addSubview(deleteButton)

        resizeKnob.backgroundColor = .white
        resizeKnob.layer.cornerRadius = 11
        resizeKnob.layer.borderWidth = 2.5
        resizeKnob.layer.borderColor = UIColor.systemBlue.cgColor
        let resizePan = UIPanGestureRecognizer(target: self, action: #selector(handleResize(_:)))
        resizeKnob.addGestureRecognizer(resizePan)
        addSubview(resizeKnob)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        border.frame = bounds
        border.path = UIBezierPath(rect: bounds).cgPath
        CATransaction.commit()
        // Delete sits on the top-left corner, diagonally opposite the resize
        // knob, so a resize grab on a small or zoomed-out image can't hit it.
        deleteButton.frame = CGRect(x: -11, y: -11, width: 22, height: 22)
        resizeKnob.frame = CGRect(x: bounds.maxX - 11, y: bounds.maxY - 11, width: 22, height: 22)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // With generous touch slop the two controls can overlap on a tiny image:
        // pick whichever center is closer, never delete by default.
        let candidates = [resizeKnob, deleteButton].filter {
            $0.bounds.insetBy(dx: -8, dy: -8).contains(convert(point, to: $0))
        }
        if let nearest = candidates.min(by: {
            hypot($0.center.x - point.x, $0.center.y - point.y) < hypot($1.center.x - point.x, $1.center.y - point.y)
        }) {
            return nearest
        }
        return super.hitTest(point, with: event)
    }

    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        guard let container = superview else { return }
        let d = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onMove?(imageID, d, g.state == .ended || g.state == .cancelled)
    }

    @objc private func handleResize(_ g: UIPanGestureRecognizer) {
        guard let container = superview else { return }
        let d = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onResize?(imageID, d, g.state == .ended || g.state == .cancelled)
    }
}
