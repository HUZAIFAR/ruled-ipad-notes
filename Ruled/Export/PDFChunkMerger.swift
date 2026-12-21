import Foundation

/// Joins PDF files written by CoreGraphics (`UIGraphicsPDFRenderer`) into one
/// file by copying their objects byte for byte, without drawing anything again.
///
/// A CoreGraphics PDF context keeps every image it has written (a scanned
/// page's JPEG, each page's ink) until the context is closed, so a long note
/// written through one context grows by megabytes per page. The exporter
/// writes long notes in chunks of a few pages, each through its own context,
/// and joins the chunks here. Drawing them into one context again (or letting
/// PDFKit write them) would bring the growth back.
///
/// Only the simple files CoreGraphics writes are understood: one classic
/// cross-reference table, no object or cross-reference streams, no
/// incremental updates, no encryption. Anything else throws `Unsupported`,
/// and the caller draws the note again in one pass instead. Most such files
/// are caught while reading the parts' structure, before anything is
/// written; an object that turns out unreadable while copying, or a join
/// too big for the cross-reference table, throws after writing has begun:
/// the destination is removed, and the parts copied so far are already
/// gone (each part is deleted once copied).
enum PDFChunkMerger {
    struct Unsupported: Error, CustomStringConvertible {
        let reason: String
        var description: String { "Can't join PDF chunks: \(reason)" }
    }

    /// The file is cut short or has a hole in it. The PDF context doesn't
    /// report a failed write (a full disk), so this is the only sign of one.
    /// Writing the note again wouldn't help, and the file must not be shared.
    struct Damaged: Error, CustomStringConvertible {
        let reason: String
        var description: String { "Damaged PDF: \(reason)" }
    }

    /// Reads the structure and every object of a PDF CoreGraphics has just
    /// written: throws `Damaged` if it isn't all there, `Unsupported` if it is
    /// a kind of file the merger doesn't read.
    static func check(_ url: URL, expectedPageCount: Int) throws {
        let file = try PartFile(url: url, partIndex: 0)
        guard file.pages.count == expectedPageCount else {
            throw Damaged(reason: "found \(file.pages.count) pages, expected \(expectedPageCount)")
        }
        let data = try NSData(contentsOf: url, options: .alwaysMapped)
        defer { withExtendedLifetime(data) {} }
        try file.checkObjects(in: Bytes(data))
    }

