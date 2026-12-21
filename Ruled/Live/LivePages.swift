import PencilKit
import UIKit

/// Works out which pages changed since the Mac last got them. Each page gets a
/// fingerprint of the strokes touching it; only pages whose fingerprint differs
/// from the Mac's copy are rendered and sent.
enum LivePages {
    /// Bump when page images change for the same ink, so every page is sent again.
    static let renderVersion: UInt64 = 1
    /// The same for pages with text boxes or sticky notes only.
    static let textRenderVersion: UInt64 = 2

    /// Fingerprints keyed by page number (1-based). Fast-path: skips overlay
    /// hashing completely when the note has no text boxes or inserted images.
    /// `drawnImages`: the images the page PNG can draw (loaded for display). One
    /// that isn't loaded yet is left out of the page image, so it's left out of
    /// the fingerprint too, and the page goes again once it's drawn.
    static func fingerprints(of drawing: PKDrawing, pageCount: Int, style: PaperStyle,
                             paperColor: PaperColor = .white,
                             pdfPageMap: [Int?]? = nil,
                             textBoxes: [PageTextBox] = [],
                             pageImages: [PageImage] = [],
                             drawnImages: Set<UUID>? = nil,
                             stickies: [StickyNote] = [],
                             tapes: [TapeStrip] = []) -> [Int: String] {
        guard pageCount > 0 else { return [:] }
        let drawing = (try? PKDrawing(data: drawing.dataRepresentation())) ?? drawing
        var hashes = (0..<pageCount).map { index -> FNV in
            var hash = FNV()
            hash.add(renderVersion)
            hash.add(style.rawValue)
            if paperColor != .white { hash.add(paperColor.rawValue) }
            if let map = pdfPageMap, index < map.count, let pdfIdx = map[index] {
                hash.add("pdf")
                hash.add(UInt64(max(0, pdfIdx)))
            }
            hash.add(UInt64(index))
            return hash
        }
        let light = UITraitCollection(userInterfaceStyle: .light)
        for stroke in drawing.strokes {
            let bounds = stroke.renderBounds
            guard !bounds.isNull, !bounds.isInfinite else { continue }
            let first = PageLayout.pageIndex(atY: bounds.minY)
            let last = min(pageCount - 1, PageLayout.pageIndex(atY: bounds.maxY))
            guard first <= last else { continue }
            let strokeHash = hash(stroke, light: light)
            for page in first...last where bounds.intersects(PageLayout.pageRect(page)) {
                hashes[page].add(strokeHash)
            }
        }
        if !textBoxes.isEmpty {
            for box in textBoxes where box.pageIndex >= 0 && box.pageIndex < pageCount {
                hashes[box.pageIndex].add(textRenderVersion)
                hashes[box.pageIndex].add(box.id.uuidString)
                hashes[box.pageIndex].add(box.x); hashes[box.pageIndex].add(box.y)
                hashes[box.pageIndex].add(box.width); hashes[box.pageIndex].add(box.height)
                hashes[box.pageIndex].add(box.text)
                hashes[box.pageIndex].add(box.fontSize)
                hashes[box.pageIndex].add(box.color.rawValue)
                hashes[box.pageIndex].add(box.background.rawValue)
                hashes[box.pageIndex].add(UInt64((box.isBold ? 1 : 0) | (box.isItalic ? 2 : 0)))
            }
        }
        if !pageImages.isEmpty {
            for img in pageImages where img.pageIndex >= 0 && img.pageIndex < pageCount
                && drawnImages?.contains(img.id) != false {
                hashes[img.pageIndex].add(img.id.uuidString)
                hashes[img.pageIndex].add(img.fileName)
                hashes[img.pageIndex].add(img.x); hashes[img.pageIndex].add(img.y)
                hashes[img.pageIndex].add(img.width); hashes[img.pageIndex].add(img.height)
            }
        }
        // Sticky notes and study tape only change the pages they're on, so other
        // pages keep their fingerprints (and aren't sent again).
        for sticky in stickies where sticky.pageIndex >= 0 && sticky.pageIndex < pageCount {
            var item = FNV()
            item.add("sticky")
            item.add(textRenderVersion)
            item.add(sticky.id.uuidString)
            item.add(sticky.x); item.add(sticky.y); item.add(sticky.width); item.add(sticky.height)
            item.add(sticky.title); item.add(sticky.text); item.add(sticky.color.rawValue)
            item.add(UInt64(sticky.isCollapsed ? 1 : 0))
            hashes[sticky.pageIndex].add(item.value)
        }
        for tape in tapes where tape.pageIndex >= 0 && tape.pageIndex < pageCount {
            var item = FNV()
            item.add("tape")
            item.add(tape.id.uuidString)
            item.add(tape.x1); item.add(tape.y1); item.add(tape.x2); item.add(tape.y2)
            item.add(tape.thickness); item.add(tape.color.rawValue)
            item.add(UInt64(tape.isRevealed ? 1 : 0))
            hashes[tape.pageIndex].add(item.value)
        }
        var result: [Int: String] = [:]
        for (index, hash) in hashes.enumerated() { result[index + 1] = hash.hex }
        return result
    }

