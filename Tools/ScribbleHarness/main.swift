import CoreGraphics
import Foundation

// Offline scenes for Scribble to Erase. Scenes are authored in screen points
// (what the user sees at the given zoom), then mapped to drawing points by
// dividing by the zoom, sampled about every screen point with a little jitter,
// as PencilKit would record them. Each seed also changes the geometry of the
// hand-drawn scenes (sweep counts, overshoot, slant, uneven sweeps, rounded
// turnarounds, wobbling drift, sloppy corners), not just the jitter.
//
// The scenes are synthetic. Passing them is necessary, not sufficient: real
// strokes on the iPad are the final check.

struct Rng {
    var state: UInt64
    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(Double(state >> 11) / Double(UInt64(1) << 53))
    }
    mutating func signed() -> CGFloat { next() * 2 - 1 }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + min(Int(next() * CGFloat(range.count)), range.count - 1)
    }
    mutating func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * next() }
}

typealias Template = [(CGFloat, CGFloat)]

/// Unit template (x-height 1, y down, baseline at y = 1) placed in screen points.
func place(_ t: Template, x: CGFloat, y: CGFloat, size: CGFloat) -> [CGPoint] {
    t.map { CGPoint(x: x + $0.0 * size, y: y + $0.1 * size) }
}

/// Joins templates as one connected (cursive) stroke.
func chain(_ parts: [Template], advances: [CGFloat]) -> Template {
    var out: Template = []
    var dx: CGFloat = 0
    for (i, part) in parts.enumerated() {
        out += part.map { ($0.0 + dx, $0.1) }
        dx += advances[i]
    }
    return out
}

func repeated(_ t: Template, _ n: Int, advance: CGFloat) -> Template {
    chain(Array(repeating: t, count: n), advances: Array(repeating: advance, count: n))
}

/// Italic: leans the template right by `k` per x-height above the baseline.
func slanted(_ t: Template, _ k: CGFloat) -> Template {
    t.map { ($0.0 + k * (1 - $0.1), $0.1) }
}

func resample(_ poly: [CGPoint], step: CGFloat) -> [CGPoint] {
    guard var prev = poly.first else { return [] }
    var out = [prev]
    var carry: CGFloat = 0
    for p in poly.dropFirst() {
        let d = hypot(p.x - prev.x, p.y - prev.y)
        var t = step - carry
        while t <= d {
            let f = t / d
            out.append(CGPoint(x: prev.x + (p.x - prev.x) * f, y: prev.y + (p.y - prev.y) * f))
            t += step
        }
        carry = d - (t - step)
        prev = p
    }
    if let last = poly.last, out.last != last { out.append(last) }
    return out
}

func ellipse(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat, start: CGFloat = -.pi / 2, turns: CGFloat = 1) -> [CGPoint] {
    (0...48).map { i in
        let a = start + CGFloat(i) / 48 * 2 * .pi * turns
        return CGPoint(x: cx + cos(a) * rx, y: cy + sin(a) * ry)
    }
}

func rotated(_ pts: [CGPoint], _ angle: CGFloat, about c: CGPoint) -> [CGPoint] {
    guard angle != 0 else { return pts }
    return pts.map { p in
        let dx = p.x - c.x, dy = p.y - c.y
        return CGPoint(x: c.x + dx * cos(angle) - dy * sin(angle), y: c.y + dx * sin(angle) + dy * cos(angle))
    }
}

/// Back-and-forth sweeps between `x0` and `x1`, drifting from `y0` to `y1`.
func sweeps(_ n: Int, x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat, angle: CGFloat = 0) -> [CGPoint] {
    var pts: [CGPoint] = []
    for i in 0...n {
        let x = i % 2 == 0 ? x0 : x1
        let y = y0 + (y1 - y0) * CGFloat(i) / CGFloat(n)
        pts.append(CGPoint(x: x, y: y))
    }
    return rotated(pts, angle, about: CGPoint(x: (x0 + x1) / 2, y: (y0 + y1) / 2))
}

/// Up-and-down sweeps between `y0` and `y1`, drifting from `x0` to `x1`.
func verticalSweeps(_ n: Int, x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat) -> [CGPoint] {
    (0...n).map { i in
        CGPoint(x: x0 + (x1 - x0) * CGFloat(i) / CGFloat(n), y: i % 2 == 0 ? y0 : y1)
    }
}

/// Replaces each corner with a short curve, as a hand turns around.
func roundCorners(_ poly: [CGPoint], radius r: CGFloat) -> [CGPoint] {
    guard poly.count >= 3 else { return poly }
    var out = [poly[0]]
    for i in 1..<(poly.count - 1) {
        let p = poly[i - 1], v = poly[i], n = poly[i + 1]
        let tp = min(r / max(hypot(p.x - v.x, p.y - v.y), 0.001), 0.45)
        let tn = min(r / max(hypot(n.x - v.x, n.y - v.y), 0.001), 0.45)
        let a = CGPoint(x: v.x + (p.x - v.x) * tp, y: v.y + (p.y - v.y) * tp)
        let b = CGPoint(x: v.x + (n.x - v.x) * tn, y: v.y + (n.y - v.y) * tn)
        for k in 0...4 {
            let t = CGFloat(k) / 4
            out.append(CGPoint(x: (1 - t) * (1 - t) * a.x + 2 * (1 - t) * t * v.x + t * t * b.x,
                               y: (1 - t) * (1 - t) * a.y + 2 * (1 - t) * t * v.y + t * t * b.y))
        }
    }
    out.append(poly[poly.count - 1])
    return out
}

/// A hand-drawn scribble over `rect`: `n` sweeps along x (along y when
/// `vertical`), each ending `overshoot` plus up to `jitter` past the rect,
/// drifting across it unevenly (down, or down and back up when `returning`),
/// with rounded turnarounds, rotated by `angle` about the rect's center.
func handScribble(_ n: Int, _ rect: CGRect, _ rng: inout Rng, overshoot: CGFloat = 1, jitter: CGFloat = 2,
                  angle: CGFloat = 0, vertical: Bool = false, returning: Bool = false) -> [CGPoint] {
    let a0 = vertical ? rect.minY : rect.minX, a1 = vertical ? rect.maxY : rect.maxX
    let c0 = vertical ? rect.minX : rect.minY, c1 = vertical ? rect.maxX : rect.maxY
    var v: [CGPoint] = []
    for i in 0...n {
        let a = i % 2 == 0 ? a0 - overshoot - rng.next() * jitter : a1 + overshoot + rng.next() * jitter
        var f = CGFloat(i) / CGFloat(n)
        if returning { f = f <= 0.5 ? 2 * f : 2 * (1 - f) }
        let wobble = rng.signed() * 0.3 * (c1 - c0) / CGFloat(n)
        let c = min(max(c0 + (c1 - c0) * f + wobble, c0 - 1), c1 + 1)
        v.append(vertical ? CGPoint(x: c, y: a) : CGPoint(x: a, y: c))
    }
    return rotated(roundCorners(v, radius: 2.5), angle, about: CGPoint(x: rect.midX, y: rect.midY))
}

/// Sweeps that fill the closed polygon `outline` the way a hand shades it:
/// each sweep runs across the shape at its own height (along x, or along y
/// when `vertical`) and turns `overshoot` plus up to `jitter` past the edge;
/// the first and last sweeps sit `inset` inside (negative: past) its ends.
func fill(_ outline: [CGPoint], _ n: Int, _ rng: inout Rng, overshoot: CGFloat, jitter: CGFloat = 1.5,
          inset: CGFloat = 1, vertical: Bool = false) -> [CGPoint] {
    let flip: (CGPoint) -> CGPoint = { vertical ? CGPoint(x: $0.y, y: $0.x) : $0 }
    let poly = outline.map(flip)
    let ys = poly.map(\.y)
    let top = ys.min()! + inset, bottom = ys.max()! - inset
    var v: [CGPoint] = []
    for i in 0...n {
        let y = top + (bottom - top) * CGFloat(i) / CGFloat(n) + rng.signed() * 0.2 * (bottom - top) / CGFloat(n)
        // Where this height crosses the outline (clamped into it at the ends).
        let yy = min(max(y, ys.min()! + 0.5), ys.max()! - 0.5)
        var xs: [CGFloat] = []
        for j in 0..<poly.count {
            let a = poly[j], b = poly[(j + 1) % poly.count]
            if (a.y <= yy) != (b.y <= yy) { xs.append(a.x + (yy - a.y) / (b.y - a.y) * (b.x - a.x)) }
        }
        let lo = xs.min() ?? poly.map(\.x).min()!, hi = xs.max() ?? poly.map(\.x).max()!
        let x = i % 2 == 0 ? lo - overshoot - rng.next() * jitter : hi + overshoot + rng.next() * jitter
        v.append(flip(CGPoint(x: x, y: y)))
    }
    return roundCorners(v, radius: 1.5)
}

/// Hatching across `outline` at `angle`: sweeps running at that angle,
/// each turning `margin` before the edge (or past it, if negative).
func hatch(_ outline: [CGPoint], _ n: Int, _ rng: inout Rng, angle: CGFloat, margin: CGFloat, inset: CGFloat = 3) -> [CGPoint] {
    let xs = outline.map(\.x), ys = outline.map(\.y)
    let c = CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
    return rotated(fill(rotated(outline, -angle, about: c), n, &rng, overshoot: -margin, jitter: 1, inset: inset), angle, about: c)
}

func boundingBox(_ pts: [CGPoint]) -> CGRect { ScribbleCore.boundingBox(of: pts) }

func rectOutline(_ r: CGRect) -> [CGPoint] {
    [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
}

/// A box drawn as 1 stroke (closed), 2 strokes (two corners) or 4 strokes
/// (one per side), corners overshooting or falling short by up to `slop`.
func boxInk(_ r: CGRect, strokes: Int, _ rng: inout Rng, slop: CGFloat = 1.2) -> [Ink] {
    let c = rectOutline(r)
    func j(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + rng.signed() * slop, y: p.y + rng.signed() * slop) }
    switch strokes {
    case 1: return [Ink(pts: [j(c[0]), c[1], c[2], c[3], j(c[0])])]
    case 2: return [Ink(pts: [j(c[3]), c[0], j(c[1])]), Ink(pts: [j(c[1]), c[2], j(c[3])])]
    default: return (0..<4).map { Ink(pts: [j(c[$0]), j(c[($0 + 1) % 4])]) }
    }
}

/// A triangle (apex up) as 1 or 3 strokes.
func triangleInk(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, strokes: Int, _ rng: inout Rng, slop: CGFloat = 1.2) -> [Ink] {
    func j(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + rng.signed() * slop, y: p.y + rng.signed() * slop) }
    if strokes == 1 { return [Ink(pts: [j(a), b, c, j(a)])] }
    return [Ink(pts: [j(a), j(b)]), Ink(pts: [j(b), j(c)]), Ink(pts: [j(c), j(a)])]
}

func strokes(_ parts: [Template], x: CGFloat, y: CGFloat, size: CGFloat) -> [Ink] {
    parts.map { Ink(pts: place($0, x: x, y: y, size: size)) }
}

// MARK: Letters (x-height 1, y down, baseline 1)

let N: Template = [(0, 0.1), (0, 1), (0, 0.4), (0.12, 0.12), (0.3, 0), (0.5, 0.05), (0.6, 0.3), (0.6, 1)]
let M: Template = [(0, 0.1), (0, 1), (0, 0.4), (0.1, 0.1), (0.25, 0), (0.4, 0.15), (0.42, 1), (0.42, 0.4),
                   (0.52, 0.1), (0.68, 0), (0.82, 0.15), (0.85, 1)]
