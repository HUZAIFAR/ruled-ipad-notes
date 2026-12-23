import Combine
import ImageIO
import PencilKit
import PhotosUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import UniformTypeIdentifiers

/// One PencilKit canvas for the whole note. It scrolls and zooms itself; the
/// lined paper or PDF pages are drawn by `PaperBackgroundView` behind the ink,
/// and collapsible Post-It notes float in `StickyNotesOverlay` above it.
final class CanvasViewController: UIViewController, PKCanvasViewDelegate, UIPencilInteractionDelegate {
    let model: NoteEditorModel
    let canvasView: PKCanvasView = CatchingCanvasView()
    private let paperView = PaperBackgroundView()
    private let pdfBackdrop: PDFBackdrop?
    private lazy var selection = BoxSelection(host: self)
    private lazy var space = InsertSpace(host: self)
    private lazy var stickyOverlay = StickyNotesOverlay(host: self)
    private lazy var textOverlay = TextBoxesOverlay(host: self)
    private lazy var imagesDisplay = PageImagesDisplayView(host: self, folderURL: model.store.imagesFolderURL(for: model.noteID))
    private lazy var imagesEditOverlay = PageImagesEditOverlay(host: self)
    private lazy var tapeOverlay = TapeOverlay(host: self)
    private lazy var laser = LaserPointer(host: self)
    private let holdObserver = ShapeHoldObserver()
    let noteUndoManager = NoteUndoManager()
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)

    private var cancellables = Set<AnyCancellable>()
    private var lastLayoutSize = CGSize.zero
    /// The part of the note on screen, in drawing coordinates, as of the last
    /// scroll or zoom at `lastLayoutSize`.
    private var visibleRect = CGRect.zero
    /// Where the last stroke ended, in drawing coordinates.
    private var lastStrokeEnd: CGPoint?
    private var hasAppeared = false
    /// From when the note has appeared until it starts to go away.
    private var isOnScreen = false
    private var positionRestored = false
    /// The opening ink's measure is still on its way, and still wanted.
    private var isMeasuringOpeningInk = false
    /// Where the note was left, when that is past the pages known so far.
    private var unreachedPosition: CGFloat?
    /// Something was handed to the store since the note opened.
    private var hasSaved = false
    /// The page (from 1) at the middle of the screen when last worked out.
    private var pageInView = 1
    private var isLoading = true
    private var isApplyingInternalChange = false
    /// What changed since the last save; only those parts are written.
    private var unsaved: NoteParts = []
    /// One edit changed several of them, so they are written as one.
    private var unsavedIsLinked = false
    /// When the last change among them was made that counts as an edit.
    private var lastUnsavedEdit: Date?
    /// Image files that go with the next save, by file name.
    private var newImageFiles: [String: NoteSave.ImageFile] = [:]
    private var saveWork: DispatchWorkItem?
    /// When the oldest change that isn't saved yet was made.
    private var unsavedSince: Date?
    /// The library card may look different though nothing in the note's
    /// files changed (another paper).
    private var cardIsStale = false
    private var lastPencilTap = Date.distantPast
    private var lastEdit = Date()
    private var overlayVersion = 0

    /// How many strokes the canvas held after the last change, while a pen
    /// gesture is enabled (nil otherwise): a change that adds exactly one is a
    /// stroke just drawn, the only stroke a gesture may act on.
    private var knownStrokeCount: Int?
    /// Pen gestures stay off until then after the toolbar's undo or redo:
    /// PencilKit may report the ink it put back after the call returns.
    private var gesturesPausedUntil: CFTimeInterval = 0
    /// Holds the real drawing safely while `model.annotationsHidden` is true.
    private var hiddenDrawing: PKDrawing?
    private var wasAnnotationsHidden = false
    /// Avoids calling `selection.clear()` inside `applyTool()` during an automatic Circle-to-Lasso switch.
    private var preservingCircleSelection = false

    /// Each overlay layer as of its last reported change.
    private var lastStickies: [StickyNote]
    private var lastBoxes: [PageTextBox]
    private var lastImages: [PageImage]
    private var lastTapes: [TapeStrip]
    /// Image files written in this session; their writes may still be queued.
    private var sessionImageFiles: Set<String> = []

    /// The first page's overlays, which the library thumbnail shows.
    private struct PageZeroOverlays: Equatable {
        var stickies: [StickyNote]
        var boxes: [PageTextBox]
        var images: [PageImage]
        var tapes: [TapeStrip]

        init(_ stickies: [StickyNote], _ boxes: [PageTextBox], _ images: [PageImage], _ tapes: [TapeStrip]) {
            self.stickies = stickies.filter { $0.pageIndex == 0 }
            self.boxes = boxes.filter { $0.pageIndex == 0 }
            self.images = images.filter { $0.pageIndex == 0 }
            self.tapes = tapes.filter { $0.pageIndex == 0 }
        }
    }
    /// The first page's overlays as last handed to the store: the thumbnail
    /// is only redrawn when they change.
    private var thumbnailOverlays: PageZeroOverlays

    init(model: NoteEditorModel) {
        self.model = model
        self.pdfBackdrop = model.pdfURL.flatMap { PDFBackdrop(url: $0) }
        lastStickies = model.initialStickies
        lastBoxes = model.initialTextBoxes
        lastImages = model.initialImages
        lastTapes = model.initialTapes
        thumbnailOverlays = PageZeroOverlays(model.initialStickies, model.initialTextBoxes,
                                             model.initialImages, model.initialTapes)
        // Their files may still not exist, and undo asks for one or the other.
        sessionImageFiles = Set(model.unwrittenPictures.keys)
        super.init(nibName: nil, bundle: nil)
        noteUndoManager.levelsOfUndo = Self.undoLevels
        // While the page scrolls too: a step's group otherwise stays open until
        // the scroll ends, and takes in whatever is done meanwhile.
        noteUndoManager.runLoopModes = [.default, .tracking]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        removeUnusedImageFiles()
    }

    /// None while the ink is hidden: the canvas then shows a blank stand-in
    /// drawing, and PencilKit's steps would act on that. Shake, three-finger
    /// swipe and ⌘Z call this manager's `undo()` and `redo()` directly; it
    /// runs `prepareForUndoOrRedo()` first for them as for the toolbar.
    override var undoManager: UndoManager? { hiddenDrawing == nil ? noteUndoManager : nil }

    // MARK: Keyboard undo
    //
    // ⌘Z, shake and the three-finger swipe act on the first responder's undo
    // manager, so this controller is the first responder whenever no text is
    // being edited. (Not the canvas: PencilKit would then answer Select All
    // and Paste too.)

    override var canBecomeFirstResponder: Bool { true }

    /// On iPhone the system brings up its keyboard for whatever is the first
    /// responder when a menu opens, over half the page. This takes its place.
    /// Only while the controller has the role itself: text boxes and stickies
    /// look here too when they have no keyboard of their own.
    private let noKeyboard = UIView()
    override var inputView: UIView? {
        isFirstResponder && traitCollection.userInterfaceIdiom == .phone ? noKeyboard : super.inputView
    }

    override var keyCommands: [UIKeyCommand]? {
        // While text is edited, ⌘Z belongs to the text.
        guard isFirstResponder || canvasView.isFirstResponder else { return nil }
        let commands = [UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoFromKeyboard)),
                        UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoFromKeyboard))]
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    // Not behind an alert or panel: undoing a page edit there would change
    // which page Delete Page is asking about.
    @objc private func undoFromKeyboard() {
        if presentedViewController == nil { undo() }
    }

    @objc private func redoFromKeyboard() {
        if presentedViewController == nil { redo() }
    }

    /// Becomes the first responder, unless text is being edited, something is
    /// shown over the editor, or the canvas has the role (PencilKit's own
    /// selection takes it, and undo reaches the note from there too).
    func claimKeyboard() {
        guard isOnScreen, !isFirstResponder, !canvasView.isFirstResponder, presentedViewController == nil,
              let window = view.window, Self.focusedText(in: window) == nil else { return }
        becomeFirstResponder()
    }

    /// The text field or text view being edited inside `view`, if any.
    private static func focusedText(in view: UIView) -> (UIView & UITextInput)? {
        if view.isFirstResponder, let text = view as? (UIView & UITextInput) { return text }
        for child in view.subviews {
            if let text = focusedText(in: child) { return text }
        }
        return nil
    }

    /// Takes the keyboard back when text editing ends anywhere in the app: in
    /// a text box or sticky, or in an alert, which is gone a moment later.
    private func observeTextEditing() {
        for name in [UITextView.textDidEndEditingNotification, UITextField.textDidEndEditingNotification] {
            for delay in [0, 0.6] {
                NotificationCenter.default.publisher(for: name)
                    .delay(for: .seconds(delay), scheduler: DispatchQueue.main)
                    .sink { [weak self] _ in
                        self?.claimKeyboard()
                        self?.updateUndoState()
                    }
                    .store(in: &cancellables)
            }
        }
    }

    var zoomScale: CGFloat { canvasView.zoomScale }

    /// The note's whole ink, even while it is hidden or while selected
    /// strokes are lifted off the canvas for a move or resize.
    var activeDrawing: PKDrawing {
        hiddenDrawing ?? selection.dragBaseDrawing ?? canvasView.drawing
    }

    /// Shows `drawing` on the canvas without an undo step, a save or pen
    /// gesture checks: for ink lifted while it is moved, and put back after.
    func setDrawingQuietly(_ drawing: PKDrawing) {
        let wasInternal = isApplyingInternalChange
        isApplyingInternalChange = true
        noteUndoManager.disableUndoRegistration()
        canvasView.drawing = drawing
        noteUndoManager.enableUndoRegistration()
        isApplyingInternalChange = wasInternal
        refreshKnownStrokeCount(force: true)
    }

    var currentStickies: [StickyNote] {
        stickyOverlay.notes
    }

    var backdrop: PDFBackdrop? {
        pdfBackdrop
    }

    private static let undoLevels = 50

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light // ink must stay dark on light paper
        view.backgroundColor = PaperRenderer.deskColor
        // The overlays draw past their edges: without this, a text box scrolled
        // half off the top would cover the toolbar.
        view.clipsToBounds = true

        canvasView.frame = view.bounds
        canvasView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvasView.backgroundColor = .clear
        canvasView.isOpaque = false
        canvasView.contentInsetAdjustmentBehavior = .never
        canvasView.alwaysBounceVertical = true
        canvasView.showsHorizontalScrollIndicator = false
        canvasView.bouncesZoom = true
        let openingDrawing = model.takeOpeningDrawing()
        canvasView.drawing = openingDrawing
        if model.opensUnmeasured { measureOpeningInk(openingDrawing) }
        canvasView.delegate = self
        lastEdit = model.store.note(model.noteID)?.modified ?? Date()

        // Paper / PDF sits behind images, which sit behind transparent ink canvas.
        paperView.frame = view.bounds
        paperView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(paperView)

        imagesDisplay.frame = view.bounds
        imagesDisplay.setItems(model.initialImages)
        for item in model.initialImages {
            if let picture = model.unwrittenPictures[item.fileName] { imagesDisplay.cacheImage(picture, for: item.id) }
        }
        // Images Live couldn't draw yet were opened: their pages go again.
        imagesDisplay.onFullImagesOpened = { LiveShareService.shared.noteDidChange() }
        view.addSubview(imagesDisplay)

        view.addSubview(canvasView)

        imagesEditOverlay.frame = view.bounds
        imagesEditOverlay.setItems(model.initialImages)
        imagesEditOverlay.onChange = { [weak self] items, ended in
            guard let self else { return }
            self.imagesDisplay.setItems(items)
            if self.model.imageCount != items.count { self.model.imageCount = items.count }
            if ended { self.imagesChanged(items) }
        }
        imagesEditOverlay.onUndoableChange = { [weak self] before, after, name in
            self?.overlayActionFinished(NoteEdit(images: after), before: NoteEdit(images: before), actionName: name)
        }
        // A deleted image's file stays until the note closes: undo can bring it back.
        imagesEditOverlay.onDelete = nil
        view.addSubview(imagesEditOverlay)

        // Typed text boxes sit above ink and below sticky notes.
        textOverlay.frame = view.bounds
        textOverlay.setBoxes(model.initialTextBoxes)
        textOverlay.onChange = { [weak self] items, ended in
            if ended { self?.textBoxesChanged(items) }
        }
        textOverlay.onUndoableChange = { [weak self] before, after, name in
            self?.overlayActionFinished(NoteEdit(textBoxes: after), before: NoteEdit(textBoxes: before), actionName: name)
        }
        view.addSubview(textOverlay)

        // Study tape strips sit over ink/text so they can cover formulas & answers.
        tapeOverlay.frame = view.bounds
        tapeOverlay.setStrips(model.initialTapes)
        tapeOverlay.onChange = { [weak self] strips in
            self?.tapesChanged(strips)
        }
        tapeOverlay.onUndoableChange = { [weak self] before, after, name in
            self?.overlayActionFinished(NoteEdit(tapes: after), before: NoteEdit(tapes: before), actionName: name)
        }
        view.addSubview(tapeOverlay)

        // Collapsible sticky notes sit above the canvas as a passthrough overlay.
        stickyOverlay.frame = view.bounds
        stickyOverlay.setNotes(model.initialStickies)
        stickyOverlay.onChange = { [weak self] notes, _ in
            self?.stickiesChanged(notes)
        }
        stickyOverlay.onUndoableChange = { [weak self] before, after, name in
            self?.overlayActionFinished(NoteEdit(stickies: after), before: NoteEdit(stickies: before), actionName: name)
        }
        view.addSubview(stickyOverlay)

        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)

        FingerSelection.turnOff(in: canvasView)
        selection.install(on: canvasView)
        space.install(on: canvasView)
        space.onFinish = { [weak self] in self?.model.backToInk() }
        textOverlay.install(on: canvasView)
        // Covered study tape is peeled by a tap, so text boxes under it don't
        // take that tap (or open for editing).
        textOverlay.isCoveredByTape = { [weak self] point in
            self?.tapeOverlay.isCovered(canvasPoint: point) ?? false
        }
        tapeOverlay.install(on: canvasView)
        laser.install(on: canvasView)
        holdObserver.install(on: canvasView)
        holdObserver.onPencilLifted = { [weak self] in self?.pencilLifted() }
        noteUndoManager.willUndoOrRedo = { [weak self] in self?.prepareForUndoOrRedo() ?? false }
        noteUndoManager.didUndoOrRedo = { [weak self] in self?.updateUndoState() }
        bindModel()
        observeUndo()
        observeTextEditing()

        NotificationCenter.default.addObserver(self, selector: #selector(flushSave),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(flushSave),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        isLoading = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = canvasView.bounds.size
        guard size.width > 0 else { return }
        // The paper's layers never animate, so nothing on them may either: in
        // a rotation the ink would slide into place over paper already there.
        UIView.performWithoutAnimation {
            if size != lastLayoutSize { relayout(for: size) }
            refreshPaper()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        isOnScreen = true
        // Again: PencilKit may only have added its selection view by now.
        FingerSelection.turnOff(in: canvasView)
        claimKeyboard()
        LiveShareService.shared.attach(self)
    }

    /// A step that rebuilt the ink (a lasso move, Scribble to Erase, a page
    /// edit) keeps a whole drawing, about 8 MB on a long note. When memory runs
    /// out the oldest go: better than iOS ending the app. A short note's steps
    /// are too small to matter, and stay.
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        guard !noteUndoManager.isUndoing, !noteUndoManager.isRedoing,
              activeDrawing.strokes.count > 2000 else { return }
        noteUndoManager.levelsOfUndo = 5 // drops the older ones at once
        noteUndoManager.levelsOfUndo = Self.undoLevels
        updateUndoState()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
        resignFirstResponder()
        stickyOverlay.dismissKeyboard()
        textOverlay.dismissEditing()
        selection.cancelActiveDrag()
        space.cancel()
        laser.clear()
        laser.isEnabled = false
        flushSave()
        LiveShareService.shared.detach(self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        flushSave() // the canvas takes strokes while the note slides away
    }

    /// Fits the page to a canvas of a new size: the window was resized, the
    /// device was turned or folded, or the toolbar took another row.
    private func relayout(for size: CGSize) {
        let oldSize = lastLayoutSize
        // Until the note is on screen, every layout opens it where it was left.
        let opening = oldSize.width == 0 || !hasAppeared
        // Read before anything moves, as they are kept in place.
        let seen = visibleRect
        let spot = opening ? nil : workingSpot
        let relativeZoom = opening ? 1 : canvasView.zoomScale / (oldSize.width / PageLayout.canvasWidth)
        lastLayoutSize = size

        if size.width != oldSize.width || opening {
            let fit = size.width / PageLayout.canvasWidth
            canvasView.minimumZoomScale = fit * 0.5
            canvasView.maximumZoomScale = fit * 5
            canvasView.zoomScale = min(max(fit * relativeZoom, canvasView.minimumZoomScale), canvasView.maximumZoomScale)
            updateContentSize()
        }
        let z = canvasView.zoomScale
        let inset = canvasView.contentInset
        var offset = canvasView.contentOffset
        if opening || seen.isEmpty {
            let left = NoteViewState.position(for: model.noteID) ?? 0
            offset = CGPoint(x: -inset.left, y: left * z)
            // Past the pages known so far: gone to once the ink is measured.
            let reach = max(0, canvasView.contentSize.height - size.height)
            if opening, isMeasuringOpeningInk, offset.y > reach + 1 { unreachedPosition = left }
        } else if size.width != oldSize.width {
            // The spot being worked on stays where it was in the view, or else
            // the middle does (the top, when the note was at its top).
            let anchor = spot ?? CGPoint(x: seen.midX, y: seen.minY <= 1 ? seen.minY : seen.midY)
            offset = CGPoint(x: anchor.x * z - (anchor.x - seen.minX) / seen.width * size.width,
                             y: anchor.y * z - (anchor.y - seen.minY) / seen.height * size.height)
        } else if let spot, size.height < oldSize.height {
            // Only as far as it takes to keep the spot above the new bottom.
            let margin = min(60, size.height / 4)
            offset.y = max(seen.minY * z, spot.y * z + margin - size.height)
        }
        let maxX = max(-inset.left, canvasView.contentSize.width - size.width + inset.right)
        var maxY = max(0, canvasView.contentSize.height - size.height)
        // Text being edited may be scrolled past the end, clear of the keyboard.
        if Self.focusedText(in: view) != nil { maxY = max(maxY, offset.y) }
        let target = CGPoint(x: min(maxX, max(-inset.left, offset.x)), y: min(maxY, max(0, offset.y)))
        let moves = canvasView.contentOffset != target
        if moves { canvasView.contentOffset = target }
        positionRestored = true
        // Not for a change of height alone: the nudge would stop a scroll to a
        // page that was just added.
        if opening ? target.y > 0 : (moves || size.width != oldSize.width) { refreshInkTiles() }
    }

    /// Where the user is working, in drawing coordinates, if it is on screen:
    /// the caret while text is edited, else where the last stroke ended.
    private var workingSpot: CGPoint? {
        if let text = Self.focusedText(in: view), let end = text.selectedTextRange?.end {
            let caret = view.convert(text.caretRect(for: end), from: text)
            let z = max(canvasView.zoomScale, 0.01)
            let spot = CGPoint(x: visibleRect.minX + caret.midX / z, y: visibleRect.minY + caret.midY / z)
            if spot.x.isFinite, spot.y.isFinite, visibleRect.contains(spot) { return spot }
        }
        return lastStrokeEnd.flatMap { visibleRect.contains($0) ? $0 : nil }
    }

    private func refreshInkTiles() {
        DispatchQueue.main.async { [weak self] in
            guard let canvas = self?.canvasView else { return }
            let offset = canvas.contentOffset
            canvas.contentOffset = CGPoint(x: offset.x, y: offset.y + 1)
            canvas.layoutIfNeeded()
            canvas.contentOffset = offset
            canvas.layoutIfNeeded()
        }
    }

    private func updateContentSize() {
        let z = canvasView.zoomScale
        let size = CGSize(width: PageLayout.canvasWidth * z,
                          height: PageLayout.contentHeight(pageCount: model.pageCount) * z)
        if canvasView.contentSize != size {
            canvasView.contentSize = size
        }
        let side = max(0, (canvasView.bounds.width - size.width) / 2)
        if canvasView.contentInset.left != side {
            canvasView.contentInset = UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
        }
    }

    private func refreshPaper() {
        paperView.update(contentOrigin: canvasView.bounds.origin,
                         zoomScale: canvasView.zoomScale,
                         pageCount: model.pageCount,
                         style: model.paperStyle,
                         paperColor: model.paperColor,
                         pdfBackdrop: pdfBackdrop,
                         pdfPageMap: model.pdfPageMap)
        selection.layout()
        imagesDisplay.setNeedsDisplay()
        imagesEditOverlay.layoutHandles()
        textOverlay.layoutBoxes()
        tapeOverlay.setNeedsDisplay()
        stickyOverlay.layoutNotes()

        let z = max(canvasView.zoomScale, 0.01)
        // Not while a new size is being laid out: the canvas may have moved
        // by itself to fit it.
        if canvasView.bounds.size == lastLayoutSize {
            visibleRect = canvasView.bounds.applying(CGAffineTransform(scaleX: 1 / z, y: 1 / z))
        }
        let centerY = canvasView.bounds.midY / z
        pageInView = min(model.pageCount, PageLayout.pageIndex(atY: centerY) + 1)
        if pageInView != model.currentPage {
            DispatchQueue.main.async { [weak self] in
                // The page by now, not when this was queued: a zoom bouncing
                // back passes other pages on its way.
                guard let self, self.model.currentPage != self.pageInView else { return }
                self.model.currentPage = self.pageInView
                LiveShareService.shared.noteDidChange()
            }
        }
    }

    // MARK: Tools & Visibility

    private func bindModel() {
        let changes: [AnyPublisher<Void, Never>] = [
            model.$tool.map { _ in () }.eraseToAnyPublisher(),
            model.$selectionMode.map { _ in () }.eraseToAnyPublisher(),
            model.$colorIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$widthIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$highlighterColorIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$highlighterWidthIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$eraserMode.map { _ in () }.eraseToAnyPublisher(),
            model.$eraserSizeIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$fingerDrawing.map { _ in () }.eraseToAnyPublisher(),
            model.$annotationsHidden.map { _ in () }.eraseToAnyPublisher(),
            model.$inkHidden.map { _ in () }.eraseToAnyPublisher(),
            model.$stickiesHidden.map { _ in () }.eraseToAnyPublisher(),
            model.$textBoxesHidden.map { _ in () }.eraseToAnyPublisher(),
            model.$imagesHidden.map { _ in () }.eraseToAnyPublisher(),
            model.$tapesHidden.map { _ in () }.eraseToAnyPublisher(),
            model.$rulerActive.map { _ in () }.eraseToAnyPublisher(),
            model.$arrangingImages.map { _ in () }.eraseToAnyPublisher(),
            model.$tapeColor.map { _ in () }.eraseToAnyPublisher(),
            model.$scribbleToErase.map { _ in () }.eraseToAnyPublisher(),
            model.$circleToLasso.map { _ in () }.eraseToAnyPublisher(),
            model.$shapeSnapping.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.applyTool() }
            .store(in: &cancellables)

        model.$title.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { _ in LiveShareService.shared.noteDidChange() }
            .store(in: &cancellables)
    }

    private func applyTool() {
        applyAnnotationsVisibility()

        let tool = model.tool
        canvasView.drawingPolicy = model.fingerDrawing ? .anyInput : .pencilOnly
        switch tool {
        case .pen:
            canvasView.tool = PKInkingTool(.pen, color: model.penColor.uiColor, width: model.penWidth.points)
        case .highlighter:
            let ink = PKInkingTool.InkType.marker
            let color = model.highlighterColor.uiColor.withAlphaComponent(Highlighter.opacity)
            canvasView.tool = PKInkingTool(ink, color: color,
                                           width: Self.clamp(model.highlighterWidth.points, to: ink.validWidthRange))
        case .eraser:
            let type: PKEraserTool.EraserType = model.eraserMode == .pixel ? .bitmap : .vector
            canvasView.tool = PKEraserTool(type, width: Self.clamp(model.eraserSize.points, to: type.validWidthRange))
        case .box, .space, .tape, .laser:
            break
        }
        setTouchMode(tool, finger: model.fingerDrawing)
        refreshKnownStrokeCount()
    }

    private func applyAnnotationsVisibility() {
        let hideAll = model.annotationsHidden
        let hideInk = hideAll || model.inkHidden

        imagesDisplay.areHidden = hideAll || model.imagesHidden
        imagesEditOverlay.isEditing = model.arrangingImages && !hideAll && !model.imagesHidden
        tapeOverlay.areHidden = hideAll || model.tapesHidden
        stickyOverlay.areHidden = hideAll || model.stickiesHidden
        textOverlay.areHidden = hideAll || model.textBoxesHidden

        guard hideInk != wasAnnotationsHidden else { return }
        wasAnnotationsHidden = hideInk

        if hideInk {
            // Typing ends while its undo step can still be registered.
            stickyOverlay.dismissKeyboard()
            textOverlay.dismissEditing()
        }
        isApplyingInternalChange = true
        noteUndoManager.disableUndoRegistration()
        if hideInk {
            selection.cancelActiveDrag()
            selection.clear()
            hiddenDrawing = canvasView.drawing
            canvasView.drawing = PKDrawing()
        } else {
            let restored = hiddenDrawing ?? PKDrawing()
            hiddenDrawing = nil
            canvasView.drawing = restored
            refreshInkTiles()
        }
        noteUndoManager.enableUndoRegistration()
        isApplyingInternalChange = false
        refreshKnownStrokeCount(force: true)
    }

    private static func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        guard range.upperBound > range.lowerBound else { return value }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private func setTouchMode(_ tool: EditorTool, finger: Bool) {
        let inkAllowed = !model.annotationsHidden && !model.inkHidden && (tool == .pen || tool == .highlighter || tool == .eraser)
        canvasView.drawingGestureRecognizer.isEnabled = inkAllowed
        canvasView.isRulerActive = model.rulerActive && inkAllowed
        selection.mode = model.selectionMode
        selection.isEnabled = !model.annotationsHidden && !model.inkHidden && tool == .box
        selection.allowsFinger = finger
        space.isEnabled = !model.annotationsHidden && !model.inkHidden && tool == .space
        space.allowsFinger = finger
        tapeOverlay.setDrawingMode(!model.annotationsHidden && !model.tapesHidden && tool == .tape, allowsFinger: finger, color: model.tapeColor)
        laser.isEnabled = !model.annotationsHidden && tool == .laser
        laser.allowsFinger = finger
        holdObserver.allowsFinger = finger
        if tool != .box && !preservingCircleSelection {
            // A Pencil double-tap can switch tools in the middle of a move.
            if selection.isDragging { selection.cancelActiveDrag() }
            selection.clear()
        }
        preservingCircleSelection = false
    }

    // MARK: Apple Pencil double-tap and squeeze

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        handlePencilTap()
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        handlePencilTap()
    }

    private func handlePencilTap() {
        guard Date().timeIntervalSince(lastPencilTap) > 0.25 else { return }
        lastPencilTap = Date()
        perform(UIPencilInteraction.preferredTapAction)
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction,
                           didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }
        perform(UIPencilInteraction.preferredSqueezeAction)
    }

    /// Does what the user chose for the Pencil in Settings. Its palette
    /// choices need nothing: the tool's colours and widths are always in the
    /// toolbar. Off does nothing, and the system runs a shortcut itself.
    private func perform(_ action: UIPencilPreferredAction) {
        model.pencilWasUsed()
        switch action {
        case .switchEraser: model.toggleEraser()
        case .switchPrevious: model.switchToPreviousTool()
        default: break
        }
    }

    /// The Pencil left the page. Told to the model a moment later and only
    /// between strokes, as changing who may draw could end a stroke.
    private func pencilLifted() {
        guard !model.pencilSeen else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            let state = self.canvasView.drawingGestureRecognizer.state
            guard state != .began, state != .changed, !self.selection.isDragging else { return }
            self.model.pencilWasUsed()
        }
    }

    // MARK: Drawing changes & natural pen gestures

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        unreachedPosition = nil // the page mustn't move under the Pencil
        claimKeyboard()
        // They come before this stroke's step: above it, undoing one that
        // replaced the ink would leave the stroke out for good.
        registerWaitingStepsNow()
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        let z = max(canvasView.zoomScale, 0.01)
        lastStrokeEnd = holdObserver.lastLocation.map { CGPoint(x: $0.x / z, y: $0.y / z) }
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isLoading, !isApplyingInternalChange else { return }
        selection.clear() // stroke indices may have changed
        let holdDuration = holdObserver.consumeLastHoldDuration()

        // Pen gestures look at the one stroke just drawn. The stroke list is
        // read once, and only while a gesture is on: on a long note it is
        // tens of thousands of strokes.
        var newInk: CGRect?
        if gesturesEnabled {
            var strokes = canvasView.drawing.strokes
            let added = strokes.count - (knownStrokeCount ?? 0)
            let addedOne = knownStrokeCount != nil && added == 1
            knownStrokeCount = strokes.count
            // Null when nothing was added, as after an undo.
            newInk = Self.bounds(of: strokes.suffix(max(0, added)))
            // Taken off in place: `strokes` is then the strokes before it,
            // without copying the array.
            if addedOne, let candidate = strokes.popLast() {
                // Never act on ink that undo or redo put back.
                let canAct = !noteUndoManager.isUndoing && !noteUndoManager.isRedoing
                    && CACurrentMediaTime() >= gesturesPausedUntil
                    && Self.wasJustDrawn(candidate, heldFor: holdDuration)
                if canAct, handleNaturalGesture(candidate, existing: strokes, holdDuration: holdDuration) {
                    return
                }
            }
        } else {
            knownStrokeCount = nil
        }

        // Erasing never needs another page, but ink that Redo puts back may.
        if model.tool != .eraser || CACurrentMediaTime() < gesturesPausedUntil {
            growPagesIfNeeded(newInk: newInk)
        }
        markUnsaved(.ink)
        lastEdit = Date()
        LiveShareService.shared.noteDidChange()
    }

    /// Whether a pen gesture could act on the next stroke.
    private var gesturesEnabled: Bool {
        guard hiddenDrawing == nil, !selection.isDragging else { return false }
        switch model.tool {
        case .pen: return model.shapeSnapping || model.scribbleToErase || model.circleToLasso
        case .highlighter: return model.shapeSnapping
        default: return false
        }
    }

    /// Keeps `knownStrokeCount` while gestures are on. `force` recounts after
    /// the drawing was replaced; otherwise only a missing count is filled in.
    private func refreshKnownStrokeCount(force: Bool = false) {
        guard gesturesEnabled else {
            knownStrokeCount = nil
            return
        }
        if force || knownStrokeCount == nil {
            knownStrokeCount = canvasView.drawing.strokes.count
        }
    }

    /// Returns true if the stroke just drawn was consumed by Shape Snap,
    /// Scribble to Erase, or Circle to Lasso. `existing` is the drawing's
    /// strokes before `candidate`, its last stroke.
    private func handleNaturalGesture(_ candidate: PKStroke, existing: [PKStroke], holdDuration: CFTimeInterval) -> Bool {
        let strokeCount = existing.count + 1

        // 1. Hold-to-Snap Shape (highest priority when the user deliberately held still).
        // The hand-drawn stroke stays for a moment (and is saved as usual)
        // until the snap replaces it.
        if model.shapeSnapping && holdDuration >= ShapeHoldObserver.snapThreshold {
            if let snapped = PenGestures.recognizeShape(from: candidate, zoomScale: zoomScale) {
                lightHaptic.impactOccurred()
                snap(candidate, to: snapped, strokeCount: strokeCount)
            }
            return false
        }

        // A gesture whose stroke can't be taken off the undo stack is left as ink.

        // 2. Scribble to Erase (pen only — highlighting back and forth must never erase ink!)
        if model.tool == .pen,
           model.scribbleToErase,
           let hits = PenGestures.detectScribble(stroke: candidate, in: existing, zoomScale: zoomScale, isCovered: tapeOverlay.isCovered) {
            guard let base = popUndoStep(of: candidate, strokeCount: strokeCount) else { return false }
            let baseStrokes = base.strokes
            // The indices were found in `existing`; erase only if they still
            // name the same strokes.
            guard hits.allSatisfy({ baseStrokes.indices.contains($0) && Self.isSameStroke(baseStrokes[$0], existing[$0]) }) else {
                putBackPoppedStroke()
                return false
            }
            let hitSet = Set(hits)
            let kept = baseStrokes.enumerated().filter { !hitSet.contains($0.offset) }.map(\.element)
            let flashRect = candidate.renderBounds.insetBy(dx: -8, dy: -8)
            showErasePuff(at: flashRect)
            lightHaptic.impactOccurred()
            model.showToast("Erased \(hits.count == 1 ? "stroke" : "\(hits.count) strokes")")
            commit(PKDrawing(strokes: kept), previous: base, actionName: "Scribble Erase")
            return true
        }

        // 3. Circle to Lasso (pen only)
        if model.tool == .pen,
           model.circleToLasso,
           let match = PenGestures.detectLassoLoop(stroke: candidate, in: existing, zoomScale: zoomScale, isCovered: tapeOverlay.isCovered) {
            guard popUndoStep(of: candidate, strokeCount: strokeCount) != nil else { return false }
            clearRedoStack() // or Redo would put the ring back as ink
            refreshKnownStrokeCount(force: true)
            lightHaptic.impactOccurred()
            preservingCircleSelection = true
            model.tool = .box
            selection.selectFromCircleGesture(indices: match.enclosedIndices) { [weak self] in
                guard let self else { return }
                // Put the ring back as ink on top of whatever is there now.
                let current = self.canvasView.drawing
                self.commit(PKDrawing(strokes: current.strokes + [candidate]), previous: current, actionName: "Keep Circle")
            }
            model.showToast("Selected \(match.enclosedIndices.count == 1 ? "1 stroke" : "\(match.enclosedIndices.count) strokes")")
            return true
        }

        return false
    }

    /// Replaces the stroke just drawn with its snapped shape as an undo step of
    /// its own, above PencilKit's step for the stroke: Undo first brings back
    /// the hand-drawn stroke, and then removes it. The step is registered once
    /// the run-loop pass that ended the stroke has closed its undo group, as
    /// registering inside it would merge both steps into one.
    private func snap(_ candidate: PKStroke, to shape: PKStroke, strokeCount: Int, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self else { return }
            if self.noteUndoManager.groupingLevel > 0, attempt < 5 {
                self.snap(candidate, to: shape, strokeCount: strokeCount, attempt: attempt + 1)
                return
            }
            // Only if nothing happened meanwhile: the stroke is still the last
            // one, and no new stroke, undo or hiding is under way.
            let drawingState = self.canvasView.drawingGestureRecognizer.state
            guard self.hiddenDrawing == nil, !self.selection.isDragging,
                  !self.noteUndoManager.isUndoing, !self.noteUndoManager.isRedoing,
                  drawingState != .began, drawingState != .changed else { return }
            let current = self.canvasView.drawing
            var strokes = current.strokes
            guard strokes.count == strokeCount, let last = strokes.last, Self.isSameStroke(last, candidate) else { return }
            strokes[strokes.count - 1] = shape
            self.commit(PKDrawing(strokes: strokes), previous: current, actionName: "Snap Shape")
            self.model.showToast("Shape snapped")
        }
    }

    /// A stroke the user has just finished, rather than one PencilKit's undo
    /// or redo put back. `heldFor` is how long the Pencil rested before
    /// lifting, which PencilKit may not record as points.
    private static func wasJustDrawn(_ stroke: PKStroke, heldFor hold: CFTimeInterval) -> Bool {
        let path = stroke.path
        let ended = path.creationDate.addingTimeInterval(path.last?.timeOffset ?? 0)
        let sinceEnd = Date().timeIntervalSince(ended)
        return sinceEnd > -1 && sinceEnd < 2 + hold
    }

    /// PKStroke has no identity before iOS 27; these together tell strokes apart.
    private static func isSameStroke(_ a: PKStroke, _ b: PKStroke) -> Bool {
        a.renderBounds == b.renderBounds
            && a.path.count == b.path.count
            && a.path.creationDate == b.path.creationDate
    }

    /// Takes PencilKit's undo step for `candidate`, the stroke just drawn, off
    /// the stack, which also takes the stroke off the canvas, and returns the
    /// drawing without it. If the step on top turns out to be anything else,
    /// it is redone, so stack and canvas are as before, and nil is returned:
    /// the stroke then simply stays as ink.
    private func popUndoStep(of candidate: PKStroke, strokeCount: Int) -> PKDrawing? {
        guard noteUndoManager.canUndo, noteUndoManager.groupingLevel <= 1,
              !noteUndoManager.isUndoing, !noteUndoManager.isRedoing else { return nil }
        let wasInternal = isApplyingInternalChange
        isApplyingInternalChange = true
        defer { isApplyingInternalChange = wasInternal }
        // Undo registration stays on, so the step can be redone if it was the wrong one.
        noteUndoManager.undoStep()
        let after = canvasView.drawing
        let strokes = after.strokes
        if strokes.count == strokeCount - 1, !strokes.contains(where: { Self.isSameStroke($0, candidate) }) {
            return after
        }
        putBackPoppedStroke()
        return nil
    }

    /// Redoes the step `popUndoStep` just undid.
    private func putBackPoppedStroke() {
        guard noteUndoManager.canRedo else { return }
        let wasInternal = isApplyingInternalChange
        isApplyingInternalChange = true
        noteUndoManager.redoStep()
        isApplyingInternalChange = wasInternal
        refreshKnownStrokeCount(force: true)
    }

    /// Empties the redo stack: registering any step does, so register one that
    /// does nothing in a group of its own, and undo it without a redo. (Only
    /// removing its action would leave the empty group: an Undo doing nothing.)
    private func clearRedoStack() {
        let manager = noteUndoManager
        guard manager.canRedo else { return }
        let token = NSObject()
        if manager.groupingLevel == 0 {
            manager.groupsByEvent = false
            manager.beginUndoGrouping()
            manager.registerUndo(withTarget: token) { _ in }
            manager.endUndoGrouping()
            manager.disableUndoRegistration()
            manager.undoNestedGroup()
            manager.enableUndoRegistration()
            manager.groupsByEvent = true
        } else {
            manager.registerUndo(withTarget: token) { _ in }
            manager.removeAllActions(withTarget: token)
        }
        updateUndoState()
    }

    private func showErasePuff(at rect: CGRect) {
        let z = zoomScale
        let origin = canvasView.bounds.origin
        let screenRect = CGRect(x: rect.minX * z - origin.x,
                                y: rect.minY * z - origin.y,
                                width: max(28, rect.width * z),
                                height: max(28, rect.height * z))
        let puff = UIView(frame: screenRect)
        puff.backgroundColor = UIColor.systemGray3.withAlphaComponent(0.32)
        puff.layer.cornerRadius = min(screenRect.width, screenRect.height) * 0.45
        puff.isUserInteractionEnabled = false
        view.insertSubview(puff, aboveSubview: canvasView)
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut], animations: {
            puff.alpha = 0
            puff.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        }, completion: { _ in puff.removeFromSuperview() })
    }

    /// The strokes' own bounds are at hand, while `PKDrawing.bounds` measures
    /// all the ink again after every rebuild (about 90 ms on a long note).
    private static func bounds<Strokes: Sequence>(of strokes: Strokes) -> CGRect where Strokes.Element == PKStroke {
        strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
    }

    /// Adds pages so every stroke has one, plus a blank page after the last
    /// ink. `newInk` is the bounds of strokes just added to ink that already
    /// fits; without it the whole drawing is measured.
    private func growPagesIfNeeded(newInk: CGRect? = nil) {
        if newInk == nil { isMeasuringOpeningInk = false }
        let needed = PageLayout.pagesNeeded(for: newInk ?? Self.bounds(of: activeDrawing.strokes),
                                            pdfPageMap: model.pdfPageMap)
        guard needed > model.pageCount else { return }
        model.pageCount = needed
        if var map = model.pdfPageMap {
            while map.count < needed { map.append(nil) }
            model.pdfPageMap = map
        }
        markUnsaved(.pages)
        updateContentSize()
        refreshPaper()
    }

    /// Checks away from the main thread that the note has pages for all of
    /// its ink. The saved count is only short if it couldn't be saved.
    private func measureOpeningInk(_ drawing: PKDrawing) {
        isMeasuringOpeningInk = true
        let pdfPageMap = model.pdfPageMap
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let needed = PageLayout.pagesNeeded(for: drawing.bounds, pdfPageMap: pdfPageMap)
            DispatchQueue.main.async { self?.openingInkMeasured(needed) }
        }
    }

    private func openingInkMeasured(_ needed: Int) {
        let position = unreachedPosition
        unreachedPosition = nil
        // Measured again meanwhile, after a page was moved, say.
        guard isMeasuringOpeningInk else { return }
        isMeasuringOpeningInk = false
        guard needed > model.pageCount else { return }
        model.pageCount = needed
        // Opening a note writes nothing; but a save made since then has
        // stored the count that was too small.
        if hasSaved { markUnsaved(.pages, edits: false) }
        updateContentSize()
        if let position, !canvasView.isTracking, !canvasView.isDecelerating {
            let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
            canvasView.contentOffset.y = min(maxY, position * canvasView.zoomScale)
            refreshInkTiles()
        }
        refreshPaper()
        LiveShareService.shared.noteDidChange()
    }

    // MARK: Undoable edits

    /// The page count and the PDF page map, which always change together.
    struct PageState: Equatable {
        var count: Int
        var pdfPageMap: [Int?]?
    }

    /// The parts of the note one undoable edit changes. A part left nil is not
    /// touched by the edit, nor by its undo and redo, so undoing an older edit
    /// never reverts later work on another layer.
    struct NoteEdit: Equatable {
        var drawing: PKDrawing?
        var pages: PageState?
        var stickies: [StickyNote]?
        var textBoxes: [PageTextBox]?
        var images: [PageImage]?
        var tapes: [TapeStrip]?
        var bookmarks: Set<Int>?

        /// Whether it changes parts that are saved separately.
        var isLinked: Bool {
            let parts = [drawing != nil, pages != nil || bookmarks != nil, stickies != nil,
                         textBoxes != nil, images != nil, tapes != nil]
            return parts.filter { $0 }.count > 1
        }
    }

    private var currentPages: PageState {
        PageState(count: model.pageCount, pdfPageMap: model.pdfPageMap)
    }

    /// Replaces the ink as one undoable step.
    func commit(_ newDrawing: PKDrawing, previous: PKDrawing, actionName: String) {
        commit(NoteEdit(drawing: newDrawing), undo: NoteEdit(drawing: previous), actionName: actionName)
    }

    /// Applies `edit` as one undoable step; `undo` holds the same parts as
    /// they were before. Undo applies `undo` and registers `edit` as the redo.
    func commit(_ edit: NoteEdit, undo: NoteEdit, actionName: String) {
        let replaying = noteUndoManager.isUndoing || noteUndoManager.isRedoing
        if edit.drawing != nil, replaying || selection.isDragging {
            // Ink lifted for a move or resize would otherwise come back over
            // this edit when the drag ends, and be saved meanwhile.
            selection.cancelActiveDrag()
        }
        if replaying {
            if edit.drawing != nil {
                selection.clear() // its stroke indices belong to the ink being replaced
            }
        } else {
            commitOpenOverlaySteps()
        }
        registerUndo(edit, undo: undo, actionName: actionName)
        apply(edit)
    }

    /// Puts what was typed so far in a text box or sticky on the undo stack
    /// as its own step (editing continues), so steps never overlap: before
    /// Undo/Redo (see `prepareForUndoOrRedo`), and before any step the canvas
    /// registers itself.
    private func commitOpenOverlaySteps() {
        textOverlay.commitPendingUndoStep()
        stickyOverlay.commitPendingUndoStep()
    }

    /// Registers an edit that is already on screen (an overlay changed it).
    ///
    /// Every step registered in one pass of the run loop lands in that pass's
    /// undo group, and one Undo takes the whole group back. A step that comes
    /// while a group is open (typing in a text box or sticky, then the action
    /// that ended it: a collapse, Add Page, a lasso edit…) waits for the group
    /// to close, so each is an Undo of its own; waiting steps keep their
    /// order. (Ending the group early isn't possible: Foundation then throws
    /// at the end of the pass.)
    private func registerUndo(_ edit: NoteEdit, undo: NoteEdit, actionName: String) {
        let manager = noteUndoManager
        if !registeringBeforeUndo, !manager.isUndoing, !manager.isRedoing,
           !waitingSteps.isEmpty || manager.groupingLevel > 0 {
            waitingSteps.append(WaitingStep(edit: edit, undo: undo, actionName: actionName))
            registerWaitingStepSoon()
            return
        }
        registerNow(edit, undo: undo, actionName: actionName)
    }

    private func registerNow(_ edit: NoteEdit, undo: NoteEdit, actionName: String) {
        noteUndoManager.registerUndo(withTarget: self) { target in
            target.commit(undo, undo: edit, actionName: actionName)
        }
        noteUndoManager.setActionName(actionName)
        updateUndoState()
    }

    private struct WaitingStep {
        let edit: NoteEdit
        let undo: NoteEdit
        let actionName: String
    }

    /// Steps waiting for the open undo group to close, oldest first.
    private var waitingSteps: [WaitingStep] = []
    private var waitingStepScheduled = false
    private var waitingStepTries = 0
    /// True while Undo or Redo puts open work on the stack: it must be there
    /// before the undo runs, so nothing waits.
    private var registeringBeforeUndo = false

    private func registerWaitingStepSoon() {
        guard !waitingStepScheduled else { return }
        waitingStepScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self else { return }
            self.waitingStepScheduled = false
            self.registerWaitingStep()
        }
    }

    /// Registers the oldest waiting step once no undo group is open, or after
    /// about a second regardless: a step is never dropped.
    private func registerWaitingStep() {
        guard !waitingSteps.isEmpty else { return }
        if noteUndoManager.groupingLevel > 0, waitingStepTries < 50 {
            waitingStepTries += 1
            registerWaitingStepSoon()
            return
        }
        waitingStepTries = 0
        let step = waitingSteps.removeFirst()
        registerNow(step.edit, undo: step.undo, actionName: step.actionName)
        if !waitingSteps.isEmpty { registerWaitingStepSoon() }
    }

    /// Registers every waiting step right away (before Undo or Redo).
    private func registerWaitingStepsNow() {
        waitingStepTries = 0
        while !waitingSteps.isEmpty {
            let step = waitingSteps.removeFirst()
            registerNow(step.edit, undo: step.undo, actionName: step.actionName)
        }
    }

    private func apply(_ edit: NoteEdit) {
        if edit.isLinked { unsavedIsLinked = true }
        if let pages = edit.pages {
            if pages.count != model.pageCount {
                model.pageCount = pages.count
                updateContentSize()
                let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
                if canvasView.contentOffset.y > maxY { canvasView.contentOffset.y = maxY }
            }
            model.pdfPageMap = pages.pdfPageMap
            markUnsaved(.pages)
        }
        if let stickies = edit.stickies {
            lastStickies = stickies
            if stickies != stickyOverlay.notes {
                stickyOverlay.setNotes(stickies)
                if model.stickyCount != stickies.count { model.stickyCount = stickies.count }
                markUnsaved(.stickies)
            }
        }
        if let boxes = edit.textBoxes {
            lastBoxes = boxes
            if boxes != textOverlay.boxes {
                textOverlay.setBoxes(boxes)
                markUnsaved(.textBoxes)
                overlayVersion &+= 1
            }
        }
        if let requested = edit.images {
            let images = availableImages(requested)
            lastImages = images
            if images != imagesDisplay.items {
                imagesDisplay.setItems(images)
                imagesEditOverlay.setItems(images)
                if model.imageCount != images.count { model.imageCount = images.count }
                markUnsaved(.images)
                overlayVersion &+= 1
            }
            if images.isEmpty, model.arrangingImages { model.arrangingImages = false }
        }
        if var tapes = edit.tapes {
            // Peeling tape is viewing, not editing: it isn't undone, so keep
            // each strip's current peel state when strips come back.
            let revealed = Dictionary(tapeOverlay.strips.map { ($0.id, $0.isRevealed) }, uniquingKeysWith: { a, _ in a })
            for i in tapes.indices {
                if let isRevealed = revealed[tapes[i].id] { tapes[i].isRevealed = isRevealed }
            }
            lastTapes = tapes
            if tapes != tapeOverlay.strips {
                tapeOverlay.setStrips(tapes)
                if model.tapeCount != tapes.count { model.tapeCount = tapes.count }
                markUnsaved(.tapes, edits: false)
            }
        }
        if let bookmarks = edit.bookmarks, bookmarks != model.bookmarkedPages {
            model.bookmarkedPages = bookmarks
            // With the rest of the edit: after a page is inserted or deleted
            // the new bookmarks only fit the new ink.
            markUnsaved(.pages, edits: false)
        }
        if let drawing = edit.drawing {
            let wasInternal = isApplyingInternalChange
            isApplyingInternalChange = true
            noteUndoManager.disableUndoRegistration()
            // Where the ink is now, not where the settings say it will be
            // (visibility is applied a main-queue hop after they change).
            if hiddenDrawing != nil {
                hiddenDrawing = drawing
            } else {
                canvasView.drawing = drawing
            }
            noteUndoManager.enableUndoRegistration()
            isApplyingInternalChange = wasInternal
            refreshKnownStrokeCount(force: true)
            markUnsaved(.ink)
        }
        if edit.drawing != nil || edit.pages != nil {
            growPagesIfNeeded()
        }
        refreshPaper()
        updateUndoState()
        lastEdit = Date()
        LiveShareService.shared.noteDidChange()
    }

    // MARK: Overlay undo
    //
    // The overlays edit their own state. They report every change for saving
    // (onChange), and each finished user action, with the layer before and
    // after it, for undo (onUndoableChange; an editing session in a text box
    // or sticky is one action). The undo step puts the previous array back.

    /// A text box or sticky changed since its last undo step.
    private var typedSinceStep = false

    /// Registers a finished overlay action that is already on screen.
    private func overlayActionFinished(_ after: NoteEdit, before: NoteEdit, actionName: String) {
        typedSinceStep = false
        // Never while undo or redo is running: the step would land on the wrong stack.
        guard !noteUndoManager.isUndoing, !noteUndoManager.isRedoing, after != before else { return }
        registerUndo(after, undo: before, actionName: actionName)
    }

    private func stickiesChanged(_ notes: [StickyNote]) {
        guard notes != lastStickies else { return }
        lastStickies = notes
        typedSinceStep = true
        updateUndoState()
        if model.stickyCount != notes.count { model.stickyCount = notes.count }
        markUnsaved(.stickies)
        LiveShareService.shared.noteDidChange()
    }

    private func textBoxesChanged(_ boxes: [PageTextBox]) {
        guard boxes != lastBoxes else { return }
        lastBoxes = boxes
        typedSinceStep = true
        updateUndoState()
        markUnsaved(.textBoxes)
        overlayVersion &+= 1
        LiveShareService.shared.noteDidChange()
    }

    private func imagesChanged(_ items: [PageImage]) {
        guard items != lastImages else { return }
        lastImages = items
        markUnsaved(.images)
        overlayVersion &+= 1
        LiveShareService.shared.noteDidChange()
    }

    private func tapesChanged(_ strips: [TapeStrip]) {
        guard strips != lastTapes else { return }
        lastTapes = strips
        if model.tapeCount != strips.count { model.tapeCount = strips.count }
        // Saves the tape alone, peeling included, which isn't an edit.
        markUnsaved(.tapes, edits: false)
        LiveShareService.shared.noteDidChange() // a peel re-sends the page
    }

    /// Images whose file is still there (or still being written). An item
    /// whose file has gone can't be shown, so undo doesn't bring it back.
    private func availableImages(_ items: [PageImage]) -> [PageImage] {
        let folder = model.store.imagesFolderURL(for: model.noteID)
        let known = Set(imagesDisplay.items.map(\.fileName)).union(sessionImageFiles)
        let available = items.filter { item in
            known.contains(item.fileName)
                || FileManager.default.fileExists(atPath: folder.appendingPathComponent(item.fileName).path)
        }
        if available.count < items.count {
            model.showToast(items.count - available.count == 1 ? "An image couldn't be restored"
                                                               : "Some images couldn't be restored")
        }
        return available
    }

    /// Deletes the files of images removed in this session: a deleted image
    /// keeps its file while undo could bring it back, and the undo stack ends
    /// with the editor. Only files this editor knew as images are touched
    /// (what the note opened with, and what it added), never other files in
    /// the folder, such as those of entries a damaged images.json lost.
    private func removeUnusedImageFiles() {
        let store = model.store
        let noteID = model.noteID
        let known = Set(model.initialImages.map(\.fileName)).union(sessionImageFiles)
        let used = Set(lastImages.map(\.fileName))
        for name in known.subtracting(used) {
            store.deletePageImageFile(name, for: noteID)
        }
    }

    /// Bookmarks or un-bookmarks a page, as an undoable step.
    func toggleBookmark(_ page: Int) {
        var marks = model.bookmarkedPages
        let adding = !marks.contains(page)
        if adding { marks.insert(page) } else { marks.remove(page) }
        commit(NoteEdit(bookmarks: marks), undo: NoteEdit(bookmarks: model.bookmarkedPages),
               actionName: adding ? "Bookmark Page" : "Remove Bookmark")
        if unsaved == .pages { flushSave() } // no ink to wait for
    }

    func revealAllTapes() { tapeOverlay.revealAll() }
    func coverAllTapes() { tapeOverlay.coverAll() }

    func pickImage() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    /// Longest side, in pixels, of an inserted picture: plenty for a note, and
    /// a 48 MP photo would otherwise take about 190 MB once decoded. Half of a
    /// 12 MP photo's 4032: a JPEG can be decoded at half its size but not just
    /// above it, where the full-size bitmap would be made first.
    static let maxImagePixels: CGFloat = 2016

    func insertImage(_ picked: UIImage) {
        let image = Self.boundedImage(picked)
        if model.annotationsHidden { model.annotationsHidden = false }
        if model.imagesHidden { model.imagesHidden = false }
        let id = UUID()
        let fileName = "\(id.uuidString).png"
        newImageFiles[fileName] = .picture(image) // written with the list that names it

        let z = max(zoomScale, 0.01)
        let centerCanvas = CGPoint(x: canvasView.bounds.midX / z, y: canvasView.bounds.midY / z)
        let page = min(max(0, PageLayout.pageIndex(atY: centerCanvas.y)), model.pageCount - 1)
        let pageRect = PageLayout.pageRect(page)

        let maxW: CGFloat = 360
        let maxH: CGFloat = 360
        let aspect = image.size.width / max(image.size.height, 1)
        var w = maxW
        var h = w / max(aspect, 0.1)
        if h > maxH { h = maxH; w = h * aspect }

        var item = PageImage(id: id, pageIndex: page,
                             x: centerCanvas.x - pageRect.minX - w / 2,
                             y: centerCanvas.y - pageRect.minY - h / 2,
                             width: w, height: h, fileName: fileName)
        item.clampToPage()
        sessionImageFiles.insert(fileName)
        imagesDisplay.cacheImage(image, for: id)
        let old = imagesDisplay.items
        commit(NoteEdit(images: old + [item]), undo: NoteEdit(images: old), actionName: "Insert Image")
        model.arrangingImages = true
        model.showToast("Drag to place image")
    }

    func addTextBox() {
        if model.annotationsHidden { model.annotationsHidden = false }
        if model.textBoxesHidden { model.textBoxesHidden = false }
        let z = max(zoomScale, 0.01)
        let centerCanvas = CGPoint(x: canvasView.bounds.midX / z, y: canvasView.bounds.midY / z)
        let page = min(max(0, PageLayout.pageIndex(atY: centerCanvas.y)), model.pageCount - 1)
        let pageRect = PageLayout.pageRect(page)
        let localPoint = CGPoint(x: centerCanvas.x - pageRect.minX, y: centerCanvas.y - pageRect.minY)
        _ = textOverlay.addBox(on: page, at: localPoint)
    }

    func addStickyNote(color: StickyColor? = nil) {
        if model.annotationsHidden { model.annotationsHidden = false }
        if model.stickiesHidden { model.stickiesHidden = false }
        let z = max(zoomScale, 0.01)
        let centerCanvas = CGPoint(x: canvasView.bounds.midX / z, y: canvasView.bounds.midY / z)
        let page = min(max(0, PageLayout.pageIndex(atY: centerCanvas.y)), model.pageCount - 1)
        let pageRect = PageLayout.pageRect(page)
        let localPoint = CGPoint(x: centerCanvas.x - pageRect.minX, y: centerCanvas.y - pageRect.minY)
        _ = stickyOverlay.addNote(on: page, at: localPoint, color: color ?? model.stickyDefaultColor)
    }

    func collapseAllStickies() {
        stickyOverlay.collapseAll()
    }

    func expandAllStickies() {
        stickyOverlay.expandAll()
    }

    // MARK: Commands from the toolbar

    func undo() {
        if model.canUndo { showInkForUndo() }
        noteUndoManager.undo()
    }

    func redo() {
        if model.canRedo { showInkForUndo() }
        noteUndoManager.redo()
    }

    /// Hidden handwriting comes back before an undo or redo: PencilKit's steps
    /// act on the canvas, which holds a blank stand-in meanwhile, and a change
    /// nobody can see is no help.
    private func showInkForUndo() {
        guard hiddenDrawing != nil else { return }
        model.annotationsHidden = false
        model.inkHidden = false
        applyAnnotationsVisibility()
    }

    /// Runs before every Undo and Redo, from the toolbar or the system;
    /// returns false to refuse it.
    private func prepareForUndoOrRedo() -> Bool {
        // Ink lifted for a move goes back first: dropped after the undo, it
        // would bring back what the undo took away.
        if selection.isDragging { selection.cancelActiveDrag() }
        if space.isEnabled { space.cancel() }
        selection.dismiss()
        guard hiddenDrawing == nil else { return false }
        // Steps still waiting go on the stack first, then typing so far: the
        // step Undo takes back (new typing ends what can be redone).
        registeringBeforeUndo = true
        registerWaitingStepsNow()
        commitOpenOverlaySteps()
        registeringBeforeUndo = false
        typedSinceStep = false
        gesturesPausedUntil = CACurrentMediaTime() + 0.5
        return true
    }

    func selectAll() {
        if model.annotationsHidden { model.annotationsHidden = false }
        if model.inkHidden { model.inkHidden = false }
        applyAnnotationsVisibility()
        model.tool = .box
        selection.selectAll()
    }

    func paperStyleDidChange() {
        refreshPaper()
        cardIsStale = true
        scheduleSave()
        LiveShareService.shared.noteDidChange()
    }

    func addPage() {
        guard model.pageCount < PageLayout.maxPages else { return }
        var map = model.pdfPageMap
        if var m = map {
            while m.count < model.pageCount { m.append(nil) }
            m.append(nil)
            map = m
        }
        commit(NoteEdit(pages: PageState(count: model.pageCount + 1, pdfPageMap: map)),
               undo: NoteEdit(pages: currentPages), actionName: "Add Page")
        scrollToPage(model.pageCount - 1, animated: true)
    }

    /// Shows the page at `index` (from 0). Animating straight to a far page
    /// would scroll past, and render, every page in between, so that lands
    /// just short of it and animates only the last stretch.
    func scrollToPage(_ index: Int, animated: Bool) {
        let z = max(canvasView.zoomScale, 0.01)
        let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
        let top = index == 0 ? 0 : (PageLayout.pageRect(index).minY - PageLayout.pageGap / 2) * z
        let target = CGPoint(x: canvasView.contentOffset.x, y: min(max(0, top), maxY))
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            canvasView.setContentOffset(target, animated: false)
            savePosition()
            return
        }
        let current = PageLayout.pageIndex(atY: canvasView.bounds.midY / z)
        if abs(index - current) > 2 {
            let lead = min(canvasView.bounds.height / 2, PageLayout.pageStride * z)
            let start = index > current ? max(0, target.y - lead) : min(maxY, target.y + lead)
            canvasView.contentOffset = CGPoint(x: target.x, y: start)
        }
        canvasView.setContentOffset(target, animated: true)
    }

    func goToFirstPage() {
        scrollToPage(0, animated: true)
    }

    /// The last page with anything on it, not the blank one kept after it. In
    /// an empty note, the last page.
    func goToLastPage() {
        let last = model.pageCount - 1
        scrollToPage(min(last, lastUsedPage ?? last), animated: true)
    }

    /// The last page (from 0) with ink, a sticky note, text box, image, tape
    /// or PDF page on it.
    private var lastUsedPage: Int? {
        var used = overlayRects().map { PageLayout.pageIndex(atY: $0.midY) }
        let ink = Self.bounds(of: activeDrawing.strokes)
        if !ink.isEmpty { used.append(PageLayout.pageIndex(atY: ink.maxY)) }
        if let pdf = model.pdfPageMap?.lastIndex(where: { $0 != nil }) { used.append(pdf) }
        return used.max()
    }

    /// Every page-indexed layer as it is now, for the undo side of a page edit
    /// and the page thumbnails.
    var pageLayersNow: NoteEdit {
        NoteEdit(pages: currentPages,
                 stickies: stickyOverlay.notes,
                 textBoxes: textOverlay.boxes,
                 images: imagesDisplay.items,
                 tapes: tapeOverlay.strips,
                 bookmarks: model.bookmarkedPages)
    }

    /// Every page-indexed layer with a blank page inserted after page `index`.
    /// The ink is left to the caller.
    private func layersWithPage(insertedAfter index: Int) -> NoteEdit {
        var map = model.pdfPageMap
        if var m = map {
            while m.count < model.pageCount { m.append(nil) }
            m.insert(nil, at: min(index + 1, m.count))
            map = m
        }
        func shifted(_ page: Int) -> Int { page > index ? page + 1 : page }
        return NoteEdit(pages: PageState(count: model.pageCount + 1, pdfPageMap: map),
                        stickies: stickyOverlay.notes.map { var c = $0; c.pageIndex = shifted(c.pageIndex); return c },
                        textBoxes: textOverlay.boxes.map { var c = $0; c.pageIndex = shifted(c.pageIndex); return c },
                        images: imagesDisplay.items.map { var c = $0; c.pageIndex = shifted(c.pageIndex); return c },
                        tapes: tapeOverlay.strips.map { var c = $0; c.pageIndex = shifted(c.pageIndex); return c },
                        bookmarks: Set(model.bookmarkedPages.map(shifted)))
    }

    /// Where every sticky note, text box, image and tape strip is, in drawing
    /// coordinates, in that order.
    private func overlayRects() -> [CGRect] {
        func onPage(_ index: Int, _ rect: CGRect) -> CGRect {
            rect.offsetBy(dx: PageLayout.pageRect(index).minX, dy: PageLayout.pageRect(index).minY)
        }
        var rects = stickyOverlay.notes.map { n in
            let pill = CGSize(width: StickyNote.collapsedSize, height: StickyNote.collapsedSize)
            return onPage(n.pageIndex, n.isCollapsed ? CGRect(origin: CGPoint(x: n.x, y: n.y), size: pill) : n.shownFrame)
        }
        rects += textOverlay.boxes.map { onPage($0.pageIndex, $0.shownFrame) }
        rects += imagesDisplay.items.map { onPage($0.pageIndex, CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)) }
        rects += tapeOverlay.strips.map { t in
            onPage(t.pageIndex, CGRect(x: min(t.x1, t.x2), y: min(t.y1, t.y2),
                                       width: abs(t.x2 - t.x1), height: abs(t.y2 - t.y1))
                .insetBy(dx: -t.thickness / 2, dy: -t.thickness / 2))
        }
        return rects
    }

    /// Whether Insert Space at `y` on page `page` would move any overlay.
    func hasOverlays(below y: CGFloat, onPage page: Int) -> Bool {
        overlayRects().contains { $0.midY > y && PageLayout.pageIndex(atY: $0.midY) == page }
    }

    /// Adds `dy` of space at `y` on page `page`, as one undoable step: the ink,
    /// text boxes, images, sticky notes and tape below that point on the page
    /// move down, and what no longer fits goes to a new page after it (later
    /// pages move down a page). Returns false when that would pass the page
    /// limit.
    func insertSpace(_ dy: CGFloat, at y: CGFloat, page: Int) -> Bool {
        let before = activeDrawing
        let strokes = before.strokes
        let stickies = stickyOverlay.notes
        let boxes = textOverlay.boxes
        let images = imagesDisplay.items
        let tapes = tapeOverlay.strips

        let rects = strokes.map(\.renderBounds) + overlayRects()
        guard let plan = InsertSpace.plan(dy, at: y, page: page, boxes: rects, style: model.paperStyle,
                                          canAddPage: model.pageCount < PageLayout.maxPages) else { return false }
        guard plan.moves.contains(where: { $0 != .stays }) else { return true } // nothing to undo either
        let inkMoves = plan.moves.prefix(strokes.count).contains { $0 != .stays }

        var moves = plan.moves[...]
        func take(_ count: Int) -> [InsertSpace.Move] {
            let taken = Array(moves.prefix(count))
            moves = moves.dropFirst(count)
            return taken
        }
        /// A page-local y and page index after `move`.
        func moved(_ move: InsertSpace.Move, page index: Int, y local: CGFloat) -> (page: Int, y: CGFloat) {
            switch move {
            case .stays: return (index, local)
            case let .down(d): return (index, local + d)
            case let .toNextPage(d): return (index + 1, local + d - PageLayout.pageStride)
            }
        }

        let newStrokes = zip(strokes, take(strokes.count)).map { stroke, move -> PKStroke in
            let shift: CGFloat
            switch move {
            case .stays: return stroke
            case let .down(d), let .toNextPage(d): shift = d
            }
            var s = stroke
            s.transform = s.transform.concatenating(CGAffineTransform(translationX: 0, y: shift))
            return s
        }
        let newStickies = zip(stickies, take(stickies.count)).map { note, move -> StickyNote in
            guard move != .stays else { return note }
            var n = note
            (n.pageIndex, n.y) = moved(move, page: n.pageIndex, y: n.y)
            n.clampToPage()
            return n
        }
        let newBoxes = zip(boxes, take(boxes.count)).map { box, move -> PageTextBox in
            guard move != .stays else { return box }
            var b = box
            (b.pageIndex, b.y) = moved(move, page: b.pageIndex, y: b.y)
            b.clampToPage()
            return b
        }
        let newImages = zip(images, take(images.count)).map { image, move -> PageImage in
            guard move != .stays else { return image }
            var i = image
            (i.pageIndex, i.y) = moved(move, page: i.pageIndex, y: i.y)
            i.clampToPage()
            return i
        }
        let newTapes = zip(tapes, take(tapes.count)).map { tape, move -> TapeStrip in
            guard move != .stays else { return tape }
            var t = tape
            let top = min(t.y1, t.y2)
            let (newPage, newTop) = moved(move, page: t.pageIndex, y: top)
            t.pageIndex = newPage
            t.y1 += newTop - top
            t.y2 += newTop - top
            return t
        }

        // Only the layers that changed go into the step.
        var edit = NoteEdit(), undo = NoteEdit()
        if inkMoves { edit.drawing = PKDrawing(strokes: newStrokes); undo.drawing = before }
        if newStickies != stickies { edit.stickies = newStickies; undo.stickies = stickies }
        if newBoxes != boxes { edit.textBoxes = newBoxes; undo.textBoxes = boxes }
        if newImages != images { edit.images = newImages; undo.images = images }
        if newTapes != tapes { edit.tapes = newTapes; undo.tapes = tapes }
        if plan.addsPage {
            let added = layersWithPage(insertedAfter: page)
            edit.pages = added.pages
            edit.bookmarks = added.bookmarks
            undo.pages = currentPages
            undo.bookmarks = model.bookmarkedPages
        }
        commit(edit, undo: undo, actionName: "Insert Space")
        return true
    }

    func insertPage(after index: Int) {
        guard model.pageCount < PageLayout.maxPages else { return }
        let old = activeDrawing
        let shift = CGAffineTransform(translationX: 0, y: PageLayout.pageStride)
        let strokes = old.strokes.map { stroke -> PKStroke in
            guard PageLayout.pageIndex(atY: stroke.renderBounds.midY) > index else { return stroke }
            var s = stroke
            s.transform = s.transform.concatenating(shift)
            return s
        }
        var edit = layersWithPage(insertedAfter: index)
        edit.drawing = PKDrawing(strokes: strokes)
        var undo = pageLayersNow
        undo.drawing = old
        selection.clear()
        commit(edit, undo: undo, actionName: "Insert Page")
        scrollToPage(index + 1, animated: true)
    }

    func duplicatePage(_ index: Int) {
        guard model.pageCount < PageLayout.maxPages, index >= 0, index < model.pageCount else { return }
        let old = activeDrawing
        let shift = CGAffineTransform(translationX: 0, y: PageLayout.pageStride)
        var result: [PKStroke] = []
        for stroke in old.strokes {
            let p = PageLayout.pageIndex(atY: stroke.renderBounds.midY)
            if p <= index {
                result.append(stroke)
                if p == index {
                    var copy = stroke
                    copy.transform = copy.transform.concatenating(shift)
                    result.append(copy)
                }
            } else {
                var shifted = stroke
                shifted.transform = shifted.transform.concatenating(shift)
                result.append(shifted)
            }
        }

        var newMap = model.pdfPageMap
        if var map = newMap {
            while map.count < model.pageCount { map.append(nil) }
            map.insert(map[index], at: min(index + 1, map.count))
            newMap = map
        }

        /// Items on later pages move down a page; items on the page get a copy on the new one.
        func duplicated<T>(_ items: [T], page: KeyPath<T, Int>, copy: (T) -> T, shift: (T) -> T) -> [T] {
            var out: [T] = []
            for item in items {
                let p = item[keyPath: page]
                if p < index {
                    out.append(item)
                } else if p == index {
                    out.append(item)
                    out.append(copy(item))
                } else {
                    out.append(shift(item))
                }
            }
            return out
        }

        let newStickies = duplicated(stickyOverlay.notes, page: \.pageIndex,
                                     copy: { var d = $0; d.id = UUID(); d.pageIndex = index + 1; return d },
                                     shift: { var d = $0; d.pageIndex += 1; return d })
        let newBoxes = duplicated(textOverlay.boxes, page: \.pageIndex,
                                  copy: { var d = $0; d.id = UUID(); d.pageIndex = index + 1; return d },
                                  shift: { var d = $0; d.pageIndex += 1; return d })
        let sourcePictures = imagesDisplay.fullResolutionImages(of: imagesDisplay.items.filter { $0.pageIndex == index })
        let newImages = duplicated(imagesDisplay.items, page: \.pageIndex,
                                   copy: { img in
                                       let dupID = UUID()
                                       let dupFile = "\(dupID.uuidString).png"
                                       sessionImageFiles.insert(dupFile)
                                       // A byte copy, made with the save; the picture is shown until then.
                                       newImageFiles[dupFile] = .copy(of: img.fileName)
                                       if let picture = sourcePictures[img.id] {
                                           imagesDisplay.cacheImage(picture, for: dupID)
                                       }
                                       var d = img; d.id = dupID; d.fileName = dupFile; d.pageIndex = index + 1
                                       return d
                                   },
                                   shift: { var d = $0; d.pageIndex += 1; return d })
        let newTapes = duplicated(tapeOverlay.strips, page: \.pageIndex,
                                  copy: { var d = $0; d.id = UUID(); d.pageIndex = index + 1; return d },
                                  shift: { var d = $0; d.pageIndex += 1; return d })

        let edit = NoteEdit(drawing: PKDrawing(strokes: result),
                            pages: PageState(count: model.pageCount + 1, pdfPageMap: newMap),
                            stickies: newStickies,
                            textBoxes: newBoxes,
                            images: newImages,
                            tapes: newTapes,
                            bookmarks: Set(model.bookmarkedPages.map { $0 > index ? $0 + 1 : $0 }))
        var undo = pageLayersNow
        undo.drawing = old
        selection.clear()
        commit(edit, undo: undo, actionName: "Duplicate Page")
        scrollToPage(index + 1, animated: true)
    }

    /// Whether the page at `index` is the empty one always kept after the last
    /// writing: deleting it would only bring it straight back.
    func isKeptBlankPage(_ index: Int) -> Bool {
        guard index == model.pageCount - 1, !model.bookmarkedPages.contains(index),
              (lastUsedPage ?? 0) < index else { return false }
        return PageLayout.pagesNeeded(for: Self.bounds(of: activeDrawing.strokes),
                                      pdfPageMap: model.pdfPageMap) >= model.pageCount
    }

    func deletePage(_ index: Int) {
        guard model.pageCount > 1, index >= 0, index < model.pageCount else { return }
        let old = activeDrawing
        let shift = CGAffineTransform(translationX: 0, y: -PageLayout.pageStride)
        var kept: [PKStroke] = []
        for stroke in old.strokes {
            let page = PageLayout.pageIndex(atY: stroke.renderBounds.midY)
            if page == index { continue }
            var s = stroke
            if page > index { s.transform = s.transform.concatenating(shift) }
            kept.append(s)
        }

        var newMap = model.pdfPageMap
        if var map = newMap, index >= 0, index < map.count {
            map.remove(at: index)
            if map.isEmpty { map = [nil] }
            newMap = map
        }

        /// Items on the page go; items on later pages move up a page.
        func removed<T>(_ items: [T], page: WritableKeyPath<T, Int>) -> [T] {
            items.compactMap { item in
                let p = item[keyPath: page]
                if p == index { return nil }
                var copy = item
                if p > index { copy[keyPath: page] = p - 1 }
                return copy
            }
        }

        // Image files stay on disk while the deletion can be undone; files no
        // item refers to are removed when the note closes.
        let edit = NoteEdit(drawing: PKDrawing(strokes: kept),
                            pages: PageState(count: max(1, model.pageCount - 1), pdfPageMap: newMap),
                            stickies: removed(stickyOverlay.notes, page: \.pageIndex),
                            textBoxes: removed(textOverlay.boxes, page: \.pageIndex),
                            images: removed(imagesDisplay.items, page: \.pageIndex),
                            tapes: removed(tapeOverlay.strips, page: \.pageIndex),
                            bookmarks: Set(model.bookmarkedPages.compactMap { p -> Int? in
                                if p == index { return nil }
                                return p > index ? p - 1 : p
                            }))
        var undo = pageLayersNow
        undo.drawing = old
        selection.clear()
        commit(edit, undo: undo, actionName: "Delete Page")
    }

    // MARK: Undo state

    private func observeUndo() {
        let names: [Notification.Name] = [.NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange,
                                          .NSUndoManagerDidRedoChange, .NSUndoManagerWillCloseUndoGroup]
        for name in names {
            NotificationCenter.default.publisher(for: name, object: noteUndoManager)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateUndoState() }
                .store(in: &cancellables)
        }
    }

    private func updateUndoState() {
        // Typing isn't on the stack until it ends, but Undo puts it there first.
        let hasTyped = typedSinceStep && Self.focusedText(in: view) != nil
        let canUndo = noteUndoManager.canUndo || hasTyped
        let canRedo = noteUndoManager.canRedo
        if model.canUndo != canUndo { model.canUndo = canUndo }
        if model.canRedo != canRedo { model.canRedo = canRedo }
    }

    // MARK: Saving

    /// `edits` is false for a change that isn't work on the note itself: it
    /// is saved, but the note keeps its date (or it would jump to the top of
    /// Recents).
    private func markUnsaved(_ parts: NoteParts, edits: Bool = true) {
        unsaved.formUnion(parts)
        if edits { lastUnsavedEdit = Date() }
        scheduleSave()
    }

    /// Saves a moment after the last change, and during steady writing at
    /// least every few seconds. Every save writes all of the note's ink, so
    /// the longer the note, the longer both waits: 1 and 5 seconds for a
    /// short one, up to 4 and 10 at 20 MB.
    private func scheduleSave() {
        saveWork?.cancel()
        let since = unsavedSince ?? Date()
        unsavedSince = since
        let length = min(1, Double(model.store.inkSize(of: model.noteID)) / 20_000_000)
        let untilDue = since.addingTimeInterval(5 + 5 * length).timeIntervalSinceNow
        let work = DispatchWorkItem { [weak self] in self?.flushSave() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, min(1 + 3 * length, untilDue)), execute: work)
    }

    /// Hands the parts that changed, as they are on screen now, to the store,
    /// which writes them off the main thread (under a background task, so
    /// they finish when the app is being suspended) and keeps trying if it can't.
    @objc func flushSave() {
        savePosition()
        stickyOverlay.flushPendingChanges()
        textOverlay.flushPendingChanges()
        saveWork?.cancel()
        saveWork = nil
        unsavedSince = nil
        let parts = unsaved
        guard !parts.isEmpty || cardIsStale else { return }
        unsaved = []

        var save = NoteSave()
        if parts.contains(.ink) { save.drawing = activeDrawing }
        if !parts.isDisjoint(with: [.ink, .pages]) {
            save.pages = NotePages(count: model.pageCount, pdfPageMap: model.pdfPageMap, bookmarks: model.bookmarkedPages)
        }
        if parts.contains(.stickies) { save.stickies = stickyOverlay.notes }
        if parts.contains(.textBoxes) { save.textBoxes = textOverlay.boxes }
        if parts.contains(.images) { save.images = imagesDisplay.items }
        if parts.contains(.tapes) { save.tapes = tapeOverlay.strips }
        save.imageFiles = newImageFiles
        newImageFiles = [:]
        save.isLinked = unsavedIsLinked
        unsavedIsLinked = false
        save.edited = lastUnsavedEdit
        lastUnsavedEdit = nil
        // The library card shows the first page.
        let pageZero = PageZeroOverlays(stickyOverlay.notes, textOverlay.boxes, imagesDisplay.items, tapeOverlay.strips)
        if parts.contains(.ink) || cardIsStale || pageZero != thumbnailOverlays { save.cardInk = activeDrawing }
        cardIsStale = false
        thumbnailOverlays = pageZero
        hasSaved = true
        model.store.save(save, for: model.noteID)
    }

    // MARK: Scrolling & zooming

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        unreachedPosition = nil // the reader has gone somewhere else
        claimKeyboard()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        refreshPaper()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateContentSize()
        refreshPaper()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { savePosition() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        savePosition()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        savePosition()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        refreshPaper()
        savePosition()
    }

    private func savePosition() {
        guard positionRestored, unreachedPosition == nil else { return }
        NoteViewState.save(canvasView.contentOffset.y / max(canvasView.zoomScale, 0.01), for: model.noteID)
    }

    // MARK: Export & share

    func share(_ format: ExportFormat) {
        guard model.exportProgress == nil else { return }
        selection.clear()
        stickyOverlay.dismissKeyboard()
        textOverlay.dismissEditing()
        laser.clear() // it stays on: its tool is still selected
        flushSave()
        let drawing = format == .pdfClean ? PKDrawing() : activeDrawing
        let stickies = format == .pdfClean ? [] : stickyOverlay.notes
        let textBoxes = format == .pdfClean ? [] : textOverlay.boxes
        let pageImages = format == .pdfClean ? [] : imagesDisplay.items
        let imagesFolder = model.store.imagesFolderURL(for: model.noteID)
        let tapes = format == .pdfClean ? [] : tapeOverlay.strips
        let pageCount = model.pageCount
        let explicitPageCount: Int? = (model.hasPDF || format == .pdfClean) ? pageCount : nil
        let title = model.title
        let style = model.paperStyle
        let paperColor = model.paperColor
        let pdfURL = model.pdfURL
        let pdfPageMap = model.pdfPageMap
        model.exportProgress = 0
        let cancellation = ExportCancellation()
        model.exportCancellation = cancellation
        let model = self.model
        DispatchQueue.global(qos: .userInitiated).async {
            let progress: (Double) -> Void = { value in
                DispatchQueue.main.async { if model.exportProgress != nil { model.exportProgress = value } }
            }
            // Pictures are read from their files, which a new one may not have yet.
            model.store.waitForPendingWrites()
            let urls: [URL]
            do {
                switch format {
                case .pdf, .pdfClean:
                    urls = [try NoteExporter.makePDF(drawing: drawing,
                                                     title: title,
                                                     style: style,
                                                     paperColor: paperColor,
                                                     pdfURL: pdfURL,
                                                     pdfPageMap: pdfPageMap,
                                                     stickies: stickies,
                                                     textBoxes: textBoxes,
                                                     pageImages: pageImages,
                                                     imagesFolder: imagesFolder,
                                                     tapes: tapes,
                                                     pageCount: explicitPageCount,
                                                     cancellation: cancellation,
                                                     progress: progress)]
                case .png:
                    urls = try NoteExporter.makePNGs(drawing: drawing,
                                                     title: title,
                                                     style: style,
                                                     paperColor: paperColor,
                                                     pdfURL: pdfURL,
                                                     pdfPageMap: pdfPageMap,
                                                     stickies: stickies,
                                                     textBoxes: textBoxes,
                                                     pageImages: pageImages,
                                                     imagesFolder: imagesFolder,
                                                     tapes: tapes,
                                                     pageCount: explicitPageCount,
                                                     cancellation: cancellation,
                                                     progress: progress)
                }
            } catch is CancellationError {
                // The user tapped Cancel: the exporter removed its files.
                DispatchQueue.main.async {
                    model.exportProgress = nil
                    model.exportCancellation = nil
                }
                return
            } catch {
                DispatchQueue.main.async {
                    model.exportProgress = nil
                    model.exportCancellation = nil
                    SharePresenter.showError("Couldn't export the note", error)
                }
                return
            }
            DispatchQueue.main.async {
                model.exportProgress = nil
                model.exportCancellation = nil
                // Cancelled just as it finished: nothing to share after all,
                // so don't leave the finished export lying in tmp.
                guard !cancellation.isCancelled else {
                    NoteExporter.discard(urls)
                    return
                }
                let missing = cancellation.withoutBackground ? [title] : []
                SharePresenter.present(urls, notice: LibraryExporter.notice(skipped: [], withoutBackground: missing, incomplete: []),
                                       anchor: model.shareButtonFrame)
            }
        }
    }
}

