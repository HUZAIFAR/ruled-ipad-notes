import Foundation
import UIKit

/// An image placed on a page beneath PencilKit ink so you can write, draw, and
/// highlight directly over photos, screenshots, and diagrams.
struct PageImage: Codable, Identifiable, Equatable {
    static let minSide: CGFloat = 48
    static let maxWidth: CGFloat = PageLayout.pageSize.width - 16
    static let maxHeight: CGFloat = PageLayout.pageSize.height - 16

    var id = UUID()
    var pageIndex: Int
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    var fileName: String

    mutating func clampToPage() {
        if !width.isFinite { width = 240 }
        if !height.isFinite { height = 240 }
        if !x.isFinite { x = 48 }
        if !y.isFinite { y = 48 }
        width = min(max(width, Self.minSide), Self.maxWidth)
        height = min(max(height, Self.minSide), Self.maxHeight)
        x = min(max(x, 8), max(8, PageLayout.pageSize.width - width - 8))
        y = min(max(y, 8), max(8, PageLayout.pageSize.height - height - 8))
    }

    func drawInExportContext(_ ctx: CGContext, folderURL: URL) {
        let url = folderURL.appendingPathComponent(fileName)
        guard let image = UIImage(contentsOfFile: url.path) else { return }
        UIGraphicsPushContext(ctx)
        image.draw(in: CGRect(x: x, y: y, width: width, height: height))
        UIGraphicsPopContext()
    }
}
