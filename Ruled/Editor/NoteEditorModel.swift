import PencilKit
import SwiftUI
import UIKit

enum EditorTool: String {
    case pen, highlighter, eraser, box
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
    case pdf, png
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
    /// Opacity of highlighter ink, from 0 (invisible) to 1 (solid). This is
    /// the one number to tune if highlights look too faint or hide the writing.
    static let opacity: CGFloat = 0.5

    static let palette: [PenColor] = [
        PenColor(id: "yellow", name: "Yellow", uiColor: UIColor(red: 1.00, green: 0.88, blue: 0.10, alpha: 1)),
        PenColor(id: "green", name: "Green", uiColor: UIColor(red: 0.36, green: 0.86, blue: 0.40, alpha: 1)),
        PenColor(id: "pink", name: "Pink", uiColor: UIColor(red: 1.00, green: 0.42, blue: 0.68, alpha: 1)),
        PenColor(id: "blue", name: "Blue", uiColor: UIColor(red: 0.33, green: 0.70, blue: 1.00, alpha: 1)),
        PenColor(id: "orange", name: "Orange", uiColor: UIColor(red: 1.00, green: 0.62, blue: 0.16, alpha: 1)),
    ]

    // Much wider than the pen's: a highlight goes over a line of writing,
    // and the lines are ruled 32 points apart.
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
    let initialDrawing: PKDrawing

    @Published var title: String
    @Published var tool: EditorTool = .pen {
        didSet { if tool == .pen || tool == .highlighter { lastInkTool = tool } }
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
    @Published var fingerDrawing: Bool { didSet { defaults.set(fingerDrawing, forKey: Keys.finger) } }

    @Published var pageCount: Int
    @Published var currentPage = 1
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var exportProgress: Double?
    /// Window-space frame of the share button, used to anchor the share sheet popover.
    var shareButtonFrame: CGRect = .zero

    weak var canvas: CanvasViewController?

    /// The pen or the highlighter, whichever was picked last: the tool an
    /// Apple Pencil double-tap goes back to from the eraser.
    private var lastInkTool = EditorTool.pen

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let color = "pen.color"
        static let width = "pen.width"
        static let highlighterColor = "highlighter.color"
        static let highlighterWidth = "highlighter.width"
        // A fresh key so everyone starts on the pixel eraser.
        static let eraserMode = "eraser.mode.v2"
        static let eraserSize = "eraser.size"
        static let finger = "draw.withFinger"
    }

    init(note: NoteMeta, store: LibraryStore) {
        noteID = note.id
        self.store = store
        title = note.title
        paperStyle = note.paperStyle
        let drawing = store.loadDrawing(for: note.id)
        initialDrawing = drawing
        pageCount = max(note.pageCount, PageLayout.pagesNeeded(for: drawing.bounds))

        colorIndex = min(defaults.integer(forKey: Keys.color), PenColor.palette.count - 1)
        widthIndex = min(defaults.object(forKey: Keys.width) as? Int ?? 1, PenWidth.all.count - 1)
        highlighterColorIndex = min(defaults.integer(forKey: Keys.highlighterColor), Highlighter.palette.count - 1)
        highlighterWidthIndex = min(defaults.object(forKey: Keys.highlighterWidth) as? Int ?? 1,
                                    Highlighter.widths.count - 1)
        eraserMode = EraserMode(rawValue: defaults.string(forKey: Keys.eraserMode) ?? "") ?? .pixel
        eraserSizeIndex = min(defaults.object(forKey: Keys.eraserSize) as? Int ?? 1, EraserSize.all.count - 1)
        #if targetEnvironment(simulator)
        let fingerDefault = true // the simulator has no Pencil
        #else
        let fingerDefault = false
        #endif
        fingerDrawing = defaults.object(forKey: Keys.finger) as? Bool ?? fingerDefault
    }

    var penColor: PenColor { PenColor.palette[colorIndex] }
    var penWidth: PenWidth { PenWidth.all[widthIndex] }
    var highlighterColor: PenColor { Highlighter.palette[highlighterColorIndex] }
    var highlighterWidth: PenWidth { Highlighter.widths[highlighterWidthIndex] }
    var eraserSize: EraserSize { EraserSize.all[eraserSizeIndex] }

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

    /// Apple Pencil double-tap: flip between the eraser and the pen or
    /// highlighter, whichever was in use last.
    func toggleEraser() {
        tool = tool == .eraser ? lastInkTool : .eraser
    }

    func rename(to newTitle: String) {
        store.renameNote(noteID, to: newTitle)
        title = store.note(noteID)?.title ?? title
    }
}
