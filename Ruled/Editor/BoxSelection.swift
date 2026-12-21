import PencilKit
import UIKit

enum SelectionMode: String, CaseIterable, Identifiable {
    case lasso, box
    var id: String { rawValue }
    var label: String { self == .lasso ? "Lasso" : "Box" }
    var symbol: String { self == .lasso ? "lasso" : "rectangle.dashed" }
}

/// Freeform Lasso & Rectangle Box selection: loop (or drag a box) around ink
/// to move, resize, duplicate, recolor, or delete it. Also receives automatic
/// Circle-to-Lasso selections triggered while writing with the pen.
final class BoxSelection: NSObject, UIGestureRecognizerDelegate {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    /// Longest side, in pixels, of the picture that stands in for ink being moved/resized.
    static let maxSnapshotSide: CGFloat = 4096
    /// The most pixels in that picture (4 bytes each): nearly two screens' worth.
    static let maxSnapshotPixels: CGFloat = 6_000_000

    /// The scale to draw such a picture of `rect` at, `sharpest` if it isn't too big.
    static func snapshotScale(for rect: CGRect, sharpest: CGFloat) -> CGFloat {
        min(sharpest, maxSnapshotSide / max(rect.width, rect.height, 1),
            sqrt(maxSnapshotPixels / max(rect.width * rect.height, 1)))
    }

    /// A press with no delay, so the lasso/box starts the moment the Pencil lands.
    private let press = UILongPressGestureRecognizer()
    private let marquee = SelectionFrameView(style: .marquee)
    private let lassoView = LassoPathView()
    private let frameView = SelectionFrameView(style: .selection)
    private let resizeHandle = ResizeHandleView()
    private let menu = SelectionMenuView()
    private var snapshotView: UIImageView?
    /// What the snapshot shows, in drawing coordinates.
    private var snapshotRect = CGRect.zero

    /// Selected stroke indices in the canvas drawing, and their box in drawing coordinates.
    private var selectedIndices: [Int] = []
    private var selectionRect: CGRect?
    private var keepCircleAction: (() -> Void)?
    /// The selection came from a ring drawn with the pen: the pen comes back
    /// when it is dismissed, as the user never picked the Select tool.
    private var startedByPen = false

    var mode: SelectionMode = .lasso

    private enum Drag {
        /// Touch is down but has not moved enough to count as a drag yet.
        case pending(start: CGPoint)
        case marquee(start: CGPoint)
        case lasso(points: [CGPoint])
        case move(start: CGPoint, base: PKDrawing, rest: [PKStroke], moving: [PKStroke], rect: CGRect)
        case resize(start: CGPoint, base: PKDrawing, rest: [PKStroke], moving: [PKStroke], rect: CGRect, snapBase: CGRect)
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

    var isDragging: Bool { dragBaseDrawing != nil }

