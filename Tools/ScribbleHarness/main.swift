import CoreGraphics
import Foundation

// Offline scenes for Scribble to Erase. Scenes are authored in screen points
// (what the user sees at the given zoom), then mapped to drawing points by
// dividing by the zoom, sampled about every screen point with a little jitter,
// as PencilKit would record them.

struct Rng {
    var state: UInt64
    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(Double(state >> 11) / Double(UInt64(1) << 53))
    }
    mutating func signed() -> CGFloat { next() * 2 - 1 }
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

/// Back-and-forth sweeps between `x0` and `x1`, drifting from `y0` to `y1`.
func sweeps(_ n: Int, x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat, angle: CGFloat = 0) -> [CGPoint] {
    var pts: [CGPoint] = []
    for i in 0...n {
        let x = i % 2 == 0 ? x0 : x1
        let y = y0 + (y1 - y0) * CGFloat(i) / CGFloat(n)
        pts.append(CGPoint(x: x, y: y))
    }
    guard angle != 0 else { return pts }
    let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
    return pts.map { p in
        let dx = p.x - cx, dy = p.y - cy
        return CGPoint(x: cx + dx * cos(angle) - dy * sin(angle), y: cy + dx * sin(angle) + dy * cos(angle))
    }
}

/// Up-and-down sweeps between `y0` and `y1`, drifting from `x0` to `x1`.
func verticalSweeps(_ n: Int, x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat) -> [CGPoint] {
    (0...n).map { i in
        CGPoint(x: x0 + (x1 - x0) * CGFloat(i) / CGFloat(n), y: i % 2 == 0 ? y0 : y1)
    }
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
}

let xh: CGFloat = 13 // x-height on screen
let ox: CGFloat = 100, oy: CGFloat = 100

/// "hello" as five separate strokes (indices 0–4); returns the ink and its right edge.
func hello(x: CGFloat = ox, y: CGFloat = oy) -> ([Ink], CGFloat) {
    var ink: [Ink] = []
    var cx = x
    for (t, adv) in [(H, 0.7), (E, 0.75), (TALL_L, 0.35), (TALL_L, 0.35), (O, 0.75)] as [(Template, CGFloat)] {
        ink.append(Ink(pts: place(t, x: cx, y: y, size: xh)))
        cx += adv * xh
    }
    return (ink, cx)
}

