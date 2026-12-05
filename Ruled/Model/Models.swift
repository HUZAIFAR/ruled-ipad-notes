import Foundation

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
}

/// The whole folder tree plus note metadata, stored as one JSON file.
/// Ink for each note lives in its own file named by the note's id.
struct LibraryIndex: Codable {
    var folders: [Folder] = []
    var notes: [NoteMeta] = []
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
