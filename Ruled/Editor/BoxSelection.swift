import PencilKit
import UIKit

/// Rectangle selection: drag a box around ink, then drag inside the box to
/// move it. A small menu offers Duplicate and Delete.
final class BoxSelection: NSObject, UIGestureRecognizerDelegate {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    /// Longest side, in pixels, of the picture that stands in for ink being moved.
    private static let maxSnapshotSide: CGFloat = 4096

    /// A press with no delay, so the box starts the moment the Pencil lands.
    private let press = UILongPressGestureRecognizer()
    private let marquee = SelectionFrameView(style: .marquee)
    private let frameView = SelectionFrameView(style: .selection)
    private let menu = SelectionMenuView()
    private var snapshotView: UIImageView?

    /// Selected stroke indices in the canvas drawing, and their box in drawing coordinates.
    private var selectedIndices: [Int] = []
    private var selectionRect: CGRect?

    private enum Drag {
        /// Touch is down but has not moved enough to count as a drag yet.
        case pending(start: CGPoint)
        case marquee(start: CGPoint)
        case move(start: CGPoint, base: PKDrawing, rest: [PKStroke], moving: [PKStroke], rect: CGRect)
        /// A second finger landed (scroll/zoom): ignore the rest of this touch.
        case abandoned
    }
    private var drag: Drag?

    var isEnabled = false {
        didSet { press.isEnabled = isEnabled }
    }

    var allowsFinger = false {
        didSet { updateTouchTypes() }
    }

    private(set) var isCommitting = false
    var isDragging: Bool {
        if case .move = drag { return true }
        return false
    }

    init(host: CanvasViewController) {
        self.host = host
        super.init()
    }

    func install(on canvas: PKCanvasView) {
        press.addTarget(self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = 0
        press.allowableMovement = .greatestFiniteMagnitude
        press.delegate = self
        canvas.addGestureRecognizer(press)
        updateTouchTypes()
        isEnabled = false

        menu.onDuplicate = { [weak self] in self?.duplicate() }
        menu.onDelete = { [weak self] in self?.deleteSelection() }
        for v in [marquee, frameView, menu] as [UIView] {
            v.isHidden = true
            canvas.addSubview(v)
        }
    }

    private func updateTouchTypes() {
        var types: [UITouch.TouchType] = [.pencil]
        if allowsFinger { types.append(.direct) }
        press.allowedTouchTypes = types.map { NSNumber(value: $0.rawValue) }
    }

    // MARK: Gestures

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Let the Duplicate / Delete buttons get their taps.
        if let view = touch.view, view is UIControl || view.isDescendant(of: menu) { return false }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Two-finger scroll and pinch keep working while the box tool is on.
        other === canvasView.panGestureRecognizer || other === canvasView.pinchGestureRecognizer
    }

    private func drawingPoint(_ g: UIGestureRecognizer) -> CGPoint {
        let z = host.zoomScale
        let raw = g.location(in: canvasView)
        return CGPoint(x: raw.x / z, y: raw.y / z)
    }

    @objc private func handlePress(_ g: UILongPressGestureRecognizer) {
        let point = drawingPoint(g)

        if g.numberOfTouches > 1 {
            abandonDrag()
            return
        }

        switch g.state {
        case .began:
            drag = .pending(start: point)
        case .changed:
            switch drag {
            case let .pending(start):
                // About 3 screen points of movement turns a tap into a drag.
                guard hypot(point.x - start.x, point.y - start.y) * host.zoomScale > 3 else { return }
                if let rect = selectionRect, rect.insetBy(dx: -12, dy: -12).contains(start) {
                    beginMove(at: start, rect: rect)
                } else {
                    clear()
                    drag = .marquee(start: start)
                }
                handlePress(g)
            case .marquee:
                updateMarquee(to: point)
            case let .move(start, _, _, _, rect):
                let moved = rect.offsetBy(dx: point.x - start.x, dy: point.y - start.y)
                place(snapshotView, at: moved)
                place(frameView, at: moved)
            case .abandoned, nil:
                break
            }
        case .ended:
            switch drag {
            case .pending:
                // A tap: tapping off the selection dismisses it.
                if let rect = selectionRect, rect.contains(point) { break }
                clear()
            case let .marquee(start):
                finishMarquee(from: start, to: point)
            case let .move(start, _, _, _, _):
                finishMove(dx: point.x - start.x, dy: point.y - start.y)
            case .abandoned, nil:
                break
            }
            drag = nil
        case .cancelled, .failed:
            abandonDrag()
            drag = nil
        default:
            break
        }
    }

