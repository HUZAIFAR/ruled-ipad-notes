import Foundation

/// The paper a note is written on.
enum PaperStyle: String, Codable, CaseIterable, Identifiable {
    case lined, blank, grid

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lined: return "Lined"
        case .blank: return "Blank"
        case .grid: return "Grid"
        }
    }

    var detail: String {
        switch self {
        case .lined: return "Ruled lines"
        case .blank: return "Plain pages"
        case .grid: return "Squares for maths"
        }
    }

    var symbol: String {
        switch self {
        case .lined: return "line.3.horizontal"
        case .blank: return "doc"
        case .grid: return "squareshape.split.3x3"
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
    /// The id the note had in the app it was imported from, so importing the
    /// same notes again skips the ones already here. Nil for notes made in Ruled.
    var sourceID: String?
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
        pageCount = try c.decodeIfPresent(Int.self, forKey: .pageCount) ?? 1
        // An unknown style written by a newer version falls back to lined.
        paperStyle = (try? c.decodeIfPresent(PaperStyle.self, forKey: .paperStyle)) ?? .lined
        sourceID = try? c.decodeIfPresent(String.self, forKey: .sourceID)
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
