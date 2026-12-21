import UIKit

/// Keeps text in zoomed overlay items (text boxes, sticky notes) sharp.
///
/// Those views are scaled with a transform, so at 2× zoom their text would be
/// drawn at screen resolution and magnified (blurry). Once the zoom settles the
/// overlay raises the backing-store scale of the on-screen items, capped so a
/// single item never needs more than `maxPixels` of bitmap, and drops it back to
/// the screen scale when the item scrolls away.
enum OverlayRaster {
    static let maxPixels: CGFloat = 4_000_000
    static let maxZoomFactor: CGFloat = 2.5

    static func scale(zoom: CGFloat, screenScale: CGFloat, size: CGSize) -> CGFloat {
        let wanted = screenScale * min(max(zoom, 1), maxZoomFactor)
        let area = max(size.width * size.height, 1)
        let affordable = (maxPixels / area).squareRoot()
        return max(screenScale, min(wanted, affordable))
    }

    /// Applies `scale` to `view`, all its subviews and any standalone sublayers
    /// (shape layers drawn for borders and grips).
    static func apply(_ scale: CGFloat, to view: UIView) {
        if abs(view.contentScaleFactor - scale) > 0.001 { view.contentScaleFactor = scale }
        let viewLayers = Set(view.subviews.map { ObjectIdentifier($0.layer) })
        for layer in view.layer.sublayers ?? [] where !viewLayers.contains(ObjectIdentifier(layer)) {
            if abs(layer.contentsScale - scale) > 0.001 { layer.contentsScale = scale }
        }
        for sub in view.subviews { apply(scale, to: sub) }
    }
}

/// Re-applies raster scales once scrolling/zooming has been quiet for a moment.
final class OverlayRasterScheduler {
    private var work: DispatchWorkItem?
    private var settledZoom: CGFloat = -1
    private let apply: () -> Void

    init(apply: @escaping () -> Void) {
        self.apply = apply
    }

    /// Call from every layout pass; cheap when nothing relevant changed.
    func layoutDidRun(zoom: CGFloat, visibilityChanged: Bool) {
        guard visibilityChanged || abs(zoom - settledZoom) > 0.0001 else { return }
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.work = nil
            self.settledZoom = zoom
            self.apply()
        }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Forces the next layout pass to schedule an update (e.g. new views).
    func invalidate() {
        settledZoom = -1
    }
}

/// Remembers the height each item's text needs, so scrolling and dragging
/// never lay text out again. `Fit` is what that height depends on.
struct FittingHeights<Fit: Equatable> {
    private var known: [UUID: (fit: Fit, height: CGFloat)] = [:]

    mutating func height(of id: UUID, for fit: Fit, measure: () -> CGFloat) -> CGFloat {
        if let entry = known[id], entry.fit == fit { return entry.height }
        let height = measure()
        known[id] = (fit, height)
        return height
    }

    mutating func forget(_ id: UUID) {
        known[id] = nil
    }
}

/// Reports typing for saving after a short pause rather than on every
/// keystroke (each save writes every item and nudges Live), and every few
/// seconds while there is no pause, so a kill never costs more than that.
final class TypingSaver {
    private let pause: TimeInterval
    private let longestWait: TimeInterval = 4
    private let save: () -> Void
    private var work: DispatchWorkItem?
    /// When the oldest keystroke not reported yet was typed.
    private var waitingSince: CFTimeInterval = 0

    init(pause: TimeInterval, save: @escaping () -> Void) {
        self.pause = pause
        self.save = save
    }