let W: Template = [(0, 0), (0.18, 1), (0.38, 0.3), (0.58, 1), (0.78, 0)]
let EIGHT: Template = [(0.5, -0.7), (0.15, -0.45), (0.2, -0.05), (0.5, 0.15), (0.85, 0.45), (0.8, 0.85), (0.5, 1),
                       (0.2, 0.85), (0.15, 0.45), (0.5, 0.15), (0.8, -0.05), (0.85, -0.45), (0.5, -0.7)]
let E: Template = [(0, 0.55), (0.6, 0.48), (0.55, 0.18), (0.3, 0.03), (0.06, 0.3), (0.04, 0.7), (0.28, 1), (0.65, 0.9)]
let S: Template = [(0.55, 0.1), (0.3, 0), (0.05, 0.15), (0.1, 0.4), (0.45, 0.6), (0.55, 0.85), (0.3, 1), (0, 0.9)]
let L: Template = [(0, 1), (0.3, 0.3), (0.38, -1.1), (0.25, -1.25), (0.12, -1.0), (0.15, 0.2), (0.3, 0.9), (0.45, 1)]
let I: Template = [(0, 0.1), (0, 1), (0.15, 0.9)]
let U: Template = [(0, 0), (0, 0.8), (0.2, 1), (0.45, 0.85), (0.5, 0), (0.5, 1)]
let H: Template = [(0, -1.3), (0, 1), (0, 0.4), (0.15, 0.08), (0.35, 0), (0.5, 0.25), (0.5, 1)]
let TALL_L: Template = [(0.1, -1.3), (0.05, 1)]
let O: Template = ellipse(cx: 0.35, cy: 0.5, rx: 0.35, ry: 0.5).map { ($0.x, $0.y) }
let C: Template = ellipse(cx: 0.35, cy: 0.5, rx: 0.35, ry: 0.5, start: -0.25 * .pi, turns: 0.8).map { ($0.x, $0.y) }
let A_BOWL: Template = ellipse(cx: 0.33, cy: 0.55, rx: 0.33, ry: 0.45, start: -0.2 * .pi, turns: 1).map { ($0.x, $0.y) }
    + [(0.66, 0.1), (0.66, 1), (0.75, 0.95)]
let T_STEM: Template = [(0.2, -0.9), (0.2, 1), (0.35, 0.95)]
let T_BAR: Template = [(0, -0.2), (0.45, -0.25)]
let G_TAIL: Template = [(0.5, 0.05), (0.5, 1.6), (0.3, 1.9), (0, 1.75)]
let DOT: Template = [(0, 0), (0.06, 0.04)]

// Cursive letters that join: i and t rise from the baseline and come back down.
let IC: Template = [(0, 1), (0.12, 0.45), (0.2, 0.05), (0.2, 0.6), (0.27, 0.97), (0.35, 0.95)]
let TC: Template = [(0, 1), (0.14, 0.3), (0.26, -0.9), (0.22, 0.4), (0.28, 0.95), (0.45, 1)]
let LITTLE = chain([L, IC, TC, TC, L, E], advances: [0.42, 0.33, 0.42, 0.42, 0.42, 0.6])
let TELL = chain([TC, E, L, L], advances: [0.42, 0.6, 0.42, 0.42])
let LLLL = repeated(L, 4, advance: 0.45)

// Marks, labels and symbols (cap height about 1.3 x-heights).
let CAP_A: [Template] = [[(0, 1), (0.4, -0.3)], [(0.4, -0.3), (0.8, 1)], [(0.17, 0.45), (0.63, 0.45)]]
let TICK: Template = [(0, 0.45), (0.35, 0.95), (1.0, -0.25)]
let ONE: Template = [(0.05, 0.05), (0.3, -0.3), (0.3, 1)]
let TWO: Template = [(0.05, 0.05), (0.25, -0.25), (0.55, -0.15), (0.6, 0.2), (0, 1), (0.65, 1)]
let EQUALS: [Template] = [[(0, 0.3), (1, 0.3)], [(0, 0.75), (1, 0.75)]]
let CROSS: [Template] = [[(0, 0), (0.8, 1)], [(0.8, 0), (0, 1)]]
let R_STEM: Template = [(0, -0.3), (0, 1)]
let R_BOWL: Template = [(0, -0.3), (0.35, -0.3), (0.5, -0.05), (0.4, 0.3), (0, 0.35), (0.5, 1)]

// MARK: Scenes

struct Ink {
    var pts: [CGPoint]
    var highlighter = false
    /// Ink width in drawing points.
    var width: CGFloat = 3.2
}

struct Scene {
    let name: String
    let ink: [Ink]
    let candidate: [CGPoint]
    var candidateIsHighlighter = false
    /// Indices that must be erased (empty: nothing may be).
    let expect: Set<Int>
    /// Erasing nothing is acceptable too (shown as "miss"): borderline
    /// scribbles that look like filling a shape in. Erasing anything other
    /// than `expect` still fails.
    var missOK = false
    /// Sized in drawing points rather than screen points: writing of one size
    /// on the page, scribbled on at whatever zoom the page is shown.
    var onPage = false
    var category = ""
}

let xh: CGFloat = 13 // x-height on screen
let ox: CGFloat = 100, oy: CGFloat = 100

/// A word as one stroke per letter at (`x`, `y`); returns the ink and its right edge.
func word(_ letters: [(Template, CGFloat)], x: CGFloat = ox, y: CGFloat = oy, size: CGFloat = xh) -> ([Ink], CGFloat) {
    var ink: [Ink] = []
    var cx = x
    for (t, adv) in letters {
        ink.append(Ink(pts: place(t, x: cx, y: y, size: size)))
        cx += adv * size
    }
    return (ink, cx)
}

let HELLO: [(Template, CGFloat)] = [(H, 0.7), (E, 0.75), (TALL_L, 0.35), (TALL_L, 0.35), (O, 0.75)]

/// "hello" as five separate strokes (indices 0–4); returns the ink and its right edge.
func hello(x: CGFloat = ox, y: CGFloat = oy) -> ([Ink], CGFloat) { word(HELLO, x: x, y: y) }

