import PencilKit
import UIKit

/// Passthrough overlay sitting above `PKCanvasView` that hosts collapsible
/// Post-It / sticky notes locked to page coordinates.
///
/// Empty-space touches fall straight through (`hitTest` returns nil), so
/// drawing, scrolling, and zooming keep working normally.
final class StickyNotesOverlay: UIView {
    private unowned let host: CanvasViewController
    private var canvasView: PKCanvasView { host.canvasView }

    private(set) var notes: [StickyNote] = []
    private var views: [UUID: StickyNoteView] = [:]
    private var activeNoteID: UUID?

    var areHidden = false {
        didSet { updateVisibility() }
    }

    var onChange: (([StickyNote], _ actionName: String?) -> Void)?

    /// Called once per finished user action (add, delete, move, resize, color,
    /// collapse/expand, a text-editing session) with the notes before and after
    /// it and an Undo menu name, so the host can register undo. `onChange` still
    /// reports every change for saving; this is never called while `setNotes`
    /// applies host state.
    var onUndoableChange: ((_ before: [StickyNote], _ after: [StickyNote], _ actionName: String) -> Void)?

    /// Notes at the start of the current drag/resize gesture.
    private var gestureBefore: [StickyNote]?
    /// The note the current text-editing session is in.
    private var textSessionID: UUID?
    /// Notes when the current text-editing session began.
    private var textSessionBefore: [StickyNote]?

    /// Reports one step. Steps never overlap: an editing session still open
    /// continues from the state after this step.
    private func reportUndoable(from before: [StickyNote], _ actionName: String) {
        if textSessionBefore != nil { textSessionBefore = notes }
        guard before != notes else { return }
        onUndoableChange?(before, notes, actionName)
    }

