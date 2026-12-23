import SwiftUI

/// Where an iPhone Duo's fold runs down a view, in the view's own
/// coordinates, with the room to leave on both sides.
struct Fold: Equatable {
    var minX, maxX, viewWidth: CGFloat
    var width: CGFloat { maxX - minX }
}

/// Reads where the fold of an iPhone Duo runs down a view while the phone is
/// partly open. Nothing to tap should sit on it. Nil on everything else, when
/// the phone is fully open or closed, and when the fold runs across the view:
/// Ruled's bars are along the top and bottom then, clear of it.
///
/// For views as wide as the screen gives them. One laid out by what is read
/// here, such as a grid, would move the fold it is measured by.
struct FoldReader: ViewModifier {
    @Binding var fold: Fold?

    func body(content: Content) -> some View {
        content.background {
            if #available(iOS 27.1, *) {
                GeometryReader { geo in
                    let now = geo.reservedRegions(kind: .division).map(\.frame).first { region in
                        region.height > region.width && region.minX > 0 && region.maxX < geo.size.width
                    }.map { Fold(minX: $0.minX, maxX: $0.maxX, viewWidth: geo.size.width) }
                    Color.clear
                        .onAppear { fold = now }
                        .onChange(of: now) { _, now in withAnimation(.easeInOut(duration: 0.2)) { fold = now } }
                }
            }
        }
    }
}

extension View {
    func readsFold(into fold: Binding<Fold?>) -> some View { modifier(FoldReader(fold: fold)) }
}

enum FoldLayout {
    /// The same number of columns on each side of the fold, for a grid with
    /// `padding` at its edges, so that no card lies across it. Nil if a side
    /// is too narrow for one.
    static func columns(beside fold: Fold, padding: CGFloat, minimum: CGFloat, maximum: CGFloat,
                        spacing: CGFloat) -> [GridItem]? {
        // The system's bar down one edge can make the sides unequal.
        let side = min(fold.minX, fold.viewWidth - fold.maxX) - padding
        guard side >= minimum else { return nil }
        let count = max(1, Int((side + spacing) / (minimum + spacing)))
        let width = min(maximum, (side - spacing * CGFloat(count - 1)) / CGFloat(count))
        let used = width * CGFloat(count) + spacing * CGFloat(count - 1)
        var columns = Array(repeating: GridItem(.fixed(width), spacing: spacing, alignment: .top), count: count * 2)
        columns[count - 1].spacing = fold.maxX - padding - used
        return columns
    }
}
