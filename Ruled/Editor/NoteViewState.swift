import Foundation

/// Where each note was last scrolled to, so it reopens at the same place.
/// Kept in UserDefaults rather than library.json: it is view state, changes
/// on every scroll, and losing it only means a note opens at the top.
enum NoteViewState {
    private static let defaults = UserDefaults.standard

    private static func key(_ id: UUID) -> String { "note.position.\(id.uuidString)" }

    /// The top of the viewport in drawing coordinates, or nil if the note has
    /// never been scrolled.
    static func position(for id: UUID) -> CGFloat? {
        (defaults.object(forKey: key(id)) as? Double).map { CGFloat($0) }
    }

    /// Whether any note has been opened on this device (and not deleted since).
    static var hasAnyPosition: Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("note.position.") }
    }

    static func save(_ position: CGFloat, for id: UUID) {
        defaults.set(Double(position), forKey: key(id))
    }

    /// Call when notes are deleted so their positions don't pile up.
    static func forget(_ ids: [UUID]) {
        for id in ids { defaults.removeObject(forKey: key(id)) }
    }
}
