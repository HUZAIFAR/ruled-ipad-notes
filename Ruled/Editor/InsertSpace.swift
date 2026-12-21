import PencilKit
import UIKit

/// The Insert Space tool: touch the page where the room is needed and drag
/// down. The ink below that point follows, and stays where it is let go; so
/// do the text boxes, images, sticky notes and tape below it on that page.
///
/// Only the touched page changes. Writing pushed off its bottom goes to the top
/// of a new page after it, so later pages keep their layout. PDF pages can't
/// take space (their printed content can't move), so the tool says so there.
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
    /// The same, on screen: a finger may scroll the page until the drag starts.
    private var pendingScreenY: CGFloat?
    /// The touch landed on a PDF page: it does nothing until it ends.
    private var ignoringTouch = false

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
            let page = PageLayout.pageIndex(atY: y)
            if page < host.model.pageCount, host.model.pdfPageIndex(for: page) != nil {
                ignoringTouch = true
                host.model.showToast("Insert Space doesn't work on PDF pages")
                return
            }
            pendingStart = y
            pendingScreenY = g.location(in: host.view).y
            showLine(at: y)
        case .changed:
            guard !ignoringTouch else { return }
            // Measured on screen: until the drag starts, a finger (with Draw
            // with Finger on) may still be scrolling the page, and a second
            // finger can still turn it into a scroll or zoom.
            if let start = pendingStart, let screenY = pendingScreenY, g.location(in: host.view).y - screenY > 3 {
                pendingStart = nil
                pendingScreenY = nil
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
            if !ignoringTouch, let drag { finish(drag, dy: max(0, y - drag.start)) }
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
            showRealInk()
        } else {
            canvasView.layer.mask = nil
            setScrolling(true)
        }
        pendingStart = nil
        pendingScreenY = nil
        ignoringTouch = false
        lineView.isHidden = true
    }

    // MARK: Moving the ink

    private func begin(at y: CGFloat) {
        let page = PageLayout.pageIndex(atY: y)
        let moving = canvasView.drawing.strokes.filter { stroke in
            let middle = stroke.renderBounds.midY
            return middle > y && PageLayout.pageIndex(atY: middle) == page
        }
        if moving.isEmpty {
            // No ink to lift, but text boxes, images, stickies or tape may move.
            guard host.hasOverlays(below: y, onPage: page) else { return } // nothing to push
            drag = Drag(start: y, page: page, rect: .null)
            setScrolling(false)
            return
        }

        let inkRect = moving.map(\.renderBounds).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -2, dy: -2)
        // Only what is on the screen is pictured: the page doesn't scroll
        // during the drag, and the picture only moves down.
        let z = max(host.zoomScale, 0.01)
        let screen = canvasView.bounds.insetBy(dx: -20, dy: -20).applying(CGAffineTransform(scaleX: 1 / z, y: 1 / z))
        let onScreen = inkRect.intersection(screen)
        let rect = onScreen.isEmpty ? CGRect(x: inkRect.minX, y: inkRect.minY, width: 1, height: 1) : onScreen
        let scale = BoxSelection.snapshotScale(for: rect, sharpest: canvasView.traitCollection.displayScale * z)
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
        hideRealInk(in: inkRect)
        setScrolling(false) // the picture doesn't scroll with the page
    }

    private func finish(_ drag: Drag, dy: CGFloat) {
        guard dy > 0 else { return }
        guard host.insertSpace(dy, at: drag.start, page: drag.page) else {
            host.model.showToast("Page limit reached (\(PageLayout.maxPages))")
            return
        }
        self.drag = nil
        showRealInk()
        onFinish?()
    }

    /// Where one thing on the page goes when space is added.
    enum Move: Equatable {
        case stays
        /// Down by this much, on the same page.
        case down(CGFloat)
        /// Down by this much, onto the next page (a page is added after the
        /// touched one).
        case toNextPage(CGFloat)
    }

    /// Where each of `boxes` (ink and overlays, in drawing coordinates) goes
    /// with `dy` of space added at `y` on page `page`, and whether a page is
    /// added. Nil when writing would run off the page and the note can't take
    /// another one.
    static func plan(_ dy: CGFloat, at y: CGFloat, page: Int, boxes: [CGRect],
                     style: PaperStyle, canAddPage: Bool) -> (moves: [Move], addsPage: Bool)? {
        let pageRect = PageLayout.pageRect(page)
        func isMoving(_ box: CGRect) -> Bool {
            box.midY > y && PageLayout.pageIndex(atY: box.midY) == page
        }

        /// Taller than writing (a divider, a margin line, a big image), or
        /// starting well above the touch: it doesn't fit, but isn't a line of
        /// writing to carry over. Unless so much space is added that a good
        /// part of it would be cut off, it doesn't start a new page.
        func isTall(_ box: CGRect) -> Bool {
            if box.minY < y - PageLayout.lineSpacing * 1.5 { return true }
            return box.height > pageRect.height / 2 && box.maxY + dy - pageRect.maxY < pageRect.height / 4
        }

        // The top of the first writing that no longer fits. Everything from
        // there down goes to the new page, so a line of writing isn't split by
        // one letter that hangs lower than the rest.
        let overflowTop = boxes.filter { isMoving($0) && !isTall($0) && $0.maxY + dy > pageRect.maxY }.map(\.minY).min()
        if overflowTop != nil, !canAddPage { return nil }

        // Moved up by whole lines, so the writing still sits on the ruling.
        var toNewPage: CGFloat = 0
        if let overflowTop {
            let pitch = style == .grid || style == .dotted ? PageLayout.gridSpacing : PageLayout.lineSpacing
            // On Cornell paper the first line is one down from the header.
            let firstLineTop = pageRect.minY + PageLayout.firstLineY - (style == .cornell ? 0 : pitch)
            let lines = max(0, ((overflowTop - firstLineTop) / pitch).rounded(.down))
            toNewPage = PageLayout.pageStride - lines * pitch
        }

        let moves = boxes.map { box -> Move in
            if isMoving(box) {
                if let overflowTop, isTall(box) ? box.minY >= overflowTop : box.midY >= overflowTop {
                    return .toNextPage(toNewPage)
                }
                guard isTall(box), box.maxY + dy > pageRect.maxY else { return .down(dy) }
                // A tall one goes down as far as it fits, or stays when it
                // starts above the touch.
                let room = box.minY < y ? 0 : max(0, pageRect.maxY - box.maxY)
                return room > 0 ? .down(room) : .stays
            }
            if overflowTop != nil, PageLayout.pageIndex(atY: box.midY) > page {
                return .toNextPage(PageLayout.pageStride)
            }
            return .stays
        }
        return (moves, overflowTop != nil)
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

    private func showRealInk() {
        let snapshot = snapshotView
        snapshotView = nil
        setScrolling(true)
        canvasView.layer.mask = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { snapshot?.removeFromSuperview() }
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
