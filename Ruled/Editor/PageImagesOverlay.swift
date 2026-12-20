import PencilKit
import UIKit

/// Renders inserted images beneath PencilKit ink so handwriting stays on top.
final class PageImagesDisplayView: UIView {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }
    private let folderURL: URL

    private(set) var items: [PageImage] = []
    private var cache: [UUID: UIImage] = [:]
    var cachedImages: [UUID: UIImage] { cache }

    var areHidden = false {
        didSet { isHidden = areHidden }
    }

    init(host: CanvasViewController, folderURL: URL) {
        self.host = host
        self.folderURL = folderURL
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        contentMode = .redraw
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var itemsByID: Set<UUID> = []
    private var missingIDs: Set<UUID> = []

    func setItems(_ newItems: [PageImage]) {
        items = newItems
        let keep = Set(newItems.map(\.id))
        if keep != itemsByID {
            itemsByID = keep
            cache = cache.filter { keep.contains($0.key) }
            missingIDs = missingIDs.intersection(keep)
            for item in newItems where cache[item.id] == nil && !missingIDs.contains(item.id) {
                if let url = SafeFileName.url(in: folderURL, item.fileName),
                   let img = UIImage(contentsOfFile: url.path) {
                    cache[item.id] = img
                } else {
                    missingIDs.insert(item.id)
                }
            }
        }
        setNeedsDisplay()
    }

    func cacheImage(_ image: UIImage, for id: UUID) {
        cache[id] = image
        missingIDs.remove(id)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard !isHidden, !items.isEmpty else { return }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin
        for item in items {
            guard let img = cache[item.id] else { continue }
            let page = PageLayout.pageRect(item.pageIndex)
            let onScreen = CGRect(x: (page.minX + item.x) * z - origin.x,
                                  y: (page.minY + item.y) * z - origin.y,
                                  width: item.width * z,
                                  height: item.height * z)
            guard onScreen.intersects(rect) else { continue }
            img.draw(in: onScreen)
        }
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
    var onDelete: ((PageImage) -> Void)?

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
        let z = max(host.zoomScale, 0.01)
        items[i].x += deltaScreen.x / z
        items[i].y += deltaScreen.y / z
        items[i].clampToPage()
        layoutHandles()
        onChange?(items, ended)
    }

    private func resize(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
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
    }

    private func delete(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let removed = items.remove(at: i)
        handleViews.removeValue(forKey: id)?.removeFromSuperview()
        if items.isEmpty {
            host.model.arrangingImages = false
        }
        onDelete?(removed)
        onChange?(items, true)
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
        deleteButton.frame = CGRect(x: bounds.maxX - 14, y: -10, width: 22, height: 22)
        resizeKnob.frame = CGRect(x: bounds.maxX - 11, y: bounds.maxY - 11, width: 22, height: 22)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for v in [deleteButton, resizeKnob] {
            let local = convert(point, to: v)
            if v.bounds.insetBy(dx: -8, dy: -8).contains(local) { return v }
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
