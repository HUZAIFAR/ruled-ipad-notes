import UIKit

/// Keeps text in zoomed overlay items (text boxes, sticky notes) sharp.
///
/// Those views are scaled with a transform, so at 2× zoom their text would be
/// drawn at screen resolution and magnified (blurry). Once the zoom settles the
/// overlay raises the backing-store scale of the on-screen items, capped so a
/// single item never needs more than `maxPixels` of bitmap, and drops it back to
/// the screen scale when the item scrolls away.
enum OverlayRaster {
    static let maxPixels: CGFloat = 4_000_000
    static let maxZoomFactor: CGFloat = 2.5

    static func scale(zoom: CGFloat, screenScale: CGFloat, size: CGSize) -> CGFloat {
        let wanted = screenScale * min(max(zoom, 1), maxZoomFactor)
        let area = max(size.width * size.height, 1)
        let affordable = (maxPixels / area).squareRoot()
        return max(screenScale, min(wanted, affordable))
    }

    /// Applies `scale` to `view`, all its subviews and any standalone sublayers
    /// (shape layers drawn for borders and grips).
    static func apply(_ scale: CGFloat, to view: UIView) {
        if abs(view.contentScaleFactor - scale) > 0.001 { view.contentScaleFactor = scale }
        let viewLayers = Set(view.subviews.map { ObjectIdentifier($0.layer) })
        for layer in view.layer.sublayers ?? [] where !viewLayers.contains(ObjectIdentifier(layer)) {
            if abs(layer.contentsScale - scale) > 0.001 { layer.contentsScale = scale }
        }
        for sub in view.subviews { apply(scale, to: sub) }
    }
}

/// Re-applies raster scales once scrolling/zooming has been quiet for a moment.
final class OverlayRasterScheduler {
    private var work: DispatchWorkItem?
    private var settledZoom: CGFloat = -1
    private let apply: () -> Void

    init(apply: @escaping () -> Void) {
        self.apply = apply
    }

    /// Call from every layout pass; cheap when nothing relevant changed.
    func layoutDidRun(zoom: CGFloat, visibilityChanged: Bool) {
        guard visibilityChanged || abs(zoom - settledZoom) > 0.0001 else { return }
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.work = nil
            self.settledZoom = zoom
            self.apply()
        }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Forces the next layout pass to schedule an update (e.g. new views).
    func invalidate() {
        settledZoom = -1
    }
}
