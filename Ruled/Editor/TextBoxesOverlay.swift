import PencilKit
import UIKit

/// Passthrough overlay managing typed text boxes locked to page coordinates.
///
/// Only the box being edited takes touches directly. Every other box is
/// transparent to hit-testing, so Apple Pencil ink and finger scrolling go to
/// the canvas underneath; a tap recognizer on the canvas activates a box
/// (finger always, Pencil only when no inking tool is selected). With Draw
/// with Finger on, a finger tap on a box opens it rather than leaving a dot
/// of ink: drawing waits for that tap to fail, which it does as soon as the
/// finger moves.
final class TextBoxesOverlay: UIView, UIGestureRecognizerDelegate {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    private(set) var boxes: [PageTextBox] = []
    private var views: [UUID: TextBoxView] = [:]
    private var activeID: UUID?

    var areHidden = false {
        didSet {
            guard areHidden != oldValue else { return }
            isHidden = areHidden
            if areHidden {
                dismissEditing()
            } else {
                layoutBoxes()  // positions weren't updated while hidden
            }
        }
    }

    var onChange: (([PageTextBox], _ ended: Bool) -> Void)?

    /// Asks whether a canvas point (content coordinates at zoom 1) is under
    /// study tape that is still covering. Text there can't be tapped or
    /// edited until the tape is peeled; the tap goes to the tape instead.
    var isCoveredByTape: ((CGPoint) -> Bool)?

    /// Called once per finished user action with the boxes before and after it
    /// and an Undo menu name, so the host can register undo. Everything done to
    /// a box while it is open for editing (typing, style, move, resize) is one
    /// step, reported when editing ends or the keyboard goes away ("Add Text
    /// Box" for a new box, else "Edit Text Box"); deleting a box is a step of
    /// its own ("Delete Text Box"). `onChange` still reports every change for
    /// saving; this is never called while `setBoxes` applies host state.
    var onUndoableChange: ((_ before: [PageTextBox], _ after: [PageTextBox], _ actionName: String) -> Void)?

    /// Boxes when the current editing session began, and its Undo name.
    private var session: (before: [PageTextBox], actionName: String)?

    private func beginSession(before: [PageTextBox], actionName: String) {
        guard !isApplyingExternalState, session == nil else { return }
        session = (before, actionName)
    }

    /// Reports everything done in the current editing session so far as one
    /// undo step right now (editing continues in a new session), and flushes
    /// the debounced save. The host should call this before undo/redo or any
    /// change it registers itself, so each step's "before" is the previous
    /// step's "after"; otherwise an undo during editing discards the session.
    func commitPendingUndoStep() {
        flushPendingChanges()
        if let id = activeID { views[id]?.forgetTypingUndo() }
        guard let current = session else { return }
        session = activeID == nil ? nil : (boxes, "Edit Text Box")
        guard current.before != boxes else { return }
        onUndoableChange?(current.before, boxes, current.actionName)
    }

    /// Without the boxes that have nothing in them, which aren't kept.
    private static func kept(_ boxes: [PageTextBox]) -> [PageTextBox] {
        boxes.filter { !isBlank($0) }
    }

    private func endSession() {
        guard let current = session else { return }
        session = nil
        flushPendingChanges()
        // A step that only adds or removes an empty box would undo nothing.
        let before = Self.kept(current.before)
        guard before != Self.kept(boxes) else { return }
        onUndoableChange?(before, boxes, current.actionName)
    }

    /// True while the overlay itself ends editing (dismissing or deleting a
    /// box), which reports the session its own way.
    private var isEndingEditing = false

    /// The keyboard went away while the box stays open (its own hide key, or
    /// another field took over): what was typed becomes an undo step now, so
    /// it is on the stack whatever happens next. A box with nothing in it is
    /// left to `dismissEditing`, which removes it without a step.
    private func textEditingEnded() {
        guard let id = activeID, let box = boxes.first(where: { $0.id == id }), !Self.isBlank(box) else {
            flushPendingChanges()
            return
        }
        commitPendingUndoStep()
    }

    /// A box with no text and no background: invisible, so it isn't kept.
    private static func isBlank(_ box: PageTextBox) -> Bool {
        box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && box.background == .clear
    }

    /// Name of the canvas tap that activates/dismisses boxes, so other canvas
    /// gestures (tape peeling) can wait for it to fail.
    static let tapGestureName = "ruled.textBoxes.tap"
    private let boxTap = SingleTouchTap()
    private var tapTouchType: UITouch.TouchType = .direct
    /// The tap's touch is a finger that came down on a box it could open.
    private var fingerTapOnBox = false

