import Combine
import PencilKit
import UIKit

/// One PencilKit canvas for the whole note. It scrolls and zooms itself; the
/// lined pages are drawn by `PaperBackgroundView` behind the ink.
final class CanvasViewController: UIViewController, PKCanvasViewDelegate, UIPencilInteractionDelegate {
    let model: NoteEditorModel
    let canvasView: PKCanvasView = CatchingCanvasView()
    private let paperView = PaperBackgroundView()
    private lazy var selection = BoxSelection(host: self)
    private let noteUndoManager = UndoManager()

    private var cancellables = Set<AnyCancellable>()
    private var lastLayoutWidth: CGFloat = 0
    /// False until the first layout has put the note back where it was left.
    /// Saving the position before then would overwrite it with the top.
    private var positionRestored = false
    private var isLoading = true
    private var hasUnsavedChanges = false
    private var saveWork: DispatchWorkItem?
    private var lastPencilTap = Date.distantPast
    /// When the ink last changed, reported to the Mac by Live.
    private var lastEdit = Date()

    init(model: NoteEditorModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        // A box move or page edit keeps two whole copies of the note for undo;
        // without a limit a long session holds hundreds of them.
        noteUndoManager.levelsOfUndo = 50
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var undoManager: UndoManager? { noteUndoManager }

    var zoomScale: CGFloat { canvasView.zoomScale }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light // ink must stay dark on white paper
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
        canvasView.delegate = self
        lastEdit = model.store.note(model.noteID)?.modified ?? Date()
        // The paper sits behind the transparent canvas, not inside it (see PaperBackgroundView).
        paperView.frame = view.bounds
        paperView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(paperView)
        view.addSubview(canvasView)

        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)

