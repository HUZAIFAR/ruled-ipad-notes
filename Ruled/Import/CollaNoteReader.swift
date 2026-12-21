import Compression
import Foundation
import PencilKit
#if canImport(UIKit)
import UIKit
private typealias InkColor = UIColor
#else
import AppKit
private typealias InkColor = NSColor
#endif

/// Reads CollaNote's `.cnote` notes and turns their handwriting into PencilKit ink
/// laid out on Ruled's pages.
///
/// A `.cnote` is either a folder (a package) or a ZIP holding the same files:
///
///     manifest.cnm       JSON: format version, page count, PDF count
///     basenote.cdat      JSON: name, dates, page size, paper, thumbnail
///                        (in a ZIP this is the one other `*.cnote` entry)
///     0.cpage, 1.cpage…  JSON per page; `_dkDrawing` holds the ink
///     0.pdf              a PDF the note was written on, if any
///
/// `_dkDrawing` is a list of base64 protocol-buffer messages. Each holds strokes:
///
///     stroke  1: id   2: point (repeated)   3: style   4: date
///     point   1: x  2: y  3: width (float)  4: time (double)
///     style   1: width (float)  2: color { 1 r  2 g  3 b  4 a }  3: tool (1 pen, 27 highlighter)
///
/// Coordinates are page points from the page's top-left corner. The page's `drawing`
/// field is a PencilKit blob too, but CollaNote leaves it empty.
enum CollaNoteReader {
    struct Note {
        var name: String
        var created: Date?
        var modified: Date?
        /// CollaNote's own id for the note, used to skip notes imported before.
        var sourceID: String?
        var pageSize: CGSize
        var paper: PaperStyle
        /// Ink of every page, already placed on Ruled's pages.
        var drawing: PKDrawing
        var pageCount: Int
        /// Pages written on top of a PDF. The PDF itself isn't brought across.
        var pdfPageCount: Int
        /// Pages with something on them that couldn't be read. They are in the
        /// note, with the ink that could be.
        var unreadPageCount: Int
        /// Pages left out because a note can't have that many.
        var droppedPageCount: Int
    }

    struct ReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let highlighterTool = 27
    /// Largest single file (page, record) read from a note, unpacked.
    static let maxEntrySize = 100 * 1024 * 1024
    /// Most data read from one note in all, unpacked, so a crafted file can't
    /// make the import unpack gigabytes.
    static let maxNoteSize = 1024 * 1024 * 1024
    /// Most ink read from one note, in points, a stroke counting as
    /// `strokeCost` of them more: about 800 MB of memory at the most, while the
    /// note is saved. Far more than anyone writes, but a small crafted file can
    /// hold it many times over.
    static let maxInk = 6_000_000
    static let strokeCost = 32
    /// Most points in one stroke, several minutes without lifting the pen.
    static let maxStrokePoints = 100_000
    /// Most values in one JSON file, each of which becomes an object. A real
    /// page has a few, its ink being in long strings.
    static let maxJSONValues = 1_000_000
    /// Longest name or id kept: they go into the library's list.
    static let maxNameLength = 200
    /// PencilKit's pen draws thinner than CollaNote's for the same width;
    /// this factor was matched by eye against CollaNote's own page renders.
    static let widthBoost: CGFloat = 1.5