    init(host: CanvasViewController) {
        self.host = host
        super.init(frame: .zero)
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        OverlayKeyboard.startTracking()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                       name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                       name: UIResponder.keyboardWillHideNotification, object: nil)
        for name in [UITextView.textDidBeginEditingNotification, UITextField.textDidBeginEditingNotification] {
            nc.addObserver(self, selector: #selector(textEditingBegan(_:)), name: name, object: nil)
        }
    }

    /// Typing started somewhere else (a sticky, the title, a search field):
    /// the open box closes, or its toolbar would stay over the page.
    @objc private func textEditingBegan(_ note: Notification) {
        guard let field = note.object as? UIView, let window, field.window === window,
              let id = activeID, let view = views[id], !field.isDescendant(of: view) else { return }
        dismissEditing()
    }

    // MARK: Keyboard avoidance

    @objc private func keyboardWillChange(_ note: Notification) {
        // OverlayKeyboard's own observer was registered first, so its frame is current.
        DispatchQueue.main.async { [weak self] in self?.revealEditingBox() }
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        guard window != nil else { return }
        OverlayKeyboard.settle(canvasView)  // no-op unless we scrolled past the end
    }

    /// Scrolls the canvas so the box being edited (or, for a tall box, the
    /// line with the caret) isn't under the keyboard.
    private func revealEditingBox() {
        guard window != nil, let id = activeID, let view = views[id], view.isEditingText else { return }
        let covered = OverlayKeyboard.obstruction(in: self)
        guard covered > 0 else { return }
        let available = bounds.height - covered - 48
        let target = view.frame.height <= available ? view.frame : view.caretRect(in: self)
        OverlayKeyboard.reveal(target, in: self, canvas: canvasView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(on canvas: PKCanvasView) {
        boxTap.addTarget(self, action: #selector(handleCanvasTap(_:)))
        boxTap.name = Self.tapGestureName
        boxTap.cancelsTouchesInView = false
        boxTap.delaysTouchesBegan = false
        boxTap.delaysTouchesEnded = false
        boxTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                    NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        // Or a Pencil landing while a finger rests on a box isn't offered here.
        boxTap.requiresExclusiveTouchType = false
        boxTap.delegate = self
        canvas.addGestureRecognizer(boxTap)
    }

    // MARK: Canvas tap (activate / dismiss)

    private enum TapAction {
        case activate(UUID)
        case dismiss
    }

    /// Tools that own the touch on the canvas (ink, tape, laser).
    private var toolOwnsCanvasTouches: Bool {
        switch host.model.tool {
        case .pen, .highlighter, .eraser, .tape, .laser: return true
        case .box, .space: return false
        }
    }

    /// A finger tap always opens a box; a Pencil tap only when the Pencil
    /// isn't writing on the canvas.
    private func canActivate(with type: UITouch.TouchType) -> Bool {
        type != .pencil || !toolOwnsCanvasTouches
    }

    private func tapAction(at point: CGPoint, touchType: UITouch.TouchType) -> TapAction? {
        if let id = inactiveBox(at: point), canActivate(with: touchType) {
            return .activate(id)
        }
        // Only a finger tap away from the box being edited dismisses it;
        // Pencil taps are ink.
        if let id = activeID, touchType != .pencil,
           let view = views[id], !view.frame.insetBy(dx: -16, dy: -36).contains(point) {
            return .dismiss
        }
        return nil
    }

    /// The topmost visible box (other than the one being edited) at `point`,
    /// unless covering tape sits on top of it there.
    private func inactiveBox(at point: CGPoint) -> UUID? {
        for case let view as TextBoxView in subviews.reversed()
        where view.boxID != activeID && !view.isHidden && view.frame.contains(point) {
            return isUnderCoveringTape(point) ? nil : view.boxID
        }
        return nil
    }

    private func isUnderCoveringTape(_ point: CGPoint) -> Bool {
        guard let isCoveredByTape else { return false }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin
        return isCoveredByTape(CGPoint(x: (point.x + origin.x) / z, y: (point.y + origin.y) / z))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Drawing waits for a finger tap on a box to fail (below). A Pencil
        // landing meanwhile fails it at once, so its stroke isn't held up.
        if gestureRecognizer === boxTap, touch.type == .pencil, fingerTapOnBox, boxTap.numberOfTouches > 0 {
            return true
        }
        fingerTapOnBox = false
        guard gestureRecognizer === boxTap, !isHidden, !boxes.isEmpty else { return false }
        let onBox = inactiveBox(at: touch.location(in: self)) != nil
        if touch.type == .pencil {
            guard canActivate(with: .pencil), onBox else { return false }
        }
        tapTouchType = touch.type
        fingerTapOnBox = touch.type != .pencil && onBox
        return true
    }

    /// With Draw with Finger on, the canvas's drawing waits for a finger tap
    /// that came down on a box to fail (the finger moves or a second one
    /// lands), so tapping a box opens it without a dot of ink, and a stroke
    /// started on a box still draws. Pencil touches never wait.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === boxTap && other === canvasView.drawingGestureRecognizer
            && fingerTapOnBox && host.model.fingerDrawing
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === boxTap else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        return tapAction(at: gestureRecognizer.location(in: self), touchType: tapTouchType) != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handleCanvasTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        let point = g.location(in: self)
        switch tapAction(at: point, touchType: tapTouchType) {
        case .activate(let id)?:
            if activeID != nil { dismissEditing() }
            guard let view = views[id] else { return }  // the tapped box may have been pruned
            activate(id)
            view.focusText(at: convert(point, to: view))
        case .dismiss?:
            dismissEditing()
        case nil:
            break
        }
    }

    private lazy var typingSaver = TypingSaver(pause: 0.6) { [weak self] in
        guard let self else { return }
        self.onChange?(self.boxes, true)
    }

    /// Reports typing that is still waiting to be saved immediately.
    func flushPendingChanges() {
        typingSaver.flush()
    }

    // Pure passthrough: NEVER mutate state inside hitTest (hover/accessibility queries trigger it).
    // Only the box being edited (and its toolbar/handles) takes touches; all
    // other boxes are activated by the canvas tap above, in every mode, so
    // ink, scrolling and zooming that start on them reach the canvas.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01 else { return nil }
        if let id = activeID, let view = views[id], !view.isHidden {
            let local = convert(point, to: view)
            if let chrome = view.chromeHitTest(local, with: event) { return chrome }
            if view.point(inside: local, with: event) {
                // Text under covering tape is hidden; the touch goes through to peel it.
                return isUnderCoveringTape(point) ? nil : view.hitTest(local, with: event)
            }
        }
        return nil
    }

    /// True while the host is replacing the boxes (undo/redo, page edits):
    /// editing callbacks must not write back or schedule saves then.
    private var isApplyingExternalState = false

    /// Replaces the boxes with state owned by the host (undo/redo, page edits).
    /// If the box being edited gets different text, editing ends first so the
    /// text view can't keep showing (and later save) text the model no longer has.
    func setBoxes(_ newBoxes: [PageTextBox]) {
        isApplyingExternalState = true
        if let id = activeID, let view = views[id], view.isEditingText {
            let incoming = newBoxes.first { $0.id == id }
            if incoming?.text != view.currentText {
                endEditing(true)
                activeID = nil
                for v in views.values { v.setEditingChrome(false) }
            }
        }
        typingSaver.cancel()  // the host saves the state it hands us
        if session != nil {
            // Editing continues on top of the host's state; undo returns to it.
            session = activeID == nil ? nil : (newBoxes, session!.actionName)
        }
        // An empty box can't be seen or found once it isn't being edited, so
        // undo and old files don't bring one back.
        boxes = newBoxes.filter { $0.id == activeID || !Self.isBlank($0) }
        syncViews()
        restack()
        if activeID == nil { session = nil }  // the next box's session starts from its own state
        isApplyingExternalState = false
        layoutBoxes()
    }

    func addBox(on pageIndex: Int, at pagePoint: CGPoint) -> PageTextBox {
        var box = PageTextBox(
            pageIndex: pageIndex,
            x: pagePoint.x - PageTextBox.defaultSize.width / 2,
            y: pagePoint.y - PageTextBox.defaultSize.height / 2
        )
        box.clampToPage()
        if activeID != nil { dismissEditing() }
        beginSession(before: boxes, actionName: "Add Text Box")
        boxes.append(box)
        activeID = box.id
        syncViews()
        layoutBoxes()
        if let view = views[box.id] {
            bringSubviewToFront(view)
            view.setEditingChrome(true)
            view.focusText()
        }
        onChange?(boxes, true)
        return box
    }

    func dismissEditing() {
        isEndingEditing = true
        endEditing(true)
        isEndingEditing = false
        flushPendingChanges()
        if let id = activeID, raise(id) { onChange?(boxes, true) }  // it may have grown over another
        activeID = nil
        // Prune completely empty transparent boxes so accidental taps don't leave invisible ghosts.
        let before = boxes.count
        boxes.removeAll(where: Self.isBlank)
        if boxes.count != before {
            syncViews()
            onChange?(boxes, true)
        }
        for v in views.values { v.setEditingChrome(false) }
        endSession()
    }

    /// Runs on every scroll/zoom frame: cheap rect math per box, and views are
    /// only touched when they are (or just stopped being) on screen.
    func layoutBoxes() {
        guard !boxes.isEmpty, !isHidden else { return }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin
        let visible = bounds.insetBy(dx: -80, dy: -80)
        var visibilityChanged = false
        for box in boxes {
            guard let view = views[box.id] else { continue }
            let page = PageLayout.pageRect(box.pageIndex)
            let frame = shownFrame(of: box)
            let sx = (page.minX + frame.minX) * z - origin.x
            let sy = (page.minY + frame.minY) * z - origin.y
            let size = frame.size
            let rect = CGRect(x: sx, y: sy, width: size.width * z, height: size.height * z)
            let offscreen = !rect.intersects(visible) && activeID != box.id
            if view.isHidden != offscreen {
                view.isHidden = offscreen
                visibilityChanged = true
            }
            if !offscreen {
                if view.bounds.size != size { rasterScheduler.invalidate() }  // the scale depends on it
                view.applyZoom(z, topLeft: CGPoint(x: sx, y: sy), size: size, container: bounds.size)
            }
        }
        rasterScheduler.layoutDidRun(zoom: z, visibilityChanged: visibilityChanged)
    }

    private var fittingHeights = FittingHeights<PageTextBox.TextFit>()

    /// `box`'s frame on its page as shown: at least tall enough for its text.
    private func shownFrame(of box: PageTextBox) -> CGRect {
        box.shownFrame(fitting: fittingHeights.height(of: box.id, for: box.textFit) { box.fittingHeight() })
    }

    private lazy var rasterScheduler = OverlayRasterScheduler { [weak self] in self?.applyRasterScales() }

    /// Sharp text for on-screen boxes at the settled zoom; screen scale for the rest.
    private func applyRasterScales() {
        let z = max(host.zoomScale, 0.01)
        let screenScale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        for view in views.values {
            view.setRasterScale(view.isHidden
                ? screenScale
                : OverlayRaster.scale(zoom: z, screenScale: screenScale, size: view.bounds.size))
        }
    }

    private func syncViews() {
        let keep = Set(boxes.map(\.id))
        for (id, v) in views where !keep.contains(id) {
            if activeID == id { activeID = nil }
            v.removeFromSuperview()
            views.removeValue(forKey: id)
            fittingHeights.forget(id)
        }
        for box in boxes {
            if let existing = views[box.id] {
                existing.configure(with: box, active: activeID == box.id)
            } else {
                let v = TextBoxView(box: box)
                v.onActivate = { [weak self] id in self?.activate(id) }
                v.noteUndoManager = { [weak self] in self?.host.undoManager }
                v.onStyle = { [weak self] id, change in self?.style(id, change) }
                v.onTextChange = { [weak self] id, text in self?.updateText(id, text: text) }
                v.onEndEditing = { [weak self] _ in
                    guard let self, !self.isApplyingExternalState else { return }
                    if self.isEndingEditing {
                        self.flushPendingChanges()
                    } else {
                        self.textEditingEnded()
                    }
                }
                v.onMove = { [weak self] id, delta, ended in self?.move(id, deltaScreen: delta, ended: ended) }
                v.onResize = { [weak self] id, delta, ended in self?.resize(id, deltaScreen: delta, ended: ended) }
                v.onDelete = { [weak self] id in self?.delete(id) }
                v.onStep = { [weak self] id, name, change in self?.step(id, name, change) }
                addSubview(v)
                views[box.id] = v
                rasterScheduler.invalidate()
            }
        }
    }

    /// Puts a box on top in the saved order as well when it overlaps one that
    /// is above it there, so exports and the next opening match the screen.
    /// Returns whether the order changed.
    private func raise(_ id: UUID) -> Bool {
        guard let i = boxes.firstIndex(where: { $0.id == id }) else { return false }
        let frame = shownFrame(of: boxes[i])
        guard boxes[(i + 1)...].contains(where: {
            $0.pageIndex == boxes[i].pageIndex && shownFrame(of: $0).intersects(frame)
        }) else { return false }
        boxes = boxes.raising(id)
        if let before = session?.before { session?.before = before.raising(id) }  // not an edit of its own
        return true
    }

    /// Puts the views in the order of the boxes, the open one on top.
    private func restack() {
        for box in boxes { views[box.id].map(bringSubviewToFront) }
        if let id = activeID { views[id].map(bringSubviewToFront) }
    }

    private func activate(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in self?.revealEditingBox() }
        if activeID != id {
            endSession()
            if raise(id) { onChange?(boxes, true) }
            beginSession(before: boxes, actionName: "Edit Text Box")
        }
        activeID = id
        for (vid, v) in views { v.setEditingChrome(vid == id) }
        if let v = views[id] { bringSubviewToFront(v) }
    }