    /// The whole drawing while selected strokes are lifted for a move or
    /// resize; the canvas then holds only the strokes left behind.
    var dragBaseDrawing: PKDrawing? {
        switch drag {
        case let .move(_, base, _, _, _): return base
        case let .resize(_, base, _, _, _, _): return base
        default: return nil
        }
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
        menu.onRecolor = { [weak self] color in self?.recolor(to: color) }
        menu.onDelete = { [weak self] in self?.deleteSelection() }
        menu.onKeepCircle = { [weak self] in self?.keepCircle() }

        for v in [marquee, lassoView, frameView, resizeHandle, menu] as [UIView] {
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
        // Let buttons & menus inside SelectionMenuView receive their taps directly.
        if let view = touch.view, view is UIControl || view.isDescendant(of: menu) { return false }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Two-finger scroll and pinch keep working while the lasso/box tool is on.
        other === canvasView.panGestureRecognizer || other === canvasView.pinchGestureRecognizer
    }

    private func drawingPoint(_ g: UIGestureRecognizer) -> CGPoint {
        let z = max(host.zoomScale, 0.01)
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
                if let rect = selectionRect {
                    let handleCenter = CGPoint(x: rect.maxX, y: rect.maxY)
                    // The handle is hidden when the selection is too tall to
                    // resize by hand; its corner then moves it like the rest.
                    if !resizeHandle.isHidden,
                       hypot(start.x - handleCenter.x, start.y - handleCenter.y) * host.zoomScale <= 24 {
                        beginResize(at: start, rect: rect)
                        handlePress(g)
                        return
                    }
                    let pad = 12.0 / max(host.zoomScale, 0.25)
                    if rect.insetBy(dx: -pad, dy: -pad).contains(start) {
                        beginMove(at: start, rect: rect)
                        handlePress(g)
                        return
                    }
                }
                clear()
                if allowsFinger { canvasView.panGestureRecognizer.isEnabled = false }
                drag = mode == .lasso ? .lasso(points: [start]) : .marquee(start: start)
                handlePress(g)
            case .marquee:
                updateMarquee(to: point)
            case var .lasso(points):
                if let last = points.last, hypot(point.x - last.x, point.y - last.y) >= 2.5 / max(host.zoomScale, 0.1) {
                    points.append(point)
                    drag = .lasso(points: points)
                    updateLasso(points)
                }
            case let .move(start, _, _, _, rect):
                let moved = rect.offsetBy(dx: point.x - start.x, dy: point.y - start.y)
                place(snapshotView, at: snapshotRect.offsetBy(dx: point.x - start.x, dy: point.y - start.y))
                placeFrame(at: moved)
                placeResizeHandle(at: moved)
            case let .resize(_, _, _, _, rect, snapBase):
                let scale = resizeScale(for: point, in: rect)
                let scaled = CGRect(x: rect.minX, y: rect.minY, width: rect.width * scale, height: rect.height * scale)
                let scaledSnap = CGRect(
                    x: rect.minX + (snapBase.minX - rect.minX) * scale,
                    y: rect.minY + (snapBase.minY - rect.minY) * scale,
                    width: snapBase.width * scale,
                    height: snapBase.height * scale
                )
                place(snapshotView, at: scaledSnap)
                placeFrame(at: scaled)
                placeResizeHandle(at: scaled)
            case .abandoned, nil:
                break
            }
        case .ended:
            switch drag {
            case .pending:
                // A tap: tapping off the selection (or resize handle) dismisses it.
                let pad = 14.0 / max(host.zoomScale, 0.25)
                if let rect = selectionRect, rect.insetBy(dx: -pad, dy: -pad).contains(point) { break }
                dismiss()
            case let .marquee(start):
                canvasView.panGestureRecognizer.isEnabled = true
                finishMarquee(from: start, to: point)
            case var .lasso(points):
                canvasView.panGestureRecognizer.isEnabled = true
                if let last = points.last, hypot(point.x - last.x, point.y - last.y) > 0.5 {
                    points.append(point)
                }
                finishLasso(points: points)
            case let .move(start, _, _, _, _):
                finishMove(dx: point.x - start.x, dy: point.y - start.y)
            case let .resize(_, _, _, _, rect, _):
                finishResize(scale: resizeScale(for: point, in: rect), anchor: rect.origin)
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

    private func resizeScale(for point: CGPoint, in rect: CGRect) -> CGFloat {
        let baseDiag = max(hypot(rect.width, rect.height), 1)
        let minW = min(24, max(4, rect.width * 0.25))
        let minH = min(24, max(4, rect.height * 0.25))
        let curW = max(minW, point.x - rect.minX)
        let curH = max(minH, point.y - rect.minY)
        let curDiag = hypot(curW, curH)
        return min(max(curDiag / baseDiag, 0.25), maxScale(for: rect))
    }

    /// Ink below the last page a note can have can't be scrolled to.
    private static let lastPageBottom = PageLayout.pageRect(PageLayout.maxPages - 1).maxY

    /// How far down `rect` (the ink's bounds plus 8 points) can still go.
    private static func roomBelow(_ rect: CGRect) -> CGFloat { max(0, lastPageBottom - (rect.maxY - 8)) }

    /// The largest scale that keeps the ink on the canvas: resizing grows
    /// right and down from the selection's top-left corner, and ink past the
    /// canvas edge or the last possible page can't be reached again.
    private func maxScale(for rect: CGRect) -> CGFloat {
        // The selection frame is the ink's bounds plus 8 points of padding.
        let inkRight = rect.maxX - 8
        let inkBottom = rect.maxY - 8
        var limit: CGFloat = 4
        if inkRight > rect.minX {
            limit = min(limit, (PageLayout.canvasWidth - rect.minX) / (inkRight - rect.minX))
        }
        if inkBottom > rect.minY {
            limit = min(limit, (Self.lastPageBottom - rect.minY) / (inkBottom - rect.minY))
        }
        return max(limit, 1) // ink already past an edge may shrink, not grow
    }

    /// Cancels any active move/resize drag synchronously, restoring the original
    /// drawing before hiding annotations or closing the note.
    func cancelActiveDrag() {
        abandonDrag()
        drag = nil
    }

    private func abandonDrag() {
        restoreLiftedInk()
        canvasView.panGestureRecognizer.isEnabled = true
        marquee.isHidden = true
        lassoView.isHidden = true
        drag = .abandoned
    }

    /// Puts back exactly the drawing from before a move or resize began; the
    /// selection stays where it was.
    private func restoreLiftedInk() {
        guard let base = dragBaseDrawing else { return }
        drag = nil
        canvasView.panGestureRecognizer.isEnabled = true
        host.setDrawingQuietly(base)
        layout()
        retireSnapshot()
    }

    // MARK: Marquee & Lasso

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
        keepCircleAction = nil
        select(indices, in: strokes)
    }

    private func updateLasso(_ points: [CGPoint]) {
        guard points.count >= 2 else { return }
        lassoView.isHidden = false
        canvasView.bringSubviewToFront(lassoView)
        lassoView.frame = canvasView.bounds
        let z = host.zoomScale
        let origin = canvasView.bounds.origin
        let localPoints = points.map { CGPoint(x: $0.x * z - origin.x, y: $0.y * z - origin.y) }
        lassoView.setPath(points: localPoints)
    }

    private func finishLasso(points: [CGPoint]) {
        lassoView.isHidden = true
        drag = nil
        guard points.count >= 3 else { return }
        let strokes = canvasView.drawing.strokes
        let indices = PenGestures.strokeIndices(inside: points, in: strokes, minimumFraction: 0.5)
        keepCircleAction = nil
        select(indices, in: strokes)
    }

    /// A stroke counts as boxed when it sits mostly inside the box.
    private static func stroke(_ stroke: PKStroke, isInside box: CGRect) -> Bool {
        let bounds = stroke.renderBounds
        guard !bounds.isNull, bounds.intersects(box) else { return false }
        if box.contains(bounds) { return true }
        let samples = PenGestures.visibleSamples(of: stroke)
        let inside = samples.filter(box.contains).count
        return !samples.isEmpty && Double(inside) / Double(samples.count) >= 0.5
    }

    /// Selects every stroke in the note.
    func selectAll() {
        let strokes = canvasView.drawing.strokes
        keepCircleAction = nil
        select(Array(strokes.indices), in: strokes)
    }

    /// Selects strokes enclosed by an automatic Circle-to-Lasso pen gesture,
    /// offering a one-tap "Keep Circle" button in case the circle was meant as ink.
    func selectFromCircleGesture(indices: [Int], onKeepCircle: @escaping () -> Void) {
        let strokes = canvasView.drawing.strokes
        let valid = indices.filter { $0 >= 0 && $0 < strokes.count }
        guard !valid.isEmpty else { return }
        keepCircleAction = onKeepCircle
        select(valid, in: strokes)
        startedByPen = true
    }

    private func select(_ indices: [Int], in strokes: [PKStroke]) {
        guard !indices.isEmpty else { clear(); return }
        selectedIndices = indices
        selectionRect = Self.frame(around: indices.map { strokes[$0] })
        menu.setShowsKeepCircle(keepCircleAction != nil)
        layout()
    }

    /// The strokes' bounds plus 8 points of padding.
    private static func frame(around strokes: [PKStroke]) -> CGRect {
        strokes.map(\.renderBounds).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -8, dy: -8)
    }

