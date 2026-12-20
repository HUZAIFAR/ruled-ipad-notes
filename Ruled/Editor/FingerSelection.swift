import PencilKit
import UIKit

/// PencilKit lets a finger select ink while the Pencil draws: holding a finger
/// on the page brings up a Select All / Insert Space menu, and tapping or
/// holding on writing selects it. A resting finger sets it off mid-sentence,
/// and its Select All locks up the app on a long note. Ruled has its own
/// selection (see `BoxSelection`), so PencilKit's is turned off.
///
/// There is no public switch. All those gestures live on one private view
/// inside the canvas, so that view is told to ignore touches. Drawing,
/// scrolling and zooming are handled by other views. If a later iOS renames
/// the view, nothing is changed and PencilKit behaves as before.
enum FingerSelection {
    static func turnOff(in canvas: PKCanvasView) {
        guard let cls = NSClassFromString("PKSelectionGestureView") else { return }
        func visit(_ view: UIView) {
            if view.isKind(of: cls) {
                view.isUserInteractionEnabled = false
            } else {
                view.subviews.forEach(visit)
            }
        }
        visit(canvas)
    }
}