        selection.install(on: canvasView)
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
        flushSave()
        LiveShareService.shared.detach(self)
    }

    /// Fit the page width to the screen. On rotation keep the same relative
    /// zoom and the same spot of the note at the top of the screen. The first
    /// layout opens the note where it was last showing (the top if it is new).
    private func relayoutForWidth(_ width: CGFloat) {
        let firstLayout = lastLayoutWidth == 0
        let oldFit = firstLayout ? 1 : lastLayoutWidth / PageLayout.canvasWidth
        let relativeZoom = firstLayout ? 1 : canvasView.zoomScale / oldFit
        let topY = firstLayout ? NoteViewState.position(for: model.noteID) ?? 0
                               : canvasView.contentOffset.y / max(canvasView.zoomScale, 0.01)
        lastLayoutWidth = width

        let fit = width / PageLayout.canvasWidth
        canvasView.minimumZoomScale = fit * 0.5
        canvasView.maximumZoomScale = fit * 5
        canvasView.zoomScale = min(max(fit * relativeZoom, canvasView.minimumZoomScale), canvasView.maximumZoomScale)
        updateContentSize()
        let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
        canvasView.contentOffset = CGPoint(x: -canvasView.contentInset.left,
                                           y: min(maxY, max(0, topY * canvasView.zoomScale)))
        positionRestored = true
        // A note that opens part-way down is also a programmatic jump.
        if !firstLayout || canvasView.contentOffset.y > 0 { refreshInkTiles() }
    }

    /// After a programmatic zoom change (rotation) PencilKit only redraws its ink
    /// tiles at the new scale once the scroll position changes. At the top of a
    /// note the position doesn't change, so some ink would stay blank until the
    /// next scroll. Nudging the offset by a point and back forces the redraw.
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
        // Center the pages horizontally when zoomed out past the screen width.
        let side = max(0, (canvasView.bounds.width - size.width) / 2)
        if canvasView.contentInset.left != side {
            canvasView.contentInset = UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
        }
    }

    private func refreshPaper() {
        paperView.update(contentOrigin: canvasView.bounds.origin, zoomScale: canvasView.zoomScale,
                         pageCount: model.pageCount, style: model.paperStyle)
        selection.layout()

        let centerY = (canvasView.bounds.midY) / max(canvasView.zoomScale, 0.01)
        let page = min(model.pageCount, PageLayout.pageIndex(atY: centerY) + 1)
        if page != model.currentPage {
            model.currentPage = page
            LiveShareService.shared.noteDidChange()
        }
    }

    // MARK: Tools

    private func bindModel() {
        // @Published fires before the value changes, so apply on the next pass
        // of the main queue and read the settled values from the model.
        let changes: [AnyPublisher<Void, Never>] = [
            model.$tool.map { _ in () }.eraseToAnyPublisher(),
            model.$colorIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$widthIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$highlighterColorIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$highlighterWidthIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$eraserMode.map { _ in () }.eraseToAnyPublisher(),
            model.$eraserSizeIndex.map { _ in () }.eraseToAnyPublisher(),
            model.$fingerDrawing.map { _ in () }.eraseToAnyPublisher(),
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
        case .box:
            break
        }
        setBoxMode(tool == .box, finger: model.fingerDrawing)
    }

    private static func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        guard range.upperBound > range.lowerBound else { return value }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// In box mode PencilKit stops drawing and the box gesture takes the Pencil
    /// (or one finger when finger drawing is on). PencilKit's own scroll gesture
    /// is left alone: it only ever takes fingers, needing one finger in
    /// Pencil-only mode and two when finger drawing is on, so scrolling keeps
    /// working either way.
    private func setBoxMode(_ on: Bool, finger: Bool) {
        canvasView.drawingGestureRecognizer.isEnabled = !on
        selection.isEnabled = on
        selection.allowsFinger = finger
        if !on { selection.clear() }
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
        // Guard against both delegate methods firing for the same tap.
        guard Date().timeIntervalSince(lastPencilTap) > 0.25 else { return }
        lastPencilTap = Date()
        model.toggleEraser()
    }

    // MARK: Drawing changes

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isLoading else { return }
        if !selection.isCommitting && !selection.isDragging {
            selection.clear()
        }
        growPagesIfNeeded()
        scheduleSave()
        lastEdit = Date()
        LiveShareService.shared.noteDidChange()
        DispatchQueue.main.async { [weak self] in self?.updateUndoState() }
    }

    private func growPagesIfNeeded() {
        let needed = PageLayout.pagesNeeded(for: canvasView.drawing.bounds)
        guard needed > model.pageCount else { return }
        model.pageCount = needed
        updateContentSize()
        refreshPaper()
    }

    /// Replaces the whole drawing as one undoable step (box moves, deletes, page edits).
    func commit(_ newDrawing: PKDrawing, previous: PKDrawing, pageCount: Int? = nil, previousPageCount: Int? = nil, actionName: String) {
        let oldPages = previousPageCount ?? model.pageCount
        let newPages = pageCount ?? model.pageCount
        noteUndoManager.registerUndo(withTarget: self) { target in
            target.commit(previous, previous: newDrawing, pageCount: oldPages, previousPageCount: newPages, actionName: actionName)
        }
        noteUndoManager.setActionName(actionName)
        if newPages != model.pageCount {
            model.pageCount = newPages
            updateContentSize()
            // With a page gone the note may now end above where it was showing.
            let maxY = max(0, canvasView.contentSize.height - canvasView.bounds.height)
            if canvasView.contentOffset.y > maxY { canvasView.contentOffset.y = maxY }
        }
        canvasView.drawing = newDrawing
        refreshPaper()
        scheduleSave()
        updateUndoState()
        lastEdit = Date()
        LiveShareService.shared.noteDidChange()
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

    /// Redraws the paper and re-saves so the library thumbnail picks up the new style.
    func paperStyleDidChange() {
        refreshPaper()
        scheduleSave()
        LiveShareService.shared.noteDidChange()
    }

    func addPage() {
        guard model.pageCount < PageLayout.maxPages else { return }
        model.pageCount += 1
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
        // An animated jump is saved when its animation ends.
        if !animated { savePosition() }
    }

    func goToFirstPage() {
        scrollToPage(0, animated: true)
    }

    /// The last page with writing on it. Ruled keeps a blank page after the
    /// writing, so the very last page is rarely where you left off.
    func goToLastPage() {
        let ink = canvasView.drawing.bounds
        let last = model.pageCount - 1
        let page = ink.isNull || ink.isEmpty ? last : min(last, PageLayout.pageIndex(atY: ink.maxY))
        scrollToPage(page, animated: true)
    }

    /// Adds a blank page after page `index` and pushes later pages down. A
    /// stroke belongs to the page that holds its middle, as in `deletePage`.
    func insertPage(after index: Int) {
        guard model.pageCount < PageLayout.maxPages else { return }
        let old = canvasView.drawing
        let shift = CGAffineTransform(translationX: 0, y: PageLayout.pageStride)
        let strokes = old.strokes.map { stroke -> PKStroke in
            guard PageLayout.pageIndex(atY: stroke.renderBounds.midY) > index else { return stroke }
            var s = stroke
            s.transform = s.transform.concatenating(shift)
            return s
        }
        selection.clear()
        commit(PKDrawing(strokes: strokes), previous: old, pageCount: model.pageCount + 1, actionName: "Insert Page")
        scrollToPage(index + 1, animated: true)
    }

    /// Removes the page in the middle of the screen and pulls later pages up.
    func deleteCurrentPage() {
        deletePage(model.currentPage - 1)
    }

    /// Removes page `index` with its ink and pulls later pages up.
    func deletePage(_ index: Int) {
        let old = canvasView.drawing
        let shift = CGAffineTransform(translationX: 0, y: -PageLayout.pageStride)
        var kept: [PKStroke] = []
        for stroke in old.strokes {
            let page = PageLayout.pageIndex(atY: stroke.renderBounds.midY)
            if page == index { continue }
            var s = stroke
            if page > index { s.transform = s.transform.concatenating(shift) }
            kept.append(s)
        }
        let pages = max(1, model.pageCount - 1)
        selection.clear()
        commit(PKDrawing(strokes: kept), previous: old, pageCount: pages, actionName: "Delete Page")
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
        guard hasUnsavedChanges, !selection.isDragging else { return }
        hasUnsavedChanges = false
        model.store.saveDrawing(canvasView.drawing, pageCount: model.pageCount, for: model.noteID)
    }

    // MARK: Scrolling & zooming

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        refreshPaper()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateContentSize()
        refreshPaper()
    }

    // The position is saved whenever scrolling or zooming settles, not only on
    // close: reinstalling the app from Xcode kills it without any warning.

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

    /// Remembers the top of the viewport in drawing coordinates, so the note
    /// reopens here whatever the zoom or rotation was.
    private func savePosition() {
        guard positionRestored else { return }
        NoteViewState.save(canvasView.contentOffset.y / max(canvasView.zoomScale, 0.01), for: model.noteID)
    }

    // MARK: Export & share

    func share(_ format: ExportFormat) {
        guard model.exportProgress == nil else { return }
        selection.clear()
        flushSave()
        let drawing = canvasView.drawing
        let title = model.title
        let style = model.paperStyle
        model.exportProgress = 0
        let model = self.model
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let progress: (Double) -> Void = { value in
                DispatchQueue.main.async { if model.exportProgress != nil { model.exportProgress = value } }
            }
            let urls: [URL]
            do {
                switch format {
                case .pdf: urls = [try NoteExporter.makePDF(drawing: drawing, title: title, style: style, progress: progress)]
                case .png: urls = try NoteExporter.makePNGs(drawing: drawing, title: title, style: style, progress: progress)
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

// MARK: - Live

extension CanvasViewController: LiveNoteSource {
    var liveNoteID: UUID { model.noteID }

    func liveSnapshot() -> LiveSnapshot? {
        // Mid-drag, the moving strokes are out of the drawing (shown as a picture).
        guard !selection.isDragging else { return nil }
        return LiveSnapshot(noteID: model.noteID, title: model.title, style: model.paperStyle,
                            drawing: canvasView.drawing, pageCount: model.pageCount,
                            currentPage: max(1, min(model.currentPage, model.pageCount)),
                            editedAt: lastEdit)
    }
}

// MARK: - Catching a coasting scroll

/// A canvas that stops a coasting scroll the moment the Pencil (or a finger)
/// lands, so the touch writes instead of being lost to the scroll. PencilKit
/// won't start a stroke while the canvas is still moving, so the scroll is
/// stopped during hit-testing, before any gesture recognizer sees the touch.
private final class CatchingCanvasView: PKCanvasView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .touches, isDecelerating {
            stopCoasting()
        }
        return super.hitTest(point, with: event)
    }

    /// Halts the scroll where it is. If it was bouncing past the top or the
    /// end of the note, it settles at the edge instead of staying overscrolled.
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
