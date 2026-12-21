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
        let fontSize = min(max(fontSize.finite(or: 18), 1), 200) // a damaged size can't stall the layout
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
    }

    // MARK: Fitting the text
    //
    // A box is shown, and exported, tall enough for all of its text, whatever
    // height it was given. That frame is worked out from the box each time and
    // never saved for its own sake, so opening a note changes nothing.

    /// What the height of the text depends on.
    struct TextFit: Equatable {
        var text: String
        var width: CGFloat
        var fontSize: CGFloat
        var isBold: Bool
        var isItalic: Bool
    }

    var textFit: TextFit {
        TextFit(text: text, width: width, fontSize: fontSize, isBold: isBold, isItalic: isItalic)
    }

    /// The height the box needs to show all of its text.
    func fittingHeight() -> CGFloat {
        let insets = Layout.textInsets
        return OverlayText.height(of: text, font: uiFont, width: width - insets.left - insets.right)
            + insets.top + insets.bottom
    }

    /// The box's frame on its page when its text needs `fitting` points.
    func shownFrame(fitting: CGFloat) -> CGRect {
        OverlayText.grown(CGRect(x: x, y: y, width: width, height: height), toFit: fitting)
    }

    /// The box's frame on its page as shown and exported.
    var shownFrame: CGRect { shownFrame(fitting: fittingHeight()) }

    func drawInExportContext(_ ctx: CGContext) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || background != .clear else { return }
        let rect = shownFrame
        ctx.saveGState()
        if background != .clear {
            let path = UIBezierPath(roundedRect: rect, cornerRadius: Layout.cornerRadius)
            ctx.setFillColor(background.uiColor.cgColor)
            ctx.addPath(path.cgPath)
            ctx.fillPath()
        }
        OverlayText.draw(text, font: uiFont, color: color.uiColor,
                         in: rect.inset(by: Layout.textInsets), clippedTo: rect, of: ctx)
        ctx.restoreGState()
    }
}

/// Typed text laid out the way `UITextView` lays it out on screen (TextKit 2,
/// in the same container), so exports, Live pages and thumbnails break and
/// place every line where the screen does. Each call makes its own layout, so
/// any thread may call.
enum OverlayText {
    /// UITextView's line-fragment padding (left and right of every line).
    static let linePadding: CGFloat = 5

    /// The most room a box or sticky takes on its page. Text that needs more
    /// is cut off at the bottom edge, on screen (where it scrolls while it is
    /// edited) and in exports alike.
    static var maxHeight: CGFloat { PageLayout.pageSize.height - 16 }

    /// The height of `text` wrapped to `width`, with the empty line after a
    /// final return, where the caret goes. Text longer than a page is only
    /// measured until it passes `maxHeight`.
    static func height(of text: String, font: UIFont, width: CGFloat) -> CGFloat {
        guard let last = text.last else { return 0 }
        // The empty last line has no character to take its font from.
        let text = last.isNewline ? text + " " : text
        var height: CGFloat = 0
        layOut(text, [.font: font], width: width) { fragment in
            height = fragment.layoutFragmentFrame.maxY
            return height <= maxHeight
        }
        return height.rounded(.up)
    }

    /// `frame` made tall enough for `fitting`, at most `maxHeight`. It grows
    /// down, and moves up only when it would pass the bottom of the page.
    static func grown(_ frame: CGRect, toFit fitting: CGFloat) -> CGRect {
        let height = min(fitting, maxHeight)
        guard height > frame.height else { return frame }
        let lowest = max(8, PageLayout.pageSize.height - 8 - height)
        return CGRect(x: frame.minX, y: min(frame.minY, lowest), width: frame.width, height: height)
    }

    /// Draws `text` wrapped to `rect`'s width from its top edge down.
    static func draw(_ text: String, font: UIFont, color: UIColor, in rect: CGRect,
                     clippedTo clip: CGRect, of ctx: CGContext) {
        ctx.saveGState()
        ctx.clip(to: clip)
        UIGraphicsPushContext(ctx)
        layOut(text, [.font: font, .foregroundColor: color], width: rect.width) { fragment in
            let frame = fragment.layoutFragmentFrame
            fragment.draw(at: CGPoint(x: rect.minX + frame.minX, y: rect.minY + frame.minY), in: ctx)
            return rect.minY + frame.maxY < clip.maxY
        }
        UIGraphicsPopContext()
        ctx.restoreGState()
    }

    /// Lays out `text` a paragraph at a time, top to bottom, until `visit`
    /// returns false.
    private static func layOut(_ text: String, _ attributes: [NSAttributedString.Key: Any], width: CGFloat,
                               visit: (NSTextLayoutFragment) -> Bool) {
        let content = NSTextContentStorage()
        let layout = NSTextLayoutManager()
        // A damaged width must not turn wrapping off (0 means unlimited).
        let container = NSTextContainer(size: CGSize(width: max(width, 2 * linePadding + 1), height: 0))
        container.lineFragmentPadding = linePadding
        layout.textContainer = container
        if #available(iOS 26.0, *) {
            // As UITextView has it: right-to-left paragraphs start at the right.
            layout.resolvesNaturalAlignmentWithBaseWritingDirection = true
        }
        content.addTextLayoutManager(layout)
        content.attributedString = NSAttributedString(string: text, attributes: attributes)
        layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout, .ensuresExtraLineFragment],
                                            using: visit)
    }
}

extension PageTextBox {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(UUID.self, forKey: .id) ?? UUID()
        pageIndex = c.pageIndex(forKey: .pageIndex, in: decoder)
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

extension KeyedDecodingContainer {
    /// The page an item is on. A damaged number that no note's pages reach
    /// puts the item on the first page, where it can be found: exports and
    /// Live make every page up to the last item's.
    func pageIndex(forKey key: Key, in decoder: Decoder) -> Int {
        guard let page = lenient(Int.self, forKey: key) else { return 0 }
        guard (0..<PageLayout.maxPages).contains(page) else {
            decoder.noteDamage()
            return 0
        }
        return page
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