    // MARK: Moving & Resizing

    private func liftSnapshot(moving: [PKStroke], rect: CGRect) -> CGRect {
        let z = host.zoomScale
        let sharp = canvasView.traitCollection.displayScale * z
        let screen = canvasView.bounds
        let nearby = screen.insetBy(dx: -screen.width / 2, dy: -screen.height / 2)
            .applying(CGAffineTransform(scaleX: 1 / z, y: 1 / z))
        let pictured = rect.intersection(nearby)
        let snapRect = pictured.isNull ? rect : pictured
        let scale = Self.snapshotScale(for: snapRect, sharpest: sharp)
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = PKDrawing(strokes: moving).image(from: snapRect, scale: scale)
        }
        let snapshot = UIImageView(image: image)
        snapshot.contentMode = .scaleToFill
        canvasView.addSubview(snapshot)
        snapshotView = snapshot
        place(snapshot, at: snapRect)
        menu.isHidden = true
        canvasView.bringSubviewToFront(frameView)
        canvasView.bringSubviewToFront(resizeHandle)
        return snapRect
    }

    private func splitSelection(in base: PKDrawing) -> (rest: [PKStroke], moving: [PKStroke]) {
        let chosen = Set(selectedIndices)
        var rest: [PKStroke] = []
        var moving: [PKStroke] = []
        for (i, stroke) in base.strokes.enumerated() {
            if chosen.contains(i) { moving.append(stroke) } else { rest.append(stroke) }
        }
        return (rest, moving)
    }

