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

    func drawInExportContext(_ ctx: CGContext) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || background != .clear else { return }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        ctx.saveGState()
        if background != .clear {
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 6)
            ctx.setFillColor(background.uiColor.cgColor)
            ctx.addPath(path.cgPath)
            ctx.fillPath()
        }
        UIGraphicsPushContext(ctx)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: uiFont,
            .foregroundColor: color.uiColor,
        ]
        (text as NSString).draw(in: rect.insetBy(dx: 8, dy: 6), withAttributes: attrs)
        UIGraphicsPopContext()
        ctx.restoreGState()
    }
}

extension PageTextBox {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        pageIndex = try c.decodeIfPresent(Int.self, forKey: .pageIndex) ?? 0
        x = try c.decodeIfPresent(CGFloat.self, forKey: .x) ?? 48
        y = try c.decodeIfPresent(CGFloat.self, forKey: .y) ?? 48
        width = try c.decodeIfPresent(CGFloat.self, forKey: .width) ?? Self.defaultSize.width
        height = try c.decodeIfPresent(CGFloat.self, forKey: .height) ?? Self.defaultSize.height
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        fontSize = try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? 18
        isBold = try c.decodeIfPresent(Bool.self, forKey: .isBold) ?? false
        isItalic = try c.decodeIfPresent(Bool.self, forKey: .isItalic) ?? false
        color = (try? c.decodeIfPresent(TextBoxColor.self, forKey: .color)) ?? .black
        background = (try? c.decodeIfPresent(TextBoxBackground.self, forKey: .background)) ?? .clear
    }
}