    /// Writes the pages of `parts`, in order, to `destination` and deletes
    /// each part once it is copied. The first part's document info (title,
    /// creator) is kept. `checkCancelled` is called between objects; whatever
    /// it throws stops the merge and removes the destination. `pagesFill` says
    /// for each part whether its pages get `PDFExtras.pageMark` (none by default).
    static func merge(_ parts: [URL], into destination: URL, expectedPageCount: Int,
                      pagesFill: [Bool] = [],
                      checkCancelled: () throws -> Void = {},
                      progress: (Double) -> Void = { _ in }) throws {
        // Read every part's structure first (small), so a file we don't
        // understand is found before anything is written.
        var files: [PartFile] = []
        for (index, url) in parts.enumerated() {
            try checkCancelled()
            files.append(try PartFile(url: url, partIndex: index,
                                      pagesFill: index < pagesFill.count && pagesFill[index]))
        }
        let pageCount = files.reduce(0) { $0 + $1.pages.count }
        guard pageCount == expectedPageCount else {
            throw Unsupported(reason: "found \(pageCount) pages, expected \(expectedPageCount)")
        }
        // The joined file is about as big as its parts together.
        guard files.reduce(0, { $0 + $1.byteCount }) < maxXrefOffset else {
            throw Unsupported(reason: "too big for a cross-reference table")
        }

        // New object numbers: 1 = page tree root, 2 = catalog, 3 = info,
        // 4 = null (for objects a part lists but never wrote), then every
        // copied object, part by part.
        let rootNumber = 1, catalogNumber = 2, infoNumber = 3, nullNumber = 4
        var next = 5
        for i in files.indices {
            next = files[i].assignNumbers(from: next, root: rootNumber, null: nullNumber)
        }

        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let out = try Output(url: destination)
            defer { out.close() }
            let version = files.map(\.version).max { $0.compare($1, options: .numeric) == .orderedAscending } ?? "1.4"
            try out.write(Array("%PDF-\(version)\n%".utf8) + [0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

            var offsets = [Int](repeating: 0, count: next)
            var kids: [Int] = []
            let totalBytes = max(1, files.reduce(0) { $0 + $1.byteCount })
            var copiedBytes = 0
            for (i, file) in files.enumerated() {
                try autoreleasepool {
                    // Mapped one part at a time: the address space a join
                    // needs stays at one chunk, not the whole export.
                    let data = try NSData(contentsOf: parts[i], options: .alwaysMapped)
                    defer { withExtendedLifetime(data) {} } // `bytes` points into it
                    guard data.length == file.byteCount else { throw Unsupported(reason: "part changed while joining") }
                    let bytes = Bytes(data)
                    for number in file.objectsToCopy {
                        try checkCancelled()
                        guard out.offset <= maxXrefOffset else { throw Unsupported(reason: "too big for a cross-reference table") }
                        let newNumber = file.map[number]!
                        offsets[newNumber] = out.offset
                        try file.copyObject(number, as: newNumber, from: bytes, to: out)
                    }
                    if i == 0, let info = file.infoObject {
                        offsets[infoNumber] = out.offset
                        try file.copyObject(info, as: infoNumber, from: bytes, to: out)
                    }
                    kids += file.pages.map { file.map[$0]! }
                    copiedBytes += file.byteCount
                    progress(Double(copiedBytes) / Double(totalBytes))
                }
                try? FileManager.default.removeItem(at: parts[i])
            }
            if offsets[infoNumber] == 0 {
                offsets[infoNumber] = out.offset
                try out.write(Array("\(infoNumber) 0 obj\n<< /Producer (Ruled) >>\nendobj\n".utf8))
            }
            offsets[nullNumber] = out.offset
            try out.write(Array("\(nullNumber) 0 obj\nnull\nendobj\n".utf8))
            offsets[rootNumber] = out.offset
            var root = "\(rootNumber) 0 obj\n<< /Type /Pages /Count \(kids.count) /Kids ["
            for kid in kids { root += " \(kid) 0 R" }
            root += " ] >>\nendobj\n"
            try out.write(Array(root.utf8))
            offsets[catalogNumber] = out.offset
            try out.write(Array("\(catalogNumber) 0 obj\n<< /Type /Catalog /Pages \(rootNumber) 0 R >>\nendobj\n".utf8))

            let xrefOffset = out.offset
            var xref = "xref\n0 \(next)\n0000000000 65535 f \n"
            for number in 1..<next {
                xref += try xrefEntry(offset: offsets[number])
            }
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            xref += "trailer\n<< /Size \(next) /Root \(catalogNumber) 0 R /Info \(infoNumber) 0 R /ID [ <\(id)> <\(id)> ] >>\n"
            xref += "startxref\n\(xrefOffset)\n%%EOF\n"
            try out.write(Array(xref.utf8))
            try out.flush()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Largest byte offset a classic cross-reference entry can hold (ten digits).
    static let maxXrefOffset = 9_999_999_999

    /// One in-use cross-reference entry: the offset as ten digits.
    /// (`String(format: "%010d")` reads only 32 bits of an `Int`, so past
    /// 2 GiB it wrote wrong or negative offsets.)
    static func xrefEntry(offset: Int) throws -> String {
        guard offset >= 0, offset <= maxXrefOffset else { throw Unsupported(reason: "offset \(offset) doesn't fit the cross-reference table") }
        let digits = String(offset)
        return String(repeating: "0", count: 10 - digits.count) + digits + " 00000 n \n"
    }

    // MARK: Reading one part

    /// One CoreGraphics-written PDF: its objects, page order and the new
    /// numbers its objects get in the joined file. Holds no file data.
    private struct PartFile {
        let partIndex: Int
        let pagesFill: Bool
        let byteCount: Int
        /// "1.3", "1.4", … from the header or the catalog, whichever is higher.
        private(set) var version = "1.4"
        /// Byte offset of every object in use, by object number.
        private var offsets: [Int: Int] = [:]
        /// Objects listed as in use at offset 0: CoreGraphics reserves numbers
        /// for fonts it then doesn't write. A reference to one reads as null.
        private var unwritten = Set<Int>()
        /// Leaf pages in order.
        private(set) var pages: [Int] = []
        /// Page tree nodes: not copied; references to them become the new root.
        private var pageTreeNodes = Set<Int>()
        /// Not copied (part 0's info is copied once as the joined file's).
        private var catalog = 0
        private(set) var infoObject: Int?
        /// Attributes each page inherits from the page tree (MediaBox, …):
        /// the key and the byte range of its value in the part.
        private var inherited: [Int: [(key: String, range: Range<Int>)]] = [:]
        /// Old object number -> new object number.
        private(set) var map: [Int: Int] = [:]

        init(url: URL, partIndex: Int, pagesFill: Bool = false) throws {
            self.partIndex = partIndex
            self.pagesFill = pagesFill
            let data = try NSData(contentsOf: url, options: .alwaysMapped) // unmapped when init returns
            defer { withExtendedLifetime(data) {} } // `bytes` points into it
            byteCount = data.length
            let bytes = Bytes(data)

            guard bytes.count > 16, bytes.starts(with: "%PDF-", at: 0) else { throw Damaged(reason: "no PDF header") }
            var p = 5
            var header = ""
            while p < min(bytes.count, 12), bytes[p] == UInt8(ascii: ".") || Bytes.isDigit(bytes[p]) {
                header.append(Character(UnicodeScalar(bytes[p]))); p += 1
            }
            if !header.isEmpty { version = header }

            // startxref -> xref table -> trailer.
            guard let sx = bytes.lastIndex(of: "startxref", searchingLast: 1024) else {
                throw Damaged(reason: "no startxref")
            }
            var lexer = Lexer(bytes, at: sx + 9)
            guard case .int(let xrefOffset)? = try? lexer.value(), xrefOffset > 0, xrefOffset < bytes.count else {
                throw Damaged(reason: "bad startxref")
            }
            guard bytes.starts(with: "xref", at: xrefOffset) else {
                // An object there is a cross-reference stream; anything else
                // means bytes before it are missing.
                if Bytes.isDigit(bytes[xrefOffset]) { throw Unsupported(reason: "no classic xref table") }
                throw Damaged(reason: "no xref table at its offset")
            }
            lexer = Lexer(bytes, at: xrefOffset + 4)
            while true {
                lexer.skipWhitespace()
                if bytes.starts(with: "trailer", at: lexer.position) { lexer.position += 7; break }
                guard case .int(let first)? = try? lexer.value(), case .int(let count)? = try? lexer.value(),
                      first >= 0, count >= 0, count < 10_000_000 else {
                    throw Unsupported(reason: "bad xref subsection")
                }
                for number in first..<(first + count) {
                    guard case .int(let offset)? = try? lexer.value(), case .int? = try? lexer.value() else {
                        throw Unsupported(reason: "bad xref entry")
                    }
                    lexer.skipWhitespace()
                    let kind = lexer.position < bytes.count ? bytes[lexer.position] : 0
                    lexer.position += 1
                    if kind == UInt8(ascii: "n") {
                        guard offset >= 0, offset < bytes.count else { throw Damaged(reason: "xref offset out of range") }
                        if offset == 0 { unwritten.insert(number) } else { offsets[number] = offset }
                    } else if kind != UInt8(ascii: "f") {
                        throw Unsupported(reason: "bad xref entry type")
                    }
                }
            }
            guard case .dict(let trailer) = try lexer.value() else { throw Unsupported(reason: "no trailer") }
            for key in ["Prev", "XRefStm", "Encrypt"] where trailer[key] != nil {
                throw Unsupported(reason: "trailer has /\(key)")
            }
            guard case .ref(let catalog)? = trailer["Root"]?.value else { throw Unsupported(reason: "no /Root") }
            if case .ref(let info)? = trailer["Info"]?.value, offsets[info] != nil { infoObject = info }

            // Catalog -> page tree, collecting leaf pages and what they inherit.
            guard case .dict(let catalogDict) = try Self.object(catalog, offsets: offsets, bytes: bytes).value,
                  case .ref(let pagesRoot)? = catalogDict["Pages"]?.value else {
                throw Unsupported(reason: "no page tree")
            }
            if case .name(let v)? = catalogDict["Version"]?.value, v.compare(version, options: .numeric) == .orderedDescending {
                version = v
            }
            self.catalog = catalog
            var visited = Set<Int>()
            func walk(_ number: Int, inheriting: [(key: String, range: Range<Int>)]) throws {
                guard visited.insert(number).inserted else { throw Unsupported(reason: "page tree loops") }
                guard case .dict(let node) = try Self.object(number, offsets: offsets, bytes: bytes).value else {
                    throw Unsupported(reason: "page tree node isn't a dictionary")
                }
                if case .name("Page")? = node["Type"]?.value {
                    pages.append(number)
                    // The old parents are dropped, so what the page inherited
                    // from them is copied into the page itself.
                    inherited[number] = inheriting.filter { node[$0.key] == nil }
                    return
                }
                pageTreeNodes.insert(number)
                var carried = inheriting
                for key in ["MediaBox", "CropBox", "Rotate", "Resources"] {
                    if let entry = node[key] {
                        carried.removeAll { $0.key == key }
                        carried.append((key, entry.range))
                    }
                }
                guard case .array(let kids)? = node["Kids"]?.value else { throw Unsupported(reason: "page tree node without /Kids") }
                for kid in kids {
                    guard case .ref(let k) = kid else { throw Unsupported(reason: "page tree kid isn't a reference") }
                    try walk(k, inheriting: carried)
                }
            }
            try walk(pagesRoot, inheriting: [])
        }

        /// Throws unless every object is where the cross-reference table says.
        func checkObjects(in bytes: Bytes) throws {
            var unsupported: Unsupported?
            for number in offsets.keys {
                do {
                    _ = try Self.object(number, offsets: offsets, bytes: bytes)
                } catch let error as Unsupported {
                    unsupported = error // damage found in a later object matters more
                }
            }
            if let unsupported { throw unsupported }
        }

        /// Objects to copy, in file order (keeps related objects together).
        var objectsToCopy: [Int] {
            offsets.keys.filter { map[$0] != nil && !pageTreeNodes.contains($0) }.sorted { offsets[$0]! < offsets[$1]! }
        }

        /// Gives every copied object a new number from `start`; page tree
        /// nodes all become `root`, unwritten objects `null`. Returns the
        /// next free number.
        mutating func assignNumbers(from start: Int, root: Int, null: Int) -> Int {
            for number in unwritten { map[number] = null }
            var next = start
            for number in offsets.keys.sorted(by: { offsets[$0]! < offsets[$1]! }) {
                if pageTreeNodes.contains(number) {
                    map[number] = root
                } else if number != catalog && number != infoObject {
                    map[number] = next
                    next += 1
                }
            }
            return next
        }

        /// Copies object `number` as `newNumber`: its value with references
        /// renumbered (and, for a page, what it inherited added), then its
        /// stream data untouched.
        func copyObject(_ number: Int, as newNumber: Int, from bytes: Bytes, to out: Output) throws {
            let parsed = try Self.object(number, offsets: offsets, bytes: bytes)
            var body = Array("\(newNumber) 0 obj\n".utf8)
            try rewrite(bytes, parsed.valueRange, into: &body)
            if let extra = inherited[number], pagesFill || !extra.isEmpty {
                guard let open = Self.dictionaryStart(in: body) else { throw Unsupported(reason: "page isn't a dictionary") }
                var added: [UInt8] = pagesFill ? Array(" /\(PDFExtras.pageMark) true".utf8) : []
                for item in extra {
                    added += Array(" /\(item.key) ".utf8)
                    try rewrite(bytes, item.range, into: &added)
                }
                body.insert(contentsOf: added, at: open)
            }
            if let stream = parsed.stream {
                body += Array("\nstream\n".utf8)
                try out.write(body)
                try out.write(bytes, stream)
                try out.write(Array("\nendstream\nendobj\n".utf8))
            } else {
                body += Array("\nendobj\n".utf8)
                try out.write(body)
            }
        }

        /// Copies `range` of a value, renumbering every `n g R` reference and
        /// giving font subset names (`/ABCDEF+Font`) a tag unique to this part
        /// (subsets in one file must have different tags).
        private func rewrite(_ bytes: Bytes, _ range: Range<Int>, into out: inout [UInt8]) throws {
            var i = range.lowerBound
            let end = range.upperBound
            // Integers seen since the last other token: (start in out, end in out, value).
            var pending: [(Int, Int, Int)] = []
            while i < end {
                let c = bytes[i]
                if Bytes.isWhitespace(c) { out.append(c); i += 1; continue }
                switch c {
                case UInt8(ascii: "%"):
                    while i < end, bytes[i] != 10, bytes[i] != 13 { out.append(bytes[i]); i += 1 }
                case UInt8(ascii: "("):
                    let stop = try Bytes.endOfLiteralString(bytes, from: i, limit: end)
                    out.append(contentsOf: bytes.slice(i..<stop)); i = stop; pending.removeAll()
                case UInt8(ascii: "<") where i + 1 < end && bytes[i + 1] == UInt8(ascii: "<"),
                     UInt8(ascii: ">") where i + 1 < end && bytes[i + 1] == UInt8(ascii: ">"):
                    out.append(c); out.append(c); i += 2; pending.removeAll()
                case UInt8(ascii: "<"):
                    var j = i + 1
                    while j < end, bytes[j] != UInt8(ascii: ">") { j += 1 }
                    guard j < end else { throw Unsupported(reason: "unterminated hex string") }
                    out.append(contentsOf: bytes.slice(i..<(j + 1))); i = j + 1; pending.removeAll()
                case UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: ")"), UInt8(ascii: ">"):
                    out.append(c); i += 1; pending.removeAll()
                case UInt8(ascii: "/"):
                    var j = i + 1
                    while j < end, !Bytes.isWhitespace(bytes[j]), !Bytes.isDelimiter(bytes[j]) { j += 1 }
                    var name = bytes.slice(i..<j)
                    if partIndex > 0, name.count >= 8, name[7] == UInt8(ascii: "+"),
                       name[1...6].allSatisfy({ $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") }) {
                        // Never "D": MuPDF takes a name starting with "DF" for
                        // a DynaLab font and leaves glyphs out.
                        let letter = UInt8((partIndex / 26) % 25)
                        name[1] = UInt8(ascii: "A") + (letter < 3 ? letter : letter + 1)
                        name[2] = UInt8(ascii: "A") + UInt8(partIndex % 26)
                    }
                    out.append(contentsOf: name); i = j; pending.removeAll()
                default:
                    var j = i
                    while j < end, !Bytes.isWhitespace(bytes[j]), !Bytes.isDelimiter(bytes[j]) { j += 1 }
                    if j == i { j += 1 } // a stray delimiter byte: copy it as is
                    let token = bytes.slice(i..<j)
                    if token == [UInt8(ascii: "R")], pending.count >= 2 {
                        let (start, _, old) = pending[pending.count - 2]
                        let (_, genEnd, _) = pending[pending.count - 1]
                        guard let new = map[old] else { throw Unsupported(reason: "reference to unknown object \(old)") }
                        out.replaceSubrange(start..<genEnd, with: Array("\(new) 0".utf8))
                        out.append(contentsOf: token)
                        pending.removeAll()
                    } else if !token.isEmpty, token.allSatisfy(Bytes.isDigit), token.count < 12 {
                        let start = out.count
                        out.append(contentsOf: token)
                        pending.append((start, out.count, Int(String(decoding: token, as: UTF8.self)) ?? -1))
                        if pending.count > 2 { pending.removeFirst() }
                    } else {
                        out.append(contentsOf: token); pending.removeAll()
                    }
                    i = j
                }
            }
        }

        /// Index just after the first `<<` in `body` (after the object header).
        private static func dictionaryStart(in body: [UInt8]) -> Int? {
            var i = 0
            while i + 1 < body.count {
                if body[i] == UInt8(ascii: "<"), body[i + 1] == UInt8(ascii: "<") { return i + 2 }
                i += 1
            }
            return nil
        }

        /// Parses `n g obj value [stream … endstream]` at the object's offset.
        static func object(_ number: Int, offsets: [Int: Int], bytes: Bytes) throws
            -> (value: Value, valueRange: Range<Int>, stream: Range<Int>?) {
            guard let offset = offsets[number] else { throw Unsupported(reason: "object \(number) missing") }
            var lexer = Lexer(bytes, at: offset)
            guard case .int(number)? = try? lexer.value(), case .int? = try? lexer.value() else {
                throw Damaged(reason: "object \(number) not at its offset")
            }
            lexer.skipWhitespace()
            guard bytes.starts(with: "obj", at: lexer.position) else { throw Damaged(reason: "object \(number) has no obj") }
            lexer.position += 3
            lexer.skipWhitespace()
            let start = lexer.position
            let value = try lexer.value()
            let valueEnd = lexer.position
            lexer.skipWhitespace()
            guard bytes.starts(with: "stream", at: lexer.position) else {
                guard bytes.starts(with: "endobj", at: lexer.position) else { throw Damaged(reason: "object \(number) has no endobj") }
                return (value, start..<valueEnd, nil)
            }
            var dataStart = lexer.position + 6
            if dataStart < bytes.count, bytes[dataStart] == 13 { dataStart += 1 }
            if dataStart < bytes.count, bytes[dataStart] == 10 { dataStart += 1 }
            guard case .dict(let dict) = value else { throw Unsupported(reason: "stream without dictionary") }
            let length: Int
            switch dict["Length"]?.value {
            case .int(let n)?: length = n
            case .ref(let r)?:
                guard case .int(let n) = try object(r, offsets: offsets, bytes: bytes).value else {
                    throw Unsupported(reason: "bad stream length")
                }
                length = n
            default: throw Unsupported(reason: "stream without length")
            }
            guard length >= 0, dataStart + length <= bytes.count else { throw Damaged(reason: "stream runs past the end") }
            var after = dataStart + length
            while after < bytes.count, Bytes.isWhitespace(bytes[after]) { after += 1 }
            guard bytes.starts(with: "endstream", at: after) else { throw Damaged(reason: "stream length is wrong") }
            return (value, start..<valueEnd, dataStart..<(dataStart + length))
        }
    }

    // MARK: Values and lexing

    indirect enum Value {
        case int(Int), real, bool, null, name(String), string, ref(Int), keyword
        case array([Value])
        case dict([String: (value: Value, range: Range<Int>)])
    }

    /// Byte access to a mapped file.
    struct Bytes {
        let base: UnsafePointer<UInt8>
        let count: Int

        init(_ data: NSData) {
            base = data.bytes.assumingMemoryBound(to: UInt8.self)
            count = data.length
        }

        subscript(_ i: Int) -> UInt8 { base[i] }

        func slice(_ r: Range<Int>) -> [UInt8] { Array(UnsafeBufferPointer(start: base + r.lowerBound, count: r.count)) }

        func starts(with text: String, at i: Int) -> Bool {
            let t = Array(text.utf8)
            guard i >= 0, i + t.count <= count else { return false }
            for k in 0..<t.count where base[i + k] != t[k] { return false }
            return true
        }

        func lastIndex(of text: String, searchingLast window: Int) -> Int? {
            let t = Array(text.utf8)
            var i = count - t.count
            let stop = max(0, count - window)
            while i >= stop {
                if starts(with: text, at: i) { return i }
                i -= 1
            }
            return nil
        }

        static func isWhitespace(_ c: UInt8) -> Bool { c == 32 || c == 10 || c == 13 || c == 9 || c == 12 || c == 0 }
        static func isDelimiter(_ c: UInt8) -> Bool {
            switch c {
            case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "["),
                 UInt8(ascii: "]"), UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "/"), UInt8(ascii: "%"): return true
            default: return false
            }
        }
        static func isDigit(_ c: UInt8) -> Bool { c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9") }

        /// Index just past the `)` closing the literal string that starts at `start`.
        static func endOfLiteralString(_ bytes: Bytes, from start: Int, limit: Int) throws -> Int {
            var depth = 0
            var i = start
            while i < limit {
                switch bytes[i] {
                case UInt8(ascii: "\\"): i += 1
                case UInt8(ascii: "("): depth += 1
                case UInt8(ascii: ")"):
                    depth -= 1
                    if depth == 0 { return i + 1 }
                default: break
                }
                i += 1
            }
            throw Unsupported(reason: "unterminated string")
        }
    }

    /// Reads PDF values (enough of the syntax for the files CoreGraphics writes).
    struct Lexer {
        let bytes: Bytes
        var position: Int

        init(_ bytes: Bytes, at position: Int) {
            self.bytes = bytes
            self.position = position
        }

        mutating func skipWhitespace() {
            while position < bytes.count {
                let c = bytes[position]
                if Bytes.isWhitespace(c) {
                    position += 1
                } else if c == UInt8(ascii: "%") {
                    while position < bytes.count, bytes[position] != 10, bytes[position] != 13 { position += 1 }
                } else {
                    return
                }
            }
        }

        mutating func value(depth: Int = 0) throws -> Value {
            guard depth < 64 else { throw Unsupported(reason: "nested too deeply") }
            skipWhitespace()
            guard position < bytes.count else { throw Unsupported(reason: "unexpected end of file") }
            let c = bytes[position]
            switch c {
            case UInt8(ascii: "<") where position + 1 < bytes.count && bytes[position + 1] == UInt8(ascii: "<"):
                position += 2
                var dict: [String: (value: Value, range: Range<Int>)] = [:]
                while true {
                    skipWhitespace()
                    guard position + 1 < bytes.count else { throw Unsupported(reason: "unterminated dictionary") }
                    if bytes[position] == UInt8(ascii: ">"), bytes[position + 1] == UInt8(ascii: ">") { position += 2; break }
                    guard case .name(let key) = try value(depth: depth + 1) else { throw Unsupported(reason: "dictionary key isn't a name") }
                    skipWhitespace()
                    let start = position
                    let v = try value(depth: depth + 1)
                    dict[key] = (v, start..<position)
                }
                return .dict(dict)
            case UInt8(ascii: "<"):
                while position < bytes.count, bytes[position] != UInt8(ascii: ">") { position += 1 }
                position += 1
                return .string
            case UInt8(ascii: "("):
                position = try Bytes.endOfLiteralString(bytes, from: position, limit: bytes.count)
                return .string
            case UInt8(ascii: "["):
                position += 1
                var items: [Value] = []
                while true {
                    skipWhitespace()
                    guard position < bytes.count else { throw Unsupported(reason: "unterminated array") }
                    if bytes[position] == UInt8(ascii: "]") { position += 1; break }
                    items.append(try value(depth: depth + 1))
                }
                return .array(items)
            case UInt8(ascii: "/"):
                var j = position + 1
                while j < bytes.count, !Bytes.isWhitespace(bytes[j]), !Bytes.isDelimiter(bytes[j]) { j += 1 }
                let name = String(decoding: bytes.slice((position + 1)..<j), as: UTF8.self)
                position = j
                return .name(name)
            default:
                var j = position
                while j < bytes.count, !Bytes.isWhitespace(bytes[j]), !Bytes.isDelimiter(bytes[j]) { j += 1 }
                guard j > position else { throw Unsupported(reason: "unexpected byte") }
                let token = bytes.slice(position..<j)
                position = j
                if token.allSatisfy(Bytes.isDigit), let n = Int(String(decoding: token, as: UTF8.self)) {
                    // `n g R` is a reference; otherwise just the integer.
                    let save = position
                    skipWhitespace()
                    var k = position
                    while k < bytes.count, Bytes.isDigit(bytes[k]) { k += 1 }
                    if k > position {
                        position = k
                        skipWhitespace()
                        if position < bytes.count, bytes[position] == UInt8(ascii: "R"),
                           position + 1 >= bytes.count || Bytes.isWhitespace(bytes[position + 1]) || Bytes.isDelimiter(bytes[position + 1]) {
                            position += 1
                            return .ref(n)
                        }
                    }
                    position = save
                    return .int(n)
                }
                switch token {
                case Array("true".utf8), Array("false".utf8): return .bool
                case Array("null".utf8): return .null
                default:
                    if token.allSatisfy({ Bytes.isDigit($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "+") }) {
                        return .real
                    }
                    return .keyword
                }
            }
        }
    }

    // MARK: Writing

    /// Buffered writes to the joined file, tracking the byte offset.
    final class Output {
        private let handle: FileHandle
        private var buffer: [UInt8] = []
        private(set) var offset = 0

        init(url: URL) throws {
            handle = try FileHandle(forWritingTo: url)
            buffer.reserveCapacity(1 << 20)
        }

        func write(_ bytes: [UInt8]) throws {
            buffer += bytes
            offset += bytes.count
            if buffer.count >= 1 << 20 { try flush() }
        }

        /// Stream data: written straight from the mapped part, without copying.
        func write(_ bytes: Bytes, _ range: Range<Int>) throws {
            try flush()
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.base + range.lowerBound),
                            count: range.count, deallocator: .none)
            try handle.write(contentsOf: data)
            offset += range.count
        }

        func flush() throws {
            guard !buffer.isEmpty else { return }
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        func close() { try? handle.close() }
    }
}
