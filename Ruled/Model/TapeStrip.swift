import Foundation
import SwiftUI
import UIKit

enum TapeColor: String, Codable, CaseIterable, Identifiable {
    case amber, mint, coral, indigo, slate

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var uiColor: UIColor {
        switch self {
        case .amber:  return UIColor(red: 0.99, green: 0.78, blue: 0.24, alpha: 1)
        case .mint:   return UIColor(red: 0.36, green: 0.80, blue: 0.66, alpha: 1)
        case .coral:  return UIColor(red: 0.97, green: 0.50, blue: 0.50, alpha: 1)
        case .indigo: return UIColor(red: 0.42, green: 0.49, blue: 0.95, alpha: 1)
        case .slate:  return UIColor(red: 0.45, green: 0.50, blue: 0.56, alpha: 1)
        }
    }

    var stripeUI: UIColor {
        UIColor.white.withAlphaComponent(0.28)
    }

    var color: Color { Color(uiColor: uiColor) }
}

/// An opaque study-tape strip placed over text or formulas for active recall.
/// Tap to peel open and reveal what's underneath; tap again to cover back up.
struct TapeStrip: Codable, Identifiable, Equatable {
    var id = UUID()
    var pageIndex: Int
    var x1: CGFloat
    var y1: CGFloat
    var x2: CGFloat
    var y2: CGFloat
    var thickness: CGFloat = 28
    var color: TapeColor = .amber
    var isRevealed: Bool = false

    var length: CGFloat { hypot(x2 - x1, y2 - y1) }
    var angle: CGFloat { atan2(y2 - y1, x2 - x1) }
    var center: CGPoint { CGPoint(x: (x1 + x2) / 2, y: (y1 + y2) / 2) }

    func contains(pagePoint pt: CGPoint, padding: CGFloat = 6) -> Bool {
        let vx = x2 - x1, vy = y2 - y1
        let lenSq = vx * vx + vy * vy
        guard lenSq > 0.001 else { return hypot(pt.x - x1, pt.y - y1) <= thickness / 2 + padding }
        let t = max(0, min(1, ((pt.x - x1) * vx + (pt.y - y1) * vy) / lenSq))
        let px = x1 + t * vx, py = y1 + t * vy
        return hypot(pt.x - px, pt.y - py) <= thickness / 2 + padding
    }

    func drawInExportContext(_ ctx: CGContext) {
        guard !isRevealed else { return }
        ctx.saveGState()
        let c = center
        ctx.translateBy(x: c.x, y: c.y)
        ctx.rotate(by: angle)
        let rect = CGRect(x: -length / 2, y: -thickness / 2, width: length, height: thickness)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 4)
        ctx.setFillColor(color.uiColor.cgColor)
        ctx.addPath(path.cgPath)
        ctx.fillPath()
        ctx.restoreGState()
    }
}

extension TapeStrip {
    /// Missing or damaged fields fall back to defaults (an unknown colour
    /// becomes amber); only the two end points are required.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Far past anything that can be drawn, a damaged number would make a
        // strip too long to lay out.
        func within(_ range: ClosedRange<CGFloat>, _ value: CGFloat) -> CGFloat {
            if range.contains(value) { return value }
            decoder.noteDamage()
            return min(max(value, range.lowerBound), range.upperBound)
        }
        let reach: ClosedRange<CGFloat> = -20_000...20_000
        x1 = within(reach, try c.decode(CGFloat.self, forKey: .x1))
        y1 = within(reach, try c.decode(CGFloat.self, forKey: .y1))
        x2 = within(reach, try c.decode(CGFloat.self, forKey: .x2))
        y2 = within(reach, try c.decode(CGFloat.self, forKey: .y2))
        id = c.lenient(UUID.self, forKey: .id) ?? UUID()
        pageIndex = c.pageIndex(forKey: .pageIndex, in: decoder)
        thickness = within(2...400, c.finite(.thickness) ?? 28)
        color = c.lenient(TapeColor.self, forKey: .color) ?? .amber
        isRevealed = c.lenient(Bool.self, forKey: .isRevealed) ?? false
    }
}

extension TapeStrip: FiniteForSaving {
    func finiteForSaving() -> TapeStrip {
        var copy = self
        copy.x1 = x1.finite(or: 0)
        copy.y1 = y1.finite(or: 0)
        copy.x2 = x2.finite(or: copy.x1)
        copy.y2 = y2.finite(or: copy.y1)
        copy.thickness = thickness.finite(or: 28)
        return copy
    }
}