func scenes() -> [Scene] {
    var list: [Scene] = []
    let (word, end) = hello()
    let wordTop = oy - 0.6 * xh, wordBottom = oy + 1.05 * xh

    // Writing next to (and touching) earlier ink must never erase.
    for (name, t) in [("letter m", M), ("letter n", N), ("letter w", W), ("digit 8", EIGHT), ("letter e", E)] as [(String, Template)] {
        list.append(Scene(name: name + " after a word", ink: word,
                          candidate: place(t, x: end + 1, y: oy, size: xh), expect: []))
    }
    let cursive: [(String, Template)] = [
        ("cursive eee", repeated(E, 3, advance: 0.6)),
        ("cursive eeeeee", repeated(E, 6, advance: 0.6)),
        ("cursive mmm", repeated(M, 3, advance: 0.95)),
        ("cursive www", repeated(W, 3, advance: 0.78)),
        ("cursive sss", repeated(S, 3, advance: 0.6)),
        ("cursive lll", repeated(L, 3, advance: 0.45)),
        ("cursive llll", repeated(L, 4, advance: 0.45)),
        ("cursive mm", repeated(M, 2, advance: 0.95)),
        ("cursive nnn", repeated(N, 3, advance: 0.7)),
        ("cursive ww", repeated(W, 2, advance: 0.78)),
        ("word minimum", chain([M, I, N, I, M, U, M], advances: [0.95, 0.3, 0.7, 0.3, 0.95, 0.65, 0.95])),
    ]
    for (name, t) in cursive {
        // Joined to the end of the word, overlapping its last letter a little.
        list.append(Scene(name: name + " joined to a word", ink: word,
                          candidate: place(t, x: end - 0.25 * xh, y: oy, size: xh), expect: []))
    }
    // The same, written over a short dash already on the page.
    let dash = Ink(pts: [CGPoint(x: 300, y: oy + 0.5 * xh), CGPoint(x: 300 + 0.9 * xh, y: oy + 0.5 * xh)])
    for (name, t) in cursive {
        list.append(Scene(name: name + " through a dash", ink: [dash],
                          candidate: place(t, x: 300 - 0.1 * xh, y: oy, size: xh), expect: []))
    }

    // A zigzag decoration line through the word's descender zone.
    let zig: Template = (0...8).map { (CGFloat($0) * 0.5, $0 % 2 == 0 ? 0.8 : 1.4) }
    list.append(Scene(name: "zigzag line under a word", ink: word,
                      candidate: place(zig, x: ox - 4, y: oy, size: xh), expect: []))

    // Shading inside a box: the box must survive.
    let box = Ink(pts: [CGPoint(x: 100, y: 140), CGPoint(x: 160, y: 140), CGPoint(x: 160, y: 180),
                        CGPoint(x: 100, y: 180), CGPoint(x: 100, y: 140)])
    list.append(Scene(name: "shading inside a box", ink: [box],
                      candidate: sweeps(12, x0: 99, x1: 161, y0: 142, y1: 178), expect: []))
    list.append(Scene(name: "diagonal hatching inside a box", ink: [box],
                      candidate: sweeps(10, x0: 104, x1: 156, y0: 146, y1: 174, angle: 0.6), expect: []))

    // Crossing a t, underlining.
    list.append(Scene(name: "crossing a t", ink: [Ink(pts: place(T_STEM, x: ox, y: oy, size: xh))],
                      candidate: place(T_BAR, x: ox, y: oy, size: xh), expect: []))
    var withG = word
    withG.append(Ink(pts: place(G_TAIL, x: end + 2, y: oy, size: xh)))
    list.append(Scene(name: "underline through a descender", ink: withG,
                      candidate: [CGPoint(x: ox - 3, y: oy + 1.25 * xh), CGPoint(x: end + 12, y: oy + 1.3 * xh)], expect: []))
    list.append(Scene(name: "double underline back and forth", ink: withG,
                      candidate: [CGPoint(x: ox - 3, y: oy + 1.25 * xh), CGPoint(x: end + 12, y: oy + 1.3 * xh),
                                  CGPoint(x: ox - 2, y: oy + 1.45 * xh)], expect: []))

    // Filling in a checkbox or a bullet: the outline must survive.
    let check = Ink(pts: [CGPoint(x: 100, y: 200), CGPoint(x: 114, y: 200), CGPoint(x: 114, y: 214),
                          CGPoint(x: 100, y: 214), CGPoint(x: 100, y: 200)])
    list.append(Scene(name: "filling a checkbox", ink: [check],
                      candidate: sweeps(9, x0: 98.5, x1: 115.5, y0: 201, y1: 213), expect: []))
    list.append(Scene(name: "filling a checkbox (vertical)", ink: [check],
                      candidate: verticalSweeps(9, x0: 101, x1: 113, y0: 198.5, y1: 215.5), expect: []))
    let bullet = Ink(pts: ellipse(cx: 110, cy: 240, rx: 7, ry: 7))
    list.append(Scene(name: "filling a bullet", ink: [bullet],
                      candidate: sweeps(9, x0: 103.5, x1: 116.5, y0: 234, y1: 246), expect: []))

    // A long doodle over blank paper.
    list.append(Scene(name: "doodle over blank paper", ink: word,
                      candidate: sweeps(14, x0: 400, x1: 470, y0: 400, y1: 440), expect: []))

    // Real scribbles must erase.
    var twoWords = word
    var hx = end + 14
    for t in [H, I] {
        twoWords.append(Ink(pts: place(t, x: hx, y: oy, size: xh)))
        hx += 0.7 * xh
    }
    list.append(Scene(name: "SCRIBBLE over a word", ink: twoWords,
                      candidate: sweeps(8, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom), expect: [0, 1, 2, 3, 4]))
    list.append(Scene(name: "SCRIBBLE over a word, 6 reversals", ink: twoWords,
                      candidate: sweeps(7, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom), expect: [0, 1, 2, 3, 4]))
    list.append(Scene(name: "SCRIBBLE over a word, slanted", ink: twoWords,
                      candidate: sweeps(9, x0: ox - 2, x1: end + 2, y0: wordTop, y1: wordBottom, angle: 0.25),
                      expect: [0, 1, 2, 3, 4]))
    // "cat": scribble over the a only.
    let cat = [Ink(pts: place(C, x: ox, y: oy, size: xh)),
               Ink(pts: place(A_BOWL, x: ox + 0.75 * xh, y: oy, size: xh)),
               Ink(pts: place(T_STEM, x: ox + 1.6 * xh, y: oy, size: xh)),
               Ink(pts: place(T_BAR, x: ox + 1.6 * xh, y: oy, size: xh))]
    list.append(Scene(name: "SCRIBBLE over one letter", ink: cat,
                      candidate: sweeps(8, x0: ox + 0.62 * xh, x1: ox + 1.56 * xh, y0: oy - 1, y1: oy + xh + 1), expect: [1]))
    // Known gap (by design): sweeps much narrower than the letter is tall
    // drift more than they sweep, like writing does.
    list.append(Scene(name: "(gap) narrow sweeps over one letter", ink: cat,
                      candidate: sweeps(8, x0: ox + 0.75 * xh, x1: ox + 1.35 * xh, y0: oy - 1, y1: oy + xh + 1), expect: []))
    // Sweeps that stay inside the letter's height and barely pass its sides
    // look like filling it in; not erasing is acceptable.
    list.append(Scene(name: "SCRIBBLE over one letter, tight", ink: cat,
                      candidate: sweeps(8, x0: ox + 0.62 * xh, x1: ox + 1.56 * xh, y0: oy + 1, y1: oy + xh - 1),
                      expect: [1], missOK: true))
    list.append(Scene(name: "SCRIBBLE over one letter (vertical)", ink: cat,
                      candidate: verticalSweeps(9, x0: ox + 0.72 * xh, x1: ox + 1.45 * xh, y0: oy - 3, y1: oy + xh + 3),
                      expect: [1]))

    // Highlights are never erased.
    var highlighted = word
    highlighted.append(Ink(pts: [CGPoint(x: ox - 4, y: oy + 0.5 * xh), CGPoint(x: end + 4, y: oy + 0.5 * xh)],
                           highlighter: true, width: 16))
    list.append(Scene(name: "SCRIBBLE over a highlighted word", ink: highlighted,
                      candidate: sweeps(8, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom), expect: [0, 1, 2, 3, 4]))
    let longHighlight = Ink(pts: [CGPoint(x: 100, y: 300), CGPoint(x: 300, y: 300)], highlighter: true, width: 16)
    list.append(Scene(name: "scribble over part of a highlight", ink: [longHighlight],
                      candidate: sweeps(8, x0: 150, x1: 190, y0: 294, y1: 306), expect: []))
    list.append(Scene(name: "highlighter scribble over a word", ink: word,
                      candidate: sweeps(8, x0: ox - 3, x1: end + 3, y0: wordTop, y1: wordBottom),
                      candidateIsHighlighter: true, expect: []))

    // Known gap (by design): a zigzag that moves along a long word rather
    // than sweeping back and forth over it is not a scribble.
    list.append(Scene(name: "(gap) vertical zigzag along a word", ink: word,
                      candidate: verticalSweeps(16, x0: ox - 2, x1: end + 2, y0: wordTop, y1: wordBottom), expect: []))
    return list
}