    /// Style changes (font, colors, background) commit immediately. The view
    /// sends only the change, which is made to the box as it is now: its own
    /// copy of the box doesn't follow moves and resizes.
    private func style(_ id: UUID, _ change: (inout PageTextBox) -> Void) {
        guard let i = boxes.firstIndex(where: { $0.id == id }) else { return }
        change(&boxes[i])
        views[id]?.configure(with: boxes[i], active: activeID == id)
        rasterScheduler.invalidate()  // a new font size can change the box's height
        layoutBoxes()
        typingSaver.cancel()
        onChange?(boxes, true)
    }

    /// Keystrokes only update the model; the write happens after a pause.
    private func updateText(_ id: UUID, text: String) {
        guard !isApplyingExternalState,
              let i = boxes.firstIndex(where: { $0.id == id }), boxes[i].text != text else { return }
        boxes[i].text = text
        layoutBoxes()  // the box grows and shrinks with its text
        if let view = views[id], OverlayKeyboard.obstruction(in: self) > 0 {
            OverlayKeyboard.reveal(view.caretRect(in: self), in: self, canvas: canvasView)
        }
        typingSaver.typed()
    }

    private func move(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        guard let i = boxes.firstIndex(where: { $0.id == id }) else { return }
        let z = max(host.zoomScale, 0.01)
        let shown = shownFrame(of: boxes[i])
        boxes[i].x = shown.minX + deltaScreen.x / z
        boxes[i].y = shown.minY + deltaScreen.y / z
        boxes[i].clampToPage()
        boxes[i].y = shownFrame(of: boxes[i]).minY
        layoutBoxes()
        if ended { typingSaver.cancel() }
        onChange?(boxes, ended)
    }

