import Foundation
import UIKit

/// An image placed on a page beneath PencilKit ink so you can write, draw, and
/// highlight directly over photos, screenshots, and diagrams.
struct PageImage: Codable, Identifiable, Equatable {
    static let minSide: CGFloat = 48
    private static let longEnough: CGFloat = 360
    static let maxWidth: CGFloat = PageLayout.pageSize.width - 16
    static let maxHeight: CGFloat = PageLayout.pageSize.height - 16

    var id = UUID()
    var pageIndex: Int
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    var fileName: String

    /// How far an image of this size may be scaled down: until its short side
    /// is `minSide`. A very long, thin image would then not fit the page, so
    /// it may be thinner than that as long as it is `longEnough`.
    static func minScale(width: CGFloat, height: CGFloat) -> CGFloat {
        min(minSide / min(width, height), longEnough / max(width, height))
    }

    mutating func clampToPage() {
        if !width.isFinite { width = 240 }
        if !height.isFinite { height = 240 }
        if !x.isFinite { x = 48 }
        if !y.isFinite { y = 48 }
        width = max(width, 1)
        height = max(height, 1)
        // Both sides together, so the picture is never stretched.
        let grow = max(1, Self.minScale(width: width, height: height))
        let scale = min(grow, Self.maxWidth / width, Self.maxHeight / height)
        width *= scale
        height *= scale
        x = min(max(x, 8), max(8, PageLayout.pageSize.width - width - 8))
        y = min(max(y, 8), max(8, PageLayout.pageSize.height - height - 8))
    }

    func drawInExportContext(_ ctx: CGContext, folderURL: URL) {
        guard let url = SafeFileName.url(in: folderURL, fileName),
              let image = UIImage(contentsOfFile: url.path) else { return }
        UIGraphicsPushContext(ctx)
        image.draw(in: CGRect(x: x, y: y, width: width, height: height))
        UIGraphicsPopContext()
    }
}

extension PageImage {
    /// Missing or damaged fields fall back to defaults; only the image's file
    /// name is required, since without it there is nothing to show.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fileName = try c.decode(String.self, forKey: .fileName)
        id = c.lenient(UUID.self, forKey: .id) ?? UUID()
        pageIndex = c.pageIndex(forKey: .pageIndex, in: decoder)
        x = c.finite(.x) ?? 48
        y = c.finite(.y) ?? 48
        width = c.finite(.width) ?? 240
        height = c.finite(.height) ?? 240
    }
}

extension PageImage: FiniteForSaving {
    func finiteForSaving() -> PageImage {
        var copy = self
        copy.x = x.finite(or: 48)
        copy.y = y.finite(or: 48)
        copy.width = width.finite(or: 240)
        copy.height = height.finite(or: 240)
        return copy
    }
}

/// File names stored in JSON (images, audio) are only trusted when they are a
/// single plain path component, so a damaged or hand-edited index can never
/// make the app read or play a file outside the note's own folder.
enum SafeFileName {
    static func isValid(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
            && name == (name as NSString).lastPathComponent
    }

    static func url(in folder: URL, _ name: String) -> URL? {
        isValid(name) ? folder.appendingPathComponent(name, isDirectory: false) : nil
    }
}
