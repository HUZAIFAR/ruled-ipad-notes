import Combine
import PencilKit
import SwiftUI
import UIKit

enum EditorTool: String {
    case pen, highlighter, eraser, box, space, tape, laser
}

/// Pixel erases only what the eraser passes over; object removes whole strokes.
enum EraserMode: String, CaseIterable, Identifiable {
    case pixel, object
    var id: String { rawValue }
    var label: String { self == .pixel ? "Pixel" : "Object" }
}

struct EraserSize: Identifiable, Equatable {
    let id: Int
    let name: String
    let points: CGFloat
    let dot: CGFloat

    // PencilKit's pixel eraser won't go below about 16 points, so the sizes
    // start there and are spaced to stay clearly different.
    static let all: [EraserSize] = [
        EraserSize(id: 0, name: "Small", points: 16, dot: 7),
        EraserSize(id: 1, name: "Medium", points: 26, dot: 11),
        EraserSize(id: 2, name: "Large", points: 40, dot: 15),
        EraserSize(id: 3, name: "Extra Large", points: 64, dot: 19),
    ]
}

enum ExportFormat {
    case pdf, pdfClean, png
}

struct PenColor: Identifiable, Equatable {
    let id: String
    let name: String
    let uiColor: UIColor
    var color: Color { Color(uiColor: uiColor) }

    static let palette: [PenColor] = [
        PenColor(id: "black", name: "Black", uiColor: UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1)),
        PenColor(id: "blue", name: "Blue", uiColor: UIColor(red: 0.12, green: 0.37, blue: 0.86, alpha: 1)),
        PenColor(id: "red", name: "Red", uiColor: UIColor(red: 0.85, green: 0.17, blue: 0.19, alpha: 1)),
        PenColor(id: "green", name: "Green", uiColor: UIColor(red: 0.11, green: 0.58, blue: 0.33, alpha: 1)),
        PenColor(id: "orange", name: "Orange", uiColor: UIColor(red: 0.95, green: 0.52, blue: 0.10, alpha: 1)),
    ]
}

struct PenWidth: Identifiable, Equatable {
    let id: Int
    let name: String
    let points: CGFloat
    let dot: CGFloat

    static let all: [PenWidth] = [
        PenWidth(id: 0, name: "Fine", points: 1.6, dot: 4),
        PenWidth(id: 1, name: "Medium", points: 3.2, dot: 7),
        PenWidth(id: 2, name: "Bold", points: 6.0, dot: 11),
        PenWidth(id: 3, name: "Heavy", points: 10.5, dot: 15),
    ]
}

/// The highlighter's own colours and widths, and how see-through its ink is.
enum Highlighter {
    static let opacity: CGFloat = 0.5

    static let palette: [PenColor] = [
        PenColor(id: "yellow", name: "Yellow", uiColor: UIColor(red: 1.00, green: 0.88, blue: 0.10, alpha: 1)),
        PenColor(id: "green", name: "Green", uiColor: UIColor(red: 0.36, green: 0.86, blue: 0.40, alpha: 1)),
        PenColor(id: "pink", name: "Pink", uiColor: UIColor(red: 1.00, green: 0.42, blue: 0.68, alpha: 1)),
        PenColor(id: "blue", name: "Blue", uiColor: UIColor(red: 0.33, green: 0.70, blue: 1.00, alpha: 1)),
        PenColor(id: "orange", name: "Orange", uiColor: UIColor(red: 1.00, green: 0.62, blue: 0.16, alpha: 1)),
    ]

    static let widths: [PenWidth] = [
        PenWidth(id: 0, name: "Fine", points: 10, dot: 7),
        PenWidth(id: 1, name: "Medium", points: 16, dot: 11),
        PenWidth(id: 2, name: "Bold", points: 24, dot: 15),
        PenWidth(id: 3, name: "Heavy", points: 34, dot: 19),
    ]
}

