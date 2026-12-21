import PencilKit
import UIKit

/// Presentation Laser Pointer: draws a glowing red/blue trail over the page or
/// PDF that smoothly fades out after about a second without modifying ink.
final class LaserPointer: NSObject, UIGestureRecognizerDelegate {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    private let press = UILongPressGestureRecognizer()
    private let trailView = LaserTrailView()

    /// The trail view is a full-screen layer above everything: it is only
    /// shown (and only ever redrawn) while the laser is the tool.
    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            press.isEnabled = isEnabled
            if isEnabled {
                trailView.isHidden = false
                host.view.bringSubviewToFront(trailView)
            } else {
                trailView.clear()
                trailView.isHidden = true
            }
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
        press.isEnabled = false // `isEnabled` starts false, so its didSet won't do it

        trailView.frame = host.view.bounds
        trailView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        trailView.isUserInteractionEnabled = false
        trailView.isHidden = true
        host.view.addSubview(trailView)
    }

    func clear() {
        trailView.clear()
        canvasView.panGestureRecognizer.isEnabled = true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if allowsFinger {
            return other === canvasView.pinchGestureRecognizer
        }
        return other === canvasView.panGestureRecognizer || other === canvasView.pinchGestureRecognizer
    }

    @objc private func handlePress(_ g: UILongPressGestureRecognizer) {
        if g.numberOfTouches > 1 {
            canvasView.panGestureRecognizer.isEnabled = true
            trailView.endStroke()
            return
        }
        let pt = g.location(in: host.view)
        switch g.state {
        case .began:
            if allowsFinger { canvasView.panGestureRecognizer.isEnabled = false }
            host.view.bringSubviewToFront(trailView)
            trailView.beginStroke(at: pt)
        case .changed:
            trailView.addPoint(pt)
        case .ended, .cancelled, .failed:
            canvasView.panGestureRecognizer.isEnabled = true
            trailView.endStroke()
        default:
            break
        }
    }
}

private final class LaserTrailView: UIView {
    struct Sample {
        let point: CGPoint
        let timestamp: CFTimeInterval
        let isStart: Bool
    }

    private let laserColor = UIColor(red: 1.0, green: 0.16, blue: 0.24, alpha: 1)
    private var samples: [Sample] = []
    private var displayLink: CADisplayLink?
    private var activeTip: CGPoint?
    private let lifetime: CFTimeInterval = 0.95
    /// Where the last redraw put something, to wipe with the next one.
    private var drawnRect = CGRect.null

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw // redrawn, not stretched, when the screen turns
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Redraws only where the trail and tip are, or were last time: the view
    /// covers the screen, and this runs on every frame.
    private func redraw() {
        var box = CGRect.null
        for p in samples.map(\.point) + [activeTip].compactMap({ $0 }) {
            box = box.union(CGRect(x: p.x - 16, y: p.y - 16, width: 32, height: 32)) // the glow round a point
        }
        let dirty = box.union(drawnRect)
        drawnRect = box
        if !dirty.isNull { setNeedsDisplay(dirty) }
    }

    func beginStroke(at point: CGPoint) {
        let now = CACurrentMediaTime()
        samples.append(Sample(point: point, timestamp: now, isStart: true))
        activeTip = point
        startDisplayLink()
        redraw()
    }

    func addPoint(_ point: CGPoint) {
        // A Pencil held still keeps reporting; that draws nothing new.
        if let tip = activeTip, hypot(point.x - tip.x, point.y - tip.y) < 0.5 { return }
        let now = CACurrentMediaTime()
        samples.append(Sample(point: point, timestamp: now, isStart: false))
        activeTip = point
        startDisplayLink()
        redraw()
    }

    func endStroke() {
        activeTip = nil
        redraw()
    }

    func clear() {
        stopDisplayLink()
        guard !samples.isEmpty || activeTip != nil else { return }
        samples.removeAll()
        activeTip = nil
        redraw()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopDisplayLink() }
    }

    private final class DisplayLinkProxy: NSObject {
        weak var owner: LaserTrailView?
        init(_ owner: LaserTrailView) { self.owner = owner }
        @objc func tick() { owner?.tick() }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick() {
        let cutoff = CACurrentMediaTime() - lifetime
        samples.removeAll { $0.timestamp < cutoff }
        // A tip on its own doesn't change until the next point.
        if samples.isEmpty { stopDisplayLink() }
        redraw()
    }

    override var isHidden: Bool {
        didSet { if isHidden { stopDisplayLink() } }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let now = CACurrentMediaTime()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Draw fading glowing trail segments.
        if samples.count >= 2 {
            for i in 1..<samples.count {
                let s0 = samples[i - 1], s1 = samples[i]
                guard !s1.isStart else { continue }
                let age = now - s1.timestamp
                let life = max(0, 1 - age / lifetime)
                guard life > 0 else { continue }
                let alpha = CGFloat(life * life)

                // Outer glow
                ctx.setStrokeColor(laserColor.withAlphaComponent(alpha * 0.42).cgColor)
                ctx.setLineWidth(10 * CGFloat(life) + 2)
                ctx.move(to: s0.point)
                ctx.addLine(to: s1.point)
                ctx.strokePath()

                // Bright white-hot core
                ctx.setStrokeColor(UIColor.white.withAlphaComponent(alpha * 0.92).cgColor)
                ctx.setLineWidth(3.2 * CGFloat(life) + 0.8)
                ctx.move(to: s0.point)
                ctx.addLine(to: s1.point)
                ctx.strokePath()
            }
        }

        // Draw active bright pointer tip.
        if let tip = activeTip {
            ctx.setFillColor(laserColor.withAlphaComponent(0.35).cgColor)
            ctx.fillEllipse(in: CGRect(x: tip.x - 14, y: tip.y - 14, width: 28, height: 28))
            ctx.setFillColor(laserColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: tip.x - 6, y: tip.y - 6, width: 12, height: 12))
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fillEllipse(in: CGRect(x: tip.x - 3, y: tip.y - 3, width: 6, height: 6))
        }
    }
}
