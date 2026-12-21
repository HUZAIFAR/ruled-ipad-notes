import Foundation
import UIKit

/// The paper a note is written on.
enum PaperStyle: String, Codable, CaseIterable, Identifiable {
    case lined, blank, grid, dotted, cornell

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lined: return "Lined"
        case .blank: return "Blank"
        case .grid: return "Grid"
        case .dotted: return "Dotted"
        case .cornell: return "Cornell"
        }
    }

    var detail: String {
        switch self {
        case .lined: return "Ruled lines"
        case .blank: return "Plain pages"
        case .grid: return "Squares for maths"
        case .dotted: return "Dot grid"
        case .cornell: return "Cue, notes & summary"
        }
    }

    var symbol: String {
        switch self {
        case .lined: return "line.3.horizontal"
        case .blank: return "doc"
        case .grid: return "squareshape.split.3x3"
        case .dotted: return "circle.grid.3x3"
        case .cornell: return "rectangle.split.2x1"
        }
    }
}

/// Paper tint behind ink on non-PDF pages (and margins around aspect-fit PDFs).
enum PaperColor: String, Codable, CaseIterable, Identifiable {
    case white, cream, yellow

    var id: String { rawValue }

    var label: String {
        switch self {
        case .white: return "White"
        case .cream: return "Warm Cream"
        case .yellow: return "Yellow Pad"
        }
    }

    var uiColor: UIColor {
        switch self {
        case .white:  return .white
        case .cream:  return UIColor(red: 0.99, green: 0.97, blue: 0.92, alpha: 1)
        case .yellow: return UIColor(red: 1.00, green: 0.97, blue: 0.84, alpha: 1)
        }
    }
}

struct Folder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var parentID: UUID?
    var created = Date()
    var modified = Date()
}

struct NoteMeta: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var folderID: UUID?
    var created = Date()
    var modified = Date()
    var pageCount = 1
    var paperStyle: PaperStyle = .lined
    var paperColor: PaperColor = .white
    /// The id the note had in the app it was imported from, so importing the
    /// same notes again skips the ones already here. Nil for notes made in Ruled.
    var sourceID: String?
    /// True when the note has an imported PDF file stored at `PDFs/<id>.pdf`.
    var hasPDF: Bool = false
    /// Maps each note page index (0-based) to a 0-based page index in the note's
    /// PDF file, or `nil` for a blank/ruled paper page inserted in the note.
    var pdfPageMap: [Int?]? = nil
    /// 0-based page indices bookmarked by the user.
    var bookmarkedPages: Set<Int> = []
}

// Decoding lives in extensions so the memberwise initializers stay available.
// Every field falls back to a default, so libraries saved by older versions of
// the app (which had no `paperStyle`, for example) still load.

extension Folder {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        // A damaged field falls back instead of losing the folder: a bad
        // parent id files it at the top level, where it can still be found.
        // Each damaged field is counted (see `DecodingDamage`).
        name = c.lenient(String.self, forKey: .name, in: decoder) ?? "Folder"
        parentID = c.lenient(UUID.self, forKey: .parentID, in: decoder)
        created = c.lenient(Date.self, forKey: .created, in: decoder) ?? Date()
        modified = c.lenient(Date.self, forKey: .modified, in: decoder) ?? Date()
    }
}

