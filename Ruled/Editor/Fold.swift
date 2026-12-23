import SwiftUI

/// Where the fold of an iPhone Duo runs down a view while the phone is partly
/// open. Nothing to tap should sit on it. Nil on everything else, when the
/// phone is fully open or closed, and when the fold runs across the view:
/// Ruled's bars are along the top and bottom then, clear of it.
struct FoldReader: ViewModifier {
    /// Where it is across the view, in the view's own coordinates, with the
    /// room to leave on both sides. Its y and height mean nothing.
    @Binding var fold: CGRect?

    func body(content: Content) -> some View {
        content.background {
            if #available(iOS 27.1, *) {
                GeometryReader { geo in
                    // Only where it is across the view: in a scrolling view its
                    // y changes with every frame.
                    let now = geo.reservedRegions(kind: .division).map(\.frame).first { region in
                        region.height > region.width && region.minX > 0 && region.maxX < geo.size.width
                    }.map { CGRect(x: $0.minX, y: 0, width: $0.width, height: 1) }
                    Color.clear
                        .onAppear { fold = now }
                        .onChange(of: now) { _, now in withAnimation(.easeInOut(duration: 0.2)) { fold = now } }
                }
            }
        }
    }
}

extension View {
    func readsFold(into fold: Binding<CGRect?>) -> some View { modifier(FoldReader(fold: fold)) }
}

enum FoldLayout {
    /// The same number of columns on each side of the fold, for a grid with
    /// `padding` at its edges, so that no card lies across it.
    static func columns(beside fold: CGRect, padding: CGFloat, minimum: CGFloat, maximum: CGFloat,
                        spacing: CGFloat) -> [GridItem] {
        let side = max(minimum, fold.minX - padding)
        let count = max(1, Int((side + spacing) / (minimum + spacing)))
        let width = min(maximum, (side - spacing * CGFloat(count - 1)) / CGFloat(count))
        let used = width * CGFloat(count) + spacing * CGFloat(count - 1)
        var columns = Array(repeating: GridItem(.fixed(width), spacing: spacing, alignment: .top), count: count * 2)
        columns[count - 1].spacing = fold.maxX - padding - used
        return columns
    }
}
