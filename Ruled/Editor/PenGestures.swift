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

    /// Counts sharp back-and-forth reversals along the stroke's dominant or
    /// minor axis, whichever has more (Circle to Lasso uses it to reject zigzags).
    static func dominantAxisReversals(of pts: [CGPoint], zoomScale: CGFloat = 1.0) -> Int {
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
        let minor = axisReversals(of: pts, axisX: -ay, axisY: ax, minExcursion: minExcursion)
        return max(major, minor)
    }

    // MARK: - Scribble to Erase

    /// If `candidate` is a scribble-out gesture over existing ink, returns the
    /// indices of the strokes in `existing` to erase. Conservative by design:
    /// erasing writing by mistake is far worse than a scribble that doesn't
    /// erase. The geometry lives in `ScribbleCore`, which is tested offline.
    /// Strokes with any part under covering tape (`isCovered`, asked about
    /// points of the drawing) are left alone: nobody can see them go.
    static func detectScribble(stroke candidate: PKStroke, in existing: [PKStroke], zoomScale: CGFloat = 1.0,
                               isCovered: (CGPoint) -> Bool = { _ in false }) -> [Int]? {
        guard !existing.isEmpty, !candidate.path.isEmpty, candidate.ink.inkType != .marker else { return nil }
        let z = max(zoomScale, 0.25)
        // Points on the drawn curve about every screen point (a path's own
        // points are its spline's control points, sparser and off the curve).
        let raw = candidate.path.interpolatedPoints(by: .distance(1 / z))
            .map { $0.location.applying(candidate.transform) }
        // The shape is checked first, without looking at any other stroke.
        guard let shape = ScribbleCore.shape(of: raw, zoomScale: zoomScale) else { return nil }
        // Every stroke near it: those it may erase, and any shape around it.
        // What the pixel eraser left of a stroke can be several pieces, each
        // a target of its own; the stroke goes only if they all do.
        let context = shape.context, reach = shape.reach
        var targets: [ScribbleTarget] = []
        var pieces: [Int: Int] = [:]
        var covered = Set<Int>()
        var underIt = 0
        for (index, stroke) in existing.enumerated() {
            let bounds = stroke.renderBounds
            guard !bounds.isNull, bounds.intersects(context) else { continue }
            if bounds.intersects(reach) {
                underIt += 1
                // So much ink under one stroke is never a mistake to erase.
                if underIt > ScribbleCore.maxNearby { return nil }
            }
            if visibleSamples(of: stroke).contains(where: isCovered) { covered.insert(index) }
            let path = stroke.path, isMasked = stroke.mask != nil
            for range in visibleRanges(of: stroke) {
                // Points on the curve every couple of screen points, so a long
                // zigzag keeps its corners (at most a few hundred).
                let samples = Array(path.interpolatedPoints(in: range, by: .distance(ScribbleCore.targetSpacing / z)))
                var pts = ScribbleCore.downsample(samples.map { $0.location.applying(stroke.transform) },
                                                  maxCount: ScribbleCore.maxTargetPoints)
                if !path.isEmpty { pts.append(path.interpolatedLocation(at: range.upperBound).applying(stroke.transform)) }
                pieces[index, default: 0] += 1
                let half = (samples.map { max($0.size.width, $0.size.height) }.max() ?? 0) / 2
                targets.append(ScribbleTarget(index: index, points: pts,
                                              bounds: isMasked ? boundingBox(of: pts).insetBy(dx: -half, dy: -half) : bounds,
                                              isHighlighter: stroke.ink.inkType == .marker))
            }
        }
        guard var hits = ScribbleCore.strokesToErase(under: shape, among: targets) else { return nil }
        if !covered.isEmpty {
            // Ink partly under tape still shows this to be shading (a box
            // around it), but it isn't a reason to erase what can be seen.
            guard let visible = ScribbleCore.strokesToErase(under: shape, among: targets.filter { !covered.contains($0.index) }) else { return nil }
            hits.removeAll { !visible.contains($0) }
        }
        let erased = Dictionary(grouping: hits, by: { $0 }).filter { $0.value.count == pieces[$0.key] }.keys.sorted()
        return erased.isEmpty ? nil : erased
    }

    /// The parts of a stroke's path that the pixel eraser left.
    private static func visibleRanges(of stroke: PKStroke) -> [ClosedRange<CGFloat>] {
        let path = stroke.path
        guard !path.isEmpty else { return [] }
        let whole = 0...CGFloat(path.count - 1)
        guard stroke.mask != nil else { return [whole] }
        let ranges = stroke.maskedPathRanges
        // PencilKit gives none for a dot of a single point.
        return ranges.isEmpty && path.count == 1 ? [whole] : ranges
    }

    /// Up to about 40 points along what can be seen of a stroke: the pixel
    /// eraser hides parts of its path without removing them.
    static func visibleSamples(of stroke: PKStroke) -> [CGPoint] {
        let path = stroke.path, t = stroke.transform
        guard stroke.mask != nil else {
            return stride(from: 0, to: path.count, by: max(1, path.count / 40)).map { path[$0].location.applying(t) }
        }
        let ranges = visibleRanges(of: stroke)
        let total = ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        let step = max(total / 40, 0.05)
        return ranges.flatMap { range in
            stride(from: range.lowerBound, through: range.upperBound, by: step).map { path.interpolatedLocation(at: $0).applying(t) }
        }
    }

    // MARK: - Circle to Lasso

    struct LassoMatch {
        let enclosedIndices: [Int]
    }

    /// Detects a closed loop drawn around existing strokes (Circle to Lasso).
    /// Returns nil for normal letters like "o", "0", or empty circles. Leaves
    /// out strokes under covering tape, like `detectScribble`.
    static func detectLassoLoop(stroke candidate: PKStroke, in existing: [PKStroke], zoomScale: CGFloat = 1.0,
                                isCovered: (CGPoint) -> Bool = { _ in false }) -> LassoMatch? {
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
        guard dominantAxisReversals(of: pts, zoomScale: z) < 4 else { return nil }

        // Must enclose a meaningful open area.
        let area = abs(signedPolygonArea(pts))
        let boxArea = max(box.width * box.height, 1)
        guard area * z * z >= 1000, area / boxArea >= 0.30 else { return nil }

        // Total signed turning angle should wind around close to a full loop (~2π).
        let turn = abs(totalTurningAngle(of: pts))
        guard turn >= 4.2, turn <= 9.5 else { return nil }

        let enclosed = strokeIndices(inside: pts, in: existing, minimumFraction: 0.62)
            .filter { !visibleSamples(of: existing[$0]).contains(where: isCovered) }
        guard !enclosed.isEmpty else { return nil }
        return LassoMatch(enclosedIndices: enclosed)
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
            let samples = visibleSamples(of: stroke)
            let inside = samples.filter { point($0, isInside: polygon) }.count
            if !samples.isEmpty, Double(inside) / Double(samples.count) >= minimumFraction {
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

        // Remaining shapes must be closed loops: what is left open is a small
        // part of the way round, and of the shape's width (a U or a C isn't one).
        guard direct <= 0.13 * length, direct <= 0.5 * min(box.width, box.height), pts.count >= 8 else { return nil }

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
/// Erasing writing by mistake is far worse than a scribble that doesn't
/// erase, so whenever it is unsure it erases nothing at all.
///
/// A scribble is a stroke that sweeps back and forth over the same place
/// many times: at least 6 reversals along the direction it mostly travels
/// in, at least 6 sweeps each covering half the sweep length or more, no
/// more than 1.5 times that length of drift sideways, and a path at least
/// three times as long as its diagonal. Writing moves on as it goes (m, w, e
/// and zigzags turn back only a little each time, or drift along the line
/// far more than they sweep), so it doesn't qualify. Writing runs sideways,
/// so sweeps closer to vertical may drift only 0.6 times their length (less
/// when slanted) and loop over themselves no more than once: tall cursive
/// (llll, little, tell), springs and zigzags drawn along a line don't count.
///
/// A stroke is a candidate if it is no bigger than the scribble, mostly
/// (60%) under the ground the sweeps went over (the hull of each two
/// successive sweeps) and crossed at least three times, or twice if wholly
/// inside. Dots wholly inside go with the rest, and so do strokes that run
/// with the sweeps (a t's bar, the stroke across 大) and dots at its edge, if
/// they sit among the crossed ones: a mark it only turned beside (a period, a
/// decimal point, the next word's i) stays. It then erases nothing at all when:
/// - more than 20 strokes would go, or 150 strokes are under it (a page or
///   a paragraph is not a mistake);
/// - a crossed stroke is shading: shaped like a scribble with 4 reversals
///   or more, or a zigzag at any angle with 8 or more (a second pass;
///   one-stroke cursive words with many humps, like minimum, look the same
///   and aren't erased);
/// - the strokes' ink doesn't span 70% of it both along and across its
///   sweeps (gaps up to a quarter of it, like spaces between words, count):
///   it is much bigger than they are (a mark under tall or sideways
///   writing, a label under a resistor, the sides of a box it is filling);
/// - it fills a shape in, labels and ticks inside it included: a stroke
///   whose hull holds 80% of it, a closed outline (box, circle, triangle, o)
///   around its middle holding 40% of it, or walls (long, fairly straight
///   strokes: the sides of a box or triangle drawn stroke by stroke) ringing
///   40% of it, when it covers at least 35% of that shape.
/// Highlighter strokes are never erased, and a highlighter scribble never
/// erases.
enum ScribbleCore {
    struct Shape {
        let points: [CGPoint]
        let bounds: CGRect
        /// Convex hull of the scribble's points.
        let hull: [CGPoint]
        /// Convex hulls of each two successive sweeps: the ground it went over.
        let bands: [[CGPoint]]
        /// Unit vector along its sweeps.
        let axis: CGPoint
        let zoomScale: CGFloat

        /// Where strokes it may erase can be.
        var reach: CGRect {
            let pad = ScribbleCore.padding / zoomScale
            return bounds.insetBy(dx: -pad, dy: -pad)
        }

        /// Where strokes that decide whether it erases can be (a shape it is
        /// filling in): pass every stroke that meets this.
        var context: CGRect {
            let pad = max(ScribbleCore.contextPadding / zoomScale, 0.25 * max(bounds.width, bounds.height))
            return bounds.insetBy(dx: -pad, dy: -pad)
        }

        /// Where `p` is along its sweeps.
        func along(_ p: CGPoint) -> CGFloat { p.x * axis.x + p.y * axis.y }
        func across(_ p: CGPoint) -> CGFloat { p.y * axis.x - p.x * axis.y }

        /// Under the ground its sweeps went over, or within `padding` of it.
        func covers(_ p: CGPoint, padding: CGFloat) -> Bool {
            guard bounds.insetBy(dx: -padding, dy: -padding).contains(p) else { return false }
            return bands.contains { ScribbleCore.isInside(p, hull: $0, padding: padding) }
        }
    }

    static let minReversals = 6
    /// A stroke under the scribble with this many reversals is shading, or
    /// with `zigzagReversals` whatever its drift.
    static let shadingReversals = 4
    static let zigzagReversals = 8
    static let longSweepFraction: CGFloat = 0.5
    static let minDensity: CGFloat = 3
    static let minUnderFraction = 0.6
    /// Sideways drift allowed, as a multiple of the sweep length.
    static let maxDriftRatio: CGFloat = 1.5
    /// The same for sweeps closer to vertical than horizontal.
    static let maxUprightDriftRatio: CGFloat = 0.6
    /// The lowest the limit above goes for a slant (30° or more).
    static let minSlantFactor: CGFloat = 0.75
    /// The most loops, like those of a cursive l, in sweeps closer to
    /// vertical: a zigzag turns back without crossing itself.
    static let maxUprightLoops = 1
    /// A loop is at least this part of the sweep length tall.
    static let minLoopHeight: CGFloat = 0.12
    static let minCrossings = 2
    /// The most strokes one scribble erases; over this it erases none.
    static let maxErased = 20
    /// The most strokes that may meet its reach; over this it erases none.
    static let maxNearby = 150
    /// How much of the scribble the erased strokes must span, along its
    /// sweeps and across them.
    static let minAlongCoverage: CGFloat = 0.7
    static let minAcrossCoverage: CGFloat = 0.7
    /// Gaps up to this part of the scribble between strokes count as spanned.
    static let coverageBridging: CGFloat = 0.25
    /// Filling a shape in: the part of the scribble inside a stroke's hull,
    /// a closed outline, or a ring of strokes, and how much of the shape it
    /// covers.
    static let maxEnclosedFraction = 0.8
    static let minInsideOutline = 0.4
    static let minRingedFraction = 0.4
    static let minFilledArea: CGFloat = 0.35
    /// An outline's ends meet within this part of its size, and it is no
    /// longer than this times its hull's perimeter (it goes round once).
    static let maxOutlineGap: CGFloat = 0.3
    static let maxOutlineLength: CGFloat = 1.25
    /// A wall of a ring is at least this part of the scribble's size, and
    /// its path at most this times its diagonal.
    static let minWallSize: CGFloat = 0.4
    static let maxWallCurl: CGFloat = 1.6
    /// Screen points a wall's ends reach on, to close a corner.
    static let wallGap: CGFloat = 2.5
    static let rayCount = 12
    static let maxRayMisses = 1
    /// How the app samples other strokes: a point every `targetSpacing`
    /// screen points, at most `maxTargetPoints` of them.
    static let targetSpacing: CGFloat = 2
    static let maxTargetPoints = 400
    // Lengths from here on are in screen points.
    /// How far past the ground it swept a stroke still counts as under it.
    static let padding: CGFloat = 3
    static let contextPadding: CGFloat = 12
    /// How far a hand's jitter puts a stroke past the end of the others.
    static let slack: CGFloat = 0.5
    /// The same as `padding` for a dot past the top or bottom of what it crossed.
    static let dotPadding: CGFloat = 1
    static let ringMargin: CGFloat = 3
    static let minLength: CGFloat = 8
    static let minWidth: CGFloat = 6
    static let dotSize: CGFloat = 6
    static let inkPadding: CGFloat = 1.5
    static let maxInkPadding: CGFloat = 3

    /// A stroke measured along the direction it mostly travels in (either
    /// way): the principal axis of its steps.
    struct Sweeps {
        /// Evenly spaced, whatever the input's sampling.
        let points: [CGPoint]
        /// Unit vector along it.
        let axis: CGPoint
        let along: [CGFloat]
        /// Its extent along the axis, and across it.
        let length: CGFloat
        let drift: CGFloat
        /// Indices of its start, of each reversal along the axis, and of its end.
        let turns: [Int]
        /// Sweeps covering `longSweepFraction` of `length` or more.
        let longSweeps: Int
        /// Its path length over its diagonal.
        let density: CGFloat

        var reversals: Int { turns.count - 2 }
        /// Turns after which it crosses the sweep before, well away from the
        /// turn itself: the loop of an l.
        var loops: Int {
            guard turns.count >= 3 else { return 0 }
            var count = 0
            for i in 1..<(turns.count - 1) {
                let before = Array(points[turns[i - 1]...turns[i]]), after = Array(points[turns[i]...turns[i + 1]])
                let level = along[turns[i]]
                func isAway(_ k: Int) -> Bool { abs(along[k] - level) >= ScribbleCore.minLoopHeight * length }
                let awayBefore = (turns[i - 1]...turns[i]).prefix(while: isAway).count
                let awayAfter = (turns[i]...turns[i + 1]).drop(while: { !isAway($0) }).count
                if ScribbleCore.crossings(Array(before.prefix(awayBefore)), Array(after.suffix(awayAfter)), atLeast: 1) > 0 { count += 1 }
            }
            return count
        }
        /// Closer to vertical than horizontal.
        var isUpright: Bool { abs(axis.y) > abs(axis.x) }
    }

    static func sweeps(of raw: [CGPoint], zoomScale z: CGFloat) -> Sweeps? {
        // Evenly spaced whatever the input's sampling, so sparse points
        // measure like dense ones.
        let pts = downsample(simplify(densify(raw, step: 1 / z), minStep: 1.5 / z), maxCount: 300)
        guard pts.count >= 12 else { return nil }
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
        // Reversals, with hysteresis so jitter doesn't count.
        let turns = turningPoints(along, minExcursion: max(4 / z, 0.25 * length))
        var longSweeps = 0
        for i in 1..<turns.count where abs(along[turns[i]] - along[turns[i - 1]]) >= longSweepFraction * length {
            longSweeps += 1
        }
        let box = boundingBox(of: pts)
        return Sweeps(points: pts, axis: CGPoint(x: ux, y: uy), along: along, length: length, drift: cMax - cMin,
                      turns: turns, longSweeps: longSweeps,
                      density: pathLength(of: pts) / max(hypot(box.width, box.height), 0.001))
    }

    /// Back and forth over the same place: at least `reversals` reversals,
    /// as many sweeps over half its length, sideways drift within limits
    /// (tighter when upright), and a path three times its diagonal.
    static func isScribbleShaped(_ s: Sweeps, zoomScale z: CGFloat, reversals: Int) -> Bool {
        let maxDrift = s.isUpright ? maxUprightDriftRatio : maxDriftRatio
        return s.length * z >= minLength && s.drift * z >= minWidth && s.drift <= maxDrift * s.length
            && s.reversals >= reversals && s.longSweeps >= reversals && s.density >= minDensity
    }

    /// Shaped like a scribble, but likelier tall cursive (till, llll): loops
    /// like an l's, or too much drift for its slant (slanted writing sweeps
    /// farther and drifts less than the same writing upright).
    static func looksWritten(_ s: Sweeps) -> Bool {
        guard s.isUpright else { return false }
        return s.drift > maxUprightDriftRatio * max(s.axis.y * s.axis.y, minSlantFactor) * s.length || s.loops > maxUprightLoops
    }

    /// The scribble, if `raw` (a stroke's points) is shaped like one.
    static func shape(of raw: [CGPoint], zoomScale: CGFloat) -> Shape? {
        let z = max(zoomScale, 0.25)
        guard let s = sweeps(of: raw, zoomScale: z), isScribbleShaped(s, zoomScale: z, reversals: minReversals),
              !looksWritten(s) else {
            return nil
        }
        let pts = s.points
        let hull = convexHull(pts)
        var bands: [[CGPoint]] = []
        for i in 0..<max(s.turns.count - 2, 0) { bands.append(convexHull(Array(pts[s.turns[i]...s.turns[i + 2]]))) }
        return Shape(points: pts, bounds: boundingBox(of: pts), hull: hull, bands: bands.isEmpty ? [hull] : bands,
                     axis: s.axis, zoomScale: z)
    }

    /// Indices of the targets the scribble erases, or nil for none.
    /// `targets` should hold every stroke that meets `shape.context`.
    static func strokesToErase(under shape: Shape, among targets: [ScribbleTarget]) -> [Int]? {
        let z = shape.zoomScale
        let pad = padding / z
        let reach = shape.reach
        let ink = targets.filter { !$0.isHighlighter && !$0.points.isEmpty && !$0.bounds.isNull }
        guard ink.lazy.filter({ $0.bounds.intersects(reach) }).count <= maxNearby else { return nil }
        var crossed: [ScribbleTarget] = []
        var dots: [ScribbleTarget] = []
        var loose: [ScribbleTarget] = []
        for target in ink where target.bounds.intersects(reach) {
            // Never a stroke bigger than the scribble.
            let size = boundingBox(of: target.points)
            guard max(size.width, size.height) <= max(reach.width, reach.height),
                  size.width * size.height <= reach.width * reach.height else { continue }

            let pts = downsample(densify(target.points, step: 1.5 / z), maxCount: 120)
            let under = pts.filter { shape.covers($0, padding: pad) }.count
            guard Double(under) >= minUnderFraction * Double(pts.count) else { continue }

            let isDot = max(size.width, size.height) * z <= dotSize
            let isInside = pts.allSatisfy { shape.covers($0, padding: 0) }
            // Two crossings can be a single turn that ran over the next
            // letter, so they count only for a stroke wholly inside.
            let isCrossed = crossings(shape.points, pts, atLeast: minCrossings + 1) >= (isInside ? minCrossings : minCrossings + 1)
            if isCrossed, !isDot {
                crossed.append(target)
            } else if isDot, isCrossed || isInside {
                dots.append(target)
            } else if isDot || under == pts.count {
                loose.append(target)
            }
            // A page or a paragraph is never a mistake to scribble out.
            if crossed.count + dots.count + loose.count > maxErased { return nil }
        }
        guard !crossed.isEmpty else { return nil }
        // Strokes running with its sweeps (a t's bar, the stroke across 大)
        // and dots at its edge (an i's) go with the crossed ones they sit
        // among. Past the end of those is something else that it turned
        // beside: a period, a decimal point, the next word's i. A dot above
        // or below them all must touch it, as other lines have dots too.
        let ends = crossed.flatMap(\.points).map { shape.along($0) }, sides = crossed.flatMap(\.points).map { shape.across($0) }
        let among = ((ends.min() ?? 0) - slack / z)...((ends.max() ?? 0) + slack / z), between = (sides.min() ?? 0)...(sides.max() ?? 0)
        let erased = crossed + dots + loose.filter {
            let box = boundingBox(of: $0.points), middle = CGPoint(x: box.midX, y: box.midY)
            return among.contains(shape.along(middle))
                && (max(box.width, box.height) * z > dotSize || between.contains(shape.across(middle))
                    || $0.points.allSatisfy { shape.covers($0, padding: dotPadding / z) })
        }

        // Shading over earlier shading, not scratching it out.
        if crossed.contains(where: { isShading($0, zoomScale: z) }) { return nil }

        // It is about the size of what it erases.
        let spans = coverage(of: erased, under: shape)
        guard spans.along >= minAlongCoverage, spans.across >= minAcrossCoverage else { return nil }

        // Filling a shape in, labels and all.
        if fillsShape(shape, ink: ink) { return nil }
        return erased.map(\.index).sorted()
    }

    /// The target is shading: shaped like a scribble, even a sparse one (4
    /// reversals), or a long zigzag at any angle and of any length (8
    /// reversals: hatching up and down, along a strip, across a tall
    /// region). One-stroke cursive words with many humps (minimum, mmm)
    /// look the same, so a scribble over them erases nothing.
    static func isShading(_ target: ScribbleTarget, zoomScale z: CGFloat) -> Bool {
        guard let s = sweeps(of: target.points, zoomScale: z) else { return false }
        if isScribbleShaped(s, zoomScale: z, reversals: shadingReversals) { return true }
        return s.reversals >= zigzagReversals && s.longSweeps >= zigzagReversals
            && s.length * z >= minLength && s.density >= minDensity
    }

    /// How much of the scribble's extent along its sweeps, and across them,
    /// the strokes' ink spans (0 to 1 each).
    static func coverage(of strokes: [ScribbleTarget], under shape: Shape) -> (along: CGFloat, across: CGFloat) {
        var alongSpans: [(CGFloat, CGFloat)] = [], acrossSpans: [(CGFloat, CGFloat)] = []
        for stroke in strokes {
            let pts = stroke.points
            // The ink as seen: its centre line plus half its width.
            let line = boundingBox(of: pts)
            // (A pen line zoomed in on is wide next to small writing, so it
            // counts only up to `maxInkPadding`.)
            let halfWidth = max(0, (stroke.bounds.width - line.width + stroke.bounds.height - line.height) / 4)
            let grow = min(max(inkPadding / shape.zoomScale, halfWidth), maxInkPadding / shape.zoomScale)
            for i in 0..<pts.count {
                let a = pts[i], b = pts[i > 0 ? i - 1 : i]
                alongSpans.append((min(shape.along(a), shape.along(b)) - grow, max(shape.along(a), shape.along(b)) + grow))
                acrossSpans.append((min(shape.across(a), shape.across(b)) - grow, max(shape.across(a), shape.across(b)) + grow))
            }
        }
        let sa = shape.points.map(shape.along), sc = shape.points.map(shape.across)
        // The spaces between words in a phrase count; the gap between two
        // things at its far ends (a box's sides) doesn't.
        return (coveredFraction(alongSpans, of: (sa.min() ?? 0, sa.max() ?? 0), bridging: coverageBridging),
                coveredFraction(acrossSpans, of: (sc.min() ?? 0, sc.max() ?? 0), bridging: coverageBridging))
    }

    /// The scribble is filling a shape in: it lies inside a stroke's hull, a
    /// closed outline or a ring of strokes, and covers a fair part of it.
    static func fillsShape(_ shape: Shape, ink: [ScribbleTarget]) -> Bool {
        let z = shape.zoomScale
        let area = abs(polygonArea(shape.hull))
        let n = Double(shape.points.count)
        let centroid = CGPoint(x: shape.points.reduce(0) { $0 + $1.x } / CGFloat(n),
                               y: shape.points.reduce(0) { $0 + $1.y } / CGFloat(n))
        for target in ink where target.points.count >= 3 && target.bounds.intersects(shape.bounds) {
            guard max(target.bounds.width, target.bounds.height) * z >= dotSize else { continue }
            let hull = convexHull(target.points)
            guard hull.count >= 3 else { continue }
            let hullArea = abs(polygonArea(hull))
            if area >= minFilledArea * hullArea,
               Double(shape.points.filter { isInside($0, hull: hull, padding: 0) }.count) >= maxEnclosedFraction * n {
                return true
            }
            if isClosedOutline(target.points, hull: hull), isInside(centroid, polygon: target.points),
               area >= minFilledArea * abs(polygonArea(target.points)),
               Double(shape.points.filter { isInside($0, polygon: target.points) }.count) >= minInsideOutline * n {
                return true
            }
        }
        return isRinged(shape, by: ink)
    }

    /// A side of a shape drawn stroke by stroke: at least `minSize` long and
    /// fairly straight (a line, a corner, an arc), unlike most letters.
    static func isWall(_ pts: [CGPoint], minSize: CGFloat) -> Bool {
        guard pts.count >= 2 else { return false }
        let box = boundingBox(of: pts)
        guard max(box.width, box.height) >= minSize else { return false }
        return pathLength(of: pts) <= maxWallCurl * hypot(box.width, box.height)
    }

    /// The stroke goes once round a closed shape: its ends meet and it is
    /// no longer than its hull's perimeter, give or take.
    static func isClosedOutline(_ pts: [CGPoint], hull: [CGPoint]) -> Bool {
        guard let first = pts.first, let last = pts.last, pts.count >= 4, hull.count >= 3 else { return false }
        let box = boundingBox(of: pts)
        guard hypot(last.x - first.x, last.y - first.y) <= maxOutlineGap * max(box.width, box.height) else { return false }
        return pathLength(of: pts) <= maxOutlineLength * pathLength(of: hull + [hull[0]])
    }

    /// Several strokes ring the scribble (a box or triangle drawn side by
    /// side): rays from enough of its points meet two or more walls (long,
    /// fairly straight strokes: sides, corners, arcs) in nearly every
    /// direction, no farther than just past its edge, and it covers a fair
    /// part of the ring. Other strokes (letters, a label inside the box)
    /// don't stop the rays, so the letters around a word in a paragraph
    /// don't ring it.
    static func isRinged(_ shape: Shape, by ink: [ScribbleTarget]) -> Bool {
        let ring = ringing(shape, by: ink)
        return ring.fraction >= minRingedFraction && ring.filled
    }

    /// The part of the scribble's points that two or more strokes ring, and
    /// whether the scribble covers `minFilledArea` of the ring's hull.
    static func ringing(_ shape: Shape, by ink: [ScribbleTarget]) -> (fraction: Double, filled: Bool) {
        let z = shape.zoomScale
        let margin = ringMargin / z + 0.2 * max(shape.bounds.width, shape.bounds.height)
        let zone = shape.bounds.insetBy(dx: -margin - 1, dy: -margin - 1)
        let minWall = minWallSize * max(shape.bounds.width, shape.bounds.height)
        var segments: [(CGPoint, CGPoint, Int)] = []
        let reachOn = wallGap / z
        for target in ink where target.bounds.intersects(zone) && isWall(target.points, minSize: minWall) {
            // Each end reaches on a little, closing the gaps a hand leaves at corners.
            var pts = target.points
            pts[0] = extended(pts[1], pts[0], by: reachOn)
            pts[pts.count - 1] = extended(pts[pts.count - 2], pts[pts.count - 1], by: reachOn)
            for i in 1..<pts.count {
                let a = pts[i - 1], b = pts[i]
                if max(a.x, b.x) < zone.minX || min(a.x, b.x) > zone.maxX || max(a.y, b.y) < zone.minY || min(a.y, b.y) > zone.maxY { continue }
                segments.append((a, b, target.index))
            }
        }
        guard !segments.isEmpty else { return (0, false) }
        let step = max(1, shape.points.count / 40)
        let samples = stride(from: 0, to: shape.points.count, by: step).map { shape.points[$0] }
        var ringed = 0
        /// Where the rays from the ringed points meet the walls.
        var ring: [CGPoint] = []
        for p in samples {
            var misses = 0
            var hitBy = Set<Int>()
            var hits: [CGPoint] = []
            for k in 0..<rayCount {
                let a = CGFloat(k) * 2 * .pi / CGFloat(rayCount)
                let d = CGPoint(x: cos(a), y: sin(a))
                let limit = exitDistance(from: p, along: d, hull: shape.hull) + margin
                var best = limit, by = -1
                for (s0, s1, index) in segments {
                    if let t = rayHit(p, d, s0, s1), t <= best { best = t; by = index }
                }
                if by >= 0 {
                    hitBy.insert(by)
                    hits.append(CGPoint(x: p.x + d.x * best, y: p.y + d.y * best))
                } else { misses += 1; if misses > maxRayMisses { break } }
            }
            if misses <= maxRayMisses, hitBy.count >= 2 {
                ringed += 1
                ring += hits
            }
        }
        guard ringed > 0 else { return (0, false) }
        // The space the walls ring, not the walls: a grid's lines run on past the cell.
        let ringHull = convexHull(ring)
        return (Double(ringed) / Double(samples.count),
                abs(polygonArea(shape.hull)) >= minFilledArea * abs(polygonArea(ringHull)))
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

    /// Signed area of the polygon `pts` (shoelace).
    static func polygonArea(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count >= 3 else { return 0 }
        var sum: CGFloat = 0
        for i in 0..<pts.count {
            let a = pts[i], b = pts[(i + 1) % pts.count]
            sum += a.x * b.y - b.x * a.y
        }
        return sum / 2
    }

    /// Inside the polygon `polygon` (closed from its last point to its first), even-odd.
    static func isInside(_ p: CGPoint, polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i], b = polygon[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// How far along the ray from `p` in direction `d` it meets segment `a`–`b`, if it does.
    static func rayHit(_ p: CGPoint, _ d: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat? {
        let ex = b.x - a.x, ey = b.y - a.y
        let denominator = d.x * ey - d.y * ex
        guard abs(denominator) > 1e-9 else { return nil }
        let wx = a.x - p.x, wy = a.y - p.y
        let t = (wx * ey - wy * ex) / denominator
        let s = (wx * d.y - wy * d.x) / denominator
        return t >= 0 && s >= 0 && s <= 1 ? t : nil
    }

    /// How far the ray from `p` (inside the convex `hull`) in direction `d` runs before leaving it.
    static func exitDistance(from p: CGPoint, along d: CGPoint, hull: [CGPoint]) -> CGFloat {
        var far: CGFloat = 0
        for i in 0..<hull.count {
            if let t = rayHit(p, d, hull[i], hull[(i + 1) % hull.count]) { far = max(far, t) }
        }
        return far
    }

    /// `b` moved `distance` farther from `a`, along the line from `a` to `b`.
    static func extended(_ a: CGPoint, _ b: CGPoint, by distance: CGFloat) -> CGPoint {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0.0001 else { return b }
        return CGPoint(x: b.x + (b.x - a.x) / length * distance, y: b.y + (b.y - a.y) / length * distance)
    }

    /// The part of `range` covered by the union of `spans`, counting gaps
    /// between them no wider than `bridging` of the range as covered.
    static func coveredFraction(_ spans: [(CGFloat, CGFloat)], of range: (CGFloat, CGFloat),
                                bridging: CGFloat = 0) -> CGFloat {
        let width = range.1 - range.0
        guard width > 0 else { return 1 }
        var covered: CGFloat = 0
        var end: CGFloat? = nil
        for (lo, hi) in spans.sorted(by: { $0.0 < $1.0 }) {
            let a = max(lo, range.0), b = min(hi, range.1)
            guard b > a else { continue }
            if let e = end {
                if a > e {
                    if a - e <= bridging * width { covered += a - e }
                    covered += b - a
                } else if b > e {
                    covered += b - e
                }
                end = max(e, b)
            } else {
                covered += b - a
                end = b
            }
        }
        return covered / width
    }
}

// MARK: - End scribble core