/// State shared between the SwiftUI toolbar and the UIKit canvas.
final class NoteEditorModel: ObservableObject {
    let noteID: UUID
    let store: LibraryStore
    /// The ink read when the note opened, until the canvas takes it.
    private var openingDrawing: PKDrawing?
    let initialStickies: [StickyNote]
    let initialTextBoxes: [PageTextBox]
    let initialImages: [PageImage]
    let initialTapes: [TapeStrip]
    /// Pictures of this note whose files aren't written yet, by file name.
    let unwrittenPictures: [String: UIImage]
    /// The ink is too long to measure while the note opens (a third of a
    /// second for 24,000 strokes): `pageCount` is the saved one until the
    /// canvas has checked that the ink fits.
    let opensUnmeasured: Bool
    let hasPDF: Bool
    let pdfURL: URL?

    @Published var title: String
    @Published var tool: EditorTool = .pen {
        didSet {
            if tool == .pen || tool == .highlighter { lastInkTool = tool }
            if tool != oldValue { previousTool = oldValue }
            // Arranging images and the other tools are separate modes.
            if tool != oldValue && arrangingImages && !isEnteringArrange { arrangingImages = false }
            // The ruler is for drawing: other tools put it away (the eraser keeps it).
            if rulerActive && tool != .pen && tool != .highlighter && tool != .eraser { rulerActive = false }
        }
    }
    @Published var selectionMode: SelectionMode {
        didSet { defaults.set(selectionMode.rawValue, forKey: Keys.selectionMode) }
    }
    @Published var colorIndex: Int { didSet { defaults.set(colorIndex, forKey: Keys.color) } }
    @Published var widthIndex: Int { didSet { defaults.set(widthIndex, forKey: Keys.width) } }
    @Published var highlighterColorIndex: Int {
        didSet { defaults.set(highlighterColorIndex, forKey: Keys.highlighterColor) }
    }
    @Published var highlighterWidthIndex: Int {
        didSet { defaults.set(highlighterWidthIndex, forKey: Keys.highlighterWidth) }
    }
    @Published var eraserMode: EraserMode { didSet { defaults.set(eraserMode.rawValue, forKey: Keys.eraserMode) } }
    @Published var eraserSizeIndex: Int { didSet { defaults.set(eraserSizeIndex, forKey: Keys.eraserSize) } }
    @Published var paperStyle: PaperStyle {
        didSet {
            guard paperStyle != oldValue else { return }
            store.setPaperStyle(paperStyle, for: noteID)
            canvas?.paperStyleDidChange()
        }
    }
    @Published var paperColor: PaperColor {
        didSet {
            guard paperColor != oldValue else { return }
            store.setPaperColor(paperColor, for: noteID)
            canvas?.paperStyleDidChange()
        }
    }
    @Published var fingerDrawing: Bool {
        // Only what the user sets is kept as their choice.
        didSet { if !isFollowingPencil { defaults.set(fingerDrawing, forKey: Keys.finger) } }
    }
    /// An Apple Pencil has been used in Ruled on this device.
    private(set) var pencilSeen: Bool
    private var isFollowingPencil = false

    // Natural pen gestures
    @Published var scribbleToErase: Bool { didSet { defaults.set(scribbleToErase, forKey: Keys.scribbleToErase) } }
    @Published var circleToLasso: Bool { didSet { defaults.set(circleToLasso, forKey: Keys.circleToLasso) } }
    @Published var shapeSnapping: Bool { didSet { defaults.set(shapeSnapping, forKey: Keys.shapeSnapping) } }

    // Visibility & overlays
    @Published var rulerActive = false
    @Published var arrangingImages = false {
        didSet {
            // Arranging happens with the pen or highlighter in hand: entering
            // it leaves Select, Space, Tape, Laser or the eraser.
            guard arrangingImages, !oldValue, tool != .pen, tool != .highlighter else { return }
            isEnteringArrange = true
            tool = lastInkTool
            isEnteringArrange = false
        }
    }
    private var isEnteringArrange = false
    @Published var imageCount = 0
    @Published var tapeCount = 0
    @Published var tapeColor: TapeColor = .amber
    @Published var annotationsHidden = false
    @Published var inkHidden = false
    @Published var stickiesHidden = false
    @Published var textBoxesHidden = false
    @Published var imagesHidden = false
    @Published var tapesHidden = false
    /// True when any of the six flags above hides something.
    var isAnyLayerHidden: Bool {
        annotationsHidden || inkHidden || stickiesHidden || textBoxesHidden || imagesHidden || tapesHidden
    }

