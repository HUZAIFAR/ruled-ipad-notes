import Foundation
import UIKit
import SwiftUI

/// Pastel colors for collapsible Post-It / sticky notes.
enum StickyColor: String, Codable, CaseIterable, Identifiable {
    case yellow, pink, blue, green, purple, orange

    var id: String { rawValue }

    var label: String {
        rawValue.capitalized
    }

    var backgroundUI: UIColor {
        switch self {
        case .yellow: return UIColor(red: 1.00, green: 0.95, blue: 0.62, alpha: 1)
        case .pink:   return UIColor(red: 1.00, green: 0.80, blue: 0.87, alpha: 1)
        case .blue:   return UIColor(red: 0.74, green: 0.89, blue: 1.00, alpha: 1)
        case .green:  return UIColor(red: 0.76, green: 0.94, blue: 0.76, alpha: 1)
        case .purple: return UIColor(red: 0.88, green: 0.80, blue: 0.99, alpha: 1)
        case .orange: return UIColor(red: 1.00, green: 0.85, blue: 0.68, alpha: 1)
        }
    }

    var headerUI: UIColor {
        switch self {
        case .yellow: return UIColor(red: 0.97, green: 0.88, blue: 0.42, alpha: 1)
        case .pink:   return UIColor(red: 0.97, green: 0.67, blue: 0.78, alpha: 1)
        case .blue:   return UIColor(red: 0.56, green: 0.80, blue: 0.97, alpha: 1)
        case .green:  return UIColor(red: 0.58, green: 0.86, blue: 0.58, alpha: 1)
        case .purple: return UIColor(red: 0.78, green: 0.66, blue: 0.96, alpha: 1)
        case .orange: return UIColor(red: 0.97, green: 0.74, blue: 0.50, alpha: 1)
        }
    }

    var accentUI: UIColor {
        switch self {
        case .yellow: return UIColor(red: 0.68, green: 0.54, blue: 0.04, alpha: 1)
        case .pink:   return UIColor(red: 0.72, green: 0.22, blue: 0.40, alpha: 1)
        case .blue:   return UIColor(red: 0.14, green: 0.42, blue: 0.74, alpha: 1)
        case .green:  return UIColor(red: 0.16, green: 0.50, blue: 0.20, alpha: 1)
        case .purple: return UIColor(red: 0.42, green: 0.24, blue: 0.72, alpha: 1)
        case .orange: return UIColor(red: 0.74, green: 0.38, blue: 0.06, alpha: 1)
        }
    }

    var color: Color { Color(uiColor: headerUI) }
}

/// A collapsible Post-It note placed on a specific page of a note.
/// Coordinates (`x`, `y`, `width`, `height`) are in page-local `PageLayout`
/// points (0…744 × 0…1052), so inserting/deleting pages shifts `pageIndex`
/// cleanly and every sticky stays pinned to the right spot on its page.
struct StickyNote: Codable, Identifiable, Equatable {
    static let defaultSize = CGSize(width: 230, height: 185)
    static let minSize = CGSize(width: 140, height: 100)
    static let maxSize = CGSize(width: 560, height: 640)
    static let collapsedSize: CGFloat = 38

    var id = UUID()
    var pageIndex: Int
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat = StickyNote.defaultSize.width
    var height: CGFloat = StickyNote.defaultSize.height
    var title: String = ""
    var text: String = ""
    var color: StickyColor = .yellow
    var isCollapsed: Bool = false
    var modified: Date = Date()

    /// Clamps the note's top-left corner inside its page so it can't get lost off-screen.
    mutating func clampToPage() {
        if !width.isFinite { width = Self.defaultSize.width }
        if !height.isFinite { height = Self.defaultSize.height }
        if !x.isFinite { x = 40 }
        if !y.isFinite { y = 40 }
        width = min(max(width, Self.minSize.width), Self.maxSize.width)
        height = min(max(height, Self.minSize.height), Self.maxSize.height)
        let pill = isCollapsed ? pillSize : nil
        let w = pill?.width ?? width
        let h = pill?.height ?? height
        x = min(max(x, 8), max(8, PageLayout.pageSize.width - w - 8))
        y = min(max(y, 8), max(8, PageLayout.pageSize.height - h - 8))
    }