    private func beginMove(at start: CGPoint, rect: CGRect) {
        let base = canvasView.drawing
        let (rest, moving) = splitSelection(in: base)
        guard !moving.isEmpty else { clear(); return }

        snapshotRect = liftSnapshot(moving: moving, rect: rect)
        drag = .move(start: start, base: base, rest: rest, moving: moving, rect: rect)
        canvasView.panGestureRecognizer.isEnabled = false
        host.setDrawingQuietly(PKDrawing(strokes: rest))
    }

    private func finishMove(dx: CGFloat, dy: CGFloat) {
        guard case let .move(_, base, rest, moving, rect) = drag else { return }
        drag = nil
        canvasView.panGestureRecognizer.isEnabled = true
        // Keep the selection on the canvas, but never push it when it wasn't
        // dragged (it may already overhang an edge by its padding).
        let clampedDX = min(max(dx, min(-rect.minX, 0)), max(PageLayout.canvasWidth - rect.maxX, 0))
        let clampedDY = min(max(dy, min(-rect.minY, 0)), Self.roomBelow(rect))
        if clampedDX != 0 || clampedDY != 0 {
            keepCircleAction = nil
            menu.setShowsKeepCircle(false)
        }
        let shift = CGAffineTransform(translationX: clampedDX, y: clampedDY)
        let moved = moving.map { stroke -> PKStroke in
            var s = stroke
            s.transform = s.transform.concatenating(shift)
            return s
        }
        if clampedDX == 0 && clampedDY == 0 {
            host.setDrawingQuietly(base)
        } else {
            host.commit(PKDrawing(strokes: rest + moved), previous: base, actionName: "Move")
        }

        let count = rest.count
        selectedIndices = clampedDX == 0 && clampedDY == 0 ? selectedIndices : Array(count..<(count + moved.count))
        selectionRect = rect.offsetBy(dx: clampedDX, dy: clampedDY)
        layout()
        retireSnapshot()
    }

    private func beginResize(at start: CGPoint, rect: CGRect) {
        let base = canvasView.drawing
        let (rest, moving) = splitSelection(in: base)
        guard !moving.isEmpty else { clear(); return }

        let snapRect = liftSnapshot(moving: moving, rect: rect)
        snapshotRect = snapRect
        drag = .resize(start: start, base: base, rest: rest, moving: moving, rect: rect, snapBase: snapRect)
        canvasView.panGestureRecognizer.isEnabled = false
        host.setDrawingQuietly(PKDrawing(strokes: rest))
    }