func scenes(seed: UInt64) -> [Scene] {
    var rng = Rng(state: seed &* 0x9E3779B97F4A7C15 &+ 12345)
    for _ in 0..<4 { _ = rng.next() }
    var list: [Scene] = []
    var category = ""
    func add(_ s: Scene) {
        var s = s
        s.category = category
        list.append(s)
    }
    let (word5, end) = hello()
    let wordTop = oy - 0.6 * xh, wordBottom = oy + 1.05 * xh

    // MARK: Writing near ink (original scenes)
    category = "writing"
    // Writing next to (and touching) earlier ink must never erase.
    for (name, t) in [("letter m", M), ("letter n", N), ("letter w", W), ("digit 8", EIGHT), ("letter e", E)] as [(String, Template)] {
        add(Scene(name: name + " after a word", ink: word5,
                  candidate: place(t, x: end + 1, y: oy, size: xh), expect: []))
    }
    let cursive: [(String, Template)] = [
        ("cursive eee", repeated(E, 3, advance: 0.6)),
        ("cursive eeeeee", repeated(E, 6, advance: 0.6)),
        ("cursive mmm", repeated(M, 3, advance: 0.95)),
        ("cursive www", repeated(W, 3, advance: 0.78)),
        ("cursive sss", repeated(S, 3, advance: 0.6)),
        ("cursive lll", repeated(L, 3, advance: 0.45)),
        ("cursive llll", LLLL),
        ("cursive mm", repeated(M, 2, advance: 0.95)),
        ("cursive nnn", repeated(N, 3, advance: 0.7)),
        ("cursive ww", repeated(W, 2, advance: 0.78)),
        ("word minimum", chain([M, I, N, I, M, U, M], advances: [0.95, 0.3, 0.7, 0.3, 0.95, 0.65, 0.95])),
    ]
    for (name, t) in cursive {
        // Joined to the end of the word, overlapping its last letter a little.
        add(Scene(name: name + " joined to a word", ink: word5,
                  candidate: place(t, x: end - 0.25 * xh, y: oy, size: xh), expect: []))
    }
    // The same, written over a short dash already on the page.
    let dash = Ink(pts: [CGPoint(x: 300, y: oy + 0.5 * xh), CGPoint(x: 300 + 0.9 * xh, y: oy + 0.5 * xh)])
    for (name, t) in cursive {
        add(Scene(name: name + " through a dash", ink: [dash],
                  candidate: place(t, x: 300 - 0.1 * xh, y: oy, size: xh), expect: []))
    }
    // A zigzag decoration line through the word's descender zone.
    let zig: Template = (0...8).map { (CGFloat($0) * 0.5, $0 % 2 == 0 ? 0.8 : 1.4) }
    add(Scene(name: "zigzag line under a word", ink: word5,
              candidate: place(zig, x: ox - 4, y: oy, size: xh), expect: []))
    // Crossing a t, underlining.
    add(Scene(name: "crossing a t", ink: [Ink(pts: place(T_STEM, x: ox, y: oy, size: xh))],
              candidate: place(T_BAR, x: ox, y: oy, size: xh), expect: []))
    var withG = word5
    withG.append(Ink(pts: place(G_TAIL, x: end + 2, y: oy, size: xh)))
    add(Scene(name: "underline through a descender", ink: withG,
              candidate: [CGPoint(x: ox - 3, y: oy + 1.25 * xh), CGPoint(x: end + 12, y: oy + 1.3 * xh)], expect: []))
    add(Scene(name: "double underline back and forth", ink: withG,
              candidate: [CGPoint(x: ox - 3, y: oy + 1.25 * xh), CGPoint(x: end + 12, y: oy + 1.3 * xh),
                          CGPoint(x: ox - 2, y: oy + 1.45 * xh)], expect: []))
    // A long doodle over blank paper.
    add(Scene(name: "doodle over blank paper", ink: word5,
              candidate: sweeps(14, x0: 400, x1: 470, y0: 400, y1: 440), expect: []))

    // MARK: Filling shapes in (original scenes)
    category = "fill"
    let box = Ink(pts: [CGPoint(x: 100, y: 140), CGPoint(x: 160, y: 140), CGPoint(x: 160, y: 180),
                        CGPoint(x: 100, y: 180), CGPoint(x: 100, y: 140)])
    add(Scene(name: "shading inside a box", ink: [box],
              candidate: sweeps(12, x0: 99, x1: 161, y0: 142, y1: 178), expect: []))
    add(Scene(name: "diagonal hatching inside a box", ink: [box],
              candidate: sweeps(10, x0: 104, x1: 156, y0: 146, y1: 174, angle: 0.6), expect: []))
    let check = Ink(pts: [CGPoint(x: 100, y: 200), CGPoint(x: 114, y: 200), CGPoint(x: 114, y: 214),
                          CGPoint(x: 100, y: 214), CGPoint(x: 100, y: 200)])
    add(Scene(name: "filling a checkbox", ink: [check],
              candidate: sweeps(9, x0: 98.5, x1: 115.5, y0: 201, y1: 213), expect: []))
    add(Scene(name: "filling a checkbox (vertical)", ink: [check],
              candidate: verticalSweeps(9, x0: 101, x1: 113, y0: 198.5, y1: 215.5), expect: []))
    let bullet = Ink(pts: ellipse(cx: 110, cy: 240, rx: 7, ry: 7))
    add(Scene(name: "filling a bullet", ink: [bullet],
              candidate: sweeps(9, x0: 103.5, x1: 116.5, y0: 234, y1: 246), expect: []))

    // MARK: Filling shapes drawn with several strokes, or overshot (verifier)
    // Checkboxes 14 pt, overshoot 1.5–5 pt sideways, a little past the ends too.
    for strokesN in [4, 2] {
        let r = CGRect(x: 200, y: 200, width: 14, height: 14)
        let ink = boxInk(r, strokes: strokesN, &rng)
        add(Scene(name: "filling a \(strokesN)-stroke checkbox", ink: ink,
                  candidate: fill(rectOutline(r), rng.int(8...11), &rng, overshoot: rng.between(1.5, 3)), expect: []))
        add(Scene(name: "filling a \(strokesN)-stroke checkbox (vertical)", ink: ink,
                  candidate: fill(rectOutline(r), rng.int(8...11), &rng, overshoot: rng.between(1.5, 3), vertical: true),
                  expect: []))
        add(Scene(name: "filling a \(strokesN)-stroke checkbox, overshoot 4", ink: ink,
                  candidate: fill(rectOutline(r), rng.int(8...11), &rng, overshoot: 4, inset: 0.5), expect: []))
    }
    do {
        let r = CGRect(x: 200, y: 200, width: 22, height: 18)
        add(Scene(name: "filling a 4-stroke box 22x18, overshoot 3 all round", ink: boxInk(r, strokes: 4, &rng),
                  candidate: fill(rectOutline(r), rng.int(9...12), &rng, overshoot: 3, inset: -3), expect: []))
    }
    for strokesN in [3, 1] {
        let a = CGPoint(x: 210, y: 250), b = CGPoint(x: 222, y: 270), c = CGPoint(x: 198, y: 270)
        let ink = triangleInk(a, b, c, strokes: strokesN, &rng)
        add(Scene(name: "filling a \(strokesN)-stroke triangle", ink: ink,
                  candidate: fill([a, b, c], rng.int(8...11), &rng, overshoot: rng.between(1.5, 3)), expect: []))
        add(Scene(name: "filling a \(strokesN)-stroke triangle, overshoot 4", ink: ink,
                  candidate: fill([a, b, c], rng.int(8...11), &rng, overshoot: 4, inset: 0.5), expect: []))
    }
    // One-stroke outlines overshot by about 4 pt.
    for (size, n) in [(CGFloat(14), 9), (20, 11)] {
        let r = CGRect(x: 300, y: 200, width: size, height: size)
        let ink = boxInk(r, strokes: 1, &rng)
        add(Scene(name: "filling a 1-stroke \(Int(size)) pt box, overshoot 4", ink: ink,
                  candidate: fill(rectOutline(r), n, &rng, overshoot: 4, inset: 0.5), expect: []))
        add(Scene(name: "filling a 1-stroke \(Int(size)) pt box, overshoot 4 (vertical)", ink: ink,
                  candidate: fill(rectOutline(r), n, &rng, overshoot: 4, inset: 0.5, vertical: true), expect: []))
        let circle = ellipse(cx: r.midX, cy: r.midY + 40, rx: size / 2, ry: size / 2)
        add(Scene(name: "filling a \(Int(size)) pt bullet, overshoot 4", ink: [Ink(pts: circle)],
                  candidate: fill(circle, n, &rng, overshoot: 4, inset: 0.5), expect: []))
    }
    do {
        let r = CGRect(x: 300, y: 300, width: 14, height: 14)
        add(Scene(name: "filling a 1-stroke checkbox, overshoot 3 all round", ink: boxInk(r, strokes: 1, &rng),
                  candidate: fill(rectOutline(r), 10, &rng, overshoot: 3, inset: -3), expect: []))
    }

    // MARK: Shading a box with a label or mark inside (verifier)
    category = "box-label"
    for (i, strokesN) in [1, 4, 1, 4].enumerated() {
        let r = CGRect(x: 100, y: 400 + CGFloat(i) * 80, width: CGFloat(30 + 10 * i), height: CGFloat(24 + 4 * i))
        var ink = boxInk(r, strokes: strokesN, &rng)
        let first = ink.count
        let label: String
        switch i {
        case 0: ink += strokes(CAP_A, x: r.midX - 5, y: r.midY - 4, size: 10); label = "A"
        case 1: ink.append(Ink(pts: place(TICK, x: r.midX - 8, y: r.midY - 6, size: 14))); label = "tick"
        case 2: ink.append(Ink(pts: place(TWO, x: r.midX - 4, y: r.midY - 5, size: 11))); label = "2"
        default: ink += strokes([ONE, TWO], x: r.midX - 7, y: r.midY - 5, size: 10)
            ink[ink.count - 1].pts = ink[ink.count - 1].pts.map { CGPoint(x: $0.x + 7, y: $0.y) }; label = "12"
        }
        _ = first
        add(Scene(name: "shading a \(strokesN)-stroke box with \(label) inside", ink: ink,
                  candidate: fill(rectOutline(r), rng.int(9...13), &rng, overshoot: rng.between(0.5, 2.5)), expect: []))
        add(Scene(name: "hatching a \(strokesN)-stroke box with \(label) inside", ink: ink,
                  candidate: hatch(rectOutline(r), rng.int(9...12), &rng, angle: rng.between(0.4, 0.8), margin: rng.between(1, 4)),
                  expect: []))
    }
    do {
        let circle = ellipse(cx: 300, cy: 420, rx: 16, ry: 16)
        var ink = [Ink(pts: circle)]
        ink.append(Ink(pts: place(ONE, x: 296, y: 414, size: 10)))
        add(Scene(name: "shading a circle with 1 inside", ink: ink,
                  candidate: fill(circle, 11, &rng, overshoot: rng.between(0.5, 2.5)), expect: []))
        let r = CGRect(x: 300, y: 480, width: 16, height: 16)
        var tickBox = boxInk(r, strokes: 1, &rng)
        tickBox.append(Ink(pts: place(TICK, x: r.minX + 2, y: r.minY + 4, size: 12)))
        add(Scene(name: "filling a ticked checkbox", ink: tickBox,
                  candidate: fill(rectOutline(r), 10, &rng, overshoot: rng.between(1.5, 4)), expect: []))
        // A label as wide as the hatching, which stays 3–4 pt off the walls.
        for strokesN in [1, 4] {
            let wide = CGRect(x: 200, y: 400 + CGFloat(strokesN) * 40, width: 64, height: 30)
            let (label, _) = word(HELLO, x: wide.minX + 9, y: wide.minY + 10, size: 11)
            add(Scene(name: "hatching a \(strokesN)-stroke box with a word inside", ink: boxInk(wide, strokes: strokesN, &rng) + label,
                      candidate: hatch(rectOutline(wide), rng.int(10...13), &rng, angle: rng.signed() * 0.8, margin: rng.between(1, 4)),
                      expect: []))
        }
    }

    // MARK: A second shading pass over earlier shading (verifier)
    category = "second-pass"
    do {
        let r = CGRect(x: 400, y: 100, width: 50, height: 30)
        let first = Ink(pts: handScribble(rng.int(10...13), r, &rng, overshoot: 0, jitter: 2))
        add(Scene(name: "second pass over shading, same way", ink: [first],
                  candidate: handScribble(rng.int(10...13), r.insetBy(dx: -2, dy: -1), &rng, overshoot: 0), expect: []))
        add(Scene(name: "second pass over shading, crosshatch", ink: [first],
                  candidate: handScribble(rng.int(12...15), r, &rng, overshoot: 0, vertical: true), expect: []))
        add(Scene(name: "second pass over shading, 45 degrees", ink: [first],
                  candidate: handScribble(rng.int(10...13), r.insetBy(dx: 6, dy: 0), &rng, overshoot: 0, angle: .pi / 4),
                  expect: []))
        add(Scene(name: "second pass over shading, bigger", ink: [first],
                  candidate: handScribble(rng.int(10...13), r.insetBy(dx: -8, dy: -6), &rng, overshoot: 0, angle: 0.2),
                  expect: []))
        add(Scene(name: "second pass over shading, half over", ink: [first],
                  candidate: handScribble(rng.int(10...13), r.offsetBy(dx: 18, dy: 6), &rng, overshoot: 0), expect: []))
        let small = CGRect(x: 400, y: 200, width: 22, height: 16)
        let firstSmall = Ink(pts: handScribble(rng.int(8...10), small, &rng, overshoot: 0, jitter: 1))
        add(Scene(name: "second pass over small shading, crosshatch", ink: [firstSmall],
                  candidate: handScribble(rng.int(8...10), small.insetBy(dx: -2, dy: -2), &rng, overshoot: 0,
                                          vertical: true), expect: []))
        add(Scene(name: "second pass over small shading, darker", ink: [firstSmall],
                  candidate: handScribble(rng.int(8...10), small.insetBy(dx: -3, dy: -3), &rng, overshoot: 1,
                                          angle: 0.15), expect: []))
        // Sparse shading (5 sweeps) made darker.
        let sparse = Ink(pts: handScribble(5, r.offsetBy(dx: 0, dy: 60), &rng, overshoot: 0, jitter: 2, angle: 0.1))
        add(Scene(name: "second pass over sparse shading", ink: [sparse],
                  candidate: handScribble(rng.int(10...12), r.offsetBy(dx: 0, dy: 60).insetBy(dx: -2, dy: -2), &rng, overshoot: 0),
                  expect: []))
        let other = Ink(pts: handScribble(rng.int(9...11), r.offsetBy(dx: 30, dy: 10), &rng, overshoot: 0))
        add(Scene(name: "third pass over two shadings", ink: [first, other],
                  candidate: handScribble(rng.int(12...14), r.union(r.offsetBy(dx: 30, dy: 10)), &rng, overshoot: 0,
                                          angle: 0.4), expect: []))
        // First passes the scribble test itself wouldn't take: up-and-down
        // sweeps, steep ones, a portrait region, a strip, a long dense pass.
        let r2 = CGRect(x: 500, y: 100, width: 50, height: 30)
        let upright = Ink(pts: handScribble(rng.int(12...15), r2, &rng, overshoot: 0, vertical: true))
        add(Scene(name: "crosshatch over up-and-down shading, bigger", ink: [upright],
                  candidate: handScribble(rng.int(10...13), r2.insetBy(dx: -4, dy: -3), &rng, overshoot: 0), expect: []))
        let steep = handScribble(rng.int(10...12), CGRect(x: 500, y: 200, width: 40, height: 24), &rng, overshoot: 0,
                                 angle: rng.between(0.9, 1.2))
        add(Scene(name: "second pass over steep shading", ink: [Ink(pts: steep)],
                  candidate: handScribble(rng.int(10...12), boundingBox(steep).insetBy(dx: -2, dy: -2), &rng, overshoot: 0),
                  expect: []))
        let portrait = CGRect(x: 500, y: 300, width: 20, height: 40)
        add(Scene(name: "second pass over portrait shading", ink: [Ink(pts: handScribble(rng.int(12...14), portrait, &rng, overshoot: 0))],
                  candidate: handScribble(rng.int(10...12), portrait.insetBy(dx: -2, dy: -2), &rng, overshoot: 0, vertical: true),
                  expect: []))
        let strip = CGRect(x: 500, y: 400, width: 90, height: 12)
        add(Scene(name: "long sweeps along a hatched strip", ink: [Ink(pts: handScribble(rng.int(28...32), strip, &rng, overshoot: 0, vertical: true))],
                  candidate: handScribble(rng.int(8...10), strip.insetBy(dx: -2, dy: -2), &rng, overshoot: 0), expect: []))
        let dense = CGRect(x: 500, y: 450, width: 60, height: 50)
        add(Scene(name: "crosshatch over long dense shading", ink: [Ink(pts: handScribble(32, dense, &rng, overshoot: 0))],
                  candidate: handScribble(rng.int(12...14), dense.insetBy(dx: -3, dy: -3), &rng, overshoot: 0, vertical: true),
                  expect: []))
        // Shading inside a box, then more shading in it.
        let br = CGRect(x: 400, y: 300, width: 40, height: 28)
        let boxed = boxInk(br, strokes: 1, &rng) + [Ink(pts: fill(rectOutline(br), 10, &rng, overshoot: 0.5))]
        add(Scene(name: "second pass of shading in a box", ink: boxed,
                  candidate: handScribble(rng.int(10...12), br.insetBy(dx: 2, dy: 2), &rng, overshoot: 0, angle: 0.7),
                  expect: []))
    }

    // MARK: Tall cursive across = / x / a diagonal (verifier)
    category = "cursive-over-marks"
    let words: [(String, Template)] = [("llll", LLLL), ("little", LITTLE), ("tell", TELL)]
    for (k, (wname, t)) in words.enumerated() {
        for size in [CGFloat(13), 18] {
            let slant = [CGFloat(0), 0.25][k % 2]
            let wx: CGFloat = 500, wy: CGFloat = 500 + CGFloat(k) * 60
            let cand = place(slanted(t, slant), x: wx, y: wy, size: size)
            let span = (t.map(\.0).max()! - t.map(\.0).min()!) * size
            let mx = wx + span * rng.between(0.3, 0.5) - 0.4 * size
            let marks: [(String, [Ink])] = [
                ("=", strokes(EQUALS, x: mx - 0.2 * size, y: wy, size: size * rng.between(0.9, 1.3))),
                ("x", strokes(CROSS, x: mx, y: wy, size: size * rng.between(0.9, 1.2))),
                ("a diagonal", [Ink(pts: [CGPoint(x: mx, y: wy + 1.1 * size), CGPoint(x: mx + 0.9 * size, y: wy - 0.2 * size)])]),
            ]
            for (mname, ink) in marks {
                add(Scene(name: "cursive \(wname) \(Int(size)) pt across \(mname)", ink: ink, candidate: cand, expect: []))
                // Written up the page (an axis label) or at a slope.
                guard size == 13 else { continue }
                let c = CGPoint(x: wx + span / 2, y: wy + 0.2 * size)
                for (aname, angle) in [("sideways", -CGFloat.pi / 2), ("sloping", -0.7)] {
                    add(Scene(name: "cursive \(wname) \(aname) across \(mname)",
                              ink: ink.map { Ink(pts: rotated($0.pts, angle, about: c)) },
                              candidate: rotated(cand, angle, about: c), expect: []))
                }
            }
        }
    }

    // MARK: A compact resistor zigzag over its label (verifier)
    category = "resistor"
    for (k, peaks) in [6, 8, 10].enumerated() {
        let rx: CGFloat = 600, ry: CGFloat = 100 + CGFloat(k) * 70
        let pitch = rng.between(1.4, 2.2), amp = rng.between(5, 7)
        var zigH: [CGPoint] = [CGPoint(x: rx, y: ry)]
        for i in 1...peaks {
            zigH.append(CGPoint(x: rx + CGFloat(i) * pitch, y: ry + (i % 2 == 0 ? amp : -amp)))
        }
        zigH.append(CGPoint(x: rx + CGFloat(peaks + 1) * pitch, y: ry))
        let w = CGFloat(peaks + 1) * pitch
        let wires = [Ink(pts: [CGPoint(x: rx - 30, y: ry), CGPoint(x: rx, y: ry)]),
                     Ink(pts: [CGPoint(x: rx + w, y: ry), CGPoint(x: rx + w + 30, y: ry)])]
        let label = strokes([R_STEM, R_BOWL, ONE], x: rx + w / 2 - 6, y: ry + amp - 8, size: 8)
            .enumerated().map { i, ink in i == 2 ? Ink(pts: ink.pts.map { CGPoint(x: $0.x + 6, y: $0.y) }) : ink }
        add(Scene(name: "resistor with \(peaks) peaks over its label R1", ink: wires + label,
                  candidate: roundCorners(zigH, radius: 0.8), expect: []))
        // Drawn upright (zigzag across, running down).
        let vertical = zigH.map { CGPoint(x: rx + ($0.y - ry), y: ry + ($0.x - rx)) }
        // Its label beside it, the zigzag's tips over the letter's right half.
        let vlabel = strokes([R_STEM, R_BOWL], x: rx - amp - 3, y: ry + w / 2 - 6, size: 9)
        add(Scene(name: "upright resistor with \(peaks) peaks over its label R", ink: vlabel,
                  candidate: roundCorners(vertical, radius: 0.8), expect: []))
    }

    // MARK: No cap: a page-wide zigzag, a paragraph (verifier)
    category = "cap"
    do {
        var page: [Ink] = []
        let letters: [Template] = [H, E, TALL_L, O, N, I, T_STEM, M, U, S]
        for row in 0..<26 {
            var x: CGFloat = 60 + rng.between(0, 10)
            while x < 700 {
                let n = rng.int(2...6)
                for _ in 0..<n {
                    let t = letters[rng.int(0...(letters.count - 1))]
                    page.append(Ink(pts: place(t, x: x, y: 60 + CGFloat(row) * 34, size: 11)))
                    x += 9
                }
                x += 12
            }
        }
        add(Scene(name: "page-wide zigzag over \(page.count / 100 * 100)+ strokes", ink: page,
                  candidate: handScribble(rng.int(16...22), CGRect(x: 60, y: 50, width: 640, height: 880), &rng,
                                          overshoot: 5, jitter: 20, angle: 0.05), expect: []))
        add(Scene(name: "page-wide dense zigzag", ink: page,
                  candidate: handScribble(60, CGRect(x: 60, y: 50, width: 640, height: 880), &rng,
                                          overshoot: 5, jitter: 20), expect: []))
        var para: [Ink] = []
        for row in 0..<3 {
            for w in 0..<3 {
                let (ink, _) = word(HELLO, x: 100 + CGFloat(w) * 60, y: 700 + CGFloat(row) * 24)
                para += ink
            }
        }
        add(Scene(name: "scribble over a paragraph (45 strokes)", ink: para,
                  candidate: handScribble(rng.int(12...16), CGRect(x: 98, y: 690, width: 170, height: 64), &rng,
                                          overshoot: 3), expect: []))
    }

    // MARK: Everyday writing that could look like a scribble
    category = "everyday"
    /// A unit-cell drawing (0…1, y down) placed in a `size` pt cell at (`x`, `y`).
    func cell(_ t: Template, x: CGFloat, y: CGFloat, size: CGFloat) -> [CGPoint] {
        t.map { CGPoint(x: x + $0.0 * size, y: y + $0.1 * size) }
    }
    // A signature over its line, with a back-and-forth flourish; one with a
    // tight zigzag flourish over the "x" that marks the line.
    do {
        let sx: CGFloat = 100, sy: CGFloat = 800, size: CGFloat = 16
        let lineInk = [Ink(pts: [CGPoint(x: sx - 25, y: sy + 1.35 * size), CGPoint(x: sx + 170, y: sy + 1.35 * size)])]
            + strokes(CROSS, x: sx - 22, y: sy + 0.55 * size, size: 9)
        let letters = slanted(chain([L, E, N, L, L, E, M], advances: [0.45, 0.6, 0.7, 0.45, 0.45, 0.6, 0.9]), 0.3)
        let span = letters.map(\.0).max()!
        let flourish: Template = [(span + 0.3, 0.7), (span * 1.05, 1.3), (-0.2, 1.45), (span * 0.9, 1.6), (0.1, 1.75), (span * 0.7, 1.8)]
        add(Scene(name: "signature with a flourish over its line", ink: lineInk,
                  candidate: roundCorners(place(letters + flourish, x: sx, y: sy, size: size), radius: 2), expect: []))
        var zig: Template = [(0.2, 0.9)]
        for i in 0..<8 { zig.append((i % 2 == 0 ? -1.7 : -0.6, 0.55 + 0.1 * CGFloat(i))) }
        add(Scene(name: "signature with a zigzag flourish over the x", ink: lineInk,
                  candidate: roundCorners(place(zig + letters, x: sx, y: sy, size: size), radius: 1.5), expect: []))
        let field = boxInk(CGRect(x: sx - 8, y: sy - 26, width: 150, height: 56), strokes: 1, &rng)
        add(Scene(name: "signature in a signature box", ink: field,
                  candidate: roundCorners(place(letters + flourish, x: sx, y: sy, size: size), radius: 2), expect: []))
    }
    // 書 in semi-cursive: its stacked horizontals linked into one zigzag
    // over its vertical (strokes out of order), with 曰 below.
    do {
        let x: CGFloat = 100, y: CGFloat = 900, size: CGFloat = rng.between(34, 44)
        let ink: [Ink] = [
            [(0.5, 0.02), (0.5, 0.62)],
            [(0.25, 0.66), (0.27, 0.98)], [(0.25, 0.66), (0.75, 0.66), (0.73, 0.98)],
            [(0.3, 0.82), (0.7, 0.82)], [(0.27, 0.97), (0.73, 0.97)],
        ].map { Ink(pts: cell($0, x: x, y: y, size: size)) }
        let horizontals: Template = [(0.2, 0.1), (0.75, 0.08), (0.28, 0.2), (0.8, 0.19), (0.22, 0.3), (0.78, 0.29),
                                     (0.05, 0.42), (0.95, 0.4), (0.25, 0.51), (0.75, 0.5), (0.12, 0.6), (0.88, 0.58)]
        add(Scene(name: "書 with its horizontals linked over its vertical", ink: ink,
                  candidate: roundCorners(cell(horizontals, x: x, y: y, size: size), radius: 1.5), expect: []))
    }
    // 線: the 糸 radical as one compact zigzag, written against 泉's strokes.
    do {
        let x: CGFloat = 200, y: CGFloat = 900, size: CGFloat = rng.between(34, 44)
        let ink: [Ink] = [
            [(0.4, 0.05), (0.4, 0.45)], [(0.4, 0.05), (0.85, 0.05), (0.85, 0.45)], [(0.4, 0.25), (0.85, 0.25)],
            [(0.4, 0.45), (0.85, 0.45)], [(0.62, 0.48), (0.62, 0.98), (0.57, 0.93)],
            [(0.4, 0.6), (0.54, 0.62), (0.42, 0.85)], [(0.9, 0.55), (0.68, 0.7), (0.95, 0.95)],
        ].map { Ink(pts: cell($0, x: x, y: y, size: size)) }
        let ito: Template = [(0.28, 0.02), (0.1, 0.18), (0.3, 0.2), (0.08, 0.38), (0.44, 0.36), (0.12, 0.5),
                             (0.46, 0.48), (0.26, 0.52)]
        add(Scene(name: "線 with a zigzag 糸 against 泉", ink: ink,
                  candidate: roundCorners(cell(ito, x: x, y: y, size: size), radius: 1.2), expect: []))
    }
    // Math: ∑ between its limits, ≡ as one stroke, ∫ touching its limits.
    do {
        let ink = strokes([N], x: 305, y: 878, size: 7) + strokes([I], x: 300, y: 934, size: 7)
            + strokes(EQUALS, x: 304, y: 934, size: 6) + strokes([ONE], x: 312, y: 934, size: 7)
            + strokes(CROSS, x: 330, y: 905, size: 12)
        add(Scene(name: "∑ between its limits", ink: ink,
                  candidate: roundCorners(cell([(0.85, 0.02), (0, 0), (0.45, 0.5), (0, 1), (0.9, 0.98)], x: 300, y: 890, size: 30),
                                          radius: 1.5), expect: []))
        let sides = [Ink(pts: place(A_BOWL, x: 400, y: 900, size: xh)), Ink(pts: place(C, x: 440, y: 900, size: xh))]
        add(Scene(name: "≡ in one stroke between two letters", ink: sides,
                  candidate: roundCorners([CGPoint(x: 413, y: 903), CGPoint(x: 433, y: 903), CGPoint(x: 413, y: 908.5),
                                           CGPoint(x: 433, y: 908.5), CGPoint(x: 413, y: 914), CGPoint(x: 433, y: 914)], radius: 1),
                  expect: []))
        let limits = strokes([ONE], x: 526, y: 868, size: 7) + [Ink(pts: ellipse(cx: 494, cy: 946, rx: 2.5, ry: 3.5))]
            + strokes(CROSS, x: 534, y: 902, size: 10)
        add(Scene(name: "∫ touching its limits", ink: limits,
                  candidate: [CGPoint(x: 529, y: 884), CGPoint(x: 524, y: 879), CGPoint(x: 518, y: 882), CGPoint(x: 514, y: 895),
                              CGPoint(x: 510, y: 925), CGPoint(x: 505, y: 938), CGPoint(x: 499, y: 941), CGPoint(x: 494, y: 936)],
                  expect: []))
    }
    // A damped oscillation plotted over a time axis with ticks.
    do {
        var ink = [Ink(pts: [CGPoint(x: 100, y: 1100), CGPoint(x: 220, y: 1100)])]
        for k in 0..<7 { ink.append(Ink(pts: [CGPoint(x: 110 + CGFloat(k) * 10, y: 1097), CGPoint(x: 110 + CGFloat(k) * 10, y: 1103)])) }
        let wave = (0...240).map { i -> CGPoint in
            let t = CGFloat(i) / 240
            return CGPoint(x: 105 + 30 * t, y: 1100 - 18 * exp(-1.2 * t) * cos(t * 9 * .pi))
        }
        add(Scene(name: "damped oscillation over an axis with ticks", ink: ink, candidate: wave, expect: []))
    }
    // Springs: compact coils over the rod inside them, hanging onto a mass.
    do {
        let turns = rng.int(7...9)
        func coil(_ c: CGPoint, radius: CGFloat, pitch: CGFloat, horizontal: Bool) -> [CGPoint] {
            (0...(turns * 24)).map { i in
                let a = CGFloat(i) / 24 * 2 * .pi
                let along = pitch * a / (2 * .pi) + 3 * sin(a), across = radius * cos(a)
                return horizontal ? CGPoint(x: c.x + along, y: c.y + across) : CGPoint(x: c.x + across, y: c.y + along)
            }
        }
        let pitch = rng.between(1.8, 2.4)
        let height = pitch * CGFloat(turns) + 3
        add(Scene(name: "spring coiled round its rod", ink: [Ink(pts: [CGPoint(x: 700, y: 847), CGPoint(x: 700, y: 850 + height)])],
                  candidate: coil(CGPoint(x: 700, y: 850), radius: 8, pitch: pitch, horizontal: false), expect: []))
        add(Scene(name: "spring lying along its rod", ink: [Ink(pts: [CGPoint(x: 697, y: 950), CGPoint(x: 700 + height, y: 950)])],
                  candidate: coil(CGPoint(x: 700, y: 950), radius: 8, pitch: pitch, horizontal: true), expect: []))
        let mass = boxInk(CGRect(x: 686, y: 1050 + height - 4, width: 28, height: 22), strokes: 1, &rng)
            + strokes([M], x: 693, y: 1050 + height + 4, size: 9)
        add(Scene(name: "spring hanging onto a mass", ink: mass,
                  candidate: coil(CGPoint(x: 700, y: 1050), radius: 8, pitch: pitch, horizontal: false), expect: []))
    }
    // Crossed-out words the writer means to keep crossed out.
    do {
        let mid = oy + 0.5 * xh
        add(Scene(name: "triple strike-through", ink: word5,
                  candidate: [CGPoint(x: ox - 3, y: mid - 2), CGPoint(x: end + 3, y: mid - 2.5), CGPoint(x: ox - 2, y: mid),
                              CGPoint(x: end + 2, y: mid + 0.5), CGPoint(x: ox - 3, y: mid + 2.5)], expect: []))
        let struck = word5 + [Ink(pts: [CGPoint(x: ox - 3, y: mid - 1), CGPoint(x: end + 3, y: mid - 1.5)])]
        add(Scene(name: "second strike-through line", ink: struck,
                  candidate: [CGPoint(x: ox - 3, y: mid + 2), CGPoint(x: end + 3, y: mid + 1.5)], expect: []))
        let xed = word5 + [Ink(pts: [CGPoint(x: ox - 3, y: wordTop), CGPoint(x: end + 3, y: wordBottom)])]
        add(Scene(name: "crossing a word out with an X", ink: xed,
                  candidate: [CGPoint(x: ox - 3, y: wordBottom), CGPoint(x: end + 3, y: wordTop)], expect: []))
        add(Scene(name: "heavy strike-through, 5 lines", ink: word5,
                  candidate: roundCorners(sweeps(4, x0: ox - 3, x1: end + 3, y0: mid - 3, y1: mid + 3), radius: 2), expect: []))
        let wavy = word5 + [Ink(pts: (0...40).map { CGPoint(x: ox - 3 + CGFloat($0) * (end - ox + 6) / 40, y: mid + 2 * sin(CGFloat($0) * 0.8)) })]
        add(Scene(name: "second wavy strike-through", ink: wavy,
                  candidate: (0...40).map { CGPoint(x: ox - 3 + CGFloat($0) * (end - ox + 6) / 40, y: mid + 1 + 2 * cos(CGFloat($0) * 0.8)) },
                  expect: []))
    }
    // Stippling: shading over a field of dots and short ticks; a word next to dots.
    do {
        let field = CGRect(x: 300, y: 1000, width: 60, height: 40)
        var dots: [Ink] = []
        for k in 0..<48 {
            let p = CGPoint(x: field.minX + rng.next() * field.width, y: field.minY + rng.next() * field.height)
            if k % 6 == 0 {
                let a = rng.next() * .pi, l = rng.between(3, 5)
                dots.append(Ink(pts: [p, CGPoint(x: p.x + l * cos(a), y: p.y + l * sin(a))]))
            } else {
                dots.append(Ink(pts: [p, CGPoint(x: p.x + 0.6, y: p.y + 0.4)]))
            }
        }
        add(Scene(name: "shading over stippling", ink: dots,
                  candidate: handScribble(rng.int(10...13), field, &rng, overshoot: 0, jitter: 2), expect: []))
        var dotted = word5
        for k in 0..<12 {
            dotted.append(Ink(pts: [CGPoint(x: end + 10 + CGFloat(k % 4) * 5, y: oy - 4 + CGFloat(k / 4) * 6),
                                    CGPoint(x: end + 10.6 + CGFloat(k % 4) * 5, y: oy - 3.6 + CGFloat(k / 4) * 6)]))
        }
        add(Scene(name: "SCRIBBLE over a word beside stippling", ink: dotted,
                  candidate: handScribble(rng.int(7...10), CGRect(x: ox - 2, y: wordTop, width: end - ox + 4, height: wordBottom - wordTop),
                                          &rng, overshoot: 1, jitter: 2), expect: [0, 1, 2, 3, 4]))
    }
    // CJK: erasing an open character works; 日 is a box with a line in it.
    do {
        let x: CGFloat = 400, y: CGFloat = 1000, size: CGFloat = 30
        let da = [[(0.1, 0.35), (0.9, 0.33)], [(0.5, 0.05), (0.48, 0.5), (0.1, 0.95)], [(0.52, 0.5), (0.92, 0.95)]]
            .map { Ink(pts: cell($0, x: x, y: y, size: size)) }
        add(Scene(name: "SCRIBBLE over 大", ink: da,
                  candidate: handScribble(rng.int(8...10), CGRect(x: x + 2, y: y + 1, width: size - 4, height: size - 2), &rng,
                                          overshoot: 1.5, jitter: 2), expect: [0, 1, 2]))
    }

    // MARK: Erasing (must erase exactly these)
    category = "erase"
    var twoWords = word5
    var hx = end + 14
    for t in [H, I] {
        twoWords.append(Ink(pts: place(t, x: hx, y: oy, size: xh)))
        hx += 0.7 * xh
    }
    add(Scene(name: "SCRIBBLE over a word", ink: twoWords,
              candidate: sweeps(8, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom), expect: [0, 1, 2, 3, 4]))
    add(Scene(name: "SCRIBBLE over a word, 6 reversals", ink: twoWords,
              candidate: sweeps(7, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom), expect: [0, 1, 2, 3, 4]))
    add(Scene(name: "SCRIBBLE over a word, slanted", ink: twoWords,
              candidate: sweeps(9, x0: ox - 2, x1: end + 2, y0: wordTop, y1: wordBottom, angle: 0.25),
              expect: [0, 1, 2, 3, 4]))
    let wordRect = CGRect(x: ox - 2, y: wordTop, width: end - ox + 4, height: wordBottom - wordTop)
    add(Scene(name: "SCRIBBLE by hand over a word", ink: twoWords,
              candidate: handScribble(rng.int(7...10), wordRect, &rng, overshoot: 1, jitter: 3, angle: rng.signed() * 0.15),
              expect: [0, 1, 2, 3, 4]))
    add(Scene(name: "SCRIBBLE by hand over a word, down and up", ink: twoWords,
              candidate: handScribble(rng.int(8...11), wordRect, &rng, overshoot: 1, jitter: 3, returning: true),
              expect: [0, 1, 2, 3, 4]))
    // "cat": scribble over the a only.
    let cat = [Ink(pts: place(C, x: ox, y: oy, size: xh)),
               Ink(pts: place(A_BOWL, x: ox + 0.75 * xh, y: oy, size: xh)),
               Ink(pts: place(T_STEM, x: ox + 1.6 * xh, y: oy, size: xh)),
               Ink(pts: place(T_BAR, x: ox + 1.6 * xh, y: oy, size: xh))]
    add(Scene(name: "SCRIBBLE over one letter", ink: cat,
              candidate: sweeps(8, x0: ox + 0.62 * xh, x1: ox + 1.56 * xh, y0: oy - 1, y1: oy + xh + 1), expect: [1]))
    // Sweeps that stay inside the letter's height and barely pass its sides
    // look like filling it in; not erasing is acceptable.
    add(Scene(name: "SCRIBBLE over one letter, tight", ink: cat,
              candidate: sweeps(8, x0: ox + 0.62 * xh, x1: ox + 1.56 * xh, y0: oy + 1, y1: oy + xh - 1),
              expect: [1], missOK: true))
    add(Scene(name: "SCRIBBLE over one letter (vertical)", ink: cat,
              candidate: verticalSweeps(9, x0: ox + 0.72 * xh, x1: ox + 1.45 * xh, y0: oy - 3, y1: oy + xh + 3),
              expect: [1]))
    // By hand: sweeps a couple of points past the letter's sides, top and bottom.
    add(Scene(name: "SCRIBBLE by hand over one letter", ink: cat,
              candidate: handScribble(rng.int(8...10), CGRect(x: ox + 0.72 * xh, y: oy - 1, width: 0.72 * xh, height: xh + 2),
                                      &rng, overshoot: 1.5, jitter: 1.5),
              expect: [1]))
    add(Scene(name: "SCRIBBLE by hand over one letter, tight", ink: cat,
              candidate: handScribble(rng.int(7...9), CGRect(x: ox + 0.7 * xh, y: oy, width: 0.8 * xh, height: xh), &rng,
                                      overshoot: 1, jitter: 1.5),
              expect: [1], missOK: true))
    // Highlights are never erased.
    var highlighted = word5
    highlighted.append(Ink(pts: [CGPoint(x: ox - 4, y: oy + 0.5 * xh), CGPoint(x: end + 4, y: oy + 0.5 * xh)],
                           highlighter: true, width: 16))
    add(Scene(name: "SCRIBBLE over a highlighted word", ink: highlighted,
              candidate: sweeps(8, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom), expect: [0, 1, 2, 3, 4]))
    add(Scene(name: "SCRIBBLE by hand over a highlighted word", ink: highlighted,
              candidate: handScribble(rng.int(7...10), wordRect, &rng, overshoot: 1, jitter: 3), expect: [0, 1, 2, 3, 4]))
    // A cursive word in one stroke, a word with a dotted i.
    let minimum = Ink(pts: place(chain([M, I, N, I, M, U, M], advances: [0.95, 0.3, 0.7, 0.3, 0.95, 0.65, 0.95]),
                                 x: ox, y: oy, size: xh))
    let (tin, tinEnd) = word([(T_STEM, 0.5), (I, 0.35), (N, 0.8)])
    let tinInk = tin + [Ink(pts: place(T_BAR, x: ox, y: oy, size: xh)), Ink(pts: place(DOT, x: ox + 0.5 * xh, y: oy - 0.4 * xh, size: xh))]
    add(Scene(name: "SCRIBBLE over a word with a dotted i", ink: tinInk,
              candidate: handScribble(rng.int(7...9), CGRect(x: ox - 1, y: oy - 1.05 * xh, width: tinEnd - ox, height: 2.15 * xh), &rng,
                                      overshoot: 1, jitter: 2),
              expect: [0, 1, 2, 3, 4]))
    // A dense list: erase one item, not its neighbours.
    do {
        var list5: [Ink] = []
        var rows: [[Int]] = []
        let items: [[(Template, CGFloat)]] = [
            [(M, 1.0), (I, 0.35), (TALL_L, 0.35), (E, 0.75)],
            [(T_STEM, 0.5), (E, 0.75), (A_BOWL, 0.85)],
            [(S, 0.65), (U, 0.65), (N, 0.75)],
            [(H, 0.7), (E, 0.75), (N, 0.75)],
        ]
        let gap = 1.55 * xh
        for (r, item) in items.enumerated() {
            let (ink, _) = word(item, x: ox, y: 600 + CGFloat(r) * gap)
            rows.append(Array(list5.count..<(list5.count + ink.count)))
            list5 += ink
        }
        list5.append(Ink(pts: place(T_BAR, x: ox, y: 600 + gap, size: xh)))
        rows[1].append(list5.count - 1)
        list5.append(Ink(pts: place(G_TAIL, x: ox + 2.4 * xh, y: 600, size: xh)))  // a descender from row 0
        add(Scene(name: "SCRIBBLE over one item of a dense list", ink: list5,
                  candidate: handScribble(rng.int(7...9), CGRect(x: ox - 1, y: 600 + gap - 0.35 * xh, width: 2.1 * xh, height: 1.45 * xh),
                                          &rng, overshoot: 1, jitter: 2),
                  expect: Set(rows[1])))
        add(Scene(name: "SCRIBBLE over the last item of a dense list", ink: list5,
                  candidate: handScribble(rng.int(7...9), CGRect(x: ox - 1, y: 600 + 3 * gap - 0.4 * xh, width: 2.2 * xh, height: 1.5 * xh),
                                          &rng, overshoot: 1, jitter: 2),
                  expect: Set(rows[3])))
    }
    // A word in a table cell much bigger than it.
    do {
        let cell = boxInk(CGRect(x: 80, y: 80, width: 120, height: 50), strokes: 4, &rng)
        let (w, wEnd) = word(HELLO, x: 110, y: 100)
        add(Scene(name: "SCRIBBLE over a word in a big table cell", ink: cell + w,
                  candidate: handScribble(rng.int(7...10), CGRect(x: 108, y: 100 - 0.6 * xh, width: wEnd - 106, height: 1.65 * xh),
                                          &rng, overshoot: 1, jitter: 2),
                  expect: [4, 5, 6, 7, 8]))
    }
    add(Scene(name: "SCRIBBLE over two words", ink: twoWords,
              candidate: handScribble(rng.int(9...12), CGRect(x: ox - 2, y: wordTop, width: hx - ox + 2, height: wordBottom - wordTop),
                                      &rng, overshoot: 1, jitter: 3), expect: Set(0...6)))
    do {
        // A printed word of 9 strokes (two dotted i's), and a number.
        let (printed, pEnd) = word([(M, 1.0), (I, 0.35), (N, 0.75), (I, 0.35), (M, 1.0), (U, 0.65), (M, 1.0)], x: ox, y: 300)
        let dots = [Ink(pts: place(DOT, x: ox + 1.0 * xh, y: 300 - 0.4 * xh, size: xh)),
                    Ink(pts: place(DOT, x: ox + 2.1 * xh, y: 300 - 0.4 * xh, size: xh))]
        add(Scene(name: "SCRIBBLE over a long printed word", ink: printed + dots,
                  candidate: handScribble(rng.int(9...12), CGRect(x: ox - 2, y: 300 - 0.6 * xh, width: pEnd - ox + 2, height: 1.7 * xh),
                                          &rng, overshoot: 1, jitter: 3), expect: Set(0...8)))
        let four: [Template] = [[(0.5, -0.3), (0, 0.55), (0.7, 0.55)], [(0.5, -0.1), (0.5, 1)]]
        var number = strokes([TWO], x: ox, y: 400, size: xh)
        number.append(Ink(pts: ellipse(cx: ox + 1.15 * xh, cy: 400 + 0.35 * xh, rx: 0.33 * xh, ry: 0.65 * xh)))
        number += strokes([TWO], x: ox + 1.7 * xh, y: 400, size: xh) + strokes(four, x: ox + 2.6 * xh, y: 400, size: xh)
        add(Scene(name: "SCRIBBLE over a number 2024", ink: number,
                  candidate: handScribble(rng.int(9...11), CGRect(x: ox - 2, y: 400 - 0.4 * xh, width: 3.4 * xh, height: 1.5 * xh),
                                          &rng, overshoot: 1, jitter: 3), expect: Set(0...4)))
        // HELLO in block capitals: 12 strokes.
        let capsT: [[Template]] = [
            [[(0, -0.3), (0, 1)], [(0.6, -0.3), (0.6, 1)], [(0, 0.35), (0.6, 0.35)]],
            [[(0, -0.3), (0, 1)], [(0, -0.3), (0.55, -0.3)], [(0, 0.35), (0.45, 0.35)], [(0, 1), (0.55, 1)]],
            [[(0, -0.3), (0, 1)], [(0, 1), (0.5, 1)]],
            [[(0, -0.3), (0, 1)], [(0, 1), (0.5, 1)]],
            [ellipse(cx: 0.38, cy: 0.35, rx: 0.38, ry: 0.65).map { ($0.x, $0.y) }],
        ]
        var caps: [Ink] = []
        for (i, letter) in capsT.enumerated() { caps += strokes(letter, x: ox + CGFloat(i) * 0.85 * xh, y: 700, size: xh) }
        add(Scene(name: "SCRIBBLE over a word in block capitals (12 strokes)", ink: caps,
                  candidate: handScribble(rng.int(9...12), CGRect(x: ox - 1, y: 700 - 0.4 * xh, width: 4.3 * xh, height: 1.45 * xh),
                                          &rng, overshoot: 1.5, jitter: 3), expect: Set(0...11)))
        // "10" and "no": the 0 and o are closed loops.
        let ten = strokes([ONE], x: ox, y: 760, size: xh) + [Ink(pts: ellipse(cx: ox + 0.95 * xh, cy: 760 + 0.35 * xh, rx: 0.32 * xh, ry: 0.65 * xh))]
        add(Scene(name: "SCRIBBLE over 10", ink: ten,
                  candidate: handScribble(rng.int(8...10), CGRect(x: ox - 1, y: 760 - 0.35 * xh, width: 1.4 * xh, height: 1.4 * xh),
                                          &rng, overshoot: 1.5, jitter: 2), expect: [0, 1]))
        let no = strokes([N], x: ox, y: 800, size: xh) + [Ink(pts: place(O, x: ox + 0.75 * xh, y: 800, size: xh))]
        add(Scene(name: "SCRIBBLE over no", ink: no,
                  candidate: handScribble(rng.int(8...10), CGRect(x: ox - 1, y: 800 - 1, width: 1.5 * xh, height: xh + 2),
                                          &rng, overshoot: 1.5, jitter: 2), expect: [0, 1]))
        // 線 in full: 15 strokes.
        let senT: [Template] = [
            [(0.22, 0.03), (0.08, 0.2), (0.24, 0.24)], [(0.24, 0.24), (0.06, 0.45), (0.3, 0.42)], [(0.27, 0.3), (0.33, 0.38)],
            [(0.2, 0.45), (0.2, 0.97)], [(0.1, 0.62), (0.05, 0.8)], [(0.3, 0.6), (0.36, 0.75)],
            [(0.62, 0.02), (0.58, 0.08)], [(0.45, 0.1), (0.45, 0.45)], [(0.45, 0.1), (0.85, 0.1), (0.85, 0.45)],
            [(0.45, 0.27), (0.85, 0.27)], [(0.45, 0.44), (0.85, 0.44)],
            [(0.65, 0.5), (0.65, 0.97), (0.6, 0.93)], [(0.45, 0.6), (0.58, 0.62), (0.46, 0.85)],
            [(0.92, 0.55), (0.7, 0.7)], [(0.7, 0.7), (0.95, 0.95)],
        ]
        let sen = senT.map { Ink(pts: $0.map { CGPoint(x: 300 + $0.0 * 36, y: 700 + $0.1 * 36) }) }
        add(Scene(name: "SCRIBBLE over 線 (15 strokes)", ink: sen,
                  candidate: handScribble(rng.int(10...12), CGRect(x: 301, y: 700, width: 34, height: 36), &rng,
                                          overshoot: 1.5, jitter: 2), expect: Set(0...14)))
        // The middle word of a dense paragraph.
        var para: [Ink] = []
        for row in 0..<3 {
            for w in 0..<3 {
                let (ink, _) = word(HELLO, x: 100 + CGFloat(w) * 50, y: 500 + CGFloat(row) * 22)
                para += ink
            }
        }
        add(Scene(name: "SCRIBBLE over a word in a dense paragraph", ink: para,
                  candidate: handScribble(rng.int(8...10), CGRect(x: 149, y: 522 - 0.6 * xh, width: 40, height: 1.65 * xh),
                                          &rng, overshoot: 1, jitter: 2), expect: Set(20...24)))
    }
    add(Scene(name: "scribble over part of a highlight",
              ink: [Ink(pts: [CGPoint(x: 100, y: 300), CGPoint(x: 300, y: 300)], highlighter: true, width: 16)],
              candidate: sweeps(8, x0: 150, x1: 190, y0: 294, y1: 306), expect: []))
    add(Scene(name: "highlighter scribble over a word", ink: word5,
              candidate: sweeps(8, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom),
              candidateIsHighlighter: true, expect: []))

    // MARK: Known gaps and trade-offs
    category = "gaps"
    // Sweeps much narrower than the letter is tall drift more than they sweep, like writing does.
    add(Scene(name: "(gap) narrow sweeps over one letter", ink: cat,
              candidate: sweeps(8, x0: ox + 0.75 * xh, x1: ox + 1.35 * xh, y0: oy - 1, y1: oy + xh + 1), expect: []))
    // A zigzag that moves along a long word rather than sweeping back and forth over it.
    add(Scene(name: "(gap) vertical zigzag along a word", ink: word5,
              candidate: verticalSweeps(16, x0: ox - 2, x1: end + 2, y0: wordTop, y1: wordBottom), expect: []))
    // A scribble declined earlier stays as ink; scribbling again over it and
    // the word looks like a second pass of shading.
    // A one-stroke cursive word with many humps (minimum) is a zigzag, like
    // hatching along a strip: a scribble over it is a second pass of shading.
    add(Scene(name: "(gap) scribble over a one-stroke cursive word", ink: [minimum] + Array(twoWords[5...]).map {
                  Ink(pts: $0.pts.map { CGPoint(x: $0.x + 40, y: $0.y) }) },
              candidate: handScribble(rng.int(7...10), CGRect(x: ox - 1, y: oy - 2, width: 5.8 * xh, height: xh + 4), &rng,
                                      overshoot: 1, jitter: 3),
              expect: []))
    // 日 drawn as a box with a line in it looks just like shading a labelled box.
    do {
        let x: CGFloat = 450, y: CGFloat = 1000, size: CGFloat = 30
        let ri = [[(0.2, 0.05), (0.22, 0.95)], [(0.2, 0.05), (0.8, 0.05), (0.78, 0.95)], [(0.22, 0.5), (0.78, 0.5)],
                  [(0.22, 0.93), (0.78, 0.93)]]
            .map { Ink(pts: $0.map { CGPoint(x: x + $0.0 * size, y: y + $0.1 * size) }) }
        add(Scene(name: "(gap) scribble over 日", ink: ri,
                  candidate: handScribble(rng.int(8...10), CGRect(x: x + 5, y: y + 1, width: 18, height: 28), &rng,
                                          overshoot: 2, jitter: 2), expect: []))
    }
    // A lone o (or 0, O) is a closed outline: scribbling over it looks like
    // filling a bullet in, so it is often left alone (erasing it is fine too).
    add(Scene(name: "(gap) scribble over a lone o", ink: [Ink(pts: place(O, x: 500, y: 1000, size: xh))],
              candidate: handScribble(rng.int(7...9), CGRect(x: 499, y: 999, width: 0.7 * xh + 2, height: xh + 2), &rng,
                                      overshoot: 1.5, jitter: 1.5), expect: [0], missOK: true))
    // A label in a box only a little bigger than it: scribbling it out looks like shading the box.
    do {
        let (label, lEnd) = word(HELLO, x: 560, y: 1000)
        let snug = boxInk(CGRect(x: 555, y: 1000 - 0.9 * xh, width: lEnd - 550, height: 2.2 * xh), strokes: 1, &rng)
        add(Scene(name: "(gap) scribble over a label in a snug box", ink: snug + label,
                  candidate: handScribble(rng.int(8...10), CGRect(x: 558, y: 1000 - 0.6 * xh, width: lEnd - 556, height: 1.65 * xh),
                                          &rng, overshoot: 1, jitter: 2), expect: []))
    }
    add(Scene(name: "(trade-off) retry over a declined scribble", ink: twoWords + [Ink(pts: handScribble(5, wordRect, &rng))],
              candidate: handScribble(rng.int(8...10), wordRect.insetBy(dx: -2, dy: -2), &rng, overshoot: 1, jitter: 3),
              expect: []))

    // MARK: Dots and small marks just past where the scribble turns
    category = "beside"
    /// Where `pts` turns farthest right among the turns in the middle of its height.
    func rightTurn(_ pts: [CGPoint]) -> CGPoint {
        let box = boundingBox(pts)
        let middle = pts.filter { $0.y > box.minY + 0.25 * box.height && $0.y < box.maxY - 0.15 * box.height }
        return middle.max { $0.x < $1.x } ?? pts[0]
    }
    for onPage in [false, true] {
        let on = onPage ? ", sized on the page" : ""
        /// A scribble over the word and a small mark `gap` past its right turn.
        func beside(_ name: String, _ mark: [Template], over letters: [(Template, CGFloat)] = HELLO, size: CGFloat = xh,
                    missOK: Bool = false) {
            let (ink, wEnd) = word(letters, x: 100, y: 1300, size: size)
            let scribble = handScribble(rng.int(7...10), CGRect(x: 99, y: 1300 - 0.6 * size, width: wEnd - 98, height: 1.65 * size),
                                        &rng, overshoot: 0.5, jitter: 2)
            var turn = rightTurn(scribble)
            // A tall mark is beside every turn, not just the middle one.
            if mark.count > 1 || boundingBox(place(mark[0], x: 0, y: 0, size: size)).height > 2 { turn.x = boundingBox(scribble).maxX }
            let gap = rng.between(0.5, 1.5)
            let marks = mark.map { t in
                Ink(pts: t.map { CGPoint(x: turn.x + gap + $0.0 * size, y: turn.y + $0.1 * size) })
            }
            add(Scene(name: "SCRIBBLE beside " + name + on, ink: ink + marks, candidate: scribble,
                      expect: Set(ink.indices), missOK: missOK || onPage, onPage: onPage))
        }
        beside("a period", [[(0, 0), (0.04, 0.03)]])
        beside("the next word's i-dot", [[(0.02, 0), (0.08, 0.05)], [(0.05, 0.45), (0.05, 1.4), (0.2, 1.3)]])
        beside("a decimal point", [[(0, 0), (0.03, 0.04)]], over: [(TWO, 0.8)], missOK: true)
        beside("a narrow i", [[(0, -0.45), (0.02, 0.45)], [(0.02, -0.8), (0.05, -0.77)]])
        beside("a comma", [[(0.08, 0), (0.1, 0.12), (0, 0.35)]])
        beside("a minus sign", [[(0, 0), (0.5, 0.02)]])
        beside("the next word's l", [[(0.05, -1.1), (0, 0.9)]])
        do {
            // One turn runs a little way over the next word's i.
            let (ink, wEnd) = word(HELLO, x: 100, y: 1350)
            var scribble = sweeps(rng.int(7...9), x0: 97, x1: wEnd + 1.5, y0: 1350 - 0.6 * xh, y1: 1350 + 1.05 * xh)
            scribble[3].x += rng.between(3, 5)
            add(Scene(name: "SCRIBBLE with one turn over the next word's i" + on,
                      ink: ink + [Ink(pts: [CGPoint(x: wEnd + 3, y: 1350), CGPoint(x: wEnd + 3, y: 1350 + xh)])],
                      candidate: roundCorners(scribble, radius: 1.5), expect: Set(ink.indices), missOK: onPage, onPage: onPage))
        }
        beside("a colon", [[(0, -0.2), (0.04, -0.17)], [(0, 0.25), (0.04, 0.28)]])
    }

    // MARK: Slanted and narrow cursive with tall loops, written over a word
    category = "slanted-cursive"
    let slantedWords: [(String, Template)] = [
        ("till", chain([TC, IC, L, L], advances: [0.42, 0.33, 0.42, 0.42])),
        ("little", LITTLE), ("tell", TELL), ("llll", LLLL),
        ("lll", repeated(L, 3, advance: 0.45)),
        ("still", chain([S, TC, IC, L, L], advances: [0.6, 0.42, 0.33, 0.42, 0.42])),
        ("hill", chain([H, IC, L, L], advances: [0.6, 0.33, 0.42, 0.42])),
    ]
    for (name, t) in slantedWords {
        for (kind, lo, hi, squeeze) in [("slanted", 0.2, 0.45, 1.0), ("narrow", 0, 0.1, 0.72), ("slanted narrow", 0.2, 0.45, 0.72),
                                        ("leaning back", -0.3, -0.15, 0.85)] as [(String, CGFloat, CGFloat, CGFloat)] {
            let k = rng.between(lo, hi)
            let hand = slanted(t.map { ($0.0 * squeeze * rng.between(0.97, 1.03), $0.1 * rng.between(0.95, 1.05)) }, k)
            let width = (hand.map(\.0).max()! - hand.map(\.0).min()!) * xh
            // As wide as what is written over it.
            let under = word([(C, 0.8), (A_BOWL, 0.85), (TALL_L, 0.4)], x: 200, y: 1400, size: min(xh, max(6, width / 2)))
            add(Scene(name: kind + " cursive " + name + " over a word", ink: under.0,
                      candidate: roundCorners(place(hand, x: 200 - hand.map(\.0).min()! * xh, y: 1400, size: xh), radius: 1.5),
                      expect: []))
        }
    }

    // MARK: Shading a cell of a grid drawn with long lines
    category = "grid"
    for (kind, angle, rows) in [("diagonal", 0.7, 4), ("level", 0, 4), ("steep", 1.2, 3), ("diagonal, two columns", 0.7, 2)] as [(String, CGFloat, Int)] {
        let cellSize = rng.between(18, 21)
        let x0: CGFloat = 300, y0: CGFloat = 1500
        let span = cellSize * CGFloat(rows)
        var grid: [Ink] = []
        for i in 0...rows {
            let d = CGFloat(i) * cellSize
            grid.append(Ink(pts: [CGPoint(x: x0 - 1 + rng.signed(), y: y0 + d + rng.signed()), CGPoint(x: x0 + span + 1, y: y0 + d + rng.signed())]))
            grid.append(Ink(pts: [CGPoint(x: x0 + d + rng.signed(), y: y0 - 1 + rng.signed()), CGPoint(x: x0 + d + rng.signed(), y: y0 + span + 1)]))
        }
        let cellRect = CGRect(x: x0 + cellSize, y: y0 + cellSize, width: cellSize, height: cellSize)
        let digit = rng.between(10, 12.5)
        grid.append(Ink(pts: place(TWO, x: cellRect.midX - 0.32 * digit, y: cellRect.midY - 0.35 * digit, size: digit)))
        add(Scene(name: kind + " shading of a grid cell with a digit", ink: grid,
                  candidate: hatch(rectOutline(cellRect), rng.int(8...10), &rng, angle: angle, margin: rng.between(0.5, 1.5), inset: 2),
                  expect: []))
    }
    return list
}

