import Foundation

/// A note or folder in Recently Deleted.
///
/// Deleting takes it out of library.json and lists it here, in
/// `recently-deleted.json`; the notes' own files stay where they are until
/// it is deleted for good. A file of its own, because an earlier build would
/// drop a key it doesn't know from library.json, or show the note again.
struct DeletedEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var deleted: Date
    /// For a folder: the folder itself first, then every folder inside it.
    /// Empty for a note.
    var folders: [Folder] = []
    /// The note, or every note inside the folder.
    var notes: [NoteMeta] = []
    /// It is being deleted for good: its files may be half gone, so it can't
    /// come back, and removing them is finished later if it was cut short.
    var purging = false
    /// When it was first seen to be out of time (see `isOver`).
    var overdueSince: Date?

    /// How long something stays in Recently Deleted.
    static let daysKept = 30
    private static let day: TimeInterval = 86_400

    var isFolder: Bool { !folders.isEmpty }
    /// The id of the folder or note that was deleted.
    var rootID: UUID? { folders.first?.id ?? notes.first?.id }
    var title: String { folders.first?.name ?? notes.first?.title ?? "Untitled" }

    /// Whole days until it is deleted for good.
    func daysLeft(now: Date = Date()) -> Int {
        let left = Double(Self.daysKept) - now.timeIntervalSince(deleted) / Self.day
        return max(0, min(Self.daysKept, Int(left.rounded(.up))))
    }

    /// Whether its time is up. One look at the clock isn't enough, as the
    /// clock may be wrong: it must still be out of time a day after that was
    /// first noticed. A clock put right in between starts this over.
    mutating func isOver(now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(deleted) >= Double(Self.daysKept) * Self.day else {
            overdueSince = nil
            return false
        }
        guard let since = overdueSince, since <= now else {
            overdueSince = now
            return false
        }
        return now.timeIntervalSince(since) >= Self.day
    }
}

extension DeletedEntry {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        deleted = try c.decode(Date.self, forKey: .deleted)
        folders = try c.decodeIfPresent([Folder].self, forKey: .folders) ?? []
        notes = try c.decodeIfPresent([NoteMeta].self, forKey: .notes) ?? []
        purging = try c.decodeIfPresent(Bool.self, forKey: .purging) ?? false
        overdueSince = c.lenient(Date.self, forKey: .overdueSince)
    }

    /// What is left of this entry once anything the library lists is taken
    /// out: a listed note or folder is in the library, whatever is written
    /// here (the app was stopped between the two files, or an earlier
    /// library.json was put back). Notes left without their folder each get
    /// an entry of their own.
    func without(listed: Set<UUID>) -> [DeletedEntry] {
        guard folders.contains(where: { listed.contains($0.id) }) || notes.contains(where: { listed.contains($0.id) }) else {
            return [self]
        }
        return notes.filter { !listed.contains($0.id) }.map { note in
            DeletedEntry(deleted: deleted, notes: [note], purging: purging, overdueSince: overdueSince)
        }
    }
}

/// The contents of `recently-deleted.json`.
struct DeletedList: Codable {
    var entries: [DeletedEntry] = []
    /// Entries this version couldn't read, written back as they were.
    var unreadable: [JSONValue] = []

    private enum CodingKeys: String, CodingKey { case entries }

    init(entries: [DeletedEntry] = [], unreadable: [JSONValue] = []) {
        self.entries = entries
        self.unreadable = unreadable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let list = try c.decode(LossyArray<DeletedEntry>.self, forKey: .entries)
        entries = list.elements
        unreadable = list.unreadable
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        var list = c.nestedUnkeyedContainer(forKey: .entries)
        for entry in entries { try list.encode(entry) }
        for raw in unreadable { try list.encode(raw) }
    }
}

/// The ids library.json lists, and nothing else. Fails if any of them can't
/// be read, so nothing is ever deleted on a guess.
struct ListedIDs: Decodable {
    private struct Item: Decodable { let id: UUID }
    let all: Set<UUID>

    private enum CodingKeys: String, CodingKey { case folders, notes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let folders = try c.decode([Item].self, forKey: .folders)
        let notes = try c.decode([Item].self, forKey: .notes)
        all = Set((folders + notes).map(\.id))
    }
}