    /// Reads a `.cnote` at `url`, whether it is a package folder or a ZIP.
    static func read(_ url: URL) throws -> Note {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ReadError(message: "Missing file")
        }
        let fallbackName = url.deletingPathExtension().lastPathComponent
        var total = 0
        /// Counts what each entry unpacks to against the note's limit.
        func counted(_ data: Data) throws -> Data {
            total += data.count
            guard total <= maxNoteSize else { throw TooLarge() }
            return data
        }
        if isDir.boolValue {
            let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
            return try read(entries: files, fallbackName: fallbackName) { name in
                let file = url.appendingPathComponent(name)
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard size <= maxEntrySize, size <= maxNoteSize - total else { throw TooLarge() }
                return try counted(Data(contentsOf: file))
            }
        }
        let zip = try ZipReader(url: url)
        return try read(entries: zip.names, fallbackName: fallbackName) { try counted(zip.data(for: $0)) }
    }

    private static func read(entries: [String], fallbackName: String,
                             load: (String) throws -> Data) throws -> Note {
        // The note's own record: basenote.cdat in a package, the inner *.cnote in a ZIP.
        let baseName = entries.first { $0 == "basenote.cdat" }
            ?? entries.first { $0.hasSuffix(".cnote") && !$0.contains("/") }
        var base: [String: Any] = [:]
        if let baseName, let json = try? object(from: load(baseName)) { base = json }

        // A page size that isn't a sensible finite size (it divides every
        // coordinate) falls back to CollaNote's usual page.
        var pageSize = CGSize(width: 1050, height: 1485)
        if let size = base["size"] as? [NSNumber], size.count == 2 {
            let width = size[0].doubleValue, height = size[1].doubleValue
            let sensible = 50.0...100_000.0
            if width.isFinite, height.isFinite, sensible.contains(width), sensible.contains(height) {
                pageSize = CGSize(width: width, height: height)
            }
        }

        // Pages are named by number; sort numerically so 10 follows 9.
        let pages = entries
            .compactMap { name -> (Int, String)? in
                guard name.hasSuffix(".cpage"), !name.contains("/"),
                      let n = Int(name.dropLast(6)) else { return nil }
                return (n, name)
            }
            .sorted { $0.0 < $1.0 }
        guard !pages.isEmpty else { throw ReadError(message: "No pages found") }

        // Fit CollaNote's page inside Ruled's, keeping its shape, centred across.
        let ruled = PageLayout.pageSize
        let scale = min(ruled.width / pageSize.width, ruled.height / pageSize.height)
        let insetX = (ruled.width - pageSize.width * scale) / 2

        var strokes: [PKStroke] = []
        var inkLeft = maxInk
        var pdfPages = 0
        var unreadPages = 0
        for (index, (_, name)) in pages.prefix(PageLayout.maxPages).enumerated() {
            try autoreleasepool {
                // One bad page or piece of ink costs only itself. Going over
                // a limit ends the import of the note.
                let page: [String: Any]
                do {
                    page = try object(from: load(name))
                } catch let error as TooLarge {
                    throw error
                } catch let error as CocoaError where error.isFileError {
                    throw error // the file, not what is in it: worth another try later
                } catch {
                    unreadPages += 1
                    return
                }
                if page["pdfPointer"] != nil { pdfPages += 1 }
                let origin = PageLayout.pageRect(index).origin
                let placement = Placement(
                    transform: CGAffineTransform(translationX: origin.x + insetX, y: origin.y).scaledBy(x: scale, y: scale),
                    scale: scale, pageSize: pageSize)
                var isWhole = true
                let blobs = page["_dkDrawing"].flatMap { $0 is NSNull ? nil : $0 }
                if blobs != nil, !(blobs is [Any]) { isWhole = false }
                for blob in blobs as? [Any] ?? [] {
                    guard let text = blob as? String, let bytes = Data(base64Encoded: text) else {
                        isWhole = false
                        continue
                    }
                    if try !decodeStrokes(bytes, placement: placement, into: &strokes, inkLeft: &inkLeft) { isWhole = false }
                }
                if !isWhole { unreadPages += 1 }
            }
        }
        if strokes.isEmpty, unreadPages == min(pages.count, PageLayout.maxPages) {
            throw ReadError(message: "No page could be read")
        }

        let name = (base["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            ?? fallbackName
        return Note(
            name: String(name.trimmingCharacters(in: .whitespaces).prefix(maxNameLength)),
            created: date(base["dateCreated"]),
            modified: date(base["dateEdited"]),
            sourceID: (base["id"] as? String).flatMap { $0.utf8.count <= maxNameLength ? $0 : nil },
            pageSize: pageSize,
            // CollaNote rules lines at a different spacing from Ruled, so writing
            // would sit between Ruled's lines: start on blank paper instead.
            paper: .blank,
            drawing: PKDrawing(strokes: strokes),
            pageCount: min(PageLayout.maxPages, pages.count),
            pdfPageCount: pdfPages,
            unreadPageCount: unreadPages,
            droppedPageCount: max(0, pages.count - PageLayout.maxPages))
    }

    /// Going over one of the limits above, unlike a part that can't be read.
    private struct TooLarge: LocalizedError {
        var errorDescription: String? { "Note is too large" }
    }

    /// The JSON object in `data`.
    private static func object(from data: Data) throws -> [String: Any] {
        let commas = data.withUnsafeBytes { raw in raw.reduce(into: 0) { if $1 == UInt8(ascii: ",") { $0 += 1 } } }
        guard commas < maxJSONValues else { throw TooLarge() }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError(message: "Not a page")
        }
        return object
    }

    /// CollaNote dates are seconds since 1 January 2001. One past 2100 isn't a
    /// date (and an infinite one would keep the library from being saved).
    private static func date(_ value: Any?) -> Date? {
        (value as? NSNumber).flatMap { date($0.doubleValue) }
    }

    private static func date(_ seconds: Double) -> Date? {
        guard seconds > 0, seconds < 3_124_224_000 else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    // MARK: Strokes

    /// Where a page's points go on Ruled's canvas.
    struct Placement {
        let transform: CGAffineTransform
        let scale: CGFloat
        /// CollaNote's page. Ink can hang over its edge, but not by a page.
        let pageSize: CGSize

        func holds(_ x: Float, _ y: Float) -> Bool {
            x.isFinite && y.isFinite
                && abs(CGFloat(x) - pageSize.width / 2) <= pageSize.width * 1.5
                && abs(CGFloat(y) - pageSize.height / 2) <= pageSize.height * 1.5
        }
    }

    /// Adds the strokes in `bytes` to `strokes`. Returns false when some of
    /// it couldn't be read; throws only when the note's ink passes the limit.
    static func decodeStrokes(_ bytes: Data, placement: Placement, into strokes: inout [PKStroke],
                              inkLeft: inout Int) throws -> Bool {
        var isWhole = true
        do {
            try bytes.withUnsafeBytes { raw in
                try Protobuf.forEachField(raw) { number, value in
                    guard number == 1 else { return }
                    guard case .bytes(let message) = value else { throw Protobuf.Malformed() }
                    try autoreleasepool {
                        let (stroke, whole) = try stroke(from: message, placement: placement, inkLeft: &inkLeft)
                        if let stroke { strokes.append(stroke) }
                        if !whole { isWhole = false }
                    }
                }
            }
        } catch is Protobuf.Malformed {
            isWhole = false
        }
        return isWhole
    }

    private struct RawPoint {
        var x: Float, y: Float, width: Float, time: Double
    }

    /// The stroke, or as much of it as could be read, and whether that is all of it.
    private static func stroke(from message: UnsafeRawBufferPointer, placement: Placement,
                               inkLeft: inout Int) throws -> (stroke: PKStroke?, isWhole: Bool) {
        var points: [RawPoint] = []
        var width: Float = 3
        var rgba: [CGFloat] = [0, 0, 0, 0]
        var tool = 1
        var created = Date()
        var isWhole = true
        /// PencilKit is never given a line wider than any pen's.
        func isSensible(_ width: Float) -> Bool { width > 0 && width <= 1000 }

        inkLeft -= strokeCost
        do {
            try Protobuf.forEachField(message) { number, value in
                switch (number, value) {
                case (2, .bytes(let p)):
                    // Counted before it is kept. The format leaves zeros out,
                    // but a point with neither coordinate isn't one.
                    var x: Float?, y: Float?, pointWidth: Float = 0, time = 0.0
                    try Protobuf.forEachField(p) { number, value in
                        switch (number, value) {
                        case (1, .fixed32(let v)): x = v
                        case (2, .fixed32(let v)): y = v
                        case (3, .fixed32(let v)) where isSensible(v): pointWidth = v
                        case (4, .fixed64(let v)) where v.isFinite: time = v
                        default: break
                        }
                    }
                    guard points.count < maxStrokePoints, x != nil || y != nil,
                          placement.holds(x ?? 0, y ?? 0) else {
                        isWhole = false
                        return
                    }
                    inkLeft -= 1
                    guard inkLeft >= 0 else { throw TooLarge() }
                    points.append(RawPoint(x: x ?? 0, y: y ?? 0, width: pointWidth, time: time))
                case (3, .bytes(let s)):
                    try Protobuf.forEachField(s) { number, value in
                        switch (number, value) {
                        case (1, .fixed32(let v)) where isSensible(v): width = v
                        case (2, .bytes(let c)):
                            try Protobuf.forEachField(c) { number, value in
                                if case .fixed32(let v) = value, (1...4).contains(number), v.isFinite {
                                    rgba[number - 1] = CGFloat(min(max(v, 0), 1))
                                }
                            }
                        case (3, .varint(let v)): tool = Int(truncatingIfNeeded: v)
                        default: break
                        }
                    }
                case (4, .fixed64(let v)):
                    created = date(v) ?? created
                default: break
                }
            }
        } catch is Protobuf.Malformed {
            isWhole = false
        }
        guard inkLeft >= 0 else { throw TooLarge() }
        guard let first = points.first, let last = points.last else { return (nil, isWhole) }

        let highlighter = tool == highlighterTool
        let alpha = highlighter ? CGFloat(0.5) : (rgba[3] > 0 ? rgba[3] : 1)
        let color = InkColor(red: rgba[0], green: rgba[1], blue: rgba[2], alpha: alpha)
        let ink = PKInk(highlighter ? .marker : .pen, color: color)

        // PencilKit treats points as spline controls, which pulls a stroke's ends
        // in. Repeating the first and last point keeps the ends where they were
        // written, and gives a one-point dot something to draw.
        points.insert(first, at: 0)
        points.append(last)

        let strokePoints = points.map { p -> PKStrokePoint in
            let w = max(0.3, CGFloat(p.width > 0 ? p.width : width) * placement.scale * widthBoost)
            return PKStrokePoint(location: CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)).applying(placement.transform),
                                 timeOffset: min(max(0, p.time - first.time), 86_400),
                                 size: CGSize(width: w, height: w),
                                 opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return (PKStroke(ink: ink, path: PKStrokePath(controlPoints: strokePoints, creationDate: created)), isWhole)
    }
}

// MARK: - Protocol buffers

/// Just enough of the protocol-buffer wire format to walk CollaNote's ink.
/// Nothing is copied or collected: a small file can hold millions of fields.
enum Protobuf {
    enum Value {
        case varint(UInt64)
        case fixed64(Double)
        case fixed32(Float)
        /// Only valid during the call it is passed to.
        case bytes(UnsafeRawBufferPointer)
    }

    struct Malformed: Error {}

    /// Calls `body` with each field's number and value, in order.
    static func forEachField(_ b: UnsafeRawBufferPointer, _ body: (Int, Value) throws -> Void) throws {
        var i = 0

        func varint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard i < b.count, shift < 64 else { throw Malformed() }
                let byte = b[i]
                i += 1
                result |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
        }

        while i < b.count {
            let key = try varint()
            let number = Int(key >> 3)
            switch key & 7 {
            case 0:
                try body(number, .varint(try varint()))
            case 1:
                guard b.count - i >= 8 else { throw Malformed() }
                let bits = UInt64(littleEndian: b.loadUnaligned(fromByteOffset: i, as: UInt64.self))
                i += 8
                try body(number, .fixed64(Double(bitPattern: bits)))
            case 5:
                guard b.count - i >= 4 else { throw Malformed() }
                let bits = UInt32(littleEndian: b.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                i += 4
                try body(number, .fixed32(Float(bitPattern: bits)))
            case 2:
                let length = try varint()
                guard length <= UInt64(b.count - i) else { throw Malformed() }
                let start = i
                i += Int(length)
                try body(number, .bytes(UnsafeRawBufferPointer(rebasing: b[start..<i])))
            default:
                throw Malformed()
            }
        }
    }
}

// MARK: - ZIP

/// Reads entries of a ZIP file, stored or deflated, including ZIP64.
/// Works from the central directory, because CollaNote's ZIPs leave sizes
/// out of the local headers.
struct ZipReader {
    private struct Entry {
        var method: UInt16
        var compressedSize: UInt64
        var size: UInt64
        var localOffset: UInt64
    }

    private let data: Data
    private var entries: [String: Entry] = [:]
    private(set) var names: [String] = []

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .mappedIfSafe)
        try readDirectory()
    }

    private func u16(_ at: Int) -> UInt16 {
        guard at >= 0, data.count >= 2, at <= data.count - 2 else { return 0 }
        let s = data.startIndex + at
        return UInt16(data[s]) | UInt16(data[s + 1]) << 8
    }

    private func u32(_ at: Int) -> UInt32 {
        guard at >= 0, data.count >= 4, at <= data.count - 4 else { return 0 }
        return UInt32(u16(at)) | UInt32(u16(at + 2)) << 16
    }

    private func u64(_ at: Int) -> UInt64 {
        guard at >= 0, data.count >= 8, at <= data.count - 8 else { return 0 }
        return UInt64(u32(at)) | UInt64(u32(at + 4)) << 32
    }

    private mutating func readDirectory() throws {
        let bad = CollaNoteReader.ReadError(message: "Not a readable ZIP file")
        // End of central directory: the last 22 bytes plus an optional comment.
        var eocd = -1
        var i = data.count - 22
        while i >= max(0, data.count - 22 - 65_535) {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw bad }
        var count = UInt64(u16(eocd + 10))
        var dirOffset = UInt64(u32(eocd + 16))

        // ZIP64: the real numbers are in the ZIP64 end record.
        if count == 0xFFFF || dirOffset == 0xFFFF_FFFF {
            let locator = eocd - 20
            guard locator >= 0, u32(locator) == 0x0706_4b50 else { throw bad }
            let record = Int(clamping: u64(locator + 8))
            guard record >= 0, record <= data.count, data.count - record >= 56 else { throw bad }
            guard u32(record) == 0x0606_4b50 else { throw bad }
            count = u64(record + 32)
            dirOffset = u64(record + 48)
        }

        guard dirOffset <= UInt64(data.count) else { throw bad }
        var p = Int(dirOffset)
        for _ in 0..<min(count, 100_000) {
            guard p >= 0, p <= data.count, data.count - p >= 46 else { throw bad }
            guard u32(p) == 0x0201_4b50 else { throw bad }
            let method = u16(p + 10)
            var compressed = UInt64(u32(p + 20))
            var size = UInt64(u32(p + 24))
            let nameLength = Int(u16(p + 28))
            let extraLength = Int(u16(p + 30))
            let commentLength = Int(u16(p + 32))
            var offset = UInt64(u32(p + 42))
            let afterHeader = p + 46
            guard nameLength <= data.count - afterHeader else { throw bad }
            let nameStart = data.startIndex + afterHeader
            let name = String(decoding: data[nameStart..<nameStart + nameLength], as: UTF8.self)

            // ZIP64 extra field: whichever values were 0xFFFFFFFF follow, in order.
            var e = afterHeader + nameLength
            guard extraLength <= data.count - e else { throw bad }
            let extraEnd = e + extraLength
            guard commentLength <= data.count - extraEnd else { throw bad }
            while e <= extraEnd - 4 {
                let id = u16(e), length = Int(u16(e + 2))
                guard length <= extraEnd - (e + 4) else { break }
                if id == 0x0001 {
                    var q = e + 4
                    let fieldEnd = q + length
                    if size == 0xFFFF_FFFF {
                        guard q <= fieldEnd - 8 else { throw bad }
                        size = u64(q); q += 8
                    }
                    if compressed == 0xFFFF_FFFF {
                        guard q <= fieldEnd - 8 else { throw bad }
                        compressed = u64(q); q += 8
                    }
                    if offset == 0xFFFF_FFFF {
                        guard q <= fieldEnd - 8 else { throw bad }
                        offset = u64(q)
                    }
                }
                e += 4 + length
            }

            if !name.hasSuffix("/") {
                entries[name] = Entry(method: method, compressedSize: compressed, size: size, localOffset: offset)
                names.append(name)
            }
            p = extraEnd + commentLength
        }
    }

    func data(for name: String) throws -> Data {
        let bad = CollaNoteReader.ReadError(message: "Couldn't read \(name)")
        guard let entry = entries[name] else { throw bad }
        guard entry.localOffset <= UInt64(data.count) else { throw bad }
        let local = Int(entry.localOffset)
        guard local >= 0, data.count - local >= 30, u32(local) == 0x0403_4b50 else { throw bad }
        let localNameLen = Int(u16(local + 26))
        let localExtraLen = Int(u16(local + 28))
        let headerExtra = 30 + localNameLen + localExtraLen
        guard headerExtra <= data.count - local else { throw bad }
        let start = local + headerExtra
        guard entry.compressedSize <= UInt64(data.count - start) else { throw bad }
        let length = Int(entry.compressedSize)
        let raw = data.subdata(in: data.startIndex + start..<data.startIndex + start + length)
        switch entry.method {
        case 0:
            // Stored: the bytes are the entry, so the same per-entry limit applies.
            guard raw.count <= CollaNoteReader.maxEntrySize else { throw bad }
            return raw
        case 8:
            guard entry.size <= UInt64(CollaNoteReader.maxEntrySize) else { throw bad }
            return try inflate(raw, size: Int(entry.size))
        default:
            throw bad
        }
    }

    private func inflate(_ raw: Data, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        guard size <= CollaNoteReader.maxEntrySize, !raw.isEmpty else {
            throw CollaNoteReader.ReadError(message: "Couldn't unpack a page")
        }
        var out = Data(count: size)
        let written: Int = out.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, size, srcBase, raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw CollaNoteReader.ReadError(message: "Couldn't unpack a page") }
        return out
    }
}