// MARK: - PHPickerViewControllerDelegate

extension CanvasViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider else { return }
        let type = UTType.image.identifier
        guard provider.hasItemConformingToTypeIdentifier(type) else { return }
        // The photo is read at most 2048 px on its longest side straight from
        // its file (upright), so the full-size photo is never decoded.
        let deliver: (UIImage?) -> Void = { [weak self] image in
            DispatchQueue.main.async {
                guard let self else { return }
                if let image {
                    self.insertImage(image)
                    // The note may have been closed while the photo loaded.
                    if self.viewIfLoaded?.window == nil { self.flushSave() }
                } else {
                    self.model.showToast("Couldn't add that image")
                }
            }
        }
        provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
            // The file only exists during this call.
            if let url, let image = Self.downsampledImage(CGImageSourceCreateWithURL(url as CFURL, nil)) {
                deliver(image)
                return
            }
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                deliver(Self.downsampledImage(data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }))
            }
        }
    }

    /// The image in `source`, upright and at most `maxImagePixels` on its
    /// longest side, decoded without ever holding the full-size bitmap.
    static func downsampledImage(_ source: CGImageSource?) -> UIImage? {
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, // applies the EXIF orientation
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxImagePixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// `image` redrawn upright at most `maxImagePixels` on its longest side,
    /// for images that didn't come through `downsampledImage`.
    static func boundedImage(_ image: UIImage) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixels.width, pixels.height)
        guard longest > maxImagePixels || image.imageOrientation != .up, longest > 0 else { return image }
        let factor = min(1, maxImagePixels / longest)
        let size = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: - Live