    /// The box being resized. Its height follows the finger from the height
    /// it was shown with; it is shown taller whenever its text needs that, and
    /// keeps the height it ends up with.
    private var resizingID: UUID?

    private func resize(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        guard let i = boxes.firstIndex(where: { $0.id == id }) else { return }
        rasterScheduler.invalidate()  // the size cap depends on the item's size
        if resizingID != id {
            resizingID = id
            takeShownFrame(i)
        }
        let z = max(host.zoomScale, 0.01)
        boxes[i].width += deltaScreen.x / z
        boxes[i].height += deltaScreen.y / z
        boxes[i].clampToPage()
        if ended {
            resizingID = nil
            takeShownFrame(i)
        }
        layoutBoxes()
        if ended { typingSaver.cancel() }
        onChange?(boxes, ended)
    }

    private func takeShownFrame(_ i: Int) {
        let shown = shownFrame(of: boxes[i])
        boxes[i].y = shown.minY
        boxes[i].height = shown.height
    }

    /// A move or resize made as an accessibility action. On a box that isn't
    /// open it is an undo step of its own.
    private func step(_ id: UUID, _ actionName: String, _ change: () -> Void) {
        guard activeID != id else { return change() }
        commitPendingUndoStep()
        let before = boxes
        change()
        session?.before = boxes  // another box may be open
        guard before != boxes else { return }
        onUndoableChange?(before, boxes, actionName)
    }