// MARK: Run

/// Screen points between the scribble's samples: about 1 is what the app
/// feeds the core (points interpolated along the stroke); 3 and 6 check it
/// doesn't depend on dense sampling. Other strokes get the same, but never
/// sparser than the app samples them (`ScribbleCore.targetSpacing`).
var sampleStep: CGFloat = 1
/// When set, other strokes are sampled as the app samples them (a point
/// every `ScribbleCore.targetSpacing` screen points, at most
/// `ScribbleCore.maxTargetPoints`); the scribble keeps `sampleStep`.
var appSampling = false

func drawing(_ pts: [CGPoint], zoom z: CGFloat, step: CGFloat, onPage: Bool = false, _ rng: inout Rng) -> [CGPoint] {
    let onScreen = onPage ? pts.map { CGPoint(x: $0.x * z, y: $0.y * z) } : pts
    return resample(onScreen, step: step).map { CGPoint(x: ($0.x + rng.signed() * 0.3) / z, y: ($0.y + rng.signed() * 0.3) / z) }
}

func targets(of scene: Scene, zoom z: CGFloat, step: CGFloat, _ rng: inout Rng) -> [ScribbleTarget] {
    scene.ink.enumerated().map { i, ink -> ScribbleTarget in
        // Jitter at the hand's scale (about a point) either way.
        let pts = appSampling
            ? ScribbleCore.downsample(resample(drawing(ink.pts, zoom: z, step: 1, onPage: scene.onPage, &rng), step: ScribbleCore.targetSpacing / z),
                                      maxCount: ScribbleCore.maxTargetPoints)
            : drawing(ink.pts, zoom: z, step: min(step, ScribbleCore.targetSpacing), onPage: scene.onPage, &rng)
        let box = ScribbleCore.boundingBox(of: pts).insetBy(dx: -ink.width / 2, dy: -ink.width / 2)
        return ScribbleTarget(index: i, points: pts, bounds: box, isHighlighter: ink.highlighter)
    }
}

