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
            guard total <= maxNoteSize else { throw ReadError(message: "Note is too large") }
            return data
        }
        if isDir.boolValue {
            let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
            return try read(entries: files, fallbackName: fallbackName) { name in
                let file = url.appendingPathComponent(name)
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard size <= maxEntrySize, size <= maxNoteSize - total else {
                    throw ReadError(message: "Note is too large")
                }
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
        if let baseName, let data = try? load(baseName),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            base = json
        }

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
        var pdfPages = 0
        for (index, (_, name)) in pages.enumerated() {
            try autoreleasepool {
                let data = try load(name)
                guard let page = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                if page["pdfPointer"] != nil { pdfPages += 1 }
                let origin = PageLayout.pageRect(index).origin
                let transform = CGAffineTransform(translationX: origin.x + insetX, y: origin.y).scaledBy(x: scale, y: scale)
                for blob in page["_dkDrawing"] as? [String] ?? [] {
                    guard !blob.isEmpty, let bytes = Data(base64Encoded: blob) else { continue }
                    strokes += try decodeStrokes(bytes, transform: transform, scale: scale)
                }
            }
        }

        let name = (base["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            ?? fallbackName
        return Note(
            name: name.trimmingCharacters(in: .whitespaces),
            created: date(base["dateCreated"]),
            modified: date(base["dateEdited"]),
            sourceID: base["id"] as? String,
            pageSize: pageSize,
            // CollaNote rules lines at a different spacing from Ruled, so writing
            // would sit between Ruled's lines: start on blank paper instead.
            paper: .blank,
            drawing: PKDrawing(strokes: strokes),
            pageCount: min(PageLayout.maxPages, pages.count),
            pdfPageCount: pdfPages)
    }

    /// CollaNote dates are seconds since 1 January 2001.
    private static func date(_ value: Any?) -> Date? {
        guard let n = value as? NSNumber, n.doubleValue > 0 else { return nil }
        return Date(timeIntervalSinceReferenceDate: n.doubleValue)
    }

    // MARK: Strokes

    static func decodeStrokes(_ bytes: Data, transform: CGAffineTransform, scale: CGFloat) throws -> [PKStroke] {
        var result: [PKStroke] = []
        for field in try Protobuf.fields(bytes) where field.number == 1 {
            guard case .bytes(let message) = field.value,
                  let stroke = try stroke(from: message, transform: transform, scale: scale) else { continue }
            result.append(stroke)
        }
        return result
    }

    private struct RawPoint {
        var x: CGFloat = 0, y: CGFloat = 0, width: CGFloat = 0, time: Double = 0
    }

    private static func stroke(from message: Data, transform: CGAffineTransform, scale: CGFloat) throws -> PKStroke? {
        var points: [RawPoint] = []
        var width: CGFloat = 3
        var rgba: [CGFloat] = [0, 0, 0, 0]
        var tool = 1
        var date = Date()

        for field in try Protobuf.fields(message) {
            switch (field.number, field.value) {
            case (2, .bytes(let p)):
                var point = RawPoint()
                for f in try Protobuf.fields(p) {
                    switch (f.number, f.value) {
                    case (1, .fixed32(let v)): point.x = CGFloat(v)
                    case (2, .fixed32(let v)): point.y = CGFloat(v)
                    case (3, .fixed32(let v)): point.width = CGFloat(v)
                    case (4, .fixed64(let v)): point.time = v
                    default: break
                    }
                }
                guard point.x.isFinite, point.y.isFinite else { continue }
                points.append(point)
            case (3, .bytes(let s)):
                for f in try Protobuf.fields(s) {
                    switch (f.number, f.value) {
                    case (1, .fixed32(let v)) where v.isFinite && v > 0: width = CGFloat(v)
                    case (2, .bytes(let c)):
                        for cf in try Protobuf.fields(c) {
                            if case .fixed32(let v) = cf.value, (1...4).contains(cf.number), v.isFinite {
                                rgba[cf.number - 1] = CGFloat(min(max(v, 0), 1))
                            }
                        }
                    case (3, .varint(let v)): tool = Int(truncatingIfNeeded: v)
                    default: break
                    }
                }
            case (4, .fixed64(let v)) where v.isFinite && v > 0:
                date = Date(timeIntervalSinceReferenceDate: v)
            default: break
            }
        }
        guard let first = points.first else { return nil }

        let highlighter = tool == highlighterTool
        let alpha = highlighter ? CGFloat(0.5) : (rgba[3] > 0 ? rgba[3] : 1)
        let color = InkColor(red: rgba[0], green: rgba[1], blue: rgba[2], alpha: alpha)
        let ink = PKInk(highlighter ? .marker : .pen, color: color)

        // PencilKit treats points as spline controls, which pulls a stroke's ends
        // in. Repeating the first and last point keeps the ends where they were
        // written, and gives a one-point dot something to draw.
        var placed = points
        placed.insert(first, at: 0)
        placed.append(points[points.count - 1])

        let start = first.time
        let strokePoints = placed.map { p -> PKStrokePoint in
            let w = max(0.3, (p.width > 0 ? p.width : width) * scale * widthBoost)
            return PKStrokePoint(location: CGPoint(x: p.x, y: p.y).applying(transform),
                                 timeOffset: max(0, p.time - start),
                                 size: CGSize(width: w, height: w),
                                 opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let path = PKStrokePath(controlPoints: strokePoints, creationDate: date)
        return PKStroke(ink: ink, path: path)
    }
}

// MARK: - Protocol buffers

/// Just enough of the protocol-buffer wire format to walk CollaNote's ink.
enum Protobuf {
    enum Value {
        case varint(UInt64)
        case fixed64(Double)
        case fixed32(Float)
        case bytes(Data)
    }

    struct Field {
        let number: Int
        let value: Value
    }

    struct Malformed: Error {}

    static func fields(_ data: Data) throws -> [Field] {
        try data.withUnsafeBytes { raw -> [Field] in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            var out: [Field] = []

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
                    out.append(Field(number: number, value: .varint(try varint())))
                case 1:
                    guard i + 8 <= b.count else { throw Malformed() }
                    var bits: UInt64 = 0
                    for k in 0..<8 { bits |= UInt64(b[i + k]) << (8 * UInt64(k)) }
                    i += 8
                    out.append(Field(number: number, value: .fixed64(Double(bitPattern: bits))))
                case 5:
                    guard i + 4 <= b.count else { throw Malformed() }
                    var bits: UInt32 = 0
                    for k in 0..<4 { bits |= UInt32(b[i + k]) << (8 * UInt32(k)) }
                    i += 4
                    out.append(Field(number: number, value: .fixed32(Float(bitPattern: bits))))
                case 2:
                    let length = try varint()
                    guard length <= UInt64(b.count - i) else { throw Malformed() }
                    let start = data.startIndex + i
                    out.append(Field(number: number, value: .bytes(data.subdata(in: start..<start + Int(length)))))
                    i += Int(length)
                default:
                    throw Malformed()
                }
            }
            return out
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
