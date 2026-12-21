import Foundation
import PencilKit
import UIKit

/// The parts of a note that are written to disk separately.
struct NoteParts: OptionSet, Hashable {
    let rawValue: Int

    static let ink = NoteParts(rawValue: 1 << 0)
    /// The page count, PDF page map and bookmarks, in library.json.
    static let pages = NoteParts(rawValue: 1 << 1)
    static let stickies = NoteParts(rawValue: 1 << 2)
    static let textBoxes = NoteParts(rawValue: 1 << 3)
    static let images = NoteParts(rawValue: 1 << 4)
    static let tapes = NoteParts(rawValue: 1 << 5)

    init(rawValue: Int) { self.rawValue = rawValue }

    init(_ layers: Set<NoteLayer>) {
        self = []
        for layer in layers {
            switch layer {
            // The pages describe the ink: without it they aren't saved either.
            case .drawing: formUnion([.ink, .pages])
            case .stickies: insert(.stickies)
            case .textBoxes: insert(.textBoxes)
            case .images: insert(.images)
            case .tapes: insert(.tapes)
            case .audio: break // saved on its own
            }
        }
    }

    /// For messages, e.g. "handwriting and sticky notes".
    var label: String {
        var names: [String] = []
        if contains(.ink) { names.append(NoteLayer.drawing.label) }
        if contains(.stickies) { names.append(NoteLayer.stickies.label) }
        if contains(.textBoxes) { names.append(NoteLayer.textBoxes.label) }
        if contains(.images) { names.append(NoteLayer.images.label) }
        if contains(.tapes) { names.append(NoteLayer.tapes.label) }
        // The pages go with the ink; they are only worth naming on their own.
        if names.isEmpty { names.append("pages") }
        return ListFormatter.localizedString(byJoining: names)
    }
}

/// The parts of a note's library.json entry that have to fit its ink.
struct NotePages: Codable, Equatable {
    var count: Int
    var pdfPageMap: [Int?]?
    var bookmarks: Set<Int>
}

extension NoteMeta {
    var pages: NotePages {
        get { NotePages(count: pageCount, pdfPageMap: pdfPageMap, bookmarks: bookmarkedPages) }
        set {
            pageCount = min(PageLayout.maxPages, max(1, newValue.count))
            pdfPageMap = newValue.pdfPageMap
            bookmarkedPages = newValue.bookmarks
        }
    }
}

/// Changes to an open note, handed to the store to be written. A part left
/// nil hasn't changed.
struct NoteSave {
    var drawing: PKDrawing?
    var pages: NotePages?
    var stickies: [StickyNote]?
    var textBoxes: [PageTextBox]?
    var images: [PageImage]?
    var tapes: [TapeStrip]?
    /// Image files the image list needs, by file name.
    var imageFiles: [String: ImageFile] = [:]
    /// The note's ink, changed or not, when its library card may look
    /// different and has to be drawn again.
    var cardInk: PKDrawing?
    /// When the note was last edited; nil when nothing here counts as an
    /// edit (peeled tape, a bookmark), so the note keeps its date.
    var edited: Date?

    /// `drawing` as it is written, kept when a write failed so that trying
    /// again doesn't encode a long note again.
    var encodedInk: Data?

    enum ImageFile {
        case picture(UIImage)
        case encoded(Data)
        /// A copy of another of the note's image files (a duplicated page).
        case copy(of: String)
    }

    var parts: NoteParts {
        var parts: NoteParts = []
        if drawing != nil { parts.insert(.ink) }
        if pages != nil { parts.insert(.pages) }
        if stickies != nil { parts.insert(.stickies) }
        if textBoxes != nil { parts.insert(.textBoxes) }
        if images != nil || !imageFiles.isEmpty { parts.insert(.images) }
        if tapes != nil { parts.insert(.tapes) }
        return parts
    }

    /// Leaves out `parts`.
    mutating func remove(_ parts: NoteParts) {
        if parts.contains(.ink) {
            drawing = nil
            encodedInk = nil
        }
        if parts.contains(.pages) { pages = nil }
        if parts.contains(.stickies) { stickies = nil }
        if parts.contains(.textBoxes) { textBoxes = nil }
        if parts.contains(.images) {
            images = nil
            imageFiles = [:]
        }
        if parts.contains(.tapes) { tapes = nil }
    }

    /// These changes on top of `older` ones that aren't on disk yet.
    func over(_ older: NoteSave) -> NoteSave {
        var all = self
        if drawing == nil {
            all.drawing = older.drawing
            all.encodedInk = older.encodedInk
        }
        all.pages = pages ?? older.pages
        all.stickies = stickies ?? older.stickies
        all.textBoxes = textBoxes ?? older.textBoxes
        all.images = images ?? older.images
        all.tapes = tapes ?? older.tapes
        all.imageFiles = older.imageFiles.merging(imageFiles) { _, new in new }
        all.cardInk = cardInk ?? older.cardInk
        all.edited = edited ?? older.edited
        return all
    }
}
