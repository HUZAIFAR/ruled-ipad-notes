import Foundation
import PDFKit

/// The PDF of a merged note: the pages its source notes show, copied from
/// their PDFs in order (not drawn again, so text and annotations stay).
///
/// PDFKit keeps everything it has copied until the file is written, which for
/// long scans came to over a gigabyte. Pages of big files are therefore copied
/// a few at a time into small files, each from its source opened afresh, and
/// those are joined by `PDFChunkMerger`. Small ones are copied in one go: a
/// font or image that many pages share is then stored once, not once per piece.
struct MergedPDF {
    /// Pages next to each other in the merged PDF that come from one file.
    private struct Run {
        let source: URL
        let pages: [Int]
    }

    /// Sources up to this size together are copied in one go (it takes about
    /// four times their size in memory).
    private static let onePassLimit = 32 << 20

    private var runs: [Run] = []
    private(set) var pageCount = 0

    /// Adds the 0-based `pages` of the PDF at `source`, and returns where each
    /// one will be in the merged PDF (pages the file doesn't have are left
    /// out), or nil if the file can't be opened.
    mutating func add(_ pages: [Int], from source: URL) -> [Int: Int]? {
        guard let document = CGPDFDocument(source as CFURL), document.isUnlocked,
              document.numberOfPages > 0 else { return nil }
        let present = pages.filter { $0 >= 0 && $0 < document.numberOfPages }
        var merged: [Int: Int] = [:]
        for (offset, page) in present.enumerated() { merged[page] = pageCount + offset }
        if !present.isEmpty { runs.append(Run(source: source, pages: present)) }
        pageCount += present.count
        return merged
    }

    /// Writes the merged PDF. Leaves nothing at `destination` if it throws.
    func write(to destination: URL) throws {
        func size(_ run: Run) -> Int {
            (try? run.source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        guard runs.reduce(0, { $0 + size($1) }) > Self.onePassLimit else {
            return try autoreleasepool { try Self.copy(runs, to: destination) }
        }
        let fm = FileManager.default
        let folder = try NoteExporter.freshPartsFolder()
        defer { try? fm.removeItem(at: folder) }

        var parts: [URL] = []
        for run in runs {
            let count = CGPDFDocument(run.source as CFURL)?.numberOfPages ?? 1
            let chunk = NoteExporter.pagesPerChunk(backgroundBytesPerPage: size(run) / max(1, count))
            for start in stride(from: 0, to: run.pages.count, by: chunk) {
                let part = folder.appendingPathComponent("part-\(parts.count).pdf")
                try autoreleasepool {
                    try Self.copy([Run(source: run.source, pages: Array(run.pages[start..<min(run.pages.count, start + chunk)]))],
                                  to: part)
                }
                parts.append(part)
            }
        }
        do {
            if parts.count == 1 {
                try fm.moveItem(at: parts[0], to: destination)
            } else {
                try PDFChunkMerger.merge(parts, into: destination, expectedPageCount: pageCount)
            }
        } catch let error as PDFChunkMerger.Unsupported {
            // A page brought along something the merger doesn't read: copy
            // everything in one go, which only costs memory.
            NSLog("MergedPDF: %@; copying in one pass", error.description)
            try? fm.removeItem(at: destination)
            try Self.copy(runs, to: destination)
        }
    }

    /// Copies pages into a new PDF at `url` with PDFKit.
    private static func copy(_ runs: [Run], to url: URL) throws {
        let output = PDFDocument()
        var sources: [PDFDocument] = [] // the copies read from them until written
        for run in runs {
            guard let source = PDFDocument(url: run.source) else { throw CocoaError(.fileReadCorruptFile) }
            sources.append(source)
            for page in run.pages {
                // A page that can't be copied stays as a blank one, so the note's page map still lines up.
                output.insert((source.page(at: page)?.copy() as? PDFPage) ?? PDFPage(), at: output.pageCount)
            }
        }
        do {
            guard output.write(to: url) else { throw CocoaError(.fileWriteUnknown) }
            // On a full disk the file can come out short without an error.
            do {
                try PDFChunkMerger.check(url, expectedPageCount: output.pageCount)
            } catch let error as PDFChunkMerger.Unsupported {
                NSLog("MergedPDF: %@", error.description)
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        withExtendedLifetime(sources) {}
    }
}
