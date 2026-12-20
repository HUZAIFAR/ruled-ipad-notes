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

    func setItems(_ newItems: [PageImage]) {
        items = newItems
        let keep = Set(newItems.map(\.id))
        cache = cache.filter { keep.contains($0.key) }
        for item in newItems where cache[item.id] == nil {
            let url = folderURL.appendingPathComponent(item.fileName)
            if let img = UIImage(contentsOfFile: url.path) {
                cache[item.id] = img
            }
        }
        setNeedsDisplay()
    }

    func cacheImage(_ image: UIImage, for id: UUID) {
        cache[id] = image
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

    var onChange: (([PageImage]) -> Void)?
    var onDelete: ((PageImage) -> Void)?

    init(host: CanvasViewController) {
        self.host = host
        super.init(frame: .zero)
        isHidden = true
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setItems(_ newItems: [PageImage]) {
        items = newItems
        let keep = Set(newItems.map(\.id))
        for (id, v) in handleViews where !keep.contains(id) {
            v.removeFromSuperview()
            handleViews.removeValue(forKey: id)
        }
        for item in newItems where handleViews[item.id] == nil {
            let v = ImageHandleView(id: item.id)
            v.onMove = { [weak self] id, delta in self?.move(id, deltaScreen: delta) }
            v.onResize = { [weak self] id, delta in self?.resize(id, deltaScreen: delta) }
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

    private func move(_ id: UUID, deltaScreen: CGPoint) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let z = max(host.zoomScale, 0.01)
        items[i].x += deltaScreen.x / z
        items[i].y += deltaScreen.y / z
        items[i].clampToPage()
        layoutHandles()
        onChange?(items)
    }

    private func resize(_ id: UUID, deltaScreen: CGPoint) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let z = max(host.zoomScale, 0.01)
        let aspect = max(items[i].width / max(items[i].height, 1), 0.1)
        let newWidth = min(max(items[i].width + deltaScreen.x / z, PageImage.minSide), PageImage.maxWidth)
        let newHeight = newWidth / aspect
        if newHeight <= PageImage.maxHeight && newHeight >= PageImage.minSide {
            items[i].width = newWidth
            items[i].height = newHeight
        }
        items[i].clampToPage()
        layoutHandles()
        onChange?(items)
    }

    private func delete(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let removed = items.remove(at: i)
        handleViews.removeValue(forKey: id)?.removeFromSuperview()
        onDelete?(removed)
        onChange?(items)
    }
}

private final class ImageHandleView: UIView {
    let imageID: UUID
    var onMove: ((UUID, CGPoint) -> Void)?
    var onResize: ((UUID, CGPoint) -> Void)?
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
        onMove?(imageID, d)
    }

    @objc private func handleResize(_ g: UIPanGestureRecognizer) {
        guard let container = superview else { return }
        let d = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onResize?(imageID, d)
    }
}
