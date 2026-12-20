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

    /// The 0-based PDF page displayed behind note page `index`, or `nil` if paper.
    func pdfPageIndex(for notePage: Int) -> Int? {
        guard hasPDF, let map = pdfPageMap, notePage >= 0, notePage < map.count else { return nil }
        return map[notePage]
    }
}

// Decoding lives in extensions so the memberwise initializers stay available.
// Every field falls back to a default, so libraries saved by older versions of
// the app (which had no `paperStyle`, for example) still load.

extension Folder {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Folder"
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        modified = try c.decodeIfPresent(Date.self, forKey: .modified) ?? Date()
    }
}

extension NoteMeta {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled"
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        modified = try c.decodeIfPresent(Date.self, forKey: .modified) ?? Date()
        pageCount = min(PageLayout.maxPages, max(1, try c.decodeIfPresent(Int.self, forKey: .pageCount) ?? 1))
        // An unknown style written by a newer version falls back to lined.
        paperStyle = (try? c.decodeIfPresent(PaperStyle.self, forKey: .paperStyle)) ?? .lined
        paperColor = (try? c.decodeIfPresent(PaperColor.self, forKey: .paperColor)) ?? .white
        sourceID = try? c.decodeIfPresent(String.self, forKey: .sourceID)
        hasPDF = (try? c.decodeIfPresent(Bool.self, forKey: .hasPDF)) ?? false
        if let rawMap = try? c.decodeIfPresent([Int?].self, forKey: .pdfPageMap) {
            pdfPageMap = Array(rawMap.prefix(PageLayout.maxPages)).map { entry in
                entry.flatMap { $0 >= 0 ? $0 : nil }
            }
        } else {
            pdfPageMap = nil
        }
        let rawBookmarks = (try? c.decodeIfPresent(Set<Int>.self, forKey: .bookmarkedPages)) ?? []
        bookmarkedPages = rawBookmarks.filter { $0 >= 0 && $0 < pageCount }
    }
}

/// The whole folder tree plus note metadata, stored as one JSON file.
/// Ink for each note lives in its own file named by the note's id.
struct LibraryIndex: Codable {
    var folders: [Folder] = []
    var notes: [NoteMeta] = []
}

extension LibraryIndex {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folders = try c.decodeIfPresent([Folder].self, forKey: .folders) ?? []
        notes = try c.decodeIfPresent([NoteMeta].self, forKey: .notes) ?? []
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