    func showAllLayers() {
        annotationsHidden = false
        inkHidden = false
        stickiesHidden = false
        textBoxesHidden = false
        imagesHidden = false
        tapesHidden = false
    }

    /// What is hidden, for the pill that brings it back.
    var hiddenLayersTitle: String {
        if annotationsHidden { return "Writing hidden" }
        let hidden = [(inkHidden, "Handwriting"), (stickiesHidden, "Sticky notes"), (textBoxesHidden, "Text boxes"),
                      (imagesHidden, "Images"), (tapesHidden, "Study tape")].filter { $0.0 }
        return hidden.count == 1 ? "\(hidden[0].1) hidden" : "\(hidden.count) layers hidden"
    }

    @Published var stickyCount: Int
    @Published var stickyDefaultColor: StickyColor = .yellow

    // PDF map & bookmarks
    var pdfPageMap: [Int?]?
    @Published var bookmarkedPages: Set<Int>

    @Published var pageCount: Int
    @Published var currentPage = 1
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var exportProgress: Double?
    /// Transient subtle status toast ("Erased", "Snapped Circle", etc.).
    @Published var statusToast: String?
    /// Window-space frame of the share button, used to anchor the share sheet popover.
    var shareButtonFrame: CGRect = .zero

    weak var canvas: CanvasViewController?

    /// The pen or the highlighter, whichever was picked last: the tool an
    /// Apple Pencil double-tap goes back to from the eraser.
    private var lastInkTool = EditorTool.pen
    /// The tool in use before this one.
    private var previousTool = EditorTool.eraser

    private let defaults = UserDefaults.standard
    private var storeWatch = Set<AnyCancellable>()

    /// Parts of this note whose files couldn't be read when it opened. They
    /// show empty, and the store keeps their files (plus a backup copy) from
    /// being saved over until the user chooses to start them fresh.
    @Published var unreadableLayers: Set<NoteLayer> = []
    /// Cancels the export in progress, if any.
    var exportCancellation: ExportCancellation?
    /// Saves of this note that didn't reach disk, for the editor to show one
    /// after the other. The store reports each part once per run of failures.
    @Published var saveFailures: [LibraryStore.SaveFailure] = []

    /// Lets the given unreadable parts be written again. Returns the parts
    /// that stay protected because no backup copy of them could be kept.
    @discardableResult
    func startFresh(_ layers: Set<NoteLayer>) -> Set<NoteLayer> {
        var kept: Set<NoteLayer> = []
        for layer in layers where !store.allowSavingOverUnreadableLayer(layer, for: noteID) {
            kept.insert(layer)
        }
        unreadableLayers = kept
        return kept
    }
    private enum Keys {
        static let color = "pen.color"
        static let width = "pen.width"
        static let highlighterColor = "highlighter.color"
        static let highlighterWidth = "highlighter.width"
        static let eraserMode = "eraser.mode.v2"
        static let eraserSize = "eraser.size"
        static let finger = "draw.withFinger"
        static let pencilSeen = "pencil.seen"
        static let selectionMode = "selection.mode"
        static let scribbleToErase = "gesture.scribbleToErase"
        static let circleToLasso = "gesture.circleToLasso"
        static let shapeSnapping = "gesture.shapeSnapping"
    }

