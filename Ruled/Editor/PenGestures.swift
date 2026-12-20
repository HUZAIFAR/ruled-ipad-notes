import CoreGraphics
import PencilKit
import UIKit

/// Natural pen gestures & shape recognition:
/// - **Scribble to Erase**: scratch back-and-forth over existing ink to erase it.
/// - **Circle to Lasso**: draw a closed loop around ink to select it.
/// - **Hold to Snap Shape**: pause briefly at the end of a stroke to snap lines,
///   circles, ellipses, triangles, and rectangles into crisp editable `PKStroke`s.
enum PenGestures {

    // MARK: - Point extraction

    /// Returns the stroke's points in canvas drawing space, lightly simplified
    /// to suppress micro-jitter while preserving corners and loops.
    static func points(of stroke: PKStroke, minStep: CGFloat = 2.5) -> [CGPoint] {
        let t = stroke.transform
        var result: [CGPoint] = []
        result.reserveCapacity(stroke.path.count)
        for p in stroke.path {
            let pt = p.location.applying(t)
            if let last = result.last {
                if hypot(pt.x - last.x, pt.y - last.y) < minStep { continue }
            }
            result.append(pt)
        }
        if let lastRaw = stroke.path.last?.location.applying(t) {
            if let last = result.last, hypot(lastRaw.x - last.x, lastRaw.y - last.y) > 0.5 {
                result.append(lastRaw)
            } else if result.isEmpty {
                result.append(lastRaw)
            }
        }
        return result
    }