    /// How long one page may take to reach the Mac: 20 s, plus enough for slow
    /// Wi-Fi (40 KB/s) to carry it, so a big page isn't cut off and sent again
    /// forever. The receiver allows a little more for the same page.
    static func uploadTimeout(bytes: Int) -> TimeInterval {
        min(600, 20 + Double(bytes) / 40_000)
    }

    /// The page on screen first, then outward from it.
    static func sendOrder(pageCount: Int, current: Int) -> [Int] {
        Array(1...max(1, pageCount)).sorted { a, b in
            let da = abs(a - current), db = abs(b - current)
            return da != db ? da < db : a > b
        }
    }

    /// Everything that changes how a stroke looks: ink, position, shape and
    /// what the pixel eraser has cut away (the mask).
    private static func hash(_ stroke: PKStroke, light: UITraitCollection) -> UInt64 {
        var hash = FNV()
        hash.add(stroke.ink.inkType.rawValue)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        stroke.ink.color.resolvedColor(with: light).getRed(&r, green: &g, blue: &b, alpha: &a)
        hash.add(r); hash.add(g); hash.add(b); hash.add(a)
        let t = stroke.transform
        hash.add(t.a); hash.add(t.b); hash.add(t.c); hash.add(t.d); hash.add(t.tx); hash.add(t.ty)
        hash.add(stroke.renderBounds)
        let path = stroke.path
        hash.add(UInt64(path.count))
        hash.add(path.creationDate.timeIntervalSinceReferenceDate)
        if !path.isEmpty {
            for index in [0, path.count / 2, path.count - 1] {
                let point = path[index]
                hash.add(point.location.x); hash.add(point.location.y)
                hash.add(point.size.width); hash.add(point.opacity)
            }
        }
        if let mask = stroke.mask {
            hash.add(mask.bounds)
            var elements: UInt64 = 0
            mask.cgPath.applyWithBlock { _ in elements += 1 }
            hash.add(elements)
        }
        return hash.value
    }
}

/// FNV-1a, 64-bit: the same input gives the same fingerprint on every launch
/// (Swift's own Hasher is seeded differently each run).
struct FNV {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325
    private static let prime: UInt64 = 0x100_0000_01b3

    mutating func add(_ number: UInt64) {
        var rest = number
        for _ in 0..<8 {
            value = (value ^ (rest & 0xff)) &* Self.prime
            rest >>= 8
        }
    }

    mutating func add(_ number: Double) { add(number.bitPattern) }
    mutating func add(_ number: CGFloat) { add(Double(number).bitPattern) }

    mutating func add(_ text: String) {
        for byte in text.utf8 { value = (value ^ UInt64(byte)) &* Self.prime }
        add(UInt64(text.utf8.count))
    }

    mutating func add(_ rect: CGRect) {
        add(rect.minX); add(rect.minY); add(rect.width); add(rect.height)
    }

    var hex: String { String(format: "%016llx", value) }
}