    /// Reports the text typed so far in the current editing session as its own
    /// undo step right now (editing continues in a new session), and flushes
    /// the debounced save. Called before every other sticky action; the host
    /// should also call it before undo/redo or any change it registers itself,
    /// so each step's "before" is the previous step's "after".
    func commitPendingUndoStep() {
        flushPendingChanges()
        views.values.first { $0.isEditingText }?.forgetTypingUndo()
        guard let before = textSessionBefore else { return }
        textSessionBefore = views.values.contains { $0.isEditingText } ? notes : nil
        guard before != notes else { return }
        onUndoableChange?(before, notes, "Edit Sticky Note")
    }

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
    }

    // MARK: Keyboard avoidance

    @objc private func keyboardWillChange(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in self?.revealEditingNote() }
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        guard window != nil else { return }
        OverlayKeyboard.settle(canvasView)  // no-op unless we scrolled past the end
    }

    /// Scrolls the canvas so the note being edited (or, for a tall note, the
    /// line with the caret) isn't under the keyboard.
    private func revealEditingNote() {
        guard window != nil, let view = views.values.first(where: { $0.isEditingText }) else { return }
        let covered = OverlayKeyboard.obstruction(in: self)
        guard covered > 0 else { return }
        let available = bounds.height - covered - 48
        let target = view.frame.height <= available ? view.frame : view.caretRect(in: self)
        OverlayKeyboard.reveal(target, in: self, canvas: canvasView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Passthrough: only intercept touches inside an actual sticky note view.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01 else { return nil }
        for subview in subviews.reversed() where !subview.isHidden && subview.alpha > 0.01 {
            let local = convert(point, to: subview)
            if let hit = subview.hitTest(local, with: event) {
                return hit
            }
        }
        return nil
    }

    /// True while the host is replacing the notes (undo/redo, page edits):
    /// editing callbacks must not write back or schedule saves then.
    private var isApplyingExternalState = false

    /// Replaces the notes with state owned by the host (undo/redo, page edits).
    /// If the note being edited gets a different title or text, editing ends
    /// first so the fields can't keep showing (and later save) stale text.
    func setNotes(_ newNotes: [StickyNote]) {
        isApplyingExternalState = true
        if let editing = views.first(where: { $0.value.isEditingText }) {
            let incoming = newNotes.first { $0.id == editing.key }
            if incoming?.title != editing.value.currentTitle || incoming?.text != editing.value.currentBody {
                dismissKeyboard()
            }
        }
        typingSaver.cancel()  // the host saves the state it hands us
        gestureBefore = nil
        if textSessionBefore != nil { textSessionBefore = newNotes }  // later edits undo back to this state
        notes = newNotes
        syncViews()
        restack()
        isApplyingExternalState = false
        layoutNotes()
    }

    func addNote(on pageIndex: Int, at pagePoint: CGPoint, color: StickyColor = .yellow) -> StickyNote {
        commitPendingUndoStep()
        var note = StickyNote(
            pageIndex: pageIndex,
            x: pagePoint.x - StickyNote.defaultSize.width / 2,
            y: pagePoint.y - StickyNote.defaultSize.height / 2,
            color: color,
            isCollapsed: false
        )
        note.clampToPage()
        let before = notes
        notes.append(note)
        syncViews()
        layoutNotes()
        if let v = views[note.id] {
            bringSubviewToFront(v)
            v.animateIn()
            v.focusText()
        }
        onChange?(notes, "Add Sticky Note")
        reportUndoable(from: before, "Add Sticky Note")
        return note
    }

    func collapseAll() {
        guard notes.contains(where: { !$0.isCollapsed }) else { return }
        dismissKeyboard()
        endTextSession()
        let before = notes
        var changed = false
        for i in notes.indices where !notes[i].isCollapsed {
            notes[i].isCollapsed = true
            notes[i].modified = Date()
            changed = true
        }
        guard changed else { return }
        dismissKeyboard()
        syncViews()
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.5) {
            self.layoutNotes()
        }
        onChange?(notes, "Collapse Sticky Notes")
        reportUndoable(from: before, "Collapse Sticky Notes")
    }

    func expandAll() {
        commitPendingUndoStep()
        let before = notes
        var changed = false
        for i in notes.indices where notes[i].isCollapsed {
            notes[i].isCollapsed = false
            notes[i].clampToPage()
            notes[i].modified = Date()
            changed = true
        }
        guard changed else { return }
        syncViews()
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.5) {
            self.layoutNotes()
        }
        onChange?(notes, "Expand Sticky Notes")
        reportUndoable(from: before, "Expand Sticky Notes")
    }

    func dismissKeyboard() {
        activeNoteID = nil
        endEditing(true)
    }

    func updateVisibility() {
        guard isHidden != areHidden else { return }
        isHidden = areHidden
        if areHidden {
            dismissKeyboard()
        } else {
            layoutNotes()  // positions weren't updated while hidden
        }
    }

    /// Runs on every scroll/zoom frame: cheap rect math per note, and views
    /// are only touched when they are (or just stopped being) on screen.
    func layoutNotes() {
        guard !notes.isEmpty, !isHidden else { return }
        let z = max(host.zoomScale, 0.01)
        let origin = canvasView.bounds.origin
        let visible = bounds.insetBy(dx: -80, dy: -80)
        var visibilityChanged = false
        for note in notes {
            guard let view = views[note.id] else { continue }
            let page = PageLayout.pageRect(note.pageIndex)
            let frame = shownFrame(of: note)
            let screenX = (page.minX + frame.minX) * z - origin.x
            let screenY = (page.minY + frame.minY) * z - origin.y

            let unscaledSize = note.isCollapsed ? view.pillSize(for: note) : frame.size
            let visibleRect = CGRect(x: screenX, y: screenY,
                                     width: unscaledSize.width * z,
                                     height: unscaledSize.height * z)
            let offscreen = !visibleRect.intersects(visible) && activeNoteID != note.id
            if view.isHidden != offscreen {
                view.isHidden = offscreen
                visibilityChanged = true
            }
            if offscreen { continue }

            if view.bounds.size != unscaledSize { rasterScheduler.invalidate() }  // the scale depends on it
            view.applyZoom(z, topLeft: CGPoint(x: screenX, y: screenY), size: unscaledSize)
        }
        rasterScheduler.layoutDidRun(zoom: z, visibilityChanged: visibilityChanged)
    }

    private var fittingHeights = FittingHeights<StickyNote.TextFit>()

    /// `note`'s frame on its page as shown: when open, at least tall enough
    /// for its text.
    private func shownFrame(of note: StickyNote) -> CGRect {
        guard !note.isCollapsed else { return CGRect(x: note.x, y: note.y, width: note.width, height: note.height) }
        return note.shownFrame(fitting: fittingHeights.height(of: note.id, for: note.textFit) { note.fittingHeight() })
    }

    private lazy var rasterScheduler = OverlayRasterScheduler { [weak self] in self?.applyRasterScales() }

    /// Sharp text for on-screen notes at the settled zoom; screen scale for the rest.
    private func applyRasterScales() {
        let z = max(host.zoomScale, 0.01)
        let screenScale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        for view in views.values {
            view.setRasterScale(view.isHidden
                ? screenScale
                : OverlayRaster.scale(zoom: z, screenScale: screenScale, size: view.bounds.size))
        }
    }

    // MARK: Internal sync

    private lazy var typingSaver = TypingSaver(pause: 0.45) { [weak self] in
        guard let self else { return }
        self.onChange?(self.notes, nil)
    }

    /// Reports typing that is still waiting to be saved immediately.
    func flushPendingChanges() {
        typingSaver.flush()
    }

    private func syncViews() {
        let keepIDs = Set(notes.map(\.id))
        for (id, view) in views where !keepIDs.contains(id) {
            if activeNoteID == id { activeNoteID = nil }
            view.removeFromSuperview()
            views.removeValue(forKey: id)
            fittingHeights.forget(id)
        }
        for note in notes {
            if let existing = views[note.id] {
                existing.configure(with: note)
            } else {
                let v = StickyNoteView(note: note)
                v.setNoteUndoManager { [weak self] in self?.host.undoManager }
                v.onToggleCollapse = { [weak self] id in self?.toggleCollapse(id) }
                v.onTextChange = { [weak self] id, title, text in self?.updateText(id, title: title, text: text) }
                v.onColorChange = { [weak self] id, color in self?.updateColor(id, color: color) }
                v.onMove = { [weak self] id, deltaScreen, ended in self?.move(id, deltaScreen: deltaScreen, ended: ended) }
                v.onResize = { [weak self] id, deltaScreen, ended in self?.resize(id, deltaScreen: deltaScreen, ended: ended) }
                v.onDelete = { [weak self] id in self?.delete(id) }
                v.onBringToFront = { [weak self] id in self?.bringToFront(id) }
                v.onBeginEditing = { [weak self] id in self?.beginTextSession(id) }
                v.onEndEditing = { [weak self] _ in self?.endTextSessionSoon() }
                addSubview(v)
                views[note.id] = v
                rasterScheduler.invalidate()
            }
        }
        updateVisibility()
    }

    private func bringToFront(_ id: UUID) {
        activeNoteID = id
        if let v = views[id] { bringSubviewToFront(v) }
        if raise(id) { onChange?(notes, nil) }
    }

    /// Puts a note on top in the saved order as well when it overlaps one that
    /// is above it there, so exports and the next opening match the screen.
    /// Returns whether the order changed.
    private func raise(_ id: UUID) -> Bool {
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return false }
        let frame = coveredFrame(of: notes[i])
        guard notes[(i + 1)...].contains(where: {
            $0.pageIndex == notes[i].pageIndex && coveredFrame(of: $0).intersects(frame)
        }) else { return false }
        notes = notes.raising(id)
        textSessionBefore = textSessionBefore?.raising(id)  // not an edit of its own
        return true
    }

    private func coveredFrame(of note: StickyNote) -> CGRect {
        note.isCollapsed ? CGRect(origin: CGPoint(x: note.x, y: note.y), size: note.pillSize) : shownFrame(of: note)
    }

    /// Puts the views in the order of the notes, the one being edited on top.
    private func restack() {
        for note in notes { views[note.id].map(bringSubviewToFront) }
        views.values.first { $0.isEditingText }.map(bringSubviewToFront)
    }

    private func toggleCollapse(_ id: UUID) {
        guard notes.contains(where: { $0.id == id }) else { return }
        dismissKeyboard()
        endTextSession()
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        let before = notes
        rasterScheduler.invalidate()
        notes[i].isCollapsed.toggle()
        notes[i].clampToPage()
        notes[i].modified = Date()
        views[id]?.configure(with: notes[i])
        UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.6) {
            self.layoutNotes()
        }
        onChange?(notes, nil)
        reportUndoable(from: before, notes[i].isCollapsed ? "Collapse Sticky Note" : "Expand Sticky Note")
    }

    // MARK: Text-editing sessions (one undo step per session)

    private func beginTextSession(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in self?.revealEditingNote() }
        guard !isApplyingExternalState else { return }
        // Going straight from one note to another ends the first one's session.
        if textSessionID != id { endTextSession() }
        textSessionID = id
        guard textSessionBefore == nil else { return }
        textSessionBefore = notes
    }

    /// Moving between a note's title and body ends one field and begins the
    /// other in the same turn of the run loop; only end the session if nothing
    /// is being edited afterwards.
    private func endTextSessionSoon() {
        guard !isApplyingExternalState else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.views.values.contains(where: { $0.isEditingText }) else { return }
            self.endTextSession()
        }
    }

    private func endTextSession() {
        guard let before = textSessionBefore else { return }
        textSessionBefore = nil
        flushPendingChanges()
        // It may have grown over another note, unless that one is in front by now.
        if let id = textSessionID, let view = views[id], subviews.last === view, raise(id) { onChange?(notes, nil) }
        reportUndoable(from: before, "Edit Sticky Note")
    }

    private func updateText(_ id: UUID, title: String, text: String) {
        guard !isApplyingExternalState, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[i].title = title
        notes[i].text = text
        notes[i].modified = Date()
        layoutNotes()  // the note grows and shrinks with its text
        if let view = views[id], OverlayKeyboard.obstruction(in: self) > 0 {
            OverlayKeyboard.reveal(view.caretRect(in: self), in: self, canvas: canvasView)
        }
        typingSaver.typed()
    }

    private func updateColor(_ id: UUID, color: StickyColor) {
        commitPendingUndoStep()
        guard let i = notes.firstIndex(where: { $0.id == id }), notes[i].color != color else { return }
        let before = notes
        notes[i].color = color
        notes[i].modified = Date()
        views[id]?.configure(with: notes[i])
        onChange?(notes, "Change Sticky Color")
        reportUndoable(from: before, "Change Sticky Color")
    }

    private func move(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        if gestureBefore == nil {
            commitPendingUndoStep()
            gestureBefore = notes
        }
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        let z = max(host.zoomScale, 0.01)
        let shown = shownFrame(of: notes[i])
        notes[i].x = shown.minX + deltaScreen.x / z
        notes[i].y = shown.minY + deltaScreen.y / z
        notes[i].clampToPage()
        notes[i].y = shownFrame(of: notes[i]).minY
        notes[i].modified = Date()
        layoutNotes()
        if ended {
            _ = raise(id)
            onChange?(notes, "Move Sticky Note")
            if let before = gestureBefore { reportUndoable(from: before, "Move Sticky Note") }
            gestureBefore = nil
        }
    }

    /// The note being resized. Its height follows the finger from the height
    /// it was shown with; it is shown taller whenever its text needs that, and
    /// keeps the height it ends up with.
    private var resizingID: UUID?

    private func takeShownFrame(_ i: Int) {
        let shown = shownFrame(of: notes[i])
        notes[i].y = shown.minY
        notes[i].height = shown.height
    }

    private func resize(_ id: UUID, deltaScreen: CGPoint, ended: Bool) {
        if gestureBefore == nil {
            commitPendingUndoStep()
            gestureBefore = notes
        }
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        rasterScheduler.invalidate()  // the size cap depends on the item's size
        if resizingID != id {
            resizingID = id
            takeShownFrame(i)
        }
        let z = max(host.zoomScale, 0.01)
        notes[i].width += deltaScreen.x / z
        notes[i].height += deltaScreen.y / z
        notes[i].clampToPage()
        notes[i].modified = Date()
        if ended {
            resizingID = nil
            takeShownFrame(i)
        }
        layoutNotes()
        if ended {
            _ = raise(id)
            onChange?(notes, "Resize Sticky Note")
            if let before = gestureBefore { reportUndoable(from: before, "Resize Sticky Note") }
            gestureBefore = nil
        }
    }

    private func delete(_ id: UUID) {
        guard notes.contains(where: { $0.id == id }) else { return }
        if activeNoteID == id { activeNoteID = nil }
        dismissKeyboard()
        endTextSession()
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        let before = notes
        notes.remove(at: i)
        fittingHeights.forget(id)
        if let v = views.removeValue(forKey: id) {
            UIView.animate(withDuration: 0.16, animations: {
                v.alpha = 0
                v.transform = v.transform.scaledBy(x: 0.75, y: 0.75)
            }, completion: { _ in v.removeFromSuperview() })
        }
        onChange?(notes, "Delete Sticky Note")
        reportUndoable(from: before, "Delete Sticky Note")
    }
}