    static func boundingBox(of pts: [CGPoint]) -> CGRect {
        guard let first = pts.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts.dropFirst() {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func pathLength(of pts: [CGPoint]) -> CGFloat {
        guard pts.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count {
            total += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        return total
    }

    /// Counts sharp back-and-forth reversals along an axis (`axisX`, `axisY`),
    /// normalized by `zoomScale` so gestures feel identical at any zoom level.
    private static func axisReversals(of pts: [CGPoint], axisX: CGFloat, axisY: CGFloat,
                                      minExcursion: CGFloat) -> Int {
        guard pts.count >= 4 else { return 0 }
        let projected = pts.map { $0.x * axisX + $0.y * axisY }

        var reversals = 0
        var direction = 0 // -1 or +1
        let anchor = projected[0]
        var extreme = projected[0]

        for val in projected.dropFirst() {
            if direction == 0 {
                if val - anchor >= minExcursion {
                    direction = 1
                    extreme = val
                } else if anchor - val >= minExcursion {
                    direction = -1
                    extreme = val
                }
            } else if direction == 1 {
                if val > extreme {
                    extreme = val
                } else if extreme - val >= minExcursion {
                    reversals += 1
                    direction = -1
                    extreme = val
                }
            } else {
                if val < extreme {
                    extreme = val
                } else if val - extreme >= minExcursion {
                    reversals += 1
                    direction = 1
                    extreme = val
                }
            }
        }
        return reversals
    }

    /// Counts sharp back-and-forth reversals along the stroke's dominant or minor axis
    /// (works for horizontal, vertical, diagonal, and wide sawtooth scribbles).
    static func dominantAxisReversals(of pts: [CGPoint], zoomScale: CGFloat = 1.0,
                                      includeMinorAxis: Bool = false) -> Int {
        guard pts.count >= 4 else { return 0 }
        let z = max(zoomScale, 0.25)
        let box = boundingBox(of: pts)
        let n = CGFloat(pts.count)
        let meanX = pts.reduce(CGFloat(0)) { $0 + $1.x } / n
        let meanY = pts.reduce(CGFloat(0)) { $0 + $1.y } / n
        var cxx: CGFloat = 0, cyy: CGFloat = 0, cxy: CGFloat = 0
        for p in pts {
            let dx = p.x - meanX, dy = p.y - meanY
            cxx += dx * dx
            cyy += dy * dy
            cxy += dx * dy
        }
        // Principal eigenvector of the 2×2 covariance matrix.
        let angle = 0.5 * atan2(2 * cxy, cxx - cyy)
        let ax = cos(angle), ay = sin(angle)

        // Zoom-normalized excursion threshold: tight enough for intentional zigzags,
        // large enough to ignore pen jitter and normal cursive strokes.
        let minDim = min(box.width, box.height)
        let minExcursion = min(20.0 / z, max(5.0 / z, 0.22 * minDim))
        let major = axisReversals(of: pts, axisX: ax, axisY: ay, minExcursion: minExcursion)
        if !includeMinorAxis { return major }
        let minor = axisReversals(of: pts, axisX: -ay, axisY: ax, minExcursion: minExcursion)
        return max(major, minor)
    }

    // MARK: - Scribble to Erase

    /// If `candidate` is a scribble-out gesture over existing ink, returns the
    /// indices of the strokes in `existing` to erase. Conservative by design:
    /// erasing writing by mistake is far worse than a scribble that doesn't
    /// erase. The geometry lives in `ScribbleCore`, which is tested offline.
    static func detectScribble(stroke candidate: PKStroke, in existing: [PKStroke], zoomScale: CGFloat = 1.0) -> [Int]? {
        guard !existing.isEmpty, candidate.ink.inkType != .marker else { return nil }
        let z = max(zoomScale, 0.25)
        // Points on the drawn curve about every screen point (a path's own
        // points are its spline's control points, sparser and off the curve).
        let raw = candidate.path.interpolatedPoints(by: .distance(1 / z))
            .map { $0.location.applying(candidate.transform) }
        // The shape is checked first, without looking at any other stroke.
        guard let shape = ScribbleCore.shape(of: raw, zoomScale: zoomScale) else { return nil }
        let reach = shape.reach
        var targets: [ScribbleTarget] = []
        for (index, stroke) in existing.enumerated() {
            let bounds = stroke.renderBounds
            guard !bounds.isNull, bounds.intersects(reach) else { continue }
            let path = stroke.path
            // About 80 points along the curve.
            let step = max(0.05, CGFloat(max(path.count - 1, 1)) / 80)
            var pts = path.interpolatedPoints(by: .parametricStep(step)).map { $0.location.applying(stroke.transform) }
            if let last = path.last { pts.append(last.location.applying(stroke.transform)) }
            targets.append(ScribbleTarget(index: index, points: pts, bounds: bounds,
                                          isHighlighter: stroke.ink.inkType == .marker))
        }
        return ScribbleCore.strokesToErase(under: shape, among: targets)
    }

    // MARK: - Circle to Lasso

    struct LassoMatch {
        let polygon: [CGPoint]
        let enclosedIndices: [Int]
    }

    /// Detects a closed loop drawn around existing strokes (Circle to Lasso).
    /// Returns nil for normal letters like "o", "0", or empty circles.
    static func detectLassoLoop(stroke candidate: PKStroke, in existing: [PKStroke], zoomScale: CGFloat = 1.0) -> LassoMatch? {
        guard !existing.isEmpty else { return nil }
        let z = max(zoomScale, 0.25)
        let pts = points(of: candidate, minStep: 3.0 / z)
        guard pts.count >= 10 else { return nil }

        let box = boundingBox(of: pts)
        let maxDim = max(box.width, box.height)
        guard maxDim * z >= 44, min(box.width, box.height) * z >= 32 else { return nil }

        // Must be closed (or nearly closed).
        let endGap = hypot(pts.last!.x - pts.first!.x, pts.last!.y - pts.first!.y)
        guard endGap <= max(46.0 / z, 0.34 * maxDim) else { return nil }

        // Must not be a scribble.
        guard dominantAxisReversals(of: pts, zoomScale: z, includeMinorAxis: true) < 4 else { return nil }

        // Must enclose a meaningful open area.
        let area = abs(signedPolygonArea(pts))
        let boxArea = max(box.width * box.height, 1)
        guard area * z * z >= 1000, area / boxArea >= 0.30 else { return nil }

        // Total signed turning angle should wind around close to a full loop (~2π).
        let turn = abs(totalTurningAngle(of: pts))
        guard turn >= 4.2, turn <= 9.5 else { return nil }

        let enclosed = strokeIndices(inside: pts, in: existing, minimumFraction: 0.62)
        guard !enclosed.isEmpty else { return nil }
        return LassoMatch(polygon: pts, enclosedIndices: enclosed)
    }

    /// Returns indices of strokes lying mostly inside `polygon` (ray-casting test).
    static func strokeIndices(inside polygon: [CGPoint], in strokes: [PKStroke],
                              minimumFraction: Double = 0.55) -> [Int] {
        guard polygon.count >= 3 else { return [] }
        let polyBox = boundingBox(of: polygon)
        var indices: [Int] = []
        for (i, stroke) in strokes.enumerated() {
            let bounds = stroke.renderBounds
            guard !bounds.isNull, bounds.intersects(polyBox) else { continue }
            var inside = 0
            var total = 0
            let t = stroke.transform
            let strideStep = max(1, stroke.path.count / 40)
            var idx = 0
            while idx < stroke.path.count {
                let p = stroke.path[idx].location.applying(t)
                total += 1
                if point(p, isInside: polygon) { inside += 1 }
                idx += strideStep
            }
            if total > 0 && Double(inside) / Double(total) >= minimumFraction {
                indices.append(i)
            }
        }
        return indices
    }

    /// Even-odd ray-casting point-in-polygon check.
    static func point(_ pt: CGPoint, isInside polygon: [CGPoint]) -> Bool {
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let pi = polygon[i], pj = polygon[j]
            if ((pi.y > pt.y) != (pj.y > pt.y)) {
                let xIntersect = (pj.x - pi.x) * (pt.y - pi.y) / ((pj.y - pi.y) == 0 ? 0.0001 : (pj.y - pi.y)) + pi.x
                if pt.x < xIntersect { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    // MARK: - Hold to Snap Shape

    /// Recognizes basic geometric shapes (line, circle, ellipse, triangle,
    /// rectangle/quad) and returns a clean `PKStroke` with the original ink.
    static func recognizeShape(from stroke: PKStroke, zoomScale: CGFloat = 1.0) -> PKStroke? {
        let z = max(zoomScale, 0.25)
        let pts = points(of: stroke, minStep: 2.0 / z)
        guard pts.count >= 4 else { return nil }
        let box = boundingBox(of: pts)
        let maxDim = max(box.width, box.height)
        guard maxDim * z >= 24 else { return nil }

        let length = pathLength(of: pts)
        let start = pts.first!, end = pts.last!
        let direct = hypot(end.x - start.x, end.y - start.y)

        // Compute average stroke width & opacity from original path.
        var totalW: CGFloat = 0
        var totalA: CGFloat = 0
        for p in stroke.path {
            totalW += p.size.width
            totalA += p.opacity
        }
        let count = max(CGFloat(stroke.path.count), 1)
        let width = max(1.0, totalW / count)
        let opacity = min(max(totalA / count, 0.1), 1.0)

        // 1. Straight line
        if direct * z >= 24 && direct / max(length, 1) >= 0.89 {
            return makeStroke(from: interpolateLine(from: start, to: end), ink: stroke.ink,
                              width: width, opacity: opacity)
        }

        // Remaining shapes must be closed loops.
        guard direct <= max(38.0 / z, 0.30 * maxDim), pts.count >= 8 else { return nil }

        // 2. Polygon simplification (RDP) — check corners BEFORE radial circle check
        // so hand-drawn squares and rectangles don't snap to circles!
        let closed = pts + [pts[0]]
        let epsilon = max(8.0 / z, 0.08 * maxDim)
        var simplified = rdpSimplify(closed, epsilon: epsilon)
        if simplified.count > 1, hypot(simplified.last!.x - simplified.first!.x,
                                       simplified.last!.y - simplified.first!.y) < epsilon {
            simplified.removeLast()
        }
        // Merge nearly collinear consecutive vertices (fixes mid-edge rectangle starts).
        simplified = mergeCollinearVertices(simplified)

        // Compute normalized radial deviation and isoperimetric circularity (1.0 = circle, 0.785 = square).
        let cx = box.midX, cy = box.midY
        let rx = max(box.width / 2, 1), ry = max(box.height / 2, 1)
        let radii = pts.map { hypot(($0.x - cx) / rx, ($0.y - cy) / ry) }
        let meanR = radii.reduce(0, +) / CGFloat(radii.count)
        let variance = radii.reduce(0) { $0 + ($1 - meanR) * ($1 - meanR) } / CGFloat(radii.count)
        let stdDev = sqrt(variance)
        let polyArea = abs(signedPolygonArea(pts))
        let circularity = (4 * CGFloat.pi * polyArea) / max(length * length, 1)

        // Triangles & rectangles/quads take priority when corners are crisp and circularity isn't very round.
        if simplified.count == 3 && circularity < 0.82 {
            let tri = interpolateClosedPolygon(simplified)
            return makeStroke(from: tri, ink: stroke.ink, width: width, opacity: opacity)
        }

        if simplified.count == 4 && circularity < 0.88 {
            if isNearlyAxisAlignedRect(simplified) {
                let rectCorners = [
                    CGPoint(x: box.minX, y: box.minY),
                    CGPoint(x: box.maxX, y: box.minY),
                    CGPoint(x: box.maxX, y: box.maxY),
                    CGPoint(x: box.minX, y: box.maxY),
                ]
                return makeStroke(from: interpolateClosedPolygon(rectCorners), ink: stroke.ink,
                                  width: width, opacity: opacity)
            }
            return makeStroke(from: interpolateClosedPolygon(simplified), ink: stroke.ink,
                              width: width, opacity: opacity)
        }

        // Smooth circle / ellipse
        if stdDev < 0.22 && min(rx, ry) * z >= 10 {
            let aspect = rx / ry
            let finalRX: CGFloat
            let finalRY: CGFloat
            if aspect > 0.78 && aspect < 1.28 {
                let r = (rx + ry) / 2
                finalRX = r; finalRY = r
            } else {
                finalRX = rx; finalRY = ry
            }
            let ellipsePts = makeEllipsePoints(center: CGPoint(x: cx, y: cy), rx: finalRX, ry: finalRY, segments: 64)
            return makeStroke(from: ellipsePts, ink: stroke.ink, width: width, opacity: opacity)
        }

        return nil
    }

    private static func mergeCollinearVertices(_ verts: [CGPoint], angleTolerance: CGFloat = 0.35) -> [CGPoint] {
        var current = verts
        var changed = true
        while changed && current.count > 3 {
            changed = false
            var next: [CGPoint] = []
            var remaining = current.count
            for i in 0..<current.count {
                let prev = current[(i - 1 + current.count) % current.count]
                let curr = current[i]
                let after = current[(i + 1) % current.count]
                let v1 = CGPoint(x: curr.x - prev.x, y: curr.y - prev.y)
                let v2 = CGPoint(x: after.x - curr.x, y: after.y - curr.y)
                let l1 = max(hypot(v1.x, v1.y), 0.001)
                let l2 = max(hypot(v2.x, v2.y), 0.001)
                let dot = min(1, max(-1, (v1.x * v2.x + v1.y * v2.y) / (l1 * l2)))
                let turn = acos(dot)
                if remaining > 3 && turn < angleTolerance {
                    changed = true
                    remaining -= 1
                } else {
                    next.append(curr)
                }
            }
            current = next
        }
        return current
    }

    // MARK: - Stroke builders

    private static func makeStroke(from pts: [CGPoint], ink: PKInk, width: CGFloat, opacity: CGFloat) -> PKStroke {
        let now = Date()
        let controlPoints = pts.enumerated().map { index, loc in
            PKStrokePoint(location: loc,
                          timeOffset: Double(index) * 0.008,
                          size: CGSize(width: width, height: width),
                          opacity: opacity,
                          force: 1,
                          azimuth: 0,
                          altitude: .pi / 2)
        }
        let path = PKStrokePath(controlPoints: controlPoints, creationDate: now)
        return PKStroke(ink: ink, path: path)
    }

    private static func interpolateLine(from a: CGPoint, to b: CGPoint, step: CGFloat = 10) -> [CGPoint] {
        let d = hypot(b.x - a.x, b.y - a.y)
        let segments = max(2, Int(ceil(d / step)))
        return (0...segments).map { i in
            let t = CGFloat(i) / CGFloat(segments)
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
    }

    private static func interpolateClosedPolygon(_ vertices: [CGPoint]) -> [CGPoint] {
        guard vertices.count >= 2 else { return vertices }
        var result: [CGPoint] = []
        for i in 0..<vertices.count {
            let a = vertices[i]
            let b = vertices[(i + 1) % vertices.count]
            let edge = interpolateLine(from: a, to: b, step: 12)
            if i == 0 {
                result.append(contentsOf: edge)
            } else {
                result.append(contentsOf: edge.dropFirst())
            }
        }
        return result
    }

    private static func makeEllipsePoints(center: CGPoint, rx: CGFloat, ry: CGFloat, segments: Int) -> [CGPoint] {
        (0...segments).map { i in
            let theta = (CGFloat(i) / CGFloat(segments)) * .pi * 2
            return CGPoint(x: center.x + cos(theta) * rx, y: center.y + sin(theta) * ry)
        }
    }

    // MARK: - Geometry math

    private static func signedPolygonArea(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count >= 3 else { return 0 }
        var sum: CGFloat = 0
        for i in 0..<pts.count {
            let a = pts[i]
            let b = pts[(i + 1) % pts.count]
            sum += (a.x * b.y - b.x * a.y)
        }
        return sum * 0.5
    }

    private static func totalTurningAngle(of pts: [CGPoint]) -> CGFloat {
        guard pts.count >= 3 else { return 0 }
        var total: CGFloat = 0
        var prevAngle: CGFloat?
        for i in 0..<pts.count {
            let a = pts[i]
            let b = pts[(i + 1) % pts.count]
            let dx = b.x - a.x, dy = b.y - a.y
            guard hypot(dx, dy) > 1 else { continue }
            let ang = atan2(dy, dx)
            if let prev = prevAngle {
                var diff = ang - prev
                while diff > .pi { diff -= 2 * .pi }
                while diff < -.pi { diff += 2 * .pi }
                total += diff
            }
            prevAngle = ang
        }
        return total
    }

    private static func isNearlyAxisAlignedRect(_ quad: [CGPoint]) -> Bool {
        guard quad.count == 4 else { return false }
        var axisAlignedEdges = 0
        for i in 0..<4 {
            let a = quad[i], b = quad[(i + 1) % 4]
            let dx = abs(b.x - a.x), dy = abs(b.y - a.y)
            let len = max(hypot(dx, dy), 1)
            if min(dx, dy) / len < 0.24 {
                axisAlignedEdges += 1
            }
        }
        return axisAlignedEdges == 4
    }

    private static func rdpSimplify(_ pts: [CGPoint], epsilon: CGFloat) -> [CGPoint] {
        guard pts.count > 2 else { return pts }
        var maxDist: CGFloat = 0
        var splitIndex = 0
        let first = pts.first!, last = pts.last!
        for i in 1..<(pts.count - 1) {
            let d = distanceFromPoint(pts[i], toSegment: first, last)
            if d > maxDist {
                maxDist = d
                splitIndex = i
            }
        }
        if maxDist > epsilon {
            let left = rdpSimplify(Array(pts[0...splitIndex]), epsilon: epsilon)
            let right = rdpSimplify(Array(pts[splitIndex..<pts.count]), epsilon: epsilon)
            return left.dropLast() + right
        } else {
            return [first, last]
        }
    }

    private static func distanceFromPoint(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let vx = b.x - a.x, vy = b.y - a.y
        let lenSq = vx * vx + vy * vy
        guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / lenSq))
        return hypot(p.x - (a.x + t * vx), p.y - (a.y + t * vy))
    }
}

// MARK: - Scribble core (pure; compiled by the offline test harness)

/// An existing stroke Scribble to Erase may erase, in drawing coordinates.
struct ScribbleTarget {
    let index: Int
    /// Points along the stroke (a sample is enough).
    let points: [CGPoint]
    /// Bounds including the ink's width.
    let bounds: CGRect
    let isHighlighter: Bool
}

/// The geometry of Scribble to Erase, free of PencilKit so it can be tested
/// offline. Lengths are in drawing points; thresholds are screen points
/// divided by the zoom scale, so the gesture feels the same at any zoom.
///
/// A scribble is a stroke that sweeps back and forth over the same place
/// many times: at least 6 reversals along the direction it mostly travels
/// in, at least 6 sweeps each covering half the sweep length or more, no
/// more than 1.5 times that length of drift sideways, and a path at least
/// three times as long as its diagonal. Writing moves on as it goes (m, w, e
/// and zigzags turn back only a little each time, or drift along the line
/// far more than they sweep), so it doesn't qualify.
///
/// A stroke is erased only if it is no bigger than the scribble, mostly
/// (60%) under it, crossed by it at least twice, and doesn't itself enclose
/// the scribble (a box being shaded, a checkbox being filled). The strokes
/// erased must also fill a fair part (20%) of the scribble's box: cursive
/// loops written through a small mark don't scratch it out. Highlighter
/// strokes are never erased. Dots fully under the scribble go with the rest.
enum ScribbleCore {
    struct Shape {
        let points: [CGPoint]
        let bounds: CGRect
        /// Convex hull of the scribble's points.
        let hull: [CGPoint]
        let zoomScale: CGFloat

        /// Where strokes it may erase can be.
        var reach: CGRect {
            let pad = ScribbleCore.padding / zoomScale
            return bounds.insetBy(dx: -pad, dy: -pad)
        }
    }

    static let minReversals = 6
    static let minLongSweeps = 6
    static let longSweepFraction: CGFloat = 0.5
    static let minDensity: CGFloat = 3
    static let minUnderFraction = 0.6
    static let minCoveredFraction: CGFloat = 0.2
    /// Sideways drift allowed, as a multiple of the sweep length.
    static let maxDriftRatio: CGFloat = 1.5
    static let maxEnclosedFraction = 0.8
    static let minCrossings = 2
    /// Screen points.
    static let padding: CGFloat = 3
    static let minLength: CGFloat = 8
    static let minWidth: CGFloat = 6
    static let dotSize: CGFloat = 6

    /// The scribble, if `raw` (a stroke's points) is shaped like one.
    static func shape(of raw: [CGPoint], zoomScale: CGFloat) -> Shape? {
        let z = max(zoomScale, 0.25)
        // Evenly spaced whatever the input's sampling, so sparse points
        // measure like dense ones.
        let pts = downsample(simplify(densify(raw, step: 1 / z), minStep: 1.5 / z), maxCount: 300)
        guard pts.count >= 12 else { return nil }

        // The direction it mostly travels in (either way): the principal
        // axis of its steps.
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for i in 1..<pts.count {
            let dx = pts[i].x - pts[i - 1].x, dy = pts[i].y - pts[i - 1].y
            sxx += dx * dx
            syy += dy * dy
            sxy += dx * dy
        }
        let angle = 0.5 * atan2(2 * sxy, sxx - syy)
        let ux = cos(angle), uy = sin(angle)
        let along = pts.map { $0.x * ux + $0.y * uy }
        let across = pts.map { -$0.x * uy + $0.y * ux }
        guard let aMin = along.min(), let aMax = along.max(),
              let cMin = across.min(), let cMax = across.max() else { return nil }
        let length = aMax - aMin
        let drift = cMax - cMin
        guard length * z >= minLength, drift * z >= minWidth, drift <= maxDriftRatio * length else { return nil }

        // Back and forth along it, over most of its length each time.
        guard sweepsBackAndForth(along, extent: length, zoomScale: z) else { return nil }

        // Over a compact area.
        let box = boundingBox(of: pts)
        let diagonal = max(hypot(box.width, box.height), 0.001)
        guard pathLength(of: pts) / diagonal >= minDensity else { return nil }

        return Shape(points: pts, bounds: box, hull: convexHull(pts), zoomScale: z)
    }

    /// At least `minReversals` reversals along one axis, with at least
    /// `minLongSweeps` sweeps covering `longSweepFraction` of `extent`.
    static func sweepsBackAndForth(_ values: [CGFloat], extent: CGFloat, zoomScale z: CGFloat) -> Bool {
        let turns = turningPoints(values, minExcursion: max(4 / z, 0.25 * extent))
        guard turns.count - 2 >= minReversals else { return false }
        var longSweeps = 0
        for i in 1..<turns.count where abs(values[turns[i]] - values[turns[i - 1]]) >= longSweepFraction * extent {
            longSweeps += 1
        }
        return longSweeps >= minLongSweeps
    }

    /// Indices of the targets the scribble erases, or nil for none.
    static func strokesToErase(under shape: Shape, among targets: [ScribbleTarget]) -> [Int]? {
        let z = shape.zoomScale
        let pad = padding / z
        let reach = shape.reach
        var crossed: [Int] = []
        var dots: [Int] = []
        var covered = CGRect.null
        for target in targets {
            guard !target.isHighlighter, !target.points.isEmpty, !target.bounds.isNull,
                  target.bounds.intersects(reach) else { continue }
            // Never a stroke bigger than the scribble.
            guard max(target.bounds.width, target.bounds.height) <= max(reach.width, reach.height),
                  target.bounds.width * target.bounds.height <= reach.width * reach.height else { continue }

            let pts = downsample(densify(target.points, step: 1.5 / z), maxCount: 120)
            let under = pts.filter { isInside($0, hull: shape.hull, padding: pad) }.count
            guard Double(under) >= minUnderFraction * Double(pts.count) else { continue }

            // A stroke around the scribble is being shaded or filled in, not scratched out.
            let targetHull = convexHull(pts)
            if targetHull.count >= 3 {
                let enclosed = shape.points.filter { isInside($0, hull: targetHull, padding: 0) }.count
                if Double(enclosed) >= maxEnclosedFraction * Double(shape.points.count) { continue }
            }

            if max(target.bounds.width, target.bounds.height) * z <= dotSize {
                // A dot: too small to cross; erased with the rest when wholly under the scribble.
                if under == pts.count, passes(near: target.bounds, by: shape.points, within: pad) >= 2 {
                    dots.append(target.index)
                }
                continue
            }
            if crossings(shape.points, pts, atLeast: minCrossings) >= minCrossings {
                crossed.append(target.index)
                covered = covered.union(target.bounds)
            }
        }
        guard !crossed.isEmpty else { return nil }
        // What it erases fills a fair part of the scribble.
        let scribbleBox = shape.bounds
        let overlap = covered.intersection(scribbleBox)
        guard !overlap.isNull,
              overlap.width * overlap.height >= minCoveredFraction * max(scribbleBox.width * scribbleBox.height, 0.001)
        else { return nil }
        return (crossed + dots).sorted()
    }

    // MARK: Geometry

    static func simplify(_ pts: [CGPoint], minStep: CGFloat) -> [CGPoint] {
        var result: [CGPoint] = []
        result.reserveCapacity(pts.count)
        for p in pts {
            if let last = result.last, hypot(p.x - last.x, p.y - last.y) < minStep { continue }
            result.append(p)
        }
        if let lastRaw = pts.last, let last = result.last, lastRaw != last { result.append(lastRaw) }
        return result
    }

    /// `pts` with points added along each segment so none is longer than `step`.
    static func densify(_ pts: [CGPoint], step: CGFloat) -> [CGPoint] {
        guard pts.count >= 2, step > 0 else { return pts }
        var result: [CGPoint] = [pts[0]]
        result.reserveCapacity(pts.count)
        for i in 1..<pts.count {
            let a = pts[i - 1], b = pts[i]
            let pieces = Int(min(hypot(b.x - a.x, b.y - a.y) / step, 2000).rounded(.up))
            if pieces > 1 {
                for k in 1..<pieces {
                    let t = CGFloat(k) / CGFloat(pieces)
                    result.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                }
            }
            result.append(b)
        }
        return result
    }

    static func downsample(_ pts: [CGPoint], maxCount: Int) -> [CGPoint] {
        guard pts.count > maxCount, maxCount >= 2 else { return pts }
        let step = Double(pts.count - 1) / Double(maxCount - 1)
        return (0..<maxCount).map { pts[Int((Double($0) * step).rounded())] }
    }

    static func boundingBox(of pts: [CGPoint]) -> CGRect {
        guard let first = pts.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func pathLength(of pts: [CGPoint]) -> CGFloat {
        guard pts.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count {
            total += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        return total
    }

    /// Indices of the start, of every reversal (with `minExcursion` of
    /// hysteresis so jitter doesn't count), and of the end.
    static func turningPoints(_ values: [CGFloat], minExcursion: CGFloat) -> [Int] {
        guard values.count >= 2 else { return Array(values.indices) }
        var result = [0]
        var direction = 0
        var extreme = 0
        for i in 1..<values.count {
            let value = values[i]
            switch direction {
            case 0:
                if abs(value - values[0]) >= minExcursion {
                    direction = value > values[0] ? 1 : -1
                    extreme = i
                }
            case 1:
                if value >= values[extreme] {
                    extreme = i
                } else if values[extreme] - value >= minExcursion {
                    result.append(extreme)
                    direction = -1
                    extreme = i
                }
            default:
                if value <= values[extreme] {
                    extreme = i
                } else if value - values[extreme] >= minExcursion {
                    result.append(extreme)
                    direction = 1
                    extreme = i
                }
            }
        }
        result.append(values.count - 1)
        return result
    }

    /// Convex hull (monotone chain), counter-clockwise in a y-up sense.
    static func convexHull(_ pts: [CGPoint]) -> [CGPoint] {
        let sorted = pts.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        guard sorted.count >= 3 else { return sorted }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// Inside the convex polygon `hull`, or within `padding` of its edge.
    static func isInside(_ p: CGPoint, hull: [CGPoint], padding: CGFloat) -> Bool {
        guard hull.count >= 3 else {
            return hull.contains { hypot($0.x - p.x, $0.y - p.y) <= padding }
                || (hull.count == 2 && distance(p, toSegment: hull[0], hull[1]) <= padding)
        }
        var inside = true
        for i in 0..<hull.count {
            let a = hull[i], b = hull[(i + 1) % hull.count]
            if (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) < 0 {
                inside = false
                break
            }
        }
        if inside { return true }
        guard padding > 0 else { return false }
        for i in 0..<hull.count where distance(p, toSegment: hull[i], hull[(i + 1) % hull.count]) <= padding {
            return true
        }
        return false
    }

    static func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let vx = b.x - a.x, vy = b.y - a.y
        let lengthSquared = vx * vx + vy * vy
        guard lengthSquared > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / lengthSquared))
        return hypot(p.x - (a.x + t * vx), p.y - (a.y + t * vy))
    }

    /// How many times the polylines `a` and `b` cross (counting stops at `atLeast`).
    static func crossings(_ a: [CGPoint], _ b: [CGPoint], atLeast: Int) -> Int {
        guard a.count >= 2, b.count >= 2 else { return 0 }
        let boxB = boundingBox(of: b)
        var count = 0
        for i in 1..<a.count {
            let p = a[i - 1], q = a[i]
            // Cheap reject: this segment is nowhere near `b`.
            if max(p.x, q.x) < boxB.minX || min(p.x, q.x) > boxB.maxX
                || max(p.y, q.y) < boxB.minY || min(p.y, q.y) > boxB.maxY { continue }
            for j in 1..<b.count where segmentsCross(p, q, b[j - 1], b[j]) {
                count += 1
                if count >= atLeast { return count }
            }
        }
        return count
    }

    static func segmentsCross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGFloat {
            (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x)
        }
        let d1 = cross(a, b, c), d2 = cross(a, b, d)
        let d3 = cross(c, d, a), d4 = cross(c, d, b)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }

    /// How many separate times the scribble passes within `within` of `rect`.
    static func passes(near rect: CGRect, by pts: [CGPoint], within: CGFloat) -> Int {
        let zone = rect.insetBy(dx: -within, dy: -within)
        var count = 0
        var wasNear = false
        for p in pts {
            let near = zone.contains(p)
            if near && !wasNear { count += 1 }
            wasNear = near
        }
        return count
    }
}

// MARK: - End scribble core