extension NoteMeta {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        // Each damaged field is counted (see `DecodingDamage`), so the file
        // is copied aside before the defaults replace it on the next save.
        title = c.lenient(String.self, forKey: .title, in: decoder) ?? "Untitled"
        folderID = c.lenient(UUID.self, forKey: .folderID, in: decoder)
        created = c.lenient(Date.self, forKey: .created, in: decoder) ?? Date()
        modified = c.lenient(Date.self, forKey: .modified, in: decoder) ?? Date()
        let rawPageCount = c.lenient(Int.self, forKey: .pageCount, in: decoder) ?? 1
        pageCount = min(PageLayout.maxPages, max(1, rawPageCount))
        if rawPageCount > PageLayout.maxPages { decoder.noteDamage() }
        // An unknown style written by a newer version falls back to lined.
        paperStyle = c.lenient(PaperStyle.self, forKey: .paperStyle, in: decoder) ?? .lined
        paperColor = c.lenient(PaperColor.self, forKey: .paperColor, in: decoder) ?? .white
        sourceID = c.lenient(String.self, forKey: .sourceID, in: decoder)
        hasPDF = c.lenient(Bool.self, forKey: .hasPDF, in: decoder) ?? false
        // Entry by entry: a damaged entry becomes a paper page instead of
        // the whole map (and with it every PDF background) being lost.
        if let map = c.lenient(LenientPageMap.self, forKey: .pdfPageMap, in: decoder)?.entries {
            if map.count > PageLayout.maxPages { decoder.noteDamage() }
            pdfPageMap = Array(map.prefix(PageLayout.maxPages))
        } else {
            pdfPageMap = nil
        }
        // Entry by entry too: a damaged entry is skipped, not every bookmark.
        let rawBookmarks = c.lenient(LenientPageSet.self, forKey: .bookmarkedPages, in: decoder)?.pages ?? []
        // The editor always shows a page past the ones counted here, and that
        // one can be bookmarked too: only a page no note can have is damage.
        bookmarkedPages = rawBookmarks.filter { $0 < PageLayout.maxPages }
        if bookmarkedPages.count != rawBookmarks.count { decoder.noteDamage() }
    }
}

/// The whole folder tree plus note metadata, stored as one JSON file.
/// Ink for each note lives in its own file named by the note's id.
struct LibraryIndex: Codable {
    var folders: [Folder] = []
    var notes: [NoteMeta] = []
    /// Entries this version couldn't read, kept exactly as they were and
    /// written back on every save, so a damaged entry is never dropped.
    var unreadableFolders: [JSONValue] = []
    var unreadableNotes: [JSONValue] = []

    /// How many folder and note entries couldn't be read.
    var unreadableEntryCount: Int { unreadableFolders.count + unreadableNotes.count }
    /// Entries skipped while reading, nulls and anything not kept included
    /// (not saved).
    var droppedEntryCount = 0
    /// The file had no `notes` list at all (missing or null), as opposed to
    /// an empty one (not saved).
    var notesListMissing = false

    private enum CodingKeys: String, CodingKey {
        case folders, notes
    }
}

extension LibraryIndex {
    /// Reads entry by entry, so one malformed folder or note never hides the rest.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let folderList = try c.decodeIfPresent(LossyArray<Folder>.self, forKey: .folders) ?? LossyArray()
        let decodedNotes = try c.decodeIfPresent(LossyArray<NoteMeta>.self, forKey: .notes)
        let noteList = decodedNotes ?? LossyArray()
        notesListMissing = decodedNotes == nil
        folders = folderList.elements
        unreadableFolders = folderList.unreadable
        notes = noteList.elements
        unreadableNotes = noteList.unreadable
        droppedEntryCount = folderList.dropped + noteList.dropped
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        var folderList = c.nestedUnkeyedContainer(forKey: .folders)
        for folder in folders { try folderList.encode(folder) }
        for raw in unreadableFolders { try folderList.encode(raw) }
        var noteList = c.nestedUnkeyedContainer(forKey: .notes)
        for note in notes { try noteList.encode(note) }
        for raw in unreadableNotes { try noteList.encode(raw) }
    }
}

// MARK: - Saving

/// A value whose numbers must be finite to be saved: JSONEncoder refuses
/// NaN and infinity, which would fail the whole file's save.
protocol FiniteForSaving {
    /// A copy with every non-finite number replaced by a safe default.
    func finiteForSaving() -> Self
}

extension CGFloat {
    /// The value, or `fallback` when it is NaN or infinite.
    func finite(or fallback: CGFloat) -> CGFloat { isFinite ? self : fallback }
}

// MARK: - Tolerant decoding

/// Counts fields that were present but couldn't be decoded and fell back
/// to a default, when a caller puts one in the decoder's `userInfo` under
/// `DecodingDamage.key`. The library uses it to keep a copy of the file
/// before those defaults are saved over the original values.
final class DecodingDamage {
    static let key = CodingUserInfoKey(rawValue: "ruled.decodingDamage")!
    private(set) var count = 0
    func note() { count += 1 }
}

