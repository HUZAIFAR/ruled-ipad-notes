import Combine
import PencilKit
import PhotosUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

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
    let noteUndoManager = UndoManager()
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)

    private var cancellables = Set<AnyCancellable>()
    private var lastLayoutWidth: CGFloat = 0
    private var positionRestored = false
    private var isLoading = true
    private var isApplyingInternalChange = false
    private var hasUnsavedChanges = false
    private var saveWork: DispatchWorkItem?
    private var lastPencilTap = Date.distantPast
    private var lastEdit = Date()
    private var overlayVersion = 0

    /// Previous stroke snapshot used to detect single-stroke natural pen gestures
    /// (Scribble to Erase, Circle to Lasso, Hold to Snap Shape).
    private var previousDrawing = PKDrawing()
    /// Holds the real drawing safely while `model.annotationsHidden` is true.
    private var hiddenDrawing: PKDrawing?
    private var wasAnnotationsHidden = false
    /// Avoids calling `selection.clear()` inside `applyTool()` during an automatic Circle-to-Lasso switch.
    private var preservingCircleSelection = false

    init(model: NoteEditorModel) {
        self.model = model
        self.pdfBackdrop = model.pdfURL.flatMap { PDFBackdrop(url: $0) }
        super.init(nibName: nil, bundle: nil)
        noteUndoManager.levelsOfUndo = 50
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var undoManager: UndoManager? { noteUndoManager }

    var zoomScale: CGFloat { canvasView.zoomScale }

    /// Always returns the real ink drawing, even when annotations are hidden.
    var activeDrawing: PKDrawing {
        hiddenDrawing ?? canvasView.drawing
    }

    var currentStickies: [StickyNote] {
        stickyOverlay.notes
    }

    var backdrop: PDFBackdrop? {
        pdfBackdrop
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light // ink must stay dark on light paper
        view.backgroundColor = PaperRenderer.deskColor

        canvasView.frame = view.bounds
        canvasView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvasView.backgroundColor = .clear
        canvasView.isOpaque = false
        canvasView.contentInsetAdjustmentBehavior = .never
        canvasView.alwaysBounceVertical = true
        canvasView.showsHorizontalScrollIndicator = false
        canvasView.bouncesZoom = true
        canvasView.drawing = model.initialDrawing
        previousDrawing = model.initialDrawing
        canvasView.delegate = self
        lastEdit = model.store.note(model.noteID)?.modified ?? Date()

        // Paper / PDF sits behind images, which sit behind transparent ink canvas.
        paperView.frame = view.bounds
        paperView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(paperView)

        imagesDisplay.frame = view.bounds
        imagesDisplay.setItems(model.initialImages)
        view.addSubview(imagesDisplay)

        view.addSubview(canvasView)

        imagesEditOverlay.frame = view.bounds
        imagesEditOverlay.setItems(model.initialImages)
        imagesEditOverlay.onChange = { [weak self] items, ended in
            guard let self else { return }
            self.imagesDisplay.setItems(items)
            self.model.imageCount = items.count
            if ended {
                self.overlayVersion &+= 1
                self.model.store.savePageImages(items, for: self.model.noteID)
                self.scheduleSave()
                LiveShareService.shared.noteDidChange()
            }
        }
        imagesEditOverlay.onDelete = { [weak self] removed in
            guard let self else { return }
            self.model.store.deletePageImageFile(removed.fileName, for: self.model.noteID)
        }
        view.addSubview(imagesEditOverlay)

        // Typed text boxes sit above ink and below sticky notes.
        textOverlay.frame = view.bounds
        textOverlay.setBoxes(model.initialTextBoxes)
        textOverlay.onChange = { [weak self] items, ended in
            guard let self else { return }
            if ended {
                self.overlayVersion &+= 1
                self.model.store.saveTextBoxes(items, for: self.model.noteID)
                self.scheduleSave()
                LiveShareService.shared.noteDidChange()
            }
        }
        view.addSubview(textOverlay)

        // Study tape strips sit over ink/text so they can cover formulas & answers.
        tapeOverlay.frame = view.bounds
        tapeOverlay.setStrips(model.initialTapes)
        tapeOverlay.onChange = { [weak self] strips in
            guard let self else { return }
            self.model.tapeCount = strips.count
            self.model.store.saveTapes(strips, for: self.model.noteID)
            self.scheduleSave()
        }
        view.addSubview(tapeOverlay)

        // Collapsible sticky notes sit above the canvas as a passthrough overlay.
        stickyOverlay.frame = view.bounds
        stickyOverlay.setNotes(model.initialStickies)
        stickyOverlay.onChange = { [weak self] notes, actionName in
            self?.handleStickiesChanged(notes, actionName: actionName)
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
        tapeOverlay.install(on: canvasView)
        laser.install(on: canvasView)
        holdObserver.install(on: canvasView)
        bindModel()
        observeUndo()

        NotificationCenter.default.addObserver(self, selector: #selector(flushSave),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(flushSave),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        isLoading = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = canvasView.bounds.width
        guard width > 0 else { return }
        if width != lastLayoutWidth {
            relayoutForWidth(width)
        }
        refreshPaper()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        LiveShareService.shared.attach(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stickyOverlay.dismissKeyboard()
        textOverlay.dismissEditing()
        selection.cancelActiveDrag()
        space.cancel()
        laser.clear()
        laser.isEnabled = false
        flushSave()
        LiveShareService.shared.detach(self)
    }

    private func relayoutForWidth(_ width: CGFloat) {
        let firstLayout = lastLayoutWidth == 0
        let oldFit = firstLayout ? 1 : lastLayoutWidth / PageLayout.canvasWidth
        let relativeZoom = firstLayout ? 1 : canvasView.zoomScale / oldFit
        let topY = firstLayout ? NoteViewState.position(for: model.noteID) ?? 0
                               : canvasView.contentOffset.y / max(canvasView.zoomScale, 0.01)
        let leftX = firstLayout ? 0
                                : (canvasView.contentOffset.x + canvasView.contentInset.left) / max(canvasView.zoomScale, 0.01)
        lastLayoutWidth = width

        let fit = width / PageLayout.canvasWidth
        canvasView.minimumZoomScale = fit * 0.5
        canvasView.maximumZoomScale = fit * 5
        canvasView.zoomScale = min(max(fit * relativeZoom, canvasView.minimumZoomScale), canvasView.maximumZoomScale)
        updateContentSize()
        let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
        let maxX = max(0, canvasView.contentSize.width - canvasView.bounds.width + canvasView.contentInset.right)
        let targetX = firstLayout ? -canvasView.contentInset.left
                                  : min(maxX, max(-canvasView.contentInset.left, leftX * canvasView.zoomScale - canvasView.contentInset.left))
        canvasView.contentOffset = CGPoint(x: targetX,
                                           y: min(maxY, max(0, topY * canvasView.zoomScale)))
        positionRestored = true
        if !firstLayout || canvasView.contentOffset.y > 0 { refreshInkTiles() }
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

        let centerY = canvasView.bounds.midY / max(canvasView.zoomScale, 0.01)
        let page = min(model.pageCount, PageLayout.pageIndex(atY: centerY) + 1)
        if page != model.currentPage {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.currentPage != page else { return }
                self.model.currentPage = page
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

        isApplyingInternalChange = true
        noteUndoManager.disableUndoRegistration()
        if hideInk {
            selection.cancelActiveDrag()
            selection.clear()
            stickyOverlay.dismissKeyboard()
            textOverlay.dismissEditing()
            hiddenDrawing = canvasView.drawing
            canvasView.drawing = PKDrawing()
            previousDrawing = PKDrawing()
        } else {
            let restored = hiddenDrawing ?? PKDrawing()
            hiddenDrawing = nil
            canvasView.drawing = restored
            previousDrawing = restored
            refreshInkTiles()
        }
        noteUndoManager.enableUndoRegistration()
        isApplyingInternalChange = false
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
        // Insert Space works with BOTH Pencil and finger (drawing is off while .space is active).
        space.allowsFinger = true
        tapeOverlay.setDrawingMode(!model.annotationsHidden && !model.tapesHidden && tool == .tape, allowsFinger: finger, color: model.tapeColor)
        laser.isEnabled = !model.annotationsHidden && tool == .laser
        laser.allowsFinger = finger
        holdObserver.allowsFinger = finger
        if tool != .box && !preservingCircleSelection { selection.clear() }
        preservingCircleSelection = false
    }

    // MARK: Apple Pencil double-tap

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
        model.toggleEraser()
    }

    // MARK: Drawing changes & natural pen gestures

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isLoading, !isApplyingInternalChange else { return }
        if !selection.isCommitting && !selection.isDragging {
            selection.clear()
        }

        // Handle natural pen gestures when a single new ink stroke completes.
        if !model.annotationsHidden,
           !model.inkHidden,
           !selection.isCommitting,
           !selection.isDragging,
           (model.tool == .pen || model.tool == .highlighter),
           tryHandleNaturalGesture(on: canvasView.drawing) {
            return
        }

        previousDrawing = canvasView.drawing
        growPagesIfNeeded()
        scheduleSave()
        lastEdit = Date()
        LiveShareService.shared.noteDidChange()
        DispatchQueue.main.async { [weak self] in self?.updateUndoState() }
    }

    /// Returns true if the newly drawn stroke was consumed by Shape Snap,
    /// Scribble-to-Erase, or Circle-to-Lasso.
    private func tryHandleNaturalGesture(on newDrawing: PKDrawing) -> Bool {
        let oldStrokes = previousDrawing.strokes
        let newStrokes = newDrawing.strokes
        guard newStrokes.count == oldStrokes.count + 1, let candidate = newStrokes.last else {
            return false
        }
        let baseDrawing = PKDrawing(strokes: oldStrokes)
        let holdDuration = holdObserver.consumeLastHoldDuration()

        // 1. Hold-to-Snap Shape (highest priority when the user deliberately held still)
        if model.shapeSnapping && holdDuration >= ShapeHoldObserver.snapThreshold {
            if let snapped = PenGestures.recognizeShape(from: candidate, zoomScale: zoomScale) {
                undoPencilKitLastStrokeIfPossible(expectedCount: newStrokes.count)
                let replaced = PKDrawing(strokes: oldStrokes + [snapped])
                lightHaptic.impactOccurred()
                model.showToast("Shape snapped")
                commitDrawingOnly(replaced, previous: baseDrawing, actionName: "Snap Shape")
                return true
            }
        }

        // 2. Scribble to Erase (pen only — highlighting back and forth must never erase ink!)
        if model.tool == .pen,
           model.scribbleToErase,
           let hits = PenGestures.detectScribble(stroke: candidate, in: oldStrokes, zoomScale: zoomScale) {
            undoPencilKitLastStrokeIfPossible(expectedCount: newStrokes.count)
            let hitSet = Set(hits)
            let kept = oldStrokes.enumerated().filter { !hitSet.contains($0.offset) }.map(\.element)
            let flashRect = candidate.renderBounds.insetBy(dx: -8, dy: -8)
            showErasePuff(at: flashRect)
            lightHaptic.impactOccurred()
            model.showToast("Erased \(hits.count == 1 ? "stroke" : "\(hits.count) strokes")")
            commitDrawingOnly(PKDrawing(strokes: kept), previous: baseDrawing, actionName: "Scribble Erase")
            return true
        }

        // 3. Circle to Lasso (pen only)
        if model.tool == .pen,
           model.circleToLasso,
           let match = PenGestures.detectLassoLoop(stroke: candidate, in: oldStrokes, zoomScale: zoomScale) {
            lightHaptic.impactOccurred()
            let savedRing = newDrawing
            undoPencilKitLastStrokeIfPossible(expectedCount: newStrokes.count)
            isApplyingInternalChange = true
            noteUndoManager.disableUndoRegistration()
            canvasView.drawing = baseDrawing
            noteUndoManager.enableUndoRegistration()
            previousDrawing = baseDrawing
            isApplyingInternalChange = false

            preservingCircleSelection = true
            model.tool = .box
            selection.selectFromCircleGesture(indices: match.enclosedIndices) { [weak self] in
                guard let self else { return }
                self.commitDrawingOnly(savedRing, previous: baseDrawing, actionName: "Keep Circle")
            }
            model.showToast("Selected \(match.enclosedIndices.count == 1 ? "1 stroke" : "\(match.enclosedIndices.count) strokes")")
            return true
        }

        return false
    }

    /// Pops PencilKit's automatic undo entry for the stroke that just triggered
    /// a natural pen gesture, avoiding double-undo / orphaned ring undo entries.
    private func undoPencilKitLastStrokeIfPossible(expectedCount: Int) {
        guard noteUndoManager.canUndo else { return }
        let before = canvasView.drawing.strokes.count
        guard before == expectedCount else { return }
        isApplyingInternalChange = true
        noteUndoManager.disableUndoRegistration()
        noteUndoManager.undo()
        noteUndoManager.enableUndoRegistration()
        isApplyingInternalChange = false
    }

    private func commitDrawingOnly(_ newDrawing: PKDrawing, previous: PKDrawing, actionName: String) {
        isApplyingInternalChange = true
        commit(newDrawing, previous: previous, actionName: actionName)
        isApplyingInternalChange = false
        previousDrawing = newDrawing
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

    private func growPagesIfNeeded() {
        let needed = PageLayout.pagesNeeded(for: activeDrawing.bounds)
        guard needed > model.pageCount else { return }
        model.pageCount = needed
        if var map = model.pdfPageMap {
            while map.count < needed { map.append(nil) }
            model.pdfPageMap = map
            model.store.setPDFPageMap(map, for: model.noteID)
        }
        updateContentSize()
        refreshPaper()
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
    struct NoteEdit {
        var drawing: PKDrawing?
        var pages: PageState?
        var stickies: [StickyNote]?
        var textBoxes: [PageTextBox]?
        var images: [PageImage]?
        var tapes: [TapeStrip]?
        var bookmarks: Set<Int>?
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
        noteUndoManager.registerUndo(withTarget: self) { target in
            target.commit(undo, undo: edit, actionName: actionName)
        }
        noteUndoManager.setActionName(actionName)
        apply(edit)
    }

    private func apply(_ edit: NoteEdit) {
        if let pages = edit.pages {
            if pages.count != model.pageCount {
                model.pageCount = pages.count
                updateContentSize()
                let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
                if canvasView.contentOffset.y > maxY { canvasView.contentOffset.y = maxY }
            }
            if model.pdfPageMap != pages.pdfPageMap {
                model.pdfPageMap = pages.pdfPageMap
                model.store.setPDFPageMap(pages.pdfPageMap, for: model.noteID)
            }
        }
        if let stickies = edit.stickies, stickies != stickyOverlay.notes {
            stickyOverlay.setNotes(stickies)
            model.stickyCount = stickies.count
            model.store.saveStickies(stickies, for: model.noteID)
        }
        if let boxes = edit.textBoxes, boxes != textOverlay.boxes {
            textOverlay.setBoxes(boxes)
            model.store.saveTextBoxes(boxes, for: model.noteID)
            overlayVersion &+= 1
        }
        if let images = edit.images, images != imagesDisplay.items {
            imagesDisplay.setItems(images)
            imagesEditOverlay.setItems(images)
            model.imageCount = images.count
            model.store.savePageImages(images, for: model.noteID)
            overlayVersion &+= 1
        }
        if var tapes = edit.tapes {
            // Peeling tape is viewing, not editing: it isn't undone, so keep
            // each strip's current peel state when strips come back.
            let revealed = Dictionary(tapeOverlay.strips.map { ($0.id, $0.isRevealed) }, uniquingKeysWith: { a, _ in a })
            for i in tapes.indices {
                if let isRevealed = revealed[tapes[i].id] { tapes[i].isRevealed = isRevealed }
            }
            if tapes != tapeOverlay.strips {
                tapeOverlay.setStrips(tapes)
                model.tapeCount = tapes.count
                model.store.saveTapes(tapes, for: model.noteID)
            }
        }
        if let bookmarks = edit.bookmarks, bookmarks != model.bookmarkedPages {
            model.bookmarkedPages = bookmarks
            model.store.setBookmarkedPages(bookmarks, for: model.noteID)
        }
        if let drawing = edit.drawing {
            isApplyingInternalChange = true
            noteUndoManager.disableUndoRegistration()
            if model.annotationsHidden || model.inkHidden {
                hiddenDrawing = drawing
            } else {
                canvasView.drawing = drawing
            }
            noteUndoManager.enableUndoRegistration()
            previousDrawing = drawing
            isApplyingInternalChange = false
        }
        if edit.drawing != nil || edit.pages != nil {
            growPagesIfNeeded()
        }
        refreshPaper()
        scheduleSave()
        updateUndoState()
        lastEdit = Date()
        LiveShareService.shared.noteDidChange()
    }

    // MARK: Sticky notes

    private func handleStickiesChanged(_ notes: [StickyNote], actionName: String?) {
        model.stickyCount = notes.count
        model.store.saveStickies(notes, for: model.noteID)
        scheduleSave()
        LiveShareService.shared.noteDidChange()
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

    func insertImage(_ image: UIImage) {
        if model.annotationsHidden { model.annotationsHidden = false }
        if model.imagesHidden { model.imagesHidden = false }
        let id = UUID()
        let fileName = "\(id.uuidString).png"
        model.store.writePageImageData(image, fileName: fileName, for: model.noteID)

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
        var list = imagesDisplay.items
        list.append(item)
        imagesDisplay.cacheImage(image, for: id)
        imagesDisplay.setItems(list)
        imagesEditOverlay.setItems(list)
        model.imageCount = list.count
        overlayVersion &+= 1
        model.store.savePageImages(list, for: model.noteID)
        model.arrangingImages = true
        model.showToast("Drag to place image")
        scheduleSave()
        LiveShareService.shared.noteDidChange()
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
        selection.clear()
        noteUndoManager.undo()
        updateUndoState()
    }

    func redo() {
        selection.clear()
        noteUndoManager.redo()
        updateUndoState()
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
        scheduleSave()
        LiveShareService.shared.noteDidChange()
    }

    func addPage() {
        guard model.pageCount < PageLayout.maxPages else { return }
        model.pageCount += 1
        if var map = model.pdfPageMap {
            map.append(nil)
            model.pdfPageMap = map
            model.store.setPDFPageMap(map, for: model.noteID)
        }
        updateContentSize()
        refreshPaper()
        scrollToPage(model.pageCount - 1, animated: true)
        scheduleSave()
        LiveShareService.shared.noteDidChange()
    }

    func scrollToPage(_ index: Int, animated: Bool) {
        let z = canvasView.zoomScale
        let y = index == 0 ? 0 : (PageLayout.pageRect(index).minY - PageLayout.pageGap / 2) * z
        let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
        canvasView.setContentOffset(CGPoint(x: canvasView.contentOffset.x, y: min(max(0, y), maxY)), animated: animated)
        if !animated { savePosition() }
    }

    func goToFirstPage() {
        scrollToPage(0, animated: true)
    }

    func goToLastPage() {
        scrollToPage(max(0, model.pageCount - 1), animated: true)
    }

    /// Every page-indexed layer as it is now, for the undo side of a page edit.
    private var pageLayersNow: NoteEdit {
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

    func commitInsertSpaceOverflow(newDrawing: PKDrawing, previous: PKDrawing, after index: Int) {
        guard model.pageCount < PageLayout.maxPages else { return }
        var edit = layersWithPage(insertedAfter: index)
        edit.drawing = newDrawing
        var undo = pageLayersNow
        undo.drawing = previous
        commit(edit, undo: undo, actionName: "Insert Space")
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
        let newImages = duplicated(imagesDisplay.items, page: \.pageIndex,
                                   copy: { img in
                                       let dupID = UUID()
                                       let dupFile = "\(dupID.uuidString).png"
                                       if let cached = imagesDisplay.cachedImages[img.id] {
                                           imagesDisplay.cacheImage(cached, for: dupID)
                                           model.store.writePageImageData(cached, fileName: dupFile, for: model.noteID)
                                       } else {
                                           model.store.copyPageImage(from: img.fileName, to: dupFile, for: model.noteID)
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

    func deleteCurrentPage() {
        deletePage(model.currentPage - 1)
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
        if model.canUndo != noteUndoManager.canUndo { model.canUndo = noteUndoManager.canUndo }
        if model.canRedo != noteUndoManager.canRedo { model.canRedo = noteUndoManager.canRedo }
    }

    // MARK: Saving

    private func scheduleSave() {
        hasUnsavedChanges = true
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushSave() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    @objc func flushSave() {
        savePosition()
        saveWork?.cancel()
        saveWork = nil
        stickyOverlay.flushPendingChanges()
        textOverlay.flushPendingChanges()
        if selection.isDragging { selection.cancelActiveDrag() }
        model.store.saveTextBoxes(textOverlay.boxes, for: model.noteID)
        model.store.savePageImages(imagesDisplay.items, for: model.noteID)
        guard hasUnsavedChanges else { return }
        hasUnsavedChanges = false
        model.store.saveDrawing(activeDrawing,
                                pageCount: model.pageCount,
                                for: model.noteID,
                                stickies: stickyOverlay.notes,
                                pdfPageMap: model.pdfPageMap)
    }

    // MARK: Scrolling & zooming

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
        savePosition()
    }

    private func savePosition() {
        guard positionRestored else { return }
        NoteViewState.save(canvasView.contentOffset.y / max(canvasView.zoomScale, 0.01), for: model.noteID)
    }

    // MARK: Export & share

    func share(_ format: ExportFormat) {
        guard model.exportProgress == nil else { return }
        selection.clear()
        stickyOverlay.dismissKeyboard()
        textOverlay.dismissEditing()
        laser.isEnabled = false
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
        let model = self.model
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let progress: (Double) -> Void = { value in
                DispatchQueue.main.async { if model.exportProgress != nil { model.exportProgress = value } }
            }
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
                                                     progress: progress)
                }
            } catch {
                DispatchQueue.main.async {
                    model.exportProgress = nil
                    self?.showError("Couldn't export the note", error)
                }
                return
            }
            DispatchQueue.main.async {
                model.exportProgress = nil
                self?.presentShareSheet(urls)
            }
        }
    }

    private func presentShareSheet(_ urls: [URL]) {
        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            let anchor = model.shareButtonFrame
            if anchor.isEmpty {
                popover.sourceRect = CGRect(x: view.bounds.maxX - 44, y: 0, width: 1, height: 1)
            } else {
                popover.sourceRect = view.convert(anchor, from: nil)
            }
            popover.permittedArrowDirections = [.up, .down]
        }
        present(sheet, animated: true)
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = UIAlertController(title: title, message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - PHPickerViewControllerDelegate

extension CanvasViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] obj, _ in
            guard let image = obj as? UIImage else { return }
            DispatchQueue.main.async {
                self?.insertImage(image)
            }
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
                            cachedImages: imagesDisplay.items.isEmpty ? [:] : imagesDisplay.cachedImages.compactMapValues(\.cgImage),
                            overlayVersion: overlayVersion)
    }
}

// MARK: - Passive Hold Observer (for Hold-to-Snap Shapes)

/// Observes how long the Pencil stays stationary at the end of a stroke without
/// ever blocking PencilKit's drawing, scrolling, or zooming gestures.
private final class ShapeHoldObserver: NSObject, UIGestureRecognizerDelegate {
    static let snapThreshold: CFTimeInterval = 0.36
    private let recognizer = PassiveTouchObserver()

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
    private var stillSince: CFTimeInterval = 0
    private var completedHoldDuration: CFTimeInterval = 0

    func consumeHoldDuration() -> CFTimeInterval {
        let d = completedHoldDuration
        completedHoldDuration = 0
        return d
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, let touch = touches.first, let view else { return }
        trackedTouch = touch
        lastMovePoint = touch.location(in: view)
        stillSince = CACurrentMediaTime()
        completedHoldDuration = 0
        state = .possible
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked = trackedTouch, touches.contains(tracked), let view else { return }
        let pt = tracked.location(in: view)
        if let last = lastMovePoint, hypot(pt.x - last.x, pt.y - last.y) > 5.0 {
            lastMovePoint = pt
            stillSince = CACurrentMediaTime()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        completedHoldDuration = max(0, CACurrentMediaTime() - stillSince)
        trackedTouch = nil
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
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