    init(note: NoteMeta, store: LibraryStore) {
        noteID = note.id
        self.store = store
        title = note.title
        paperStyle = note.paperStyle
        paperColor = note.paperColor
        hasPDF = note.hasPDF
        pdfURL = note.hasPDF ? store.pdfURL(for: note.id) : nil
        pdfPageMap = note.pdfPageMap
        bookmarkedPages = note.bookmarkedPages

        let contents = store.loadNoteContents(for: note.id)
        let drawing = contents.drawing
        openingDrawing = drawing
        initialStickies = contents.stickies
        initialTextBoxes = contents.textBoxes
        initialImages = contents.images
        initialTapes = contents.tapes
        unwrittenPictures = contents.unwrittenPictures
        imageCount = contents.images.count
        tapeCount = contents.tapes.count
        stickyCount = contents.stickies.count
        // The audio controller loads audio.json later; read it now so an
        // unreadable index is already marked when the layers are snapshotted.
        _ = store.loadAudioRecordings(for: note.id)
        unreadableLayers = store.unreadableLayers(for: note.id)
        let minPages = max(note.pageCount, note.pdfPageMap?.count ?? 1)
        opensUnmeasured = store.inkSize(of: note.id) > 500_000
        pageCount = opensUnmeasured ? minPages
            : max(minPages, PageLayout.pagesNeeded(for: drawing.bounds, pdfPageMap: note.pdfPageMap))

        selectionMode = SelectionMode(rawValue: defaults.string(forKey: Keys.selectionMode) ?? "") ?? .lasso
        colorIndex = max(0, min(defaults.integer(forKey: Keys.color), PenColor.palette.count - 1))
        widthIndex = max(0, min(defaults.object(forKey: Keys.width) as? Int ?? 1, PenWidth.all.count - 1))
        highlighterColorIndex = max(0, min(defaults.integer(forKey: Keys.highlighterColor), Highlighter.palette.count - 1))
        highlighterWidthIndex = max(0, min(defaults.object(forKey: Keys.highlighterWidth) as? Int ?? 1,
                                    Highlighter.widths.count - 1))
        eraserMode = EraserMode(rawValue: defaults.string(forKey: Keys.eraserMode) ?? "") ?? .pixel
        eraserSizeIndex = max(0, min(defaults.object(forKey: Keys.eraserSize) as? Int ?? 1, EraserSize.all.count - 1))
        scribbleToErase = defaults.object(forKey: Keys.scribbleToErase) as? Bool ?? true
        // Off by default so circling answers/formulas never interrupts writing; toggleable in ••• › Pen Gestures.
        circleToLasso = defaults.object(forKey: Keys.circleToLasso) as? Bool ?? false
        shapeSnapping = defaults.object(forKey: Keys.shapeSnapping) as? Bool ?? true
        // A finger draws until an Apple Pencil is used, or as the user set it.
        pencilSeen = Self.pencilSeen(defaults)
        fingerDrawing = defaults.object(forKey: Keys.finger) as? Bool ?? !pencilSeen

        // Failed saves of this note are shown in the editor; others wait for
        // the library.
        store.$lastSaveError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] failure in
                guard let self, let failure, failure.noteID == self.noteID else { return }
                if self.store.lastSaveError == failure { self.store.lastSaveError = nil }
                self.saveFailures.append(failure)
            }
            .store(in: &storeWatch)
        store.$failingParts
            .map { $0[note.id] != nil }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] failing in
                if !failing { self?.showToast("Changes saved") }
            }
            .store(in: &storeWatch)
    }

    /// The note is closing: leaves a save that fails from here on for the
    /// library to show, as this editor no longer can.
    func stopShowingSaveFailures() {
        storeWatch = []
    }

    /// Whether an Apple Pencil has been used here. Not known on the first run
    /// of a version that keeps track: fingers didn't draw by default before
    /// it, so whoever has opened notes already is taken to have a Pencil, and
    /// their fingers go on scrolling.
    private static func pencilSeen(_ defaults: UserDefaults) -> Bool {
        if let seen = defaults.object(forKey: Keys.pencilSeen) as? Bool { return seen }
        #if targetEnvironment(simulator)
        let seen = false // the simulator has no Pencil
        #else
        let seen = NoteViewState.hasAnyPosition
        #endif
        defaults.set(seen, forKey: Keys.pencilSeen)
        return seen
    }

    /// An Apple Pencil was used on the page. The first time, a finger stops
    /// drawing, so that it scrolls and a resting hand leaves no ink, unless
    /// the user has set Draw with Finger themselves.
    func pencilWasUsed() {
        guard !pencilSeen else { return }
        pencilSeen = true
        defaults.set(true, forKey: Keys.pencilSeen)
        guard fingerDrawing, defaults.object(forKey: Keys.finger) == nil else { return }
        isFollowingPencil = true
        fingerDrawing = false
        isFollowingPencil = false
        showToast("Apple Pencil draws, fingers scroll. To draw with a finger too, turn on Draw with Finger in the ••• menu.",
                  for: 6)
    }

    /// Hands the note's ink to the canvas and lets go of it: kept here, it
    /// would pin every stroke of a long note while the canvas edits its own
    /// copy. Asked again, it reads the file again; it never returns an empty
    /// drawing in place of real ink, which the next save would write.
    func takeOpeningDrawing() -> PKDrawing {
        if let drawing = openingDrawing {
            openingDrawing = nil
            return drawing
        }
        return store.loadDrawing(for: noteID)
    }

    var penColor: PenColor { PenColor.palette[colorIndex] }
    var penWidth: PenWidth { PenWidth.all[widthIndex] }
    var highlighterColor: PenColor { Highlighter.palette[highlighterColorIndex] }
    var highlighterWidth: PenWidth { Highlighter.widths[highlighterWidthIndex] }
    var eraserSize: EraserSize { EraserSize.all[eraserSizeIndex] }

    var isCurrentPageBookmarked: Bool {
        bookmarkedPages.contains(currentPage - 1)
    }

    func pdfPageIndex(for notePage: Int) -> Int? {
        guard hasPDF, let map = pdfPageMap, notePage >= 0, notePage < map.count else { return nil }
        return map[notePage]
    }

    func toggleCurrentPageBookmark() {
        let index = currentPage - 1
        if let canvas {
            canvas.toggleBookmark(index) // undoable
        } else {
            if bookmarkedPages.contains(index) {
                bookmarkedPages.remove(index)
            } else {
                bookmarkedPages.insert(index)
            }
            store.setBookmarkedPages(bookmarkedPages, for: noteID)
        }
        showToast(bookmarkedPages.contains(index) ? "Page bookmarked" : "Bookmark removed")
    }

    func select(color index: Int) {
        colorIndex = index
        tool = .pen
    }

    func select(width index: Int) {
        widthIndex = index
        tool = .pen
    }

    func select(highlighterColor index: Int) {
        highlighterColorIndex = index
        tool = .highlighter
    }

    func select(highlighterWidth index: Int) {
        highlighterWidthIndex = index
        tool = .highlighter
    }

    func select(eraserSize index: Int) {
        eraserSizeIndex = index
        tool = .eraser
    }

    func select(eraserMode mode: EraserMode) {
        eraserMode = mode
        tool = .eraser
    }

    func select(selectionMode mode: SelectionMode) {
        selectionMode = mode
        tool = .box
    }

    /// Apple Pencil double-tap: flip between the eraser and the pen or
    /// highlighter, whichever was in use last.
    func toggleEraser() {
        tool = tool == .eraser ? lastInkTool : .eraser
    }

    /// The tool in use before this one, for a Pencil set to switch to it.
    func switchToPreviousTool() {
        tool = previousTool
    }

    /// Back to the pen or highlighter, after a tool that is used once.
    func backToInk() {
        tool = lastInkTool
    }

    private var toastToken = 0

    func showToast(_ message: String, for seconds: TimeInterval = 1.25) {
        toastToken &+= 1
        let token = toastToken
        statusToast = message
        UIAccessibility.post(notification: .announcement, argument: message)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.toastToken == token { self?.statusToast = nil }
        }
    }

    func rename(to newTitle: String) {
        store.renameNote(noteID, to: newTitle)
        title = store.note(noteID)?.title ?? title
    }
}