func run(_ scene: Scene, zoom z: CGFloat, seed: UInt64) -> Set<Int>? {
    var rng = Rng(state: seed)
    let raw = drawing(scene.candidate, zoom: z, step: sampleStep, onPage: scene.onPage, &rng)
    if scene.candidateIsHighlighter { return nil } // the adaptor refuses highlighter scribbles
    guard let shape = ScribbleCore.shape(of: raw, zoomScale: z) else { return nil }
    let nearby = targets(of: scene, zoom: z, step: sampleStep, &rng).filter { $0.bounds.intersects(shape.context) }
    return ScribbleCore.strokesToErase(under: shape, among: nearby).map(Set.init)
}

/// The app's range on an iPad mini: half to five times the zoom that fits a page.
let zooms: [CGFloat] = [0.47, 0.6, 0.95, 1.0, 1.5, 2.0, 4.75]
// SEEDS=n runs n seeds instead of 3 (more hand-drawn variants).
let seeds: [UInt64] = Array(1...UInt64(ProcessInfo.processInfo.environment["SEEDS"].flatMap { Int($0) } ?? 3))
let sceneSets = seeds.map { scenes(seed: $0) }
let all = sceneSets[0]
precondition(sceneSets.allSatisfy { $0.map(\.name) == all.map(\.name) }, "scene names must not depend on the seed")
var failures = 0
var failed = Set<String>(), missed = Set<String>(), undersampledMisses = Set<String>()
let started = Date()
for (step, likeTheApp) in [(CGFloat(1), false), (3, false), (6, false), (1, true)] {
    sampleStep = step
    appSampling = likeTheApp
    print("\nsamples every \(Int(step)) screen pt" + (likeTheApp ? ", other strokes sampled as the app does" : ""))
    print(String(repeating: " ", count: 56) + zooms.map { String(format: "z=%-6.2f", Double($0)) }.joined(separator: " "))
    var lastCategory = ""
    for (j, scene) in all.enumerated() {
        if scene.category != lastCategory {
            print("[\(scene.category)]")
            lastCategory = scene.category
        }
        var cells: [String] = []
        for (k, z) in zooms.enumerated() {
            var cell = ""
            for (s, seed) in seeds.enumerated() {
                let variant = sceneSets[s][j]
                let result = run(variant, zoom: z, seed: seed &+ UInt64(k) &* 977) ?? []
                // Samples farther apart than a third of the scribble's width
                // can't show its sweeps: a miss there is reported, not failed.
                let box = ScribbleCore.boundingBox(of: variant.candidate)
                let undersampled = sampleStep * 3 > min(box.width, box.height) * (variant.onPage ? z : 1)
                if result.isEmpty, variant.missOK || (undersampled && !variant.expect.isEmpty) {
                    if !variant.missOK { undersampledMisses.insert(scene.name) }
                    cell = "miss"
                    missed.insert(scene.name)
                    continue
                }
                // Nor can samples 6 points apart show how close it came to a
                // small mark at its edge: leaving one behind is reported too.
                if sampleStep >= 6, !result.isEmpty, result.isStrictSubset(of: variant.expect) {
                    undersampledMisses.insert(scene.name)
                    cell = "miss"
                    missed.insert(scene.name)
                    continue
                }
                if result != variant.expect {
                    failures += 1
                    failed.insert(scene.name)
                    cell = "FAIL" + (result.isEmpty ? "-" : "\(result.count):" + result.sorted().prefix(3).map(String.init).joined(separator: ","))
                    break
                }
                if cell != "miss" { cell = result.isEmpty ? "none" : result.sorted().map(String.init).joined(separator: ",") }
            }
            cells.append(cell.padding(toLength: 8, withPad: " ", startingAt: 0))
        }
        print(scene.name.padding(toLength: 56, withPad: " ", startingAt: 0) + cells.joined(separator: " "))
    }
}
sampleStep = 1
appSampling = false
print("\nBy category (a scene passes when every zoom, seed and sampling does):")
var categories: [String] = []
for s in all where !categories.contains(s.category) { categories.append(s.category) }
for c in categories {
    let inC = all.filter { $0.category == c }
    let pass = inC.filter { !failed.contains($0.name) }.count
    let miss = inC.filter { missed.contains($0.name) && !failed.contains($0.name) }.count
    print("  \(c.padding(toLength: 20, withPad: " ", startingAt: 0)) \(pass)/\(inC.count) pass" + (miss > 0 ? " (\(miss) with acceptable misses)" : ""))
}
if !undersampledMisses.isEmpty {
    print("  missed only where samples are too far apart to show the sweeps: " + undersampledMisses.sorted().joined(separator: "; "))
}
print(String(format: "%.1f s", Date().timeIntervalSince(started)))
print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES in \(failed.count) scenes")