    private func abandonDrag() {
        if case .move = drag { finishMove(dx: 0, dy: 0) }
        marquee.isHidden = true
        drag = .abandoned
    }

    // MARK: Marquee

    private func updateMarquee(to point: CGPoint) {
        guard case let .marquee(start) = drag else { return }
        let rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                          width: abs(point.x - start.x), height: abs(point.y - start.y))
        marquee.isHidden = false
        canvasView.bringSubviewToFront(marquee)
        place(marquee, at: rect)
    }

    private func finishMarquee(from start: CGPoint, to end: CGPoint) {
        marquee.isHidden = true
        drag = nil
        let box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                         width: abs(end.x - start.x), height: abs(end.y - start.y))
        guard box.width > 2 || box.height > 2 else { return }

        let strokes = canvasView.drawing.strokes
        var indices: [Int] = []
        for (i, stroke) in strokes.enumerated() where Self.stroke(stroke, isInside: box) {
            indices.append(i)
        }
        select(indices, in: strokes)
    }

    /// A stroke counts as boxed when it sits mostly inside the box.
    private static func stroke(_ stroke: PKStroke, isInside box: CGRect) -> Bool {
        let bounds = stroke.renderBounds
        guard bounds.intersects(box) else { return false }
        if box.contains(bounds) { return true }
        var inside = 0
        var total = 0
        for point in stroke.path {
            total += 1
            if box.contains(point.location.applying(stroke.transform)) { inside += 1 }
        }
        return total > 0 && Double(inside) / Double(total) >= 0.5
    }

    private func select(_ indices: [Int], in strokes: [PKStroke]) {
        guard !indices.isEmpty else { clear(); return }
        selectedIndices = indices
        let union = indices.map { strokes[$0].renderBounds }.reduce(CGRect.null) { $0.union($1) }
        selectionRect = union.insetBy(dx: -8, dy: -8)
        layout()
    }

    // MARK: Moving

    private func beginMove(at start: CGPoint, rect: CGRect) {
        let base = canvasView.drawing
        let chosen = Set(selectedIndices)
        var rest: [PKStroke] = []
        var moving: [PKStroke] = []
        for (i, stroke) in base.strokes.enumerated() {
            if chosen.contains(i) { moving.append(stroke) } else { rest.append(stroke) }
        }
        guard !moving.isEmpty else { clear(); return }

        // Lift the ink into a snapshot so dragging is smooth on long notes.
        // A big selection seen zoomed in would need a picture far larger than
        // the GPU allows (or a gigabyte of memory), so it's capped: while it
        // moves it may look a little soft, and the real ink is sharp again on drop.
        let z = host.zoomScale
        let sharp = canvasView.traitCollection.displayScale * z
        let scale = min(sharp, Self.maxSnapshotSide / max(rect.width, rect.height, 1))
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = PKDrawing(strokes: moving).image(from: rect, scale: scale)
        }
        let snapshot = UIImageView(image: image)
        snapshot.contentMode = .scaleToFill
        canvasView.addSubview(snapshot)
        snapshotView = snapshot
        place(snapshot, at: rect)
        menu.isHidden = true
        canvasView.bringSubviewToFront(frameView)

        drag = .move(start: start, base: base, rest: rest, moving: moving, rect: rect)
        isCommitting = true
        canvasView.drawing = PKDrawing(strokes: rest)
        isCommitting = false
    }

    private func finishMove(dx: CGFloat, dy: CGFloat) {
        guard case let .move(_, base, rest, moving, rect) = drag else { return }
        drag = nil
        let shift = CGAffineTransform(translationX: dx, y: dy)
        let moved = moving.map { stroke -> PKStroke in
            var s = stroke
            s.transform = s.transform.concatenating(shift)
            return s
        }
        let result = PKDrawing(strokes: rest + moved)
        isCommitting = true
        if dx == 0 && dy == 0 {
            canvasView.drawing = base // nothing moved: restore without an undo step
        } else {
            host.commit(result, previous: base, actionName: "Move")
        }
        isCommitting = false

        let count = rest.count
        selectedIndices = dx == 0 && dy == 0 ? selectedIndices : Array(count..<(count + moved.count))
        selectionRect = rect.offsetBy(dx: dx, dy: dy)
        layout()

        // Let PencilKit render the moved ink before removing the snapshot.
        let snapshot = snapshotView
        snapshotView = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { snapshot?.removeFromSuperview() }
    }

    // MARK: Menu actions

    private func duplicate() {
        guard let rect = selectionRect else { return }
        let base = canvasView.drawing
        let offset = CGAffineTransform(translationX: 24, y: 24)
        let copies = selectedIndices.map { i -> PKStroke in
            var s = base.strokes[i]
            s.transform = s.transform.concatenating(offset)
            return s
        }
        isCommitting = true
        host.commit(PKDrawing(strokes: base.strokes + copies), previous: base, actionName: "Duplicate")
        isCommitting = false
        let start = base.strokes.count
        selectedIndices = Array(start..<(start + copies.count))
        selectionRect = rect.offsetBy(dx: 24, dy: 24)
        layout()
    }

    private func deleteSelection() {
        let base = canvasView.drawing
        let chosen = Set(selectedIndices)
        let kept = base.strokes.enumerated().filter { !chosen.contains($0.offset) }.map(\.element)
        clear()
        host.commit(PKDrawing(strokes: kept), previous: base, actionName: "Delete")
    }

    // MARK: Layout

    func clear() {
        selectedIndices = []
        selectionRect = nil
        frameView.isHidden = true
        menu.isHidden = true
        marquee.isHidden = true
    }

    /// Re-positions the selection views for the current zoom.
    func layout() {
        guard let rect = selectionRect else {
            frameView.isHidden = true
            menu.isHidden = true
            return
        }
        frameView.isHidden = false
        canvasView.bringSubviewToFront(frameView)
        place(frameView, at: rect)
        if let snapshotView { place(snapshotView, at: rect) }
        guard !isDragging else { return }

        let z = host.zoomScale
        let box = CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
        let size = menu.intrinsicContentSize
        var y = box.minY - size.height - 10
        if y < canvasView.bounds.minY + 8 { y = box.maxY + 10 }
        let x = min(max(box.midX - size.width / 2, canvasView.bounds.minX + 8), canvasView.bounds.maxX - size.width - 8)
        menu.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        menu.isHidden = false
        canvasView.bringSubviewToFront(menu)
    }

    private func place(_ view: UIView?, at rect: CGRect) {
        guard let view else { return }
        let z = host.zoomScale
        view.frame = CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
    }
}