extension Decoder {
    /// Counts one damaged field, if the caller is counting.
    func noteDamage() {
        (userInfo[DecodingDamage.key] as? DecodingDamage)?.note()
    }
}

/// A PDF page map read entry by entry: an entry that isn't a page number
/// of 0 or more becomes nil (a paper page), keeping later entries in place.
struct LenientPageMap: Decodable {
    var entries: [Int?] = []

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            let before = c.currentIndex
            if (try? c.decodeNil()) == true {
                entries.append(nil)
                continue
            }
            if let page = try? c.decode(Int.self) {
                if page < 0 { decoder.noteDamage() }
                entries.append(page >= 0 ? page : nil)
                continue
            }
            decoder.noteDamage()
            entries.append(nil)
            if c.currentIndex == before { _ = try? c.decode(SkippedJSON.self) }
            if c.currentIndex == before { break } // can't move on; stop rather than spin
        }
    }
}

/// A set of page numbers read entry by entry: anything that isn't a page
/// number of 0 or more is skipped (and counted) instead of losing the set.
struct LenientPageSet: Decodable {
    var pages = Set<Int>()

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            let before = c.currentIndex
            if let page = try? c.decode(Int.self), page >= 0 {
                pages.insert(page)
                continue
            }
            decoder.noteDamage()
            if c.currentIndex == before {
                if (try? c.decodeNil()) != true { _ = try? c.decode(SkippedJSON.self) }
            }
            if c.currentIndex == before { break }
        }
    }
}

extension KeyedDecodingContainer {
    /// The value for `key`, or nil when it is missing, null or of the wrong
    /// type, so one damaged field never fails the whole record.
    func lenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }

    /// Like `lenient(_:forKey:)`, but a field that is present and not null
    /// yet can't be decoded is counted as damage on `decoder`.
    func lenient<T: Decodable>(_ type: T.Type, forKey key: Key, in decoder: Decoder) -> T? {
        do {
            return try decodeIfPresent(type, forKey: key)
        } catch {
            decoder.noteDamage()
            return nil
        }
    }

    /// A finite number for `key`, or nil.
    func finite(_ key: Key) -> CGFloat? {
        guard let value = lenient(CGFloat.self, forKey: key), value.isFinite else { return nil }
        return value
    }
}

/// A JSON array read element by element: an element that can't be decoded
/// is skipped (and kept as raw JSON in `unreadable`) instead of failing the
/// whole array.
struct LossyArray<Element: Decodable>: Decodable {
    var elements: [Element] = []
    /// The raw JSON of each element that couldn't be decoded (nulls aside).
    var unreadable: [JSONValue] = []
    /// Elements that couldn't be decoded, nulls included.
    var dropped = 0

    init() {}

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            let before = c.currentIndex
            if let element = try? c.decode(Element.self) {
                elements.append(element)
                continue
            }
            dropped += 1
            // A failed decode leaves the container where it was: step over
            // the element by reading it as raw JSON (or as null).
            if c.currentIndex == before {
                if (try? c.decodeNil()) == true {
                    // nothing worth keeping
                } else if let raw = try? c.decode(JSONValue.self) {
                    unreadable.append(raw)
                } else {
                    // Not even that (a number too big to hold, say): only
                    // this one is lost, not every one after it.
                    _ = try? c.decode(SkippedJSON.self)
                }
            }
            if c.currentIndex == before { // can't move on; stop rather than spin
                dropped += c.count.map { max(1, $0 - before - 1) } ?? 1
                break
            }
        }
    }
}

/// Steps over any JSON value without looking at it.
private struct SkippedJSON: Decodable {
    init(from decoder: Decoder) throws {}
}

/// Any JSON value, so entries this version can't read can be kept verbatim.
enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let value = try? c.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? c.decode(Double.self) {
            self = .number(value)
        } else if let value = try? c.decode(String.self) {
            self = .string(value)
        } else if let value = try? c.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .number(let value): try c.encode(value.isFinite ? value : 0)
        case .string(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case modified, name, created
    var id: String { rawValue }
    var label: String {
        switch self {
        case .modified: return "Date Modified"
        case .name: return "Name"
        case .created: return "Date Created"
        }
    }
}
