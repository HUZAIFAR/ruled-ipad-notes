import Foundation
import UIKit

enum TextBoxBackground: String, Codable, CaseIterable, Identifiable {
    case clear, white, cream, yellow, blue, pink

    var id: String { rawValue }
    var label: String { self == .clear ? "Transparent" : rawValue.capitalized }

    var uiColor: UIColor {
        switch self {
        case .clear:  return .clear
        case .white:  return UIColor.white.withAlphaComponent(0.95)
        case .cream:  return UIColor(red: 0.99, green: 0.97, blue: 0.90, alpha: 0.95)
        case .yellow: return UIColor(red: 1.00, green: 0.96, blue: 0.68, alpha: 0.95)
        case .blue:   return UIColor(red: 0.84, green: 0.93, blue: 1.00, alpha: 0.95)
        case .pink:   return UIColor(red: 1.00, green: 0.87, blue: 0.92, alpha: 0.95)
        }
    }
}

enum TextBoxColor: String, Codable, CaseIterable, Identifiable {
    case black, blue, red, green, orange, purple

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var uiColor: UIColor {
        switch self {
        case .black:  return UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1)
        case .blue:   return UIColor(red: 0.12, green: 0.37, blue: 0.86, alpha: 1)
        case .red:    return UIColor(red: 0.85, green: 0.17, blue: 0.19, alpha: 1)
        case .green:  return UIColor(red: 0.11, green: 0.58, blue: 0.33, alpha: 1)
        case .orange: return UIColor(red: 0.90, green: 0.45, blue: 0.06, alpha: 1)
        case .purple: return UIColor(red: 0.46, green: 0.22, blue: 0.78, alpha: 1)
        }
    }
}

/// A typed text box placed anywhere on a page in page-local `PageLayout` points.
struct PageTextBox: Codable, Identifiable, Equatable {
    static let defaultSize = CGSize(width: 260, height: 84)
    static let minSize = CGSize(width: 100, height: 42)
    static let maxSize = CGSize(width: 680, height: 900)

    var id = UUID()
    var pageIndex: Int
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat = PageTextBox.defaultSize.width
    var height: CGFloat = PageTextBox.defaultSize.height
    var text: String = ""
    var fontSize: CGFloat = 18
    var isBold: Bool = false
    var isItalic: Bool = false
    var color: TextBoxColor = .black
    var background: TextBoxBackground = .clear

    var uiFont: UIFont {
        let base = UIFont.systemFont(ofSize: fontSize, weight: isBold ? .bold : .regular)
        if isItalic, let descriptor = base.fontDescriptor.withSymbolicTraits(isBold ? [.traitBold, .traitItalic] : [.traitItalic]) {
            return UIFont(descriptor: descriptor, size: fontSize)
        }
        return base
    }

    mutating func clampToPage() {
        if !width.isFinite { width = Self.defaultSize.width }
        if !height.isFinite { height = Self.defaultSize.height }
        if !x.isFinite { x = 48 }
        if !y.isFinite { y = 48 }
        if !fontSize.isFinite { fontSize = 18 }
        width = min(max(width, Self.minSize.width), Self.maxSize.width)
        height = min(max(height, Self.minSize.height), Self.maxSize.height)
        x = min(max(x, 8), max(8, PageLayout.pageSize.width - width - 8))
        y = min(max(y, 8), max(8, PageLayout.pageSize.height - height - 8))
        fontSize = min(max(fontSize, 10), 64)
    }

    /// Layout shared by the on-screen text view and export, so a box wraps
    /// and places its text the same way in both.
    enum Layout {
        static let cornerRadius: CGFloat = 6
        static let textInsets = UIEdgeInsets(top: 6, left: 6, bottom: 14, right: 6)
        /// UITextView's line-fragment padding (left and right of every line).
        static let linePadding: CGFloat = 5

        /// Where the text is laid out inside a box occupying `rect`.
        static func textRect(in rect: CGRect) -> CGRect {
            rect.inset(by: textInsets).insetBy(dx: linePadding, dy: 0)
        }
    }

    func drawInExportContext(_ ctx: CGContext) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || background != .clear else { return }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        ctx.saveGState()
        if background != .clear {
            let path = UIBezierPath(roundedRect: rect, cornerRadius: Layout.cornerRadius)
            ctx.setFillColor(background.uiColor.cgColor)
            ctx.addPath(path.cgPath)
            ctx.fillPath()
        }
        UIGraphicsPushContext(ctx)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: uiFont,
            .foregroundColor: color.uiColor,
        ]
        (text as NSString).draw(in: Layout.textRect(in: rect), withAttributes: attrs)
        UIGraphicsPopContext()
        ctx.restoreGState()
    }
}

extension PageTextBox {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(UUID.self, forKey: .id) ?? UUID()
        pageIndex = c.lenient(Int.self, forKey: .pageIndex) ?? 0
        x = c.finite(.x) ?? 48
        y = c.finite(.y) ?? 48
        width = c.finite(.width) ?? Self.defaultSize.width
        height = c.finite(.height) ?? Self.defaultSize.height
        text = c.lenient(String.self, forKey: .text) ?? ""
        fontSize = c.finite(.fontSize) ?? 18
        isBold = c.lenient(Bool.self, forKey: .isBold) ?? false
        isItalic = c.lenient(Bool.self, forKey: .isItalic) ?? false
        color = c.lenient(TextBoxColor.self, forKey: .color) ?? .black
        background = c.lenient(TextBoxBackground.self, forKey: .background) ?? .clear
    }
}

extension PageTextBox: FiniteForSaving {
    func finiteForSaving() -> PageTextBox {
        var copy = self
        copy.x = x.finite(or: 48)
        copy.y = y.finite(or: 48)
        copy.width = width.finite(or: Self.defaultSize.width)
        copy.height = height.finite(or: Self.defaultSize.height)
        copy.fontSize = fontSize.finite(or: 18)
        return copy
    }
}