// MARK: - Views

final class SelectionFrameView: UIView {
    enum Style { case marquee, selection }
    private let border = CAShapeLayer()

    init(style: Style) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        let tint = UIColor(red: 0.20, green: 0.42, blue: 0.90, alpha: 1)
        backgroundColor = tint.withAlphaComponent(style == .marquee ? 0.06 : 0.04)
        border.fillColor = nil
        border.strokeColor = tint.cgColor
        border.lineWidth = 1.5
        border.lineDashPattern = [6, 4]
        layer.addSublayer(border)
        layer.cornerRadius = 4
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        border.frame = bounds
        border.path = UIBezierPath(roundedRect: bounds, cornerRadius: 4).cgPath
        CATransaction.commit()
    }
}

final class SelectionMenuView: UIView {
    var onDuplicate: (() -> Void)?
    var onDelete: (() -> Void)?
    private let stack = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.12, alpha: 0.92)
        layer.cornerRadius = 18
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)

        stack.axis = .horizontal
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        stack.addArrangedSubview(button("Duplicate", icon: "plus.square.on.square", color: .white) { [weak self] in self?.onDuplicate?() })
        stack.addArrangedSubview(button("Delete", icon: "trash", color: UIColor(red: 1, green: 0.45, blue: 0.42, alpha: 1)) { [weak self] in self?.onDelete?() })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize {
        let fitted = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return CGSize(width: ceil(fitted.width) + 12, height: 38)
    }

    private func button(_ title: String, icon: String, color: UIColor, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.imagePadding = 6
        config.baseForegroundColor = color
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var a = attrs
            a.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
            return a
        }
        return UIButton(configuration: config, primaryAction: UIAction { _ in action() })
    }
}