// MARK: Run

/// Screen points between samples: about 1 is what the app feeds the core
/// (points interpolated along the stroke); 3 and 6 check it doesn't depend
/// on dense sampling.
var sampleStep: CGFloat = 1

func run(_ scene: Scene, zoom z: CGFloat, seed: UInt64) -> Set<Int>? {
    var rng = Rng(state: seed)
    func toDrawing(_ pts: [CGPoint]) -> [CGPoint] {
        resample(pts, step: sampleStep).map { CGPoint(x: ($0.x + rng.signed() * 0.3) / z, y: ($0.y + rng.signed() * 0.3) / z) }
    }
    let raw = toDrawing(scene.candidate)
    if scene.candidateIsHighlighter { return nil } // the adaptor refuses highlighter scribbles
    guard let shape = ScribbleCore.shape(of: raw, zoomScale: z) else { return nil }
    let targets = scene.ink.enumerated().map { i, ink -> ScribbleTarget in
        let pts = toDrawing(ink.pts)
        let box = ScribbleCore.boundingBox(of: pts).insetBy(dx: -ink.width / 2, dy: -ink.width / 2)
        return ScribbleTarget(index: i, points: pts, bounds: box, isHighlighter: ink.highlighter)
    }.filter { $0.bounds.intersects(shape.reach) }
    return ScribbleCore.strokesToErase(under: shape, among: targets).map(Set.init)
}