extension CanvasViewController: LiveNoteSource {
    var liveNoteID: UUID { model.noteID }

    func liveSnapshot() -> LiveSnapshot? {
        guard !selection.isDragging else { return nil }
        return LiveSnapshot(noteID: model.noteID,
                            title: model.title,
                            style: model.paperStyle,
                            paperColor: model.paperColor,
                            drawing: activeDrawing,
                            pageCount: model.pageCount,
                            currentPage: max(1, min(model.currentPage, model.pageCount)),
                            editedAt: lastEdit,
                            pdfURL: model.pdfURL,
                            pdfPageMap: model.pdfPageMap,
                            textBoxes: textOverlay.boxes,
                            pageImages: imagesDisplay.items,
                            cachedImages: imagesDisplay.items.isEmpty ? [:] : imagesDisplay.liveImages,
                            overlayVersion: overlayVersion,
                            stickies: model.annotationsHidden || model.stickiesHidden ? [] : stickyOverlay.notes,
                            tapes: model.annotationsHidden || model.tapesHidden ? [] : tapeOverlay.strips)
    }
}

// MARK: - Passive Hold Observer (for Hold-to-Snap Shapes)

/// Observes how long the Pencil stays stationary at the end of a stroke without
/// ever blocking PencilKit's drawing, scrolling, or zooming gestures.
private final class ShapeHoldObserver: NSObject, UIGestureRecognizerDelegate {
    /// How long the Pencil must rest, within `stillRadius`, before lifting.
    static let snapThreshold: CFTimeInterval = 0.6
    /// Screen points the Pencil may wander while resting.
    static let stillRadius: CGFloat = 2
    private let recognizer = PassiveTouchObserver()