    func typed() {
        let now = CACurrentMediaTime()
        if work == nil { waitingSince = now }
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        work = item
        let delay = min(pause, max(0, waitingSince + longestWait - now))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Reports typing still waiting right away.
    func flush() {
        guard work != nil else { return }
        cancel()  // first: saving may call back in here
        save()
    }

    /// Forgets typing still waiting, when something else saves it.
    func cancel() {
        work?.cancel()
        work = nil
    }
}

/// What ⌘Z and the undo gestures act on while a box or sticky is edited: the
/// text view's own typing first, then the note's steps.
///
/// Keystrokes stay off the note's undo manager, where they would outlive the
/// editing session and later rewrite a text view the model no longer matches;
/// the overlay reports the session as one step instead. Once that step is on
/// the note's stack the overlay calls `forgetTyping()`, so the same typing is
/// never undone twice and the next ⌘Z takes back the note's latest step.
final class EditingUndoManager: UndoManager {
    /// Where the text view registers its typing.
    fileprivate weak var typing: UndoManager?
    /// The note's undo manager.
    var note: () -> UndoManager? = { nil }

    fileprivate func forgetTyping() {
        removeAllActions()
        typing?.removeAllActions()
    }

    override var canUndo: Bool {
        super.canUndo || typing?.canUndo == true || note()?.canUndo == true
    }

    override var canRedo: Bool {
        super.canRedo || typing?.canRedo == true || note()?.canRedo == true
    }

    override func undo() {
        if super.canUndo {
            super.undo()
        } else if let typing, typing.canUndo {
            typing.undo()
        } else {
            note()?.undo()
        }
    }

    override func redo() {
        if super.canRedo {
            super.redo()
        } else if let typing, typing.canRedo {
            typing.redo()
        } else {
            note()?.redo()
        }
    }
}

/// The title field of a sticky.
final class OverlayTextField: UITextField {
    let editingUndo = EditingUndoManager()
    override var undoManager: UndoManager? {
        editingUndo.typing = super.undoManager
        return editingUndo
    }

    func forgetTyping() {
        editingUndo.typing = super.undoManager  // nothing may have asked for it yet
        editingUndo.forgetTyping()
    }
}

extension Array where Element: Identifiable {
    /// With `id` last: items are drawn, saved and exported in array order, so
    /// the last one is on top.
    func raising(_ id: Element.ID) -> [Element] {
        filter { $0.id != id } + filter { $0.id == id }
    }
}

/// Actions that move or resize an item in steps, for VoiceOver and Switch
/// Control, where it can't be dragged. Distances are in screen points.
enum OverlayAccessibility {
    private static let step: CGFloat = 40

    static func moves(_ move: @escaping (CGPoint) -> Void) -> [UIAccessibilityCustomAction] {
        actions([("Move Up", 0, -step), ("Move Down", 0, step), ("Move Left", -step, 0), ("Move Right", step, 0)], move)
    }

    static func resizes(_ resize: @escaping (CGPoint) -> Void) -> [UIAccessibilityCustomAction] {
        actions([("Make Wider", step, 0), ("Make Narrower", -step, 0), ("Make Taller", 0, step), ("Make Shorter", 0, -step)], resize)
    }

    /// For images, which keep their shape.
    static func scales(_ resize: @escaping (CGPoint) -> Void) -> [UIAccessibilityCustomAction] {
        actions([("Make Larger", step, step), ("Make Smaller", -step, -step)], resize)
    }

    static func action(_ name: String, _ perform: @escaping () -> Void) -> UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: name) { _ in
            perform()
            return true
        }
    }

    private static func actions(_ steps: [(name: String, dx: CGFloat, dy: CGFloat)],
                                _ perform: @escaping (CGPoint) -> Void) -> [UIAccessibilityCustomAction] {
        steps.map { step in action(step.name) { perform(CGPoint(x: step.dx, y: step.dy)) } }
    }
}

/// The text view of a text box or sticky, which is made as tall as its text.
/// While typing, UITextView scrolls to the caret before the box has grown;
/// this scrolls it back, so the text sits where exports draw it. Only text
/// longer than a page scrolls, while it is edited.
final class OverlayTextView: UITextView {
    let editingUndo = EditingUndoManager()
    override var undoManager: UndoManager? {
        editingUndo.typing = super.undoManager
        return editingUndo
    }

