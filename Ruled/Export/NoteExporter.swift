import PencilKit
import UIKit

/// Turns a note into a multi-page PDF or one PNG per page.
/// Pages are rendered one at a time so even a 500-page note stays light on memory.
enum NoteExporter {
    /// A4 width in PDF points; the page height follows the note's A4 proportions.
    static let pdfPageWidth: CGFloat = 595.28
    static let inkScale: CGFloat = 3 // ~270 dpi ink in the PDF
    static let pngScale: CGFloat = 2 // 1488 × 2104 px per page

    /// Every page up to the last one with ink (blank pages in between are kept;
    /// the spare blank page at the end is dropped). Always at least one page.
    static func exportPageCount(for drawing: PKDrawing, pageCount: Int) -> Int {
        var lastInk = -1
        for stroke in drawing.strokes {
            lastInk = max(lastInk, PageLayout.pageIndex(atY: stroke.renderBounds.maxY))
        }
        return min(PageLayout.maxPages, max(1, lastInk + 1))
    }

    static func makePDF(drawing: PKDrawing, title: String, pageCount: Int,
                        progress: (Double) -> Void) throws -> URL {
        let count = exportPageCount(for: drawing, pageCount: pageCount)
        let inked = inkedPages(drawing)
        let scale = pdfPageWidth / PageLayout.pageSize.width
        let pdfSize = CGSize(width: pdfPageWidth, height: PageLayout.pageSize.height * scale)
        let url = try exportFolder().appendingPathComponent(fileName(title) + ".pdf")

        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: title,
            kCGPDFContextCreator as String: "Ruled",
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pdfSize), format: format)
        try renderer.writePDF(to: url) { ctx in
            for index in 0..<count {
                autoreleasepool {
                    ctx.beginPage()
                    let cg = ctx.cgContext
                    cg.saveGState()
                    cg.scaleBy(x: scale, y: scale)
                    drawPage(index, of: drawing, inked: inked, in: cg, inkScale: inkScale)
                    cg.restoreGState()
                }
                progress(Double(index + 1) / Double(count))
            }
        }
        return url
    }

    static func makePNGs(drawing: PKDrawing, title: String, pageCount: Int,
                         progress: (Double) -> Void) throws -> [URL] {
        let count = exportPageCount(for: drawing, pageCount: pageCount)
        let inked = inkedPages(drawing)
        let folder = try exportFolder()
        let format = UIGraphicsImageRendererFormat()
        format.scale = pngScale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: PageLayout.pageSize, format: format)
        let base = fileName(title)
        var urls: [URL] = []
        for index in 0..<count {
            try autoreleasepool {
                let data = renderer.pngData { ctx in
                    drawPage(index, of: drawing, inked: inked, in: ctx.cgContext, inkScale: pngScale)
                }
                let name = count == 1 ? base : "\(base) - Page \(index + 1)"
                let url = folder.appendingPathComponent(name + ".png")
                try data.write(to: url, options: .atomic)
                urls.append(url)
            }
            progress(Double(index + 1) / Double(count))
        }
        return urls
    }

    /// Paper first, then the page's ink, in page-local coordinates.
    private static func drawPage(_ index: Int, of drawing: PKDrawing, inked: Set<Int>,
                                 in ctx: CGContext, inkScale: CGFloat) {
        PaperRenderer.drawPaper(in: ctx)
        guard inked.contains(index) else { return }
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: PageLayout.pageRect(index), scale: inkScale)
        }
        ink?.draw(in: CGRect(origin: .zero, size: PageLayout.pageSize))
    }

    /// Pages touched by at least one stroke, so blank pages skip ink rendering.
    private static func inkedPages(_ drawing: PKDrawing) -> Set<Int> {
        var pages = Set<Int>()
        for stroke in drawing.strokes {
            let b = stroke.renderBounds
            let first = PageLayout.pageIndex(atY: b.minY)
            let last = PageLayout.pageIndex(atY: b.maxY)
            guard first <= last else { continue }
            for p in first...min(last, PageLayout.maxPages - 1) { pages.insert(p) }
        }
        return pages
    }

    /// A fresh temp folder per export; older exports are cleared out.
    private static func exportFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func fileName(_ title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = title.components(separatedBy: illegal).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Note" : cleaned
    }
}