// MARK: - Individual Sticky Note View

private final class StickyNoteView: UIView, UITextViewDelegate, UITextFieldDelegate, UIScribbleInteractionDelegate {
    private var note: StickyNote

    var onToggleCollapse: ((UUID) -> Void)?
    var onTextChange: ((UUID, _ title: String, _ text: String) -> Void)?
    var onColorChange: ((UUID, StickyColor) -> Void)?
    var onMove: ((UUID, CGPoint, _ ended: Bool) -> Void)?
    var onResize: ((UUID, CGPoint, _ ended: Bool) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onBringToFront: ((UUID) -> Void)?
    var onBeginEditing: ((UUID) -> Void)?
    var onEndEditing: ((UUID) -> Void)?

    private let headerView = UIView()
    private let titleField = OverlayTextField()
    private let moreButton = UIButton(type: .system)
    private let collapseButton = UIButton(type: .system)
    private let bodyView = OverlayTextView()
    private let resizeHandle = UIView()
    private let resizeDots = CAShapeLayer()

    // Collapsed pill views
    private let collapsedButton = UIButton(type: .custom)
    private let collapsedIcon = UIImageView()
    private let collapsedLabel = UILabel()

    private let headerHeight = StickyNote.Layout.headerHeight

    init(note: StickyNote) {
        self.note = note
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: note.width, height: note.height)))
        setup()
        configure(with: note)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup() {
        layer.cornerRadius = StickyNote.Layout.cornerRadius
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 7
        layer.shadowOffset = CGSize(width: 0, height: 3)
        clipsToBounds = false

        // Header bar (expanded)
        headerView.layer.cornerRadius = StickyNote.Layout.cornerRadius
        headerView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        addSubview(headerView)

        titleField.font = StickyNote.Layout.titleFont
        titleField.textColor = StickyNote.Layout.titleColor
        titleField.placeholder = "Note"
        titleField.returnKeyType = .done
        titleField.delegate = self
        titleField.addTarget(self, action: #selector(titleChanged), for: .editingChanged)
        // Scribble (handwriting → text) only while this note is being edited, so
        // Pencil strokes that start on a note don't turn into stray text.
        titleField.addInteraction(UIScribbleInteraction(delegate: self))
        headerView.addSubview(titleField)

        moreButton.setImage(UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        moreButton.showsMenuAsPrimaryAction = true
        headerView.addSubview(moreButton)

        collapseButton.setImage(UIImage(systemName: "chevron.up.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)), for: .normal)
        collapseButton.addTarget(self, action: #selector(toggleCollapse), for: .touchUpInside)
        collapseButton.accessibilityLabel = "Collapse sticky note"
        headerView.addSubview(collapseButton)

        let drag = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        headerView.addGestureRecognizer(drag)

        // Body text
        bodyView.backgroundColor = .clear
        bodyView.font = StickyNote.Layout.bodyFont
        bodyView.textColor = StickyNote.Layout.bodyColor
        bodyView.textContainerInset = StickyNote.Layout.bodyInsets
        bodyView.textContainer.lineFragmentPadding = OverlayText.linePadding
        bodyView.delegate = self
        bodyView.addInteraction(UIScribbleInteraction(delegate: self))
        addSubview(bodyView)

        // Bottom-right resize grip
        resizeHandle.backgroundColor = .clear
        resizeDots.fillColor = nil
        resizeDots.lineWidth = 1.6
        resizeDots.lineCap = .round
        resizeHandle.layer.addSublayer(resizeDots)
        let resizePan = UIPanGestureRecognizer(target: self, action: #selector(handleResize(_:)))
        resizeHandle.addGestureRecognizer(resizePan)
        addSubview(resizeHandle)

        // Collapsed button
        collapsedButton.layer.cornerRadius = 10
        collapsedButton.addTarget(self, action: #selector(toggleCollapse), for: .touchUpInside)
        let collapsedDrag = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        collapsedButton.addGestureRecognizer(collapsedDrag)
        collapsedIcon.image = UIImage(systemName: "note.text", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        collapsedIcon.contentMode = .scaleAspectFit
        collapsedIcon.isUserInteractionEnabled = false
        collapsedLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        collapsedLabel.textColor = UIColor(white: 0.16, alpha: 0.92)
        collapsedLabel.lineBreakMode = .byTruncatingTail
        collapsedLabel.isUserInteractionEnabled = false
        collapsedButton.addSubview(collapsedIcon)
        collapsedButton.addSubview(collapsedLabel)
        addSubview(collapsedButton)
        setupAccessibility()
    }

    private func setupAccessibility() {
        let moves = OverlayAccessibility.moves { [weak self] delta in
            guard let self else { return }
            self.onMove?(self.note.id, delta, true)
        }
        let resizes = OverlayAccessibility.resizes { [weak self] delta in
            guard let self else { return }
            self.onResize?(self.note.id, delta, true)
        }
        let delete = OverlayAccessibility.action("Delete") { [weak self] in
            guard let self else { return }
            self.onDelete?(self.note.id)
        }
        accessibilityContainerType = .semanticGroup
        accessibilityLabel = "Sticky note"
        titleField.accessibilityLabel = "Sticky note title"
        titleField.accessibilityCustomActions = moves + resizes + [delete]
        bodyView.accessibilityLabel = "Sticky note text"
        bodyView.accessibilityCustomActions = moves + resizes + [delete]
        moreButton.accessibilityLabel = "Color and delete"
        resizeHandle.isAccessibilityElement = true
        resizeHandle.accessibilityLabel = "Resize sticky note"
        resizeHandle.accessibilityCustomActions = resizes
        collapsedButton.accessibilityHint = "Opens the note"
        collapsedButton.accessibilityCustomActions = moves + [delete]
    }

    func configure(with note: StickyNote) {
        self.note = note
        let bg = note.color.backgroundUI
        let hdr = note.color.headerUI
        let accent = note.color.accentUI

        backgroundColor = bg
        layer.borderWidth = 1
        layer.borderColor = accent.withAlphaComponent(StickyNote.Layout.borderAlpha).cgColor

        headerView.backgroundColor = hdr
        moreButton.tintColor = accent
        collapseButton.tintColor = accent
        resizeDots.strokeColor = accent.withAlphaComponent(0.55).cgColor

        if !titleField.isFirstResponder && titleField.text != note.title {
            titleField.text = note.title
        }
        if !bodyView.isFirstResponder && bodyView.text != note.text {
            bodyView.text = note.text
        }

        // Update color + delete menu
        var colorActions: [UIAction] = StickyColor.allCases.map { choice in
            UIAction(title: choice.label,
                     state: choice == note.color ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.onColorChange?(self.note.id, choice)
            }
        }
        colorActions.append(UIAction(title: "Delete Note", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            guard let self else { return }
            self.onDelete?(self.note.id)
        })
        moreButton.menu = UIMenu(children: colorActions)

        // Collapsed state
        let collapsed = note.isCollapsed
        headerView.isHidden = collapsed
        bodyView.isHidden = collapsed
        resizeHandle.isHidden = collapsed
        collapsedButton.isHidden = !collapsed
        collapsedButton.backgroundColor = bg
        collapsedIcon.tintColor = accent
        let preview = note.preview
        collapsedLabel.text = preview
        collapsedLabel.isHidden = preview.isEmpty
        collapsedButton.accessibilityLabel = "Sticky note: \(preview.isEmpty ? "empty" : preview)"
    }

    /// Measured collapsed-pill size, keyed by the title/text it was measured
    /// for (string equality is O(1) while the note's strings are unchanged).
    private var collapsedMeasure: (title: String, text: String, size: CGSize)?

    func pillSize(for note: StickyNote) -> CGSize {
        if let m = collapsedMeasure, m.title == note.title, m.text == note.text { return m.size }
        let size = note.pillSize
        collapsedMeasure = (note.title, note.text, size)
        return size
    }

    private var lastAppliedSize: CGSize = .zero
    private var lastPlacement: (zoom: CGFloat, topLeft: CGPoint)?
    private var rasterScale: CGFloat = 0

    func setRasterScale(_ scale: CGFloat) {
        guard abs(scale - rasterScale) > 0.001 else { return }
        rasterScale = scale
        OverlayRaster.apply(scale, to: self)
    }

    /// New text fragments created while typing start at screen scale; bring
    /// them up to the note's raster scale once typing pauses.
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

    func applyZoom(_ zoom: CGFloat, topLeft: CGPoint, size: CGSize) {
        if lastAppliedSize != size {
            lastAppliedSize = size
            lastPlacement = nil
            transform = .identity
            bounds = CGRect(origin: .zero, size: size)
            layoutInternal(size: size)
            // An explicit shadow path spares Core Animation an offscreen pass to
            // derive the shadow from the view's contents every frame.
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        }
        if let last = lastPlacement, last.zoom == zoom, last.topLeft == topLeft { return }
        lastPlacement = (zoom, topLeft)
        transform = CGAffineTransform(scaleX: zoom, y: zoom)
        center = CGPoint(x: topLeft.x + size.width * zoom / 2,
                         y: topLeft.y + size.height * zoom / 2)
    }

    private func layoutInternal(size: CGSize) {
        if note.isCollapsed {
            collapsedButton.frame = CGRect(origin: .zero, size: size)
            if collapsedLabel.isHidden {
                collapsedIcon.frame = CGRect(x: (size.width - 20) / 2, y: (size.height - 20) / 2, width: 20, height: 20)
            } else {
                collapsedIcon.frame = CGRect(x: 9, y: (size.height - 18) / 2, width: 18, height: 18)
                collapsedLabel.frame = CGRect(x: 31, y: 0, width: size.width - 40, height: size.height)
            }
        } else {
            headerView.frame = CGRect(x: 0, y: 0, width: size.width, height: headerHeight)
            collapseButton.frame = CGRect(x: size.width - 30, y: 0, width: 28, height: headerHeight)
            moreButton.frame = CGRect(x: size.width - 56, y: 0, width: 26, height: headerHeight)
            titleField.frame = StickyNote.Layout.titleRect(noteWidth: size.width)
            bodyView.frame = CGRect(x: 0, y: headerHeight, width: size.width, height: max(20, size.height - headerHeight))
            resizeHandle.frame = CGRect(x: size.width - 24, y: size.height - 24, width: 24, height: 24)
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 10, y: 20))
            p.addLine(to: CGPoint(x: 20, y: 10))
            p.move(to: CGPoint(x: 15, y: 20))
            p.addLine(to: CGPoint(x: 20, y: 15))
            resizeDots.path = p.cgPath
        }
    }

    func animateIn() {
        let base = transform
        alpha = 0
        transform = base.scaledBy(x: 0.85, y: 0.85)
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0.6) {
            self.alpha = 1
            self.transform = base
        }
    }

    func focusText() {
        bodyView.becomeFirstResponder()
    }

    var isEditingText: Bool { bodyView.isFirstResponder || titleField.isFirstResponder }

    /// Keeps typing off the note's undo manager (see TextBoxView).
    private let typingUndoManager = UndoManager()
    override var undoManager: UndoManager? { typingUndoManager }

    func setNoteUndoManager(_ note: @escaping () -> UndoManager?) {
        titleField.editingUndo.note = note
        bodyView.editingUndo.note = note
    }

    func forgetTypingUndo() {
        titleField.forgetTyping()
        bodyView.forgetTyping()
    }

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool {
        isEditingText
    }
    var currentTitle: String { titleField.text ?? "" }
    var currentBody: String { bodyView.text ?? "" }

    /// The caret's line in `container` coordinates (the whole note if unknown).
    func caretRect(in container: UIView) -> CGRect {
        let input: (UIView & UITextInput)? = titleField.isFirstResponder ? titleField : bodyView
        guard let input, let end = input.selectedTextRange?.end else { return convert(bounds, to: container) }
        let caret = input.caretRect(for: end)
        guard caret.origin.x.isFinite, caret.origin.y.isFinite else { return convert(bounds, to: container) }
        return input.convert(caret.insetBy(dx: 0, dy: -4), to: container)
    }

    // MARK: Actions

    @objc private func toggleCollapse() {
        onBringToFront?(note.id)
        onToggleCollapse?(note.id)
    }

    @objc private func titleChanged() {
        onTextChange?(note.id, titleField.text ?? "", bodyView.text ?? "")
    }

    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        if g.state == .began { onBringToFront?(note.id) }
        guard let container = superview else { return }
        let delta = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onMove?(note.id, delta, g.state == .ended || g.state == .cancelled)
    }

    @objc private func handleResize(_ g: UIPanGestureRecognizer) {
        if g.state == .began { onBringToFront?(note.id) }
        guard let container = superview else { return }
        let delta = g.translation(in: container)
        g.setTranslation(.zero, in: container)
        onResize?(note.id, delta, g.state == .ended || g.state == .cancelled)
    }

    // MARK: Text delegates

    func textViewDidBeginEditing(_ textView: UITextView) {
        onBringToFront?(note.id)
        onBeginEditing?(note.id)
    }

    func textViewDidChange(_ textView: UITextView) {
        refreshRasterSoon()
        onTextChange?(note.id, titleField.text ?? "", bodyView.text ?? "")
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        onBringToFront?(note.id)
        onBeginEditing?(note.id)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        if !titleField.isFirstResponder { forgetTypingUndo() }
        textView.contentOffset = .zero  // text longer than a page rests at its top, as exported
        onEndEditing?(note.id)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        if !bodyView.isFirstResponder { forgetTypingUndo() }
        onEndEditing?(note.id)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        bodyView.becomeFirstResponder()
        return false
    }
}
