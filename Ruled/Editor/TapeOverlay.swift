import PencilKit
import UIKit

/// Passthrough overlay that draws Active Recall Tape strips and lets the user
/// tap any strip to peel/reveal or re-cover it, and draw new strips when `.tape`
/// is selected.
final class TapeOverlay: UIView, UIGestureRecognizerDelegate {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    private(set) var strips: [TapeStrip] = []
    private var previewStrip: TapeStrip?
    private var isDrawingMode = false
    private var allowsFinger = false
    private var activeColor: TapeColor = .amber
    private let drawGesture = UILongPressGestureRecognizer()
    private let deleteGesture = UILongPressGestureRecognizer()
    private var didMoveDuringDraw = false
    /// True only while THIS overlay has turned the canvas pan off for a finger
    /// tape stroke, so we never re-enable a pan that BoxSelection, InsertSpace or
    /// LaserPointer turned off for their own gestures.
    private var didDisableCanvasPan = false

    var areHidden = false {
        didSet {
            isHidden = areHidden
            if areHidden { cancelDrawing() }
        }
    }

    var onChange: (([TapeStrip]) -> Void)?

    init(host: CanvasViewController) {
        self.host = host
        super.init(frame: .zero)
        backgroundColor = .clear
        contentMode = .redraw
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(on canvas: PKCanvasView) {
        drawGesture.addTarget(self, action: #selector(handleDraw(_:)))
        drawGesture.minimumPressDuration = 0
        drawGesture.allowableMovement = .greatestFiniteMagnitude
        drawGesture.delegate = self
        drawGesture.isEnabled = false
        canvas.addGestureRecognizer(drawGesture)

        // Finger tap anywhere on the canvas peels/reveals a tape strip (never triggered by Pencil ink dots!).
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.delegate = self
        canvas.addGestureRecognizer(tap)

        // Long press in tape mode deletes the strip (only when stationary, never on palm/multi-touch).
        deleteGesture.addTarget(self, action: #selector(handleLongPress(_:)))
        deleteGesture.minimumPressDuration = 0.55
        deleteGesture.allowableMovement = 8
        deleteGesture.delegate = self
        deleteGesture.isEnabled = false
        canvas.addGestureRecognizer(deleteGesture)
    }

    func setDrawingMode(_ enabled: Bool, allowsFinger: Bool, color: TapeColor) {
        if !enabled { cancelDrawing() }
        isDrawingMode = enabled
        self.allowsFinger = allowsFinger
        activeColor = color
        drawGesture.isEnabled = enabled
        deleteGesture.isEnabled = enabled
        let types: [UITouch.TouchType] = allowsFinger ? [.pencil, .direct] : [.pencil]
        let nsTypes = types.map { NSNumber(value: $0.rawValue) }
        drawGesture.allowedTouchTypes = nsTypes
        deleteGesture.allowedTouchTypes = nsTypes
    }

    func setStrips(_ newStrips: [TapeStrip]) {
        strips = newStrips
        setNeedsDisplay()
    }

    func revealAll() {
        var changed = false
        for i in strips.indices where !strips[i].isRevealed {
            strips[i].isRevealed = true
            changed = true
        }
        guard changed else { return }
        setNeedsDisplay()
        onChange?(strips)
    }

    func coverAll() {
        var changed = false
        for i in strips.indices where strips[i].isRevealed {
            strips[i].isRevealed = false
            changed = true
        }
        guard changed else { return }
        setNeedsDisplay()
        onChange?(strips)
    }

    // Never intercept empty touches directly — gestures live on canvasView.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === drawGesture {
            if allowsFinger {
                return other === canvasView.pinchGestureRecognizer
            }
            return other === canvasView.panGestureRecognizer || other === canvasView.pinchGestureRecognizer
        }
        return true
    }

    private func pageAndPoint(from g: UIGestureRecognizer) -> (page: Int, point: CGPoint) {
        let z = max(host.zoomScale, 0.01)
        let raw = g.location(in: canvasView)
        let canvasPt = CGPoint(x: raw.x / z, y: raw.y / z)
        let page = min(max(0, PageLayout.pageIndex(atY: canvasPt.y)), host.model.pageCount - 1)
        let rect = PageLayout.pageRect(page)
        return (page, CGPoint(x: canvasPt.x - rect.minX, y: canvasPt.y - rect.minY))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard !isHidden, g.state == .ended else { return }
        if host.model.fingerDrawing {
            let t = host.model.tool
            if t == .pen || t == .highlighter || t == .eraser { return }
        }
        let (page, pt) = pageAndPoint(from: g)
        let pad = 8 / max(host.zoomScale, 0.25)
        if let idx = strips.lastIndex(where: { $0.pageIndex == page && $0.contains(pagePoint: pt, padding: pad) }) {
            strips[idx].isRevealed.toggle()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            setNeedsDisplay()
            onChange?(strips)
        }
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard !isHidden, isDrawingMode, g.state == .began, g.numberOfTouches == 1, !didMoveDuringDraw else { return }
        let (page, pt) = pageAndPoint(from: g)
        let pad = 8 / max(host.zoomScale, 0.25)
        if let idx = strips.lastIndex(where: { $0.pageIndex == page && $0.contains(pagePoint: pt, padding: pad) }) {
            strips.remove(at: idx)
            previewStrip = nil
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            setNeedsDisplay()
            onChange?(strips)
            host.model.showToast("Tape removed")
        }
    }

    /// Drops any in-progress strip and gives the canvas its scrolling back.
    /// Safe to call at any time (tool change, hide, teardown).
    func cancelDrawing() {
        restoreCanvasPan()
        guard previewStrip != nil || didMoveDuringDraw else { return }
        previewStrip = nil
        didMoveDuringDraw = false
        setNeedsDisplay()
    }

    private func restoreCanvasPan() {
        guard didDisableCanvasPan else { return }
        didDisableCanvasPan = false
        canvasView.panGestureRecognizer.isEnabled = true
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { cancelDrawing() }
    }

    @objc private func handleDraw(_ g: UILongPressGestureRecognizer) {
        guard !isHidden, isDrawingMode else {
            cancelDrawing()
            return
        }
        if g.numberOfTouches > 1 {
            cancelDrawing()
            return
        }
        let (page, pt) = pageAndPoint(from: g)
        switch g.state {
        case .began:
            if allowsFinger && canvasView.panGestureRecognizer.isEnabled {
                canvasView.panGestureRecognizer.isEnabled = false
                didDisableCanvasPan = true
            }
            didMoveDuringDraw = false
            previewStrip = TapeStrip(pageIndex: page, x1: pt.x, y1: pt.y, x2: pt.x, y2: pt.y,
                                     thickness: 28, color: activeColor, isRevealed: false)
        case .changed:
            guard var s = previewStrip else { return }
            let rect = PageLayout.pageRect(s.pageIndex)
            let z = max(host.zoomScale, 0.01)
            let raw = g.location(in: canvasView)
            let x2 = raw.x / z - rect.minX
            var y2 = raw.y / z - rect.minY
            if hypot(x2 - s.x1, y2 - s.y1) * z > 8 { didMoveDuringDraw = true }
            // Snap nearly horizontal strips straight so covering lines feels crisp!
            if abs(y2 - s.y1) < 12 && abs(x2 - s.x1) > 20 { y2 = s.y1 }
            s.x2 = min(max(x2, 8), PageLayout.pageSize.width - 8)
            s.y2 = min(max(y2, 8), PageLayout.pageSize.height - 8)
            previewStrip = s
            setNeedsDisplay()
        case .ended:
            restoreCanvasPan()
            if let s = previewStrip, s.length >= 16 {
                strips.append(s)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onChange?(strips)
            }
            previewStrip = nil
            didMoveDuringDraw = false
            setNeedsDisplay()
        case .cancelled, .failed:
            cancelDrawing()
        default:
            break
        }
    }

    override func draw(_ rect: CGRect) {
        guard !isHidden, let ctx = UIGraphicsGetCurrentContext() else { return }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin

        let all = previewStrip.map { strips + [$0] } ?? strips
        for strip in all {
            let page = PageLayout.pageRect(strip.pageIndex)
            let centerScreen = CGPoint(x: (page.minX + strip.center.x) * z - origin.x,
                                       y: (page.minY + strip.center.y) * z - origin.y)
            let len = strip.length * z
            let thick = strip.thickness * z
            let roughBox = CGRect(x: centerScreen.x - len / 2 - thick,
                                  y: centerScreen.y - len / 2 - thick,
                                  width: len + thick * 2,
                                  height: len + thick * 2)
            guard roughBox.intersects(rect) else { continue }

            ctx.saveGState()
            ctx.translateBy(x: centerScreen.x, y: centerScreen.y)
            ctx.rotate(by: strip.angle)
            let stripRect = CGRect(x: -len / 2, y: -thick / 2, width: len, height: thick)
            let path = UIBezierPath(roundedRect: stripRect, cornerRadius: max(3, 5 * z))

            if strip.isRevealed {
                // Translucent peeled state: dashed outline so you know tape lives here.
                ctx.setFillColor(strip.color.uiColor.withAlphaComponent(0.10).cgColor)
                ctx.addPath(path.cgPath)
                ctx.fillPath()
                ctx.setStrokeColor(strip.color.uiColor.withAlphaComponent(0.65).cgColor)
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [6, 4])
                ctx.addPath(path.cgPath)
                ctx.strokePath()
            } else {
                // Opaque tape with subtle diagonal masking-tape sheen.
                ctx.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: UIColor(white: 0, alpha: 0.16).cgColor)
                ctx.setFillColor(strip.color.uiColor.cgColor)
                ctx.addPath(path.cgPath)
                ctx.fillPath()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)

                ctx.saveGState()
                ctx.addPath(path.cgPath)
                ctx.clip()
                ctx.setStrokeColor(strip.color.stripeUI.cgColor)
                ctx.setLineWidth(max(2, 4 * z))
                var sx = stripRect.minX - thick
                let step = max(10, 14 * z)
                while sx < stripRect.maxX + thick {
                    ctx.move(to: CGPoint(x: sx, y: stripRect.maxY))
                    ctx.addLine(to: CGPoint(x: sx + thick * 0.7, y: stripRect.minY))
                    sx += step
                }
                ctx.strokePath()
                ctx.restoreGState()
            }
            ctx.restoreGState()
        }
    }
}