    func forgetTyping() {
        editingUndo.typing = super.undoManager  // nothing may have asked for it yet
        editingUndo.forgetTyping()
    }

    /// A box that isn't being edited takes no touches (they go to the canvas),
    /// so VoiceOver's double tap has to start editing itself.
    override func accessibilityActivate() -> Bool {
        isFirstResponder ? super.accessibilityActivate() : becomeFirstResponder()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if contentOffset.y != 0, contentSize.height <= bounds.height + 0.5 { contentOffset.y = 0 }
    }
}

/// Scrolls the canvas so the text box or sticky note being edited isn't
/// hidden behind the on-screen keyboard. Works purely through the canvas's
/// content offset (the canvas has no bottom inset to grow), going past the
/// normal scroll limit only as far as needed and settling back when the
/// keyboard goes away.
enum OverlayKeyboard {
    /// Latest docked keyboard frame in screen coordinates (`.zero` when hidden,
    /// floating, undocked or a hardware keyboard's small bar off the bottom).
    private(set) static var frameInScreen: CGRect = .zero
    private static var observers: [NSObjectProtocol] = []

    /// Starts tracking keyboard frames (idempotent).
    static func startTracking() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification,
                                        object: nil, queue: .main) { note in
            frameInScreen = dockedFrame(from: note)
        })
        observers.append(nc.addObserver(forName: UIResponder.keyboardWillHideNotification,
                                        object: nil, queue: .main) { _ in
            frameInScreen = .zero
        })
    }

    private static func dockedFrame(from note: Notification) -> CGRect {
        guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
              let screen = (note.object as? UIScreen) ?? activeScreen() else { return .zero }
        // A floating/undocked keyboard doesn't reach the bottom edge; nothing to avoid.
        guard frame.height > 0, frame.maxY >= screen.bounds.maxY - 1 else { return .zero }
        return frame
    }

    private static func activeScreen() -> UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen }
            .first
    }

    /// Height of `overlay`'s area covered by the keyboard.
    static func obstruction(in overlay: UIView) -> CGFloat {
        guard frameInScreen.height > 0, let screen = overlay.window?.screen else { return 0 }
        let local = overlay.convert(frameInScreen, from: screen.coordinateSpace)
        return max(0, overlay.bounds.maxY - max(local.minY, overlay.bounds.minY))
    }

    /// Scrolls `canvas` so `rect` (in `overlay` coordinates, which share the
    /// canvas's frame) sits above the keyboard with a small margin.
    static func reveal(_ rect: CGRect, in overlay: UIView, canvas: UIScrollView, margin: CGFloat = 24) {
        let covered = obstruction(in: overlay)
        guard covered > 0, rect.height.isFinite, rect.width.isFinite else { return }
        let visibleBottom = overlay.bounds.maxY - covered
        var delta = rect.maxY + margin - visibleBottom
        guard delta > 1 else { return }
        delta = min(delta, max(0, rect.minY - margin))  // never push the top out of view
        guard delta > 1 else { return }
        let maxNormal = max(0, canvas.contentSize.height - canvas.bounds.height + canvas.adjustedContentInset.bottom)
        let target = min(canvas.contentOffset.y + delta, maxNormal + covered)
        canvas.setContentOffset(CGPoint(x: canvas.contentOffset.x, y: target), animated: true)
    }

    /// After the keyboard hides, return from any overscroll `reveal` needed.
    static func settle(_ canvas: UIScrollView) {
        let maxNormal = max(0, canvas.contentSize.height - canvas.bounds.height + canvas.adjustedContentInset.bottom)
        guard canvas.contentOffset.y > maxNormal + 0.5 else { return }
        canvas.setContentOffset(CGPoint(x: canvas.contentOffset.x, y: maxNormal), animated: true)
    }
}
