import PencilKit
import UIKit

/// The Insert Space tool: touch the page where the room is needed and drag
/// down. The ink below that point follows, and stays where it is let go.
///
/// Only the touched page changes. Writing pushed off its bottom goes to the top
/// of a new page after it, so later pages keep their layout.
///
/// While dragging, the note itself is untouched: the ink being pushed is masked
/// out and a picture of it moves instead. The drawing changes once, on release,
/// as PencilKit can leave a patch of ink blank when it is replaced twice quickly.
final class InsertSpace: NSObject, UIGestureRecognizerDelegate {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    /// A press with no delay, so the line appears the moment the Pencil lands.
    private let press = UILongPressGestureRecognizer()
    private let lineView = SpaceLineView()
    private var snapshotView: UIImageView?

    private struct Drag {
        let start: CGFloat
        let page: Int
        /// Where the lifted ink was, in drawing coordinates.
        let rect: CGRect
    }
    private var drag: Drag?
    /// Where the touch landed, until it has moved enough to count as a drag.
    private var pendingStart: CGFloat?

    /// Called after space has been added.
    var onFinish: (() -> Void)?

    var isEnabled = false {
        didSet {
            press.isEnabled = isEnabled
            if !isEnabled { cancel() }
        }
    }

    var allowsFinger = false {
        didSet {
            let types: [UITouch.TouchType] = allowsFinger ? [.pencil, .direct] : [.pencil]
            press.allowedTouchTypes = types.map { NSNumber(value: $0.rawValue) }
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
        allowsFinger = false
        isEnabled = false
        lineView.isHidden = true
        // Beside the canvas rather than in it, so the mask doesn't hide it.
        host.view.insertSubview(lineView, aboveSubview: canvas)
    }

    // MARK: Gesture

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === canvasView.panGestureRecognizer || other === canvasView.pinchGestureRecognizer
    }

    @objc private func handlePress(_ g: UILongPressGestureRecognizer) {
        if g.numberOfTouches > 1 { // a second finger landed: scroll or zoom instead
            cancel()
            return
        }
        let z = max(host.zoomScale, 0.01)
        let y = g.location(in: canvasView).y / z

        switch g.state {
        case .began:
            pendingStart = y
            showLine(at: y)
        case .changed:
            if let start = pendingStart, (y - start) * z > 3 {
                pendingStart = nil
                begin(at: start)
            }
            if let drag {
                let dy = max(0, y - drag.start)
                place(snapshotView, at: drag.rect.offsetBy(dx: 0, dy: dy))
                showLine(at: drag.start + dy)
            } else {
                showLine(at: y)
            }
        case .ended:
            if let drag { finish(drag, dy: max(0, y - drag.start)) }
            cancel()
        case .cancelled, .failed:
            cancel()
        default:
            break
        }
    }

    /// Ends the touch. Ink that was not dropped shows where it always was.
    func cancel() {
        if drag != nil {
            drag = nil
            showRealInk(immediate: true)
        } else {
            canvasView.layer.mask = nil
            setScrolling(true)
        }
        pendingStart = nil
        lineView.isHidden = true
    }

    // MARK: Moving the ink