// MARGINS=1 prints, for every scene a scribble is detected in (zoom 1, 1 pt
// samples, every seed), how close each rule came: the erased candidates'
// coverage along/across (rule: both >= 0.7), and the fill evidence: the most
// of the scribble inside one stroke's hull (>= 0.8) or one closed outline
// around its centroid (>= 0.3), and the part ringed by walls (>= 0.4), each
// where the scribble covers enough of that shape.
if ProcessInfo.processInfo.environment["MARGINS"] != nil {
    func r(_ v: Double) -> String { String(format: "%.2f", v) }
    print("\nscene" + String(repeating: " ", count: 51) + "seed shape cand  along across  hull outline ring  verdict")
    for (j, scene) in all.enumerated() {
        for (s, seed) in seeds.enumerated() {
            let variant = sceneSets[s][j]
            var rng = Rng(state: seed &+ 2 &* 977)
            let raw = drawing(variant.candidate, zoom: 1, step: 1, onPage: variant.onPage, &rng)
            guard !variant.candidateIsHighlighter, let shape = ScribbleCore.shape(of: raw, zoomScale: 1) else {
                print(scene.name.padding(toLength: 56, withPad: " ", startingAt: 0) + " \(seed)    no"); continue
            }
            let nearby = targets(of: variant, zoom: 1, step: 1, &rng).filter { $0.bounds.intersects(shape.context) && !$0.isHighlighter }
            let cand = nearby.filter { t in
                t.bounds.intersects(shape.reach)
                    && Double(t.points.filter { shape.covers($0, padding: 3) }.count) >= 0.6 * Double(t.points.count)
            }
            let cov = ScribbleCore.coverage(of: cand, under: shape)
            let area = abs(ScribbleCore.polygonArea(shape.hull))
            var hullMax = 0.0, outlineMax = 0.0
            for t in nearby where t.points.count >= 3 {
                let h = ScribbleCore.convexHull(t.points)
                guard h.count >= 3 else { continue }
                let n = Double(shape.points.count)
                if area >= 0.35 * abs(ScribbleCore.polygonArea(h)) {
                    hullMax = max(hullMax, Double(shape.points.filter { ScribbleCore.isInside($0, hull: h, padding: 0) }.count) / n)
                }
                let n2 = CGFloat(shape.points.count)
                let centroid = CGPoint(x: shape.points.reduce(0) { $0 + $1.x } / n2, y: shape.points.reduce(0) { $0 + $1.y } / n2)
                if ScribbleCore.isClosedOutline(t.points, hull: h), ScribbleCore.isInside(centroid, polygon: t.points),
                   area >= 0.35 * abs(ScribbleCore.polygonArea(t.points)) {
                    outlineMax = max(outlineMax, Double(shape.points.filter { ScribbleCore.isInside($0, polygon: t.points) }.count) / n)
                }
            }
            let ring = ScribbleCore.ringing(shape, by: nearby)
            let verdict = ScribbleCore.strokesToErase(under: shape, among: nearby).map { "erase \($0.count)" } ?? "none"
            print(scene.name.padding(toLength: 56, withPad: " ", startingAt: 0) + " \(seed)    yes   \(String(cand.count).padding(toLength: 4, withPad: " ", startingAt: 0)) \(r(Double(cov.along)))  \(r(Double(cov.across)))    \(r(hullMax))  \(r(outlineMax))   \(r(ring.fraction))\(ring.filled ? "*" : " ") \(verdict)")
        }
    }
}