    /// What a collapsed note shows: its title, or else its first line.
    var preview: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTitle.isEmpty else { return trimmedTitle }
        // Only the first line matters; don't split a long note into all its lines.
        let firstLine = text.drop(while: { $0.isWhitespace || $0.isNewline }).prefix(while: { !$0.isNewline })
        return String(firstLine.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The size of the collapsed note, which is wider when it shows a preview.
    var pillSize: CGSize {
        let preview = preview
        guard !preview.isEmpty else { return CGSize(width: Self.collapsedSize, height: Self.collapsedSize) }
        let textW = (preview as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 12, weight: .semibold)]).width
        return CGSize(width: min(148, max(Self.collapsedSize + 24, textW + 42)), height: Self.collapsedSize)
    }

    /// Layout shared by the on-screen note and export, so an exported note
    /// looks like the one on screen.
    enum Layout {
        static let cornerRadius: CGFloat = 10
        static let headerHeight: CGFloat = 30
        static let borderAlpha: CGFloat = 0.28
        static let titleFont = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
        static let titleColor = UIColor(white: 0.16, alpha: 0.92)
        /// Title frame inside the header: inset from the left, with room on the
        /// right for the menu and collapse buttons.
        static func titleRect(noteWidth: CGFloat) -> CGRect {
            CGRect(x: 10, y: 2, width: max(20, noteWidth - 68), height: headerHeight - 4)
        }
        static let bodyFont = UIFont.systemFont(ofSize: 14, weight: .regular)
        static let bodyColor = UIColor(white: 0.12, alpha: 1)
        static let bodyInsets = UIEdgeInsets(top: 8, left: 8, bottom: 18, right: 8)
    }

    // MARK: Fitting the text (see PageTextBox)

    /// What the height of the body text depends on.
    struct TextFit: Equatable {
        var text: String
        var width: CGFloat
    }

    var textFit: TextFit { TextFit(text: text, width: width) }

    /// The height the open note needs to show all of its text.
    func fittingHeight() -> CGFloat {
        let insets = Layout.bodyInsets
        return OverlayText.height(of: text, font: Layout.bodyFont, width: width - insets.left - insets.right)
            + Layout.headerHeight + insets.top + insets.bottom
    }

    /// The open note's frame on its page when its text needs `fitting` points.
    func shownFrame(fitting: CGFloat) -> CGRect {
        OverlayText.grown(CGRect(x: x, y: y, width: width, height: height), toFit: fitting)
    }

    /// The open note's frame on its page as shown and exported.
    var shownFrame: CGRect { shownFrame(fitting: fittingHeight()) }

    /// Draws an expanded sticky note into a CoreGraphics context in page-local coordinates (for PDF/PNG export).
    func drawInExportContext(_ ctx: CGContext) {
        guard !isCollapsed else {
            // Draw a subtle folded-corner badge at the collapsed position so readers see there is a note.
            let s: CGFloat = 22
            let rect = CGRect(x: x, y: y, width: s, height: s)
            ctx.saveGState()
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 4)
            ctx.setFillColor(color.backgroundUI.cgColor)
            ctx.addPath(path.cgPath)
            ctx.fillPath()
            ctx.setStrokeColor(color.accentUI.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(path.cgPath)
            ctx.strokePath()
            // Horizontal tiny lines suggesting text.
            ctx.setStrokeColor(color.accentUI.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(1.2)
            for row in 0..<3 {
                let ly = rect.minY + 6 + CGFloat(row) * 4.5
                ctx.move(to: CGPoint(x: rect.minX + 4, y: ly))
                ctx.addLine(to: CGPoint(x: rect.maxX - (row == 2 ? 7 : 4), y: ly))
            }
            ctx.strokePath()
            ctx.restoreGState()
            return
        }

        let rect = shownFrame
        let headerH = Layout.headerHeight
        let corner = Layout.cornerRadius

        ctx.saveGState()
        // Shadow
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: UIColor(white: 0, alpha: 0.16).cgColor)
        let cardPath = UIBezierPath(roundedRect: rect, cornerRadius: corner)
        ctx.setFillColor(color.backgroundUI.cgColor)
        ctx.addPath(cardPath.cgPath)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        // Header strip
        ctx.saveGState()
        ctx.addPath(cardPath.cgPath)
        ctx.clip()
        ctx.setFillColor(color.headerUI.cgColor)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: headerH))
        ctx.restoreGState()

        // Border
        ctx.setStrokeColor(color.accentUI.withAlphaComponent(Layout.borderAlpha).cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(cardPath.cgPath)
        ctx.strokePath()

        // Title & body text (using UIKit string drawing in flipped context)
        UIGraphicsPushContext(ctx)
        if !title.isEmpty {
            // One line, vertically centered and truncated like the title field.
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: Layout.titleFont,
                .foregroundColor: Layout.titleColor,
                .paragraphStyle: paragraph,
            ]
            let field = Layout.titleRect(noteWidth: rect.width).offsetBy(dx: rect.minX, dy: rect.minY)
            let lineHeight = ceil(Layout.titleFont.lineHeight)
            let titleRect = CGRect(x: field.minX, y: field.midY - lineHeight / 2, width: field.width, height: lineHeight)
            (title as NSString).draw(in: titleRect, withAttributes: titleAttrs)
        }
        UIGraphicsPopContext()
        if !text.isEmpty {
            let body = CGRect(x: rect.minX, y: rect.minY + headerH,
                              width: rect.width, height: max(0, rect.height - headerH))
            OverlayText.draw(text, font: Layout.bodyFont, color: Layout.bodyColor,
                             in: body.inset(by: Layout.bodyInsets), clippedTo: body, of: ctx)
        }
        ctx.restoreGState()
    }
}

extension StickyNote {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(UUID.self, forKey: .id) ?? UUID()
        pageIndex = c.pageIndex(forKey: .pageIndex, in: decoder)
        x = c.finite(.x) ?? 40
        y = c.finite(.y) ?? 40
        width = c.finite(.width) ?? Self.defaultSize.width
        height = c.finite(.height) ?? Self.defaultSize.height
        title = c.lenient(String.self, forKey: .title) ?? ""
        text = c.lenient(String.self, forKey: .text) ?? ""
        color = c.lenient(StickyColor.self, forKey: .color) ?? .yellow
        isCollapsed = c.lenient(Bool.self, forKey: .isCollapsed) ?? false
        modified = c.lenient(Date.self, forKey: .modified) ?? Date()
    }
}

extension StickyNote: FiniteForSaving {
    func finiteForSaving() -> StickyNote {
        var copy = self
        copy.x = x.finite(or: 40)
        copy.y = y.finite(or: 40)
        copy.width = width.finite(or: Self.defaultSize.width)
        copy.height = height.finite(or: Self.defaultSize.height)
        return copy
    }
}