    private func delete(_ id: UUID) {
        isEndingEditing = true
        endEditing(true)
        isEndingEditing = false
        // What was done in the editing session goes on the stack first, so
        // Undo brings the box back as it was when deleted, typing included.
        // A box emptied in this session goes in one step from how it was
        // before; one added and never written in leaves no step.
        let before: [PageTextBox]
        if let open = session, boxes.first(where: { $0.id == id }).map(Self.isBlank) == true {
            session = nil
            before = Self.kept(open.before)
        } else {
            commitPendingUndoStep()
            before = boxes
        }
        boxes.removeAll { $0.id == id }
        views.removeValue(forKey: id)?.removeFromSuperview()
        fittingHeights.forget(id)
        if activeID == id {
            activeID = nil
            session = nil
        } else {
            session?.before = boxes  // another box is open
        }
        typingSaver.cancel()
        onChange?(boxes, true)
        guard before != boxes else { return }
        onUndoableChange?(before, boxes, "Delete Text Box")
    }
}

/// A tap that fails as soon as a second touch joins the first.
private final class SingleTouchTap: UITapGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if numberOfTouches > 1, state == .possible { state = .failed }
    }
}

private final class TextBoxView: UIView, UITextViewDelegate, UIScribbleInteractionDelegate {
    /// The box as last configured, for its text and style. Its position and
    /// size are out of date after a move or resize: the overlay has those.
    private var box: PageTextBox
    var boxID: UUID { box.id }
    private var chromeVisible = false

