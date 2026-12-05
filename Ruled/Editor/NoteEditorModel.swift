import PencilKit
import SwiftUI
import UIKit

enum EditorTool: String {
    case pen, eraser, box
}

enum EraserMode: String, CaseIterable, Identifiable {
    case stroke, partial
    var id: String { rawValue }
    var label: String { self == .stroke ? "Whole Stroke" : "Partial" }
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
    ]
}

/// State shared between the SwiftUI toolbar and the UIKit canvas.
final class NoteEditorModel: ObservableObject {
    let noteID: UUID
    let store: LibraryStore
    let initialDrawing: PKDrawing

    @Published var title: String
    @Published var tool: EditorTool = .pen
    @Published var colorIndex: Int { didSet { defaults.set(colorIndex, forKey: Keys.color) } }
    @Published var widthIndex: Int { didSet { defaults.set(widthIndex, forKey: Keys.width) } }
    @Published var eraserMode: EraserMode { didSet { defaults.set(eraserMode.rawValue, forKey: Keys.eraser) } }
    @Published var fingerDrawing: Bool { didSet { defaults.set(fingerDrawing, forKey: Keys.finger) } }

    @Published var pageCount: Int
    @Published var currentPage = 1
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var exportProgress: Double?
    /// Window-space frame of the share button, used to anchor the share sheet popover.
    var shareButtonFrame: CGRect = .zero

    weak var canvas: CanvasViewController?

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let color = "pen.color"
        static let width = "pen.width"
        static let eraser = "eraser.mode"
        static let finger = "draw.withFinger"
    }

    init(note: NoteMeta, store: LibraryStore) {
        noteID = note.id
        self.store = store
        title = note.title
        let drawing = store.loadDrawing(for: note.id)
        initialDrawing = drawing
        pageCount = max(note.pageCount, PageLayout.pagesNeeded(for: drawing.bounds))

        colorIndex = min(defaults.integer(forKey: Keys.color), PenColor.palette.count - 1)
        widthIndex = defaults.object(forKey: Keys.width) as? Int ?? 1
        eraserMode = EraserMode(rawValue: defaults.string(forKey: Keys.eraser) ?? "") ?? .stroke
        #if targetEnvironment(simulator)
        let fingerDefault = true // the simulator has no Pencil
        #else
        let fingerDefault = false
        #endif
        fingerDrawing = defaults.object(forKey: Keys.finger) as? Bool ?? fingerDefault
    }

    var penColor: PenColor { PenColor.palette[colorIndex] }
    var penWidth: PenWidth { PenWidth.all[widthIndex] }

    func select(color index: Int) {
        colorIndex = index
        tool = .pen
    }

    func select(width index: Int) {
        widthIndex = index
        tool = .pen
    }

    /// Apple Pencil double-tap: flip between pen and eraser.
    func togglePenEraser() {
        tool = tool == .eraser ? .pen : .eraser
    }

    func rename(to newTitle: String) {
        store.renameNote(noteID, to: newTitle)
        title = store.note(noteID)?.title ?? title
    }
}