// Debug: DEBUG_SCENE="name" (DEBUG_SEED=1…3, default all; DEBUG_STEP=1, 3 or 6
// screen pt between samples, default 1) prints why it erased what it did.
if let name = ProcessInfo.processInfo.environment["DEBUG_SCENE"], let j = all.firstIndex(where: { $0.name == name }) {
    let only = ProcessInfo.processInfo.environment["DEBUG_SEED"].flatMap { Int($0) }
    let step = ProcessInfo.processInfo.environment["DEBUG_STEP"].flatMap { Double($0) }.map { CGFloat($0) } ?? 1
    for (k, z) in zooms.enumerated() { for (s, seed) in seeds.enumerated() where only == nil || only == s + 1 {
        let scene = sceneSets[s][j]
        var rng = Rng(state: seed &+ UInt64(k) &* 977)
        let raw = drawing(scene.candidate, zoom: z, step: step, onPage: scene.onPage, &rng)
        let pts = ScribbleCore.downsample(ScribbleCore.simplify(raw, minStep: 1.5 / z), maxCount: 300)
        let box = ScribbleCore.boundingBox(of: pts)
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let tx = ScribbleCore.turningPoints(xs, minExcursion: max(4 / z, 0.25 * box.width))
        let ty = ScribbleCore.turningPoints(ys, minExcursion: max(4 / z, 0.25 * box.height))
        print("z=\(z) seed=\(seed) pts=\(pts.count) box=\(box.width * z)x\(box.height * z) xRev=\(tx.count - 2) yRev=\(ty.count - 2) density=\(ScribbleCore.pathLength(of: pts) / hypot(box.width, box.height))")
        guard let shape = ScribbleCore.shape(of: raw, zoomScale: z) else {
            // What `shape(of:)` measured.
            if let sw = ScribbleCore.sweeps(of: raw, zoomScale: z) {
                print("  shape: no (axis \(Int(atan2(sw.axis.y, sw.axis.x) * 180 / .pi))°, length \(sw.length * z), drift/length \(sw.drift / sw.length), reversals \(sw.reversals), long sweeps \(sw.longSweeps), density \(sw.density))")
            } else {
                print("  shape: no (too few points)")
            }
            continue
        }
        let tg = targets(of: scene, zoom: z, step: step, &rng)
        for t in tg where t.bounds.intersects(shape.reach) {
            let tp = t.points
            let under = tp.filter { shape.covers($0, padding: 3 / z) }.count
            let th = ScribbleCore.convexHull(tp)
            let enc = shape.points.filter { ScribbleCore.isInside($0, hull: th, padding: 0) }.count
            print("  ink \(t.index): under \(under)/\(tp.count) enclosed \(enc)/\(shape.points.count) crossings \(ScribbleCore.crossings(shape.points, tp, atLeast: 99)) size \(t.bounds.width * z)x\(t.bounds.height * z) reach \(shape.reach.width * z)x\(shape.reach.height * z)")
        }
        let nearby = tg.filter { $0.bounds.intersects(shape.context) }
        let cand = nearby.filter { t in t.bounds.intersects(shape.reach) && t.points.filter { shape.covers($0, padding: 3 / z) }.count * 10 >= t.points.count * 6 }
        let cov = ScribbleCore.coverage(of: cand, under: shape)
        print("  axis \(shape.axis) bands \(shape.bands.count) coverage of the 60%-under strokes \(cand.map(\.index)): along \(cov.along) across \(cov.across)")
        print("  shading: \(cand.filter { ScribbleCore.isShading($0, zoomScale: z) }.map(\.index)) fills: \(ScribbleCore.fillsShape(shape, ink: nearby)) ringing: \(ScribbleCore.ringing(shape, by: nearby))")
        print("  erased: \(ScribbleCore.strokesToErase(under: shape, among: nearby) ?? [])")
    } }
}