    var onActivate: ((UUID) -> Void)?
    var onStyle: ((UUID, (inout PageTextBox) -> Void) -> Void)?
    var onTextChange: ((UUID, String) -> Void)?
    var onEndEditing: ((UUID) -> Void)?
    var onMove: ((UUID, CGPoint, _ ended: Bool) -> Void)?
    var onResize: ((UUID, CGPoint, _ ended: Bool) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onStep: ((UUID, _ actionName: String, _ change: () -> Void) -> Void)?

    private let borderLayer = CAShapeLayer()
    private let textView = OverlayTextView()
    private let toolbar = UIView()
    private let stack = UIStackView()
    private let dragHandle = UIButton(type: .system)
    private let resizeHandle = UIView()
    private let resizeDots = CAShapeLayer()

    init(box: PageTextBox) {
        self.box = box
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: box.width, height: box.height)))
        setup()
        configure(with: box, active: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup() {
        layer.cornerRadius = PageTextBox.Layout.cornerRadius
        clipsToBounds = false

        borderLayer.fillColor = nil
        borderLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.75).cgColor
        borderLayer.lineWidth = 1.5
        borderLayer.lineDashPattern = [5, 4]
        layer.addSublayer(borderLayer)

        textView.backgroundColor = .clear
        textView.textContainerInset = PageTextBox.Layout.textInsets
        textView.textContainer.lineFragmentPadding = OverlayText.linePadding
        textView.delegate = self
        textView.alwaysBounceVertical = false
        // Handwriting into a box only while it is being edited; otherwise
        // Pencil strokes over it are ink, not Scribble text.
        textView.addInteraction(UIScribbleInteraction(delegate: self))
        addSubview(textView)
        setupAccessibility()

        // Compact floating style bar above the box when editing.
        toolbar.backgroundColor = UIColor(white: 0.14, alpha: 0.94)
        toolbar.layer.cornerRadius = 14
        toolbar.layer.shadowColor = UIColor.black.cgColor
        toolbar.layer.shadowOpacity = 0.18
        toolbar.layer.shadowRadius = 6
        toolbar.layer.shadowOffset = CGSize(width: 0, height: 2)
        stack.axis = .horizontal
        stack.spacing = 2
        stack.alignment = .center
        toolbar.addSubview(stack)
        addSubview(toolbar)

        buildToolbarButtons()

        // Drag handle pill on top-left corner when active.
        dragHandle.setImage(UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)), for: .normal)
        dragHandle.tintColor = .white
        dragHandle.backgroundColor = .systemBlue
        dragHandle.layer.cornerRadius = 10
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        dragHandle.addGestureRecognizer(pan)
        addSubview(dragHandle)

        // Bottom-right resize knob
        resizeDots.fillColor = nil
        resizeDots.strokeColor = UIColor.systemBlue.cgColor
        resizeDots.lineWidth = 1.8
        resizeDots.lineCap = .round
        resizeHandle.layer.addSublayer(resizeDots)
        let resizePan = UIPanGestureRecognizer(target: self, action: #selector(handleResize(_:)))
        resizeHandle.addGestureRecognizer(resizePan)
        addSubview(resizeHandle)
    }

    private func buildToolbarButtons() {
        func iconBtn(_ symbol: String, label: String, tint: UIColor = .white, action: @escaping () -> Void) -> UIButton {
            let b = UIButton(type: .system)
            b.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
            b.tintColor = tint
            b.accessibilityLabel = label
            b.widthAnchor.constraint(equalToConstant: 26).isActive = true
            b.heightAnchor.constraint(equalToConstant: 26).isActive = true
            b.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return b
        }

        stack.addArrangedSubview(iconBtn("textformat.size.smaller", label: "Smaller font") { [weak self] in
            self?.style { $0.fontSize = max(10, $0.fontSize - 2) }
        })
        stack.addArrangedSubview(iconBtn("textformat.size.larger", label: "Larger font") { [weak self] in
            self?.style { $0.fontSize = min(64, $0.fontSize + 2) }
        })
        stack.addArrangedSubview(iconBtn("bold", label: "Bold") { [weak self] in
            self?.style { $0.isBold.toggle() }
        })
        stack.addArrangedSubview(iconBtn("italic", label: "Italic") { [weak self] in
            self?.style { $0.isItalic.toggle() }
        })

        let colorBtn = UIButton(type: .system)
        colorBtn.setImage(UIImage(systemName: "paintpalette", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
        colorBtn.tintColor = .white
        colorBtn.showsMenuAsPrimaryAction = true
        colorBtn.accessibilityLabel = "Text color"
        colorBtn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        colorBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true
        colorBtn.menu = UIMenu(title: "Text Color", children: TextBoxColor.allCases.map { c in
            UIAction(title: c.label) { [weak self] _ in self?.style { $0.color = c } }
        })
        stack.addArrangedSubview(colorBtn)

        let bgBtn = UIButton(type: .system)
        bgBtn.setImage(UIImage(systemName: "square.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)), for: .normal)
        bgBtn.tintColor = .white
        bgBtn.showsMenuAsPrimaryAction = true
        bgBtn.accessibilityLabel = "Background"
        bgBtn.widthAnchor.constraint(equalToConstant: 26).isActive = true
        bgBtn.heightAnchor.constraint(equalToConstant: 26).isActive = true
        bgBtn.menu = UIMenu(title: "Background", children: TextBoxBackground.allCases.map { bg in
            UIAction(title: bg.label) { [weak self] _ in self?.style { $0.background = bg } }
        })
        stack.addArrangedSubview(bgBtn)

        stack.addArrangedSubview(iconBtn("trash", label: "Delete text box", tint: UIColor(red: 1, green: 0.45, blue: 0.42, alpha: 1)) { [weak self] in
            guard let self else { return }
            self.onDelete?(self.box.id)
        })
    }

    private func setupAccessibility() {
        let moves = OverlayAccessibility.moves { [weak self] delta in
            guard let self else { return }
            self.onStep?(self.box.id, "Move Text Box") { self.onMove?(self.box.id, delta, true) }
        }
        let resizes = OverlayAccessibility.resizes { [weak self] delta in
            guard let self else { return }
            self.onStep?(self.box.id, "Resize Text Box") { self.onResize?(self.box.id, delta, true) }
        }
        let delete = OverlayAccessibility.action("Delete") { [weak self] in
            guard let self else { return }
            self.onDelete?(self.box.id)
        }
        textView.accessibilityLabel = "Text box"
        textView.accessibilityCustomActions = moves + resizes + [delete]
        dragHandle.accessibilityLabel = "Move text box"
        dragHandle.accessibilityCustomActions = moves
        resizeHandle.isAccessibilityElement = true
        resizeHandle.accessibilityLabel = "Resize text box"
        resizeHandle.accessibilityCustomActions = resizes
    }

    private func style(_ change: (inout PageTextBox) -> Void) {
        onStyle?(box.id, change)
    }

    func configure(with box: PageTextBox, active: Bool) {
        self.box = box
        applyStyleIfNeeded()
        if !textView.isFirstResponder && textView.text != box.text {
            textView.text = box.text
        }
        setEditingChrome(active)
    }

    private struct Style: Equatable {
        var fontSize: CGFloat
        var isBold: Bool
        var isItalic: Bool
        var color: TextBoxColor
        var background: TextBoxBackground

        init(_ box: PageTextBox) {
            fontSize = box.fontSize
            isBold = box.isBold
            isItalic = box.isItalic
            color = box.color
            background = box.background
        }
    }

    private var appliedStyle: Style?

    /// Re-assigning font/textColor resets the text view's typing attributes and
    /// breaks an in-progress IME composition (Japanese, Chinese, Korean, dictation),
    /// so only touch them when the style really changed and nothing is being composed.
    private func applyStyleIfNeeded() {
        let style = Style(box)
        guard style != appliedStyle, textView.markedTextRange == nil else { return }
        appliedStyle = style
        backgroundColor = box.background.uiColor
        textView.font = box.uiFont
        textView.textColor = box.color.uiColor
    }

    func setEditingChrome(_ visible: Bool) {
        chromeVisible = visible
        borderLayer.isHidden = !visible
        toolbar.isHidden = !visible
        dragHandle.isHidden = !visible
        resizeHandle.isHidden = !visible
    }

    func focusText() {
        textView.becomeFirstResponder()
    }

    /// Starts editing with the caret at `point` (in this view's coordinates).
    func focusText(at point: CGPoint) {
        guard textView.becomeFirstResponder() else { return }
        let local = convert(point, to: textView)
        if let position = textView.closestPosition(to: local) {
            textView.selectedTextRange = textView.textRange(from: position, to: position)
        }
    }

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool {
        chromeVisible || textView.isFirstResponder
    }

    var isEditingText: Bool { textView.isFirstResponder }
    var currentText: String { textView.text ?? "" }

    /// Keeps typing off the note's undo manager on systems where the text view
    /// takes its undo manager from the views around it (EditingUndoManager).
    private let typingUndoManager = UndoManager()
    override var undoManager: UndoManager? { typingUndoManager }

    /// The note's undo manager, for ⌘Z once there is no typing to undo.
    var noteUndoManager: () -> UndoManager? {
        get { textView.editingUndo.note }
        set { textView.editingUndo.note = newValue }
    }

    func forgetTypingUndo() {
        textView.forgetTyping()
    }

    /// The caret's line in `container` coordinates (the whole box if unknown).
    func caretRect(in container: UIView) -> CGRect {
        guard let end = textView.selectedTextRange?.end else { return convert(bounds, to: container) }
        let caret = textView.caretRect(for: end)
        guard caret.origin.x.isFinite, caret.origin.y.isFinite else { return convert(bounds, to: container) }
        return textView.convert(caret.insetBy(dx: 0, dy: -4), to: container)
    }

    /// The toolbar or a handle at `point`, if the editing chrome is showing.
    func chromeHitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard chromeVisible else { return nil }
        for v in [toolbar, dragHandle, resizeHandle] where !v.isHidden {
            let local = convert(point, to: v)
            if let hit = v.hitTest(local, with: event) { return hit }
        }
        return nil
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        chromeHitTest(point, with: event) ?? super.hitTest(point, with: event)
    }

    private var lastAppliedSize: CGSize = .zero
    private var lastPlacement: (zoom: CGFloat, topLeft: CGPoint, container: CGSize)?
    private var rasterScale: CGFloat = 0

    func setRasterScale(_ scale: CGFloat) {
        guard abs(scale - rasterScale) > 0.001 else { return }
        rasterScale = scale
        OverlayRaster.apply(scale, to: self)
    }

    /// New text fragments created while typing start at screen scale; bring
    /// them up to the box's raster scale once typing pauses.
    private var rasterRefresh: DispatchWorkItem?
    private func refreshRasterSoon() {
        guard rasterScale > (window?.screen.scale ?? 2) + 0.001 else { return }
        rasterRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            OverlayRaster.apply(self.rasterScale, to: self)
        }
        rasterRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func applyZoom(_ zoom: CGFloat, topLeft: CGPoint, size: CGSize, container: CGSize) {
        let safeZoom = max(zoom, 0.01)
        if lastAppliedSize == size, let last = lastPlacement,
           last.zoom == zoom, last.topLeft == topLeft, last.container == container {
            return
        }
        lastPlacement = (zoom, topLeft, container)
        if lastAppliedSize != size {
            lastAppliedSize = size
            transform = .identity
            bounds = CGRect(origin: .zero, size: size)
            textView.frame = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            borderLayer.frame = bounds
            borderLayer.path = UIBezierPath(roundedRect: bounds, cornerRadius: PageTextBox.Layout.cornerRadius).cgPath
            dragHandle.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
            resizeHandle.bounds = CGRect(x: 0, y: 0, width: 22, height: 22)
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 9, y: 18))
            p.addLine(to: CGPoint(x: 18, y: 9))
            p.move(to: CGPoint(x: 14, y: 18))
            p.addLine(to: CGPoint(x: 18, y: 14))
            resizeDots.path = p.cgPath
            CATransaction.commit()
        }

        // The toolbar and handles keep a constant on-screen size: they are
        // counter-scaled against the box's zoom transform and placed in screen
        // terms, the toolbar above the box (below it near the top) and clamped
        // inside the visible area.
        let unscale = CGAffineTransform(scaleX: 1 / safeZoom, y: 1 / safeZoom)
        let screenBox = CGRect(x: topLeft.x, y: topLeft.y, width: size.width * safeZoom, height: size.height * safeZoom)
        let barSize = CGSize(width: 216, height: 30)
        var barY = screenBox.minY - barSize.height - 6
        if barY < 8 { barY = screenBox.maxY + 6 }
        barY = min(max(barY, 8), max(8, container.height - 8 - barSize.height))
        let barX = min(max(screenBox.midX - barSize.width / 2, 8), max(8, container.width - 8 - barSize.width))
        toolbar.transform = .identity
        toolbar.bounds = CGRect(origin: .zero, size: barSize)
        stack.frame = toolbar.bounds.insetBy(dx: 6, dy: 2)
        toolbar.transform = unscale
        toolbar.center = CGPoint(x: (barX + barSize.width / 2 - topLeft.x) / safeZoom,
                                 y: (barY + barSize.height / 2 - topLeft.y) / safeZoom)
        dragHandle.transform = unscale
        dragHandle.center = .zero
        resizeHandle.transform = unscale
        resizeHandle.center = CGPoint(x: size.width - 9 / safeZoom, y: size.height - 9 / safeZoom)

        transform = CGAffineTransform(scaleX: zoom, y: zoom)
        center = CGPoint(x: topLeft.x + size.width * zoom / 2,
                         y: topLeft.y + size.height * zoom / 2)
    }

    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        guard let container = superview else { return }
        let delta = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onMove?(box.id, delta, g.state == .ended || g.state == .cancelled)
    }

    @objc private func handleResize(_ g: UIPanGestureRecognizer) {
        guard let container = superview else { return }
        let delta = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onResize?(box.id, delta, g.state == .ended || g.state == .cancelled)
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        onActivate?(box.id)
    }

    func textViewDidChange(_ textView: UITextView) {
        refreshRasterSoon()
        box.text = textView.text ?? ""
        applyStyleIfNeeded()  // a style change deferred during composition
        onTextChange?(box.id, box.text)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        forgetTypingUndo()
        applyStyleIfNeeded()
        textView.contentOffset = .zero  // text longer than a page rests at its top, as exported
        onEndEditing?(box.id)
    }
}
