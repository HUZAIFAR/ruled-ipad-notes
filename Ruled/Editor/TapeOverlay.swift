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
    private let peelGesture = UITapGestureRecognizer()
    private var didMoveDuringDraw = false
    /// The strip being held to remove it, shown faded; it goes when the touch
    /// lifts without having moved.
    private var heldStrip: (id: UUID, start: CGPoint)? {
        didSet {
            if let old = oldValue?.id { stripLayers[old]?.opacity = 1 }
            if let held = heldStrip?.id { stripLayers[held]?.opacity = 0.4 }
        }
    }
    /// True only while THIS overlay has turned the canvas pan off for a finger
    /// tape stroke, so we never re-enable a pan that BoxSelection, InsertSpace or
    /// LaserPointer turned off for their own gestures.
    private var didDisableCanvasPan = false

    private var stripLayers: [UUID: TapeStripLayer] = [:]
    private var reusableStripLayers: [TapeStripLayer] = []
    private var previewLayer: TapeStripLayer?
    private var lastLayoutZoom: CGFloat = 1
    private var rasterZoom: CGFloat = 1
    private var rasterWork: DispatchWorkItem?

    var areHidden = false {
        didSet {
            isHidden = areHidden
            if areHidden { cancelDrawing() }
            layoutStrips()
        }
    }

    var onChange: (([TapeStrip]) -> Void)?
    /// Called when a strip is added or removed, with the strips before and
    /// after and an Undo menu name, so the host can register undo. Peeling and
    /// re-covering (one strip or all) are study actions and aren't reported.
    var onUndoableChange: ((_ before: [TapeStrip], _ after: [TapeStrip], _ actionName: String) -> Void)?

    init(host: CanvasViewController) {
        self.host = host
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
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
        let tap = peelGesture
        tap.addTarget(self, action: #selector(handleTap(_:)))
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

    /// A tap that opens a text box for editing (e.g. one under peeled tape)
    /// must not also re-cover the tape; the text-box tap fails at once when it
    /// has nothing to do (including over covering tape), so peeling isn't delayed.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === peelGesture && other.name == TextBoxesOverlay.tapGestureName
    }

    /// True when `canvasPoint` (canvas content coordinates at zoom 1) lies under
    /// a strip that is currently covering (not peeled): touches there belong to
    /// the tape, not to what it hides.
    func isCovered(canvasPoint: CGPoint) -> Bool {
        guard !isHidden, !strips.isEmpty, canvasPoint.x.isFinite, canvasPoint.y.isFinite else { return false }
        let page = PageLayout.pageIndex(atY: canvasPoint.y)
        let rect = PageLayout.pageRect(page)
        let local = CGPoint(x: canvasPoint.x - rect.minX, y: canvasPoint.y - rect.minY)
        return strips.contains { !$0.isRevealed && $0.pageIndex == page && $0.contains(pagePoint: local, padding: 0) }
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

    /// The strip a touch is meant for: one still covering before a peeled one
    /// lying over it, and one right under the touch before one just beside it.
    private func hitStrip(on page: Int, at point: CGPoint) -> Int? {
        for padding in [0, 8 / max(host.zoomScale, 0.25)] {
            func hit(_ strip: TapeStrip) -> Bool {
                strip.pageIndex == page && strip.contains(pagePoint: point, padding: padding)
            }
            if let index = strips.lastIndex(where: { !$0.isRevealed && hit($0) }) ?? strips.lastIndex(where: hit) {
                return index
            }
        }
        return nil
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard !isHidden, g.state == .ended else { return }
        if host.model.fingerDrawing {
            let t = host.model.tool
            if t == .pen || t == .highlighter || t == .eraser { return }
        }
        let (page, pt) = pageAndPoint(from: g)
        if let idx = hitStrip(on: page, at: pt) {
            strips[idx].isRevealed.toggle()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            setNeedsDisplay()
            onChange?(strips)
        }
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard !isHidden, isDrawingMode else {
            heldStrip = nil
            return
        }
        let location = g.location(in: self)
        switch g.state {
        case .began:
            let (page, pt) = pageAndPoint(from: g)
            guard g.numberOfTouches == 1, !didMoveDuringDraw, let idx = hitStrip(on: page, at: pt) else { return }
            heldStrip = (strips[idx].id, location)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .changed:
            // Moving on means drawing a new strip that starts on this one.
            if let held = heldStrip, hypot(location.x - held.start.x, location.y - held.start.y) > 8
                || (previewStrip?.length ?? 0) >= 16 { heldStrip = nil }
        case .ended:
            guard let held = heldStrip else { return }
            heldStrip = nil
            removeStrip(held.id)
        default:
            heldStrip = nil
        }
    }

    private func removeStrip(_ id: UUID) {
        guard let idx = strips.firstIndex(where: { $0.id == id }) else { return }
        let before = strips
        strips.remove(at: idx)
        previewStrip = nil
        setNeedsDisplay()
        onChange?(strips)
        onUndoableChange?(before, strips, "Remove Tape")
        host.model.showToast("Tape removed")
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
                let before = strips
                strips.append(s)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onChange?(strips)
                onUndoableChange?(before, strips, "Add Tape")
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

    // MARK: Rendering (one layer per on-screen strip)

    /// The canvas calls this on every scroll/zoom frame (via `refreshPaper()`).
    /// Nothing is drawn: on-screen strips are layers that are only moved, and it
    /// returns immediately when the note has no tape.
    override func setNeedsDisplay() {
        layoutStrips()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutStrips()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        layoutStrips()
    }

    /// False when there's no tape (or it's hidden): the per-frame scroll/zoom
    /// refresh can skip this view entirely.
    var needsRedrawOnScroll: Bool { (!strips.isEmpty || previewStrip != nil) && !isHidden }

    func layoutStrips() {
        guard needsRedrawOnScroll, window != nil else {
            if !stripLayers.isEmpty || previewLayer != nil { removeAllStripLayers() }
            return
        }
        let z = max(host.zoomScale, 0.01)
        noteZoom(z)
        let origin = canvasView.bounds.origin
        let visible = bounds.insetBy(dx: -40, dy: -40)
        let screenScale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        var onScreen = Set<UUID>()

        for (index, strip) in strips.enumerated() {
            guard let frame = screenPlacement(of: strip, zoom: z, origin: origin),
                  frame.box.intersects(visible) else { continue }
            onScreen.insert(strip.id)
            let layer = stripLayers[strip.id] ?? makeStripLayer(for: strip.id)
            layer.zPosition = CGFloat(index)
            layer.configure(with: strip, rasterZoom: rasterZoom, screenScale: screenScale)
            layer.place(center: frame.center, angle: strip.angle, zoom: z)
        }
        for (id, layer) in stripLayers where !onScreen.contains(id) {
            stripLayers[id] = nil
            layer.removeFromSuperlayer()
            if reusableStripLayers.count < 12 { reusableStripLayers.append(layer) }
        }

        if let preview = previewStrip, let frame = screenPlacement(of: preview, zoom: z, origin: origin) {
            let layer = previewLayer ?? {
                let l = TapeStripLayer()
                self.layer.addSublayer(l)
                previewLayer = l
                return l
            }()
            layer.zPosition = CGFloat(strips.count + 1)
            layer.configure(with: preview, rasterZoom: rasterZoom, screenScale: screenScale)
            layer.place(center: frame.center, angle: preview.angle, zoom: z)
        } else if let layer = previewLayer {
            layer.removeFromSuperlayer()
            previewLayer = nil
        }
    }

    private func screenPlacement(of strip: TapeStrip, zoom z: CGFloat,
                                 origin: CGPoint) -> (center: CGPoint, box: CGRect)? {
        guard strip.length.isFinite, strip.thickness.isFinite else { return nil }
        let page = PageLayout.pageRect(strip.pageIndex)
        let center = CGPoint(x: (page.minX + strip.center.x) * z - origin.x,
                             y: (page.minY + strip.center.y) * z - origin.y)
        let reach = (strip.length / 2 + strip.thickness) * z
        return (center, CGRect(x: center.x - reach, y: center.y - reach, width: reach * 2, height: reach * 2))
    }

    private func makeStripLayer(for id: UUID) -> TapeStripLayer {
        let layer = reusableStripLayers.popLast() ?? TapeStripLayer()
        layer.opacity = 1
        self.layer.addSublayer(layer)
        stripLayers[id] = layer
        return layer
    }

    private func removeAllStripLayers() {
        for layer in stripLayers.values { layer.removeFromSuperlayer() }
        stripLayers.removeAll()
        reusableStripLayers.removeAll()
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
    }

    /// While pinching, strips are scaled by their transform; once the zoom has
    /// settled they are re-rasterized at the new scale so edges stay crisp.
    private func noteZoom(_ z: CGFloat) {
        guard abs(z - lastLayoutZoom) > 0.0001 else { return }
        lastLayoutZoom = z
        rasterWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rasterWork = nil
            self.rasterZoom = self.lastLayoutZoom
            self.layoutStrips()
        }
        rasterWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
}

/// One tape strip, built in page points and placed with a rotate+scale
/// transform. Paths are rebuilt only when the strip's look changes; the shadow
/// uses an explicit shadowPath so it costs no offscreen pass.
private final class TapeStripLayer: CALayer {
    private struct Look: Equatable {
        var length: CGFloat
        var thickness: CGFloat
        var color: TapeColor
        var isRevealed: Bool
    }

    private static let cornerRadius: CGFloat = 5
    private static let stripeWidth: CGFloat = 4
    private static let stripeStep: CGFloat = 14

    private let fill = TapeShapeLayer()
    private let stripes = TapeShapeLayer()
    private var look: Look?
    private var appliedRaster: (zoom: CGFloat, scale: CGFloat)?

    override init() {
        super.init()
        shadowColor = UIColor.black.cgColor
        shadowOffset = CGSize(width: 0, height: 1.5)
        addSublayer(fill)
        addSublayer(stripes)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func action(forKey event: String) -> CAAction? { nil }

    func configure(with strip: TapeStrip, rasterZoom: CGFloat, screenScale: CGFloat) {
        let newLook = Look(length: max(strip.length, 0.5), thickness: max(strip.thickness, 0.5),
                           color: strip.color, isRevealed: strip.isRevealed)
        if newLook != look {
            look = newLook
            rebuild(newLook)
            appliedRaster = nil
        }
        if appliedRaster?.zoom != rasterZoom || appliedRaster?.scale != screenScale {
            appliedRaster = (rasterZoom, screenScale)
            applyRaster(zoom: rasterZoom, screenScale: screenScale)
        }
    }

    func place(center: CGPoint, angle: CGFloat, zoom: CGFloat) {
        position = center
        transform = CATransform3DMakeAffineTransform(
            CGAffineTransform(rotationAngle: angle).scaledBy(x: zoom, y: zoom))
    }

    private func rebuild(_ look: Look) {
        let rect = CGRect(x: 0, y: 0, width: look.length, height: look.thickness)
        bounds = rect
        fill.frame = rect
        stripes.frame = rect
        let radius = min(Self.cornerRadius, look.thickness / 2, look.length / 2)
        let outline = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        fill.path = outline
        let color = look.color.uiColor

        if look.isRevealed {
            // Translucent peeled state: dashed outline so you know tape lives here.
            fill.fillColor = color.withAlphaComponent(0.10).cgColor
            fill.strokeColor = color.withAlphaComponent(0.65).cgColor
            stripes.isHidden = true
            stripes.path = nil
            shadowOpacity = 0
            shadowPath = nil
        } else {
            // Opaque tape with a subtle diagonal masking-tape sheen.
            fill.fillColor = color.cgColor
            fill.strokeColor = nil
            fill.lineDashPattern = nil
            stripes.isHidden = false
            stripes.fillColor = look.color.stripeUI.cgColor
            stripes.path = Self.stripePath(in: rect, clippedTo: outline)
            shadowOpacity = 0.16
            shadowPath = outline
        }
    }

    /// Diagonal sheen lines as filled shapes already clipped to the rounded
    /// strip, so no mask layer (and no offscreen render) is needed.
    private static func stripePath(in rect: CGRect, clippedTo outline: CGPath) -> CGPath {
        let lines = CGMutablePath()
        let thick = rect.height
        var x = rect.minX - thick
        while x < rect.maxX + thick {
            lines.move(to: CGPoint(x: x, y: rect.maxY))
            lines.addLine(to: CGPoint(x: x + thick * 0.7, y: rect.minY))
            x += stripeStep
        }
        let bands = lines.copy(strokingWithWidth: stripeWidth, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
        return bands.intersection(outline)
    }

    /// Keeps the outline, dash and shadow a constant on-screen size and
    /// re-rasterizes the shapes for the current zoom (capped to bound memory).
    private func applyRaster(zoom: CGFloat, screenScale: CGFloat) {
        let z = max(zoom, 0.01)
        let scale = min(screenScale * max(z, 1), screenScale * 3)
        contentsScale = scale
        fill.contentsScale = scale
        stripes.contentsScale = scale
        shadowRadius = 1.5 / z
        shadowOffset = CGSize(width: 0, height: 1.5 / z)
        if look?.isRevealed == true {
            fill.lineWidth = 1.5 / z
            fill.lineDashPattern = [NSNumber(value: Double(6 / z)), NSNumber(value: Double(4 / z))]
        } else {
            fill.lineWidth = 0
        }
    }
}

private final class TapeShapeLayer: CAShapeLayer {
    override func action(forKey event: String) -> CAAction? { nil }
}