    private func finishResize(scale: CGFloat, anchor: CGPoint) {
        guard case let .resize(_, base, rest, moving, rect, _) = drag else { return }
        drag = nil
        canvasView.panGestureRecognizer.isEnabled = true
        if abs(scale - 1.0) >= 0.01 {
            keepCircleAction = nil
            menu.setShowsKeepCircle(false)
        }
        let t = CGAffineTransform(translationX: -anchor.x, y: -anchor.y)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: anchor.x, y: anchor.y))
        let scaled = moving.map { stroke -> PKStroke in
            var s = stroke
            s.transform = s.transform.concatenating(t)
            return s
        }
        if abs(scale - 1.0) < 0.01 {
            host.setDrawingQuietly(base)
        } else {
            host.commit(PKDrawing(strokes: rest + scaled), previous: base, actionName: "Resize")
        }

        let count = rest.count
        selectedIndices = abs(scale - 1.0) < 0.01 ? selectedIndices : Array(count..<(count + scaled.count))
        // From the ink itself: scaling the frame would scale its padding too,
        // and the next resize would let the ink past the edge.
        selectionRect = abs(scale - 1.0) < 0.01 ? rect : Self.frame(around: scaled)
        layout()
        retireSnapshot()
    }

    private func retireSnapshot() {
        let snapshot = snapshotView
        snapshotView = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { snapshot?.removeFromSuperview() }
    }

    // MARK: Menu actions

    private func duplicate() {
        guard let rect = selectionRect else { return }
        keepCircleAction = nil
        menu.setShowsKeepCircle(false)
        let base = canvasView.drawing
        let dx = min(24, max(-rect.minX, PageLayout.canvasWidth - rect.maxX))
        let dy: CGFloat = Self.roomBelow(rect) >= 24 ? 24 : -24
        let offset = CGAffineTransform(translationX: dx, y: dy)
        let strokes = base.strokes
        let copies = selectedIndices.compactMap { i -> PKStroke? in
            guard strokes.indices.contains(i) else { return nil }
            var s = strokes[i]
            s.transform = s.transform.concatenating(offset)
            return s
        }
        guard !copies.isEmpty else { return }
        host.commit(PKDrawing(strokes: strokes + copies), previous: base, actionName: "Duplicate")
        let start = strokes.count
        selectedIndices = Array(start..<(start + copies.count))
        selectionRect = rect.offsetBy(dx: dx, dy: dy)
        layout()
    }

    private func recolor(to color: UIColor) {
        let base = canvasView.drawing
        let chosen = Set(selectedIndices)
        guard !chosen.isEmpty else { return }
        keepCircleAction = nil
        menu.setShowsKeepCircle(false)
        let recolored = base.strokes.enumerated().map { idx, stroke -> PKStroke in
            guard chosen.contains(idx) else { return stroke }
            var s = stroke
            let alpha: CGFloat = s.ink.inkType == .marker ? Highlighter.opacity : 1.0
            s.ink = PKInk(s.ink.inkType, color: color.withAlphaComponent(alpha))
            return s
        }
        host.commit(PKDrawing(strokes: recolored), previous: base, actionName: "Recolor")
        layout()
    }

    private func deleteSelection() {
        let base = canvasView.drawing
        let chosen = Set(selectedIndices)
        let kept = base.strokes.enumerated().filter { !chosen.contains($0.offset) }.map(\.element)
        dismiss()
        host.commit(PKDrawing(strokes: kept), previous: base, actionName: "Delete")
    }

    private func keepCircle() {
        let action = keepCircleAction
        dismiss()
        action?()
    }

    // MARK: Layout

    /// The user is done with the selection.
    private func dismiss() {
        let backToPen = startedByPen
        clear()
        if backToPen { host.model.backToInk() }
    }

    func clear() {
        startedByPen = false
        selectedIndices = []
        selectionRect = nil
        keepCircleAction = nil
        frameView.isHidden = true
        resizeHandle.isHidden = true
        menu.isHidden = true
        menu.setShowsKeepCircle(false)
        marquee.isHidden = true
        lassoView.isHidden = true
    }

    /// Re-positions the selection views for the current zoom.
    func layout() {
        guard let rect = selectionRect else {
            frameView.isHidden = true
            resizeHandle.isHidden = true
            menu.isHidden = true
            return
        }
        frameView.isHidden = false
        canvasView.bringSubviewToFront(frameView)
        placeFrame(at: rect)
        placeResizeHandle(at: rect)
        if let snapshotView { place(snapshotView, at: snapshotRect) }
        guard !isDragging else { return }

        let z = host.zoomScale
        let box = CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
        let size = menu.intrinsicContentSize
        var y = box.minY - size.height - 12
        if y < canvasView.bounds.minY + 8 {
            y = box.maxY + 12
            if y + size.height > canvasView.bounds.maxY - 8, box.intersects(canvasView.bounds) {
                y = canvasView.bounds.minY + 8
            }
        }
        let minX = canvasView.bounds.minX + 8
        let maxX = canvasView.bounds.maxX - size.width - 8
        let x = maxX >= minX ? min(max(box.midX - size.width / 2, minX), maxX) : minX
        menu.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        menu.isHidden = false
        canvasView.bringSubviewToFront(menu)
    }

    /// Places the dashed frame. A selection can be the whole note, and a dashed
    /// outline that tall is too much to draw, so the parts off the screen are
    /// cut off, in steps that keep the dashes still while scrolling.
    private func placeFrame(at rect: CGRect) {
        let z = host.zoomScale
        let step: CGFloat = 100
        let above = max(0, ((canvasView.bounds.minY - rect.minY * z) / step).rounded(.down) - 1) * step
        let below = max(0, ((rect.maxY * z - canvasView.bounds.maxY) / step).rounded(.down) - 1) * step
        let height = rect.height * z - above - below
        guard height > 0 else { frameView.isHidden = true; return }
        frameView.isHidden = false
        frameView.frame = CGRect(x: rect.minX * z, y: rect.minY * z + above, width: rect.width * z, height: height)
    }

    private func placeResizeHandle(at rect: CGRect) {
        let z = host.zoomScale
        let size: CGFloat = 22
        let center = CGPoint(x: rect.maxX * z, y: rect.maxY * z)
        let visible = canvasView.bounds.insetBy(dx: -24, dy: -24).contains(center) && rect.height * z < canvasView.bounds.height * 2
        resizeHandle.isHidden = !visible
        if visible {
            resizeHandle.frame = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
            canvasView.bringSubviewToFront(resizeHandle)
        }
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

final class LassoPathView: UIView {
    private let shape = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        let tint = UIColor(red: 0.20, green: 0.42, blue: 0.90, alpha: 1)
        shape.fillColor = tint.withAlphaComponent(0.08).cgColor
        shape.strokeColor = tint.cgColor
        shape.lineWidth = 2.0
        shape.lineDashPattern = [6, 4]
        shape.lineJoin = .round
        shape.lineCap = .round
        layer.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setPath(points: [CGPoint]) {
        guard let first = points.first else { shape.path = nil; return }
        let p = UIBezierPath()
        p.move(to: first)
        for pt in points.dropFirst() { p.addLine(to: pt) }
        p.close()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = p.cgPath
        CATransaction.commit()
    }
}

final class ResizeHandleView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .white
        layer.cornerRadius = 11
        layer.borderWidth = 2.5
        layer.borderColor = UIColor(red: 0.20, green: 0.42, blue: 0.90, alpha: 1).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class SelectionMenuView: UIView {
    var onDuplicate: (() -> Void)?
    var onRecolor: ((UIColor) -> Void)?
    var onDelete: (() -> Void)?
    var onKeepCircle: (() -> Void)?

    private let stack = UIStackView()
    private var keepCircleButton: UIButton!

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.12, alpha: 0.94)
        layer.cornerRadius = 19
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.20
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
        stack.addArrangedSubview(recolorButton())
        keepCircleButton = button("Keep Ring", icon: "circle", color: UIColor(red: 0.56, green: 0.78, blue: 1, alpha: 1)) { [weak self] in self?.onKeepCircle?() }
        keepCircleButton.isHidden = true
        stack.addArrangedSubview(keepCircleButton)
        stack.addArrangedSubview(button("Delete", icon: "trash", color: UIColor(red: 1, green: 0.45, blue: 0.42, alpha: 1)) { [weak self] in self?.onDelete?() })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setShowsKeepCircle(_ show: Bool) {
        keepCircleButton.isHidden = !show
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: CGSize {
        let fitted = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return CGSize(width: ceil(fitted.width) + 12, height: 38)
    }

    private func recolorButton() -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = "Color"
        config.image = UIImage(systemName: "paintpalette", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.imagePadding = 5
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var a = attrs
            a.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
            return a
        }
        let btn = UIButton(configuration: config)
        btn.showsMenuAsPrimaryAction = true
        btn.menu = UIMenu(title: "Change Color", children: PenColor.palette.map { penColor in
            UIAction(title: penColor.name, image: Self.swatch(penColor.uiColor)) { [weak self] _ in
                self?.onRecolor?(penColor.uiColor)
            }
        })
        return btn
    }

    private static func swatch(_ color: UIColor) -> UIImage {
        let size = CGSize(width: 16, height: 16)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            ctx.cgContext.setFillColor(color.cgColor)
            ctx.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size))
        }.withRenderingMode(.alwaysOriginal)
    }

    private func button(_ title: String, icon: String, color: UIColor, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.imagePadding = 5
        config.baseForegroundColor = color
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var a = attrs
            a.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
            return a
        }
        return UIButton(configuration: config, primaryAction: UIAction { _ in action() })
    }
}