    /// Where the Pencil (or drawing finger) was last, in the canvas's content.
    var lastLocation: CGPoint? { recognizer.lastLocation }

    /// Called whenever an Apple Pencil leaves the page.
    var onPencilLifted: (() -> Void)? {
        get { recognizer.onPencilLifted }
        set { recognizer.onPencilLifted = newValue }
    }

    var allowsFinger = false {
        didSet {
            let types: [UITouch.TouchType] = allowsFinger ? [.pencil, .direct] : [.pencil]
            recognizer.allowedTouchTypes = types.map { NSNumber(value: $0.rawValue) }
        }
    }

    func install(on canvas: PKCanvasView) {
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        canvas.addGestureRecognizer(recognizer)
        allowsFinger = false
    }

    func consumeLastHoldDuration() -> CFTimeInterval {
        recognizer.consumeHoldDuration()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

private final class PassiveTouchObserver: UIGestureRecognizer {
    private weak var trackedTouch: UITouch?
    private var lastMovePoint: CGPoint?
    private(set) var lastLocation: CGPoint?
    private var stillSince: CFTimeInterval = 0
    private var completedHoldDuration: CFTimeInterval = 0
    var onPencilLifted: (() -> Void)?

    private func reportPencil(in touches: Set<UITouch>) {
        if touches.contains(where: { $0.type == .pencil }) { onPencilLifted?() }
    }

    func consumeHoldDuration() -> CFTimeInterval {
        let d = completedHoldDuration
        completedHoldDuration = 0
        return d
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, let touch = touches.first, let view else { return }
        trackedTouch = touch
        lastMovePoint = touch.location(in: view)
        lastLocation = lastMovePoint
        stillSince = CACurrentMediaTime()
        completedHoldDuration = 0
        state = .possible
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked = trackedTouch, touches.contains(tracked), let view else { return }
        let pt = tracked.location(in: view)
        lastLocation = pt
        if let last = lastMovePoint, hypot(pt.x - last.x, pt.y - last.y) > ShapeHoldObserver.stillRadius {
            lastMovePoint = pt
            stillSince = CACurrentMediaTime()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        reportPencil(in: touches)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        completedHoldDuration = max(0, CACurrentMediaTime() - stillSince)
        trackedTouch = nil
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        reportPencil(in: touches)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        completedHoldDuration = 0
        trackedTouch = nil
        state = .failed
    }

    override func reset() {
        trackedTouch = nil
        lastMovePoint = nil
        stillSince = 0
    }
}

// MARK: - Undo manager

/// The note's undo manager. Every Undo and Redo, from the toolbar or the
/// system (shake, three-finger swipe, ⌘Z, which call `undo()` and `redo()`
/// directly), runs `willUndoOrRedo` first: it may refuse, and otherwise puts
/// work still open (typing in a text box or sticky) on the stack, so that
/// work is what Undo takes back rather than being lost.
final class NoteUndoManager: UndoManager {
    /// Runs before every undo or redo; returning false skips it.
    var willUndoOrRedo: (() -> Bool)?
    /// Runs after every undo or redo.
    var didUndoOrRedo: (() -> Void)?

    override func undo() {
        guard willUndoOrRedo?() ?? true, canUndo else { return }
        super.undo()
        didUndoOrRedo?()
    }

    override func redo() {
        guard willUndoOrRedo?() ?? true, canRedo else { return }
        super.redo()
        didUndoOrRedo?()
    }

    /// Undoes the top step without `willUndoOrRedo`, for the editor's own
    /// bookkeeping (taking the step of a stroke just drawn off the stack).
    func undoStep() {
        super.undo()
    }

    /// Redoes the step `undoStep()` just undid, without `willUndoOrRedo`.
    func redoStep() {
        super.redo()
    }
}

// MARK: - Catching a coasting scroll

private final class CatchingCanvasView: PKCanvasView {
    // MARK: Accessibility
    //
    // PencilKit builds an accessibility element per stroke: any accessibility
    // client (VoiceOver, Voice Control, Switch Control, the Accessibility
    // Inspector) makes it walk every stroke of the note, over and over, on the
    // main thread; a long note then pins the CPU and stops responding. The
    // canvas is exposed as one element that takes touches directly instead, so
    // that tree is never built. Drawing is unaffected.

    override var isAccessibilityElement: Bool {
        get { true }
        set {}
    }

    override var accessibilityLabel: String? {
        get { "Handwriting canvas" }
        set {}
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get { .allowsDirectInteraction }
        set {}
    }

    override var accessibilityElements: [Any]? {
        get { nil }
        set {}
    }

    override func accessibilityElementCount() -> Int { 0 }

    override func accessibilityElement(at index: Int) -> Any? { nil }

    override func index(ofAccessibilityElement element: Any) -> Int { NSNotFound }

    // MARK: Scrolling

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .touches, isDecelerating {
            stopCoasting()
        }
        return super.hitTest(point, with: event)
    }

    private func stopCoasting() {
        let inset = adjustedContentInset
        let minX = -inset.left, minY = -inset.top
        let maxX = max(minX, contentSize.width - bounds.width + inset.right)
        let maxY = max(minY, contentSize.height - bounds.height + inset.bottom)
        let stopped = CGPoint(x: min(max(contentOffset.x, minX), maxX),
                              y: min(max(contentOffset.y, minY), maxY))
        setContentOffset(stopped, animated: false)
    }
}