let zooms: [CGFloat] = [0.6, 0.95, 1.0, 1.5, 2.0]
var failures = 0
for step: CGFloat in [1, 3, 6] {
sampleStep = step
print("\nsamples every \(Int(step)) screen pt")
print(String(repeating: " ", count: 44) + zooms.map { String(format: "z=%-6.2f", Double($0)) }.joined(separator: " "))
for scene in scenes() {
    var cells: [String] = []
    for (k, z) in zooms.enumerated() {
        var cell = ""
        for seed: UInt64 in [1, 2, 3] {
            let result = run(scene, zoom: z, seed: seed &+ UInt64(k) &* 977) ?? []
            if result.isEmpty, scene.missOK {
                cell = "miss"
                continue
            }
            if result != scene.expect {
                failures += 1
                cell = "FAIL" + (result.isEmpty ? "-" : result.sorted().map(String.init).joined(separator: ","))
                break
            }
            cell = result.isEmpty ? "none" : result.sorted().map(String.init).joined(separator: ",")
        }
        cells.append(cell.padding(toLength: 8, withPad: " ", startingAt: 0))
    }
    print(scene.name.padding(toLength: 44, withPad: " ", startingAt: 0) + cells.joined(separator: " "))
}
}
sampleStep = 1
print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")

// Debug: DEBUG_SCENE="name" prints why it erased what it did.
if let name = ProcessInfo.processInfo.environment["DEBUG_SCENE"], let scene = scenes().first(where: { $0.name == name }) {
    for (k, z) in zooms.enumerated() { for seed: UInt64 in [1, 2, 3] {
        var rng = Rng(state: seed &+ UInt64(k) &* 977)
        func toDrawing(_ pts: [CGPoint]) -> [CGPoint] {
            resample(pts, step: 1).map { CGPoint(x: ($0.x + rng.signed() * 0.3) / z, y: ($0.y + rng.signed() * 0.3) / z) }
        }
        let raw = toDrawing(scene.candidate)
        let pts = ScribbleCore.downsample(ScribbleCore.simplify(raw, minStep: 1.5 / z), maxCount: 300)
        let box = ScribbleCore.boundingBox(of: pts)
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let tx = ScribbleCore.turningPoints(xs, minExcursion: max(4 / z, 0.25 * box.width))
        let ty = ScribbleCore.turningPoints(ys, minExcursion: max(4 / z, 0.25 * box.height))
        print("z=\(z) seed=\(seed) pts=\(pts.count) box=\(box.width * z)x\(box.height * z) xRev=\(tx.count - 2) yRev=\(ty.count - 2) density=\(ScribbleCore.pathLength(of: pts) / hypot(box.width, box.height))")
        guard let shape = ScribbleCore.shape(of: raw, zoomScale: z) else { print("  shape: no"); continue }
        for (i, ink) in scene.ink.enumerated() {
            let tp = toDrawing(ink.pts)
            let b = ScribbleCore.boundingBox(of: tp).insetBy(dx: -ink.width / 2, dy: -ink.width / 2)
            let under = tp.filter { ScribbleCore.isInside($0, hull: shape.hull, padding: 3 / z) }.count
            let th = ScribbleCore.convexHull(tp)
            let enc = shape.points.filter { ScribbleCore.isInside($0, hull: th, padding: 0) }.count
            print("  ink \(i): under \(under)/\(tp.count) enclosed \(enc)/\(shape.points.count) crossings \(ScribbleCore.crossings(shape.points, tp, atLeast: 99)) size \(b.width * z)x\(b.height * z) reach \(shape.reach.width * z)x\(shape.reach.height * z)")
        }
    } }
}