    private func begin(at y: CGFloat) {
        let page = PageLayout.pageIndex(atY: y)
        let moving = canvasView.drawing.strokes.filter { stroke in
            let middle = stroke.renderBounds.midY
            return middle > y && PageLayout.pageIndex(atY: middle) == page
        }
        guard !moving.isEmpty else { return } // nothing below the line to push

        let rect = moving.map(\.renderBounds).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -2, dy: -2)
        let sharp = canvasView.traitCollection.displayScale * host.zoomScale
        let scale = min(sharp, BoxSelection.maxSnapshotSide / max(rect.width, rect.height, 1))
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = PKDrawing(strokes: moving).image(from: rect, scale: scale)
        }
        let snapshot = UIImageView(image: image)
        snapshot.contentMode = .scaleToFill
        host.view.insertSubview(snapshot, aboveSubview: canvasView)
        snapshotView = snapshot
        place(snapshot, at: rect)

        drag = Drag(start: y, page: page, rect: rect)
        hideRealInk(in: rect)
        setScrolling(false) // the picture doesn't scroll with the page
    }

    private func finish(_ drag: Drag, dy: CGFloat) {
        guard dy > 0 else { return }
        let before = canvasView.drawing
        guard let result = Self.adding(dy, at: drag.start, page: drag.page, to: before.strokes,
                                       style: host.model.paperStyle,
                                       canAddPage: host.model.pageCount < PageLayout.maxPages) else {
            host.model.showToast("Page limit reached (\(PageLayout.maxPages))")
            return
        }
        self.drag = nil
        if result.addsPage {
            host.commitInsertSpaceOverflow(newDrawing: PKDrawing(strokes: result.strokes), previous: before, after: drag.page)
        } else {
            host.commit(PKDrawing(strokes: result.strokes), previous: before, actionName: "Insert Space")
        }
        showRealInk(immediate: true)
        onFinish?()
    }

    /// The strokes with `dy` of space added at `y` on page `page`. Nil when the
    /// writing would run off the page and the note can't take another one.
    static func adding(_ dy: CGFloat, at y: CGFloat, page: Int, to strokes: [PKStroke],
                       style: PaperStyle, canAddPage: Bool) -> (strokes: [PKStroke], addsPage: Bool)? {
        let pageRect = PageLayout.pageRect(page)
        let boxes = strokes.map(\.renderBounds)
        func isMoving(_ box: CGRect) -> Bool {
            box.midY > y && PageLayout.pageIndex(atY: box.midY) == page
        }

        // The top of the first writing that no longer fits. Everything from
        // there down goes to the new page, so a line of writing isn't split by
        // one letter that hangs lower than the rest.
        let overflowTop = boxes.filter { isMoving($0) && $0.maxY + dy > pageRect.maxY }.map(\.minY).min()
        if overflowTop != nil, !canAddPage { return nil }

        // Moved up by whole lines, so the writing still sits on the ruling.
        var toNewPage: CGFloat = 0
        if let overflowTop {
            let pitch = style == .grid ? PageLayout.gridSpacing : PageLayout.lineSpacing
            let firstLineTop = pageRect.minY + PageLayout.firstLineY - pitch
            let lines = max(0, ((overflowTop - firstLineTop) / pitch).rounded(.down))
            toNewPage = PageLayout.pageStride - lines * pitch
        }

        let moved = zip(strokes, boxes).map { stroke, box -> PKStroke in
            let shift: CGFloat
            if isMoving(box) {
                if let overflowTop, box.midY >= overflowTop { shift = toNewPage } else { shift = dy }
            } else if overflowTop != nil, PageLayout.pageIndex(atY: box.midY) > page {
                shift = PageLayout.pageStride
            } else {
                return stroke
            }
            var s = stroke
            s.transform = s.transform.concatenating(CGAffineTransform(translationX: 0, y: shift))
            return s
        }
        return (moved, overflowTop != nil)
    }

    // MARK: Views

    private func showLine(at y: CGFloat) {
        let z = max(host.zoomScale, 0.01)
        lineView.isHidden = false
        host.view.bringSubviewToFront(lineView)
        let frame = CGRect(x: PageLayout.sideMargin * z, y: y * z - SpaceLineView.height / 2,
                           width: PageLayout.pageSize.width * z, height: SpaceLineView.height)
        lineView.frame = canvasView.convert(frame, to: host.view)
    }

    private func place(_ view: UIView?, at rect: CGRect) {
        let z = max(host.zoomScale, 0.01)
        let frame = CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
        view?.frame = canvasView.convert(frame, to: host.view)
    }

    /// Masks the band of the canvas that holds the ink being pushed.
    private func hideRealInk(in rect: CGRect) {
        let z = max(host.zoomScale, 0.01)
        let screen = canvasView.bounds
        let band = CGRect(x: screen.minX, y: rect.minY * z, width: screen.width, height: rect.height * z)
            .intersection(screen)
        guard !band.isNull else { return }
        let mask = CAShapeLayer()
        mask.frame = screen
        let path = CGMutablePath()
        path.addRect(CGRect(origin: .zero, size: screen.size))
        path.addRect(band.offsetBy(dx: -screen.minX, dy: -screen.minY))
        mask.path = path
        mask.fillRule = .evenOdd
        canvasView.layer.mask = mask
    }

    private func showRealInk(immediate: Bool = false) {
        let snapshot = snapshotView
        snapshotView = nil
        setScrolling(true)
        if immediate {
            canvasView.layer.mask = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { snapshot?.removeFromSuperview() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                snapshot?.removeFromSuperview()
                if self?.drag == nil { self?.canvasView.layer.mask = nil }
            }
        }
    }

    private func setScrolling(_ on: Bool) {
        canvasView.panGestureRecognizer.isEnabled = on
        canvasView.pinchGestureRecognizer?.isEnabled = on
    }
}

/// The line that marks where space is being added.
private final class SpaceLineView: UIView {
    static let height: CGFloat = 12

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        let tint = UIColor(red: 0.20, green: 0.42, blue: 0.90, alpha: 1)
        let line = UIView(frame: CGRect(x: 0, y: Self.height / 2 - 1, width: 0, height: 2))
        line.autoresizingMask = .flexibleWidth
        let handle = UIView(frame: CGRect(x: 0, y: 0, width: Self.height, height: Self.height))
        handle.layer.cornerRadius = Self.height / 2
        for v in [line, handle] {
            v.backgroundColor = tint
            addSubview(v)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
