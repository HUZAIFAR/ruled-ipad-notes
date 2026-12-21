import Foundation

/// Reads what is left of a damaged library.json.
enum LibrarySalvage {
    /// Every folder and note whose own entry is still whole, in file order.
    /// The file is one object holding two lists of small ones, so a cut or a
    /// damaged spot costs only the entries it touches.
    static func read(_ data: Data) -> LibraryIndex {
        let bytes = [UInt8](data)
        var index = LibraryIndex()
        var seen = Set<UUID>()
        guard let root = bytes.firstIndex(of: UInt8(ascii: "{")) else { return index }
        var at = root + 1
        while let start = bytes[at...].firstIndex(of: UInt8(ascii: "{")) {
            at = start + 1
            guard let end = endOfObject(in: bytes, from: start) else { continue }
            let entry = Data(bytes[start...end])
            guard let fields = (try? JSONSerialization.jsonObject(with: entry)) as? [String: Any],
                  let id = (fields["id"] as? String).flatMap(UUID.init) else { continue }
            if fields["title"] != nil || fields["pageCount"] != nil {
                guard let note = try? JSONDecoder().decode(NoteMeta.self, from: entry) else { continue }
                if seen.insert(id).inserted { index.notes.append(note) }
            } else if fields["name"] != nil {
                guard let folder = try? JSONDecoder().decode(Folder.self, from: entry) else { continue }
                if seen.insert(id).inserted { index.folders.append(folder) }
            } else {
                continue
            }
            at = end + 1
        }
        return index
    }

    /// The `}` closing the `{` at `start`, skipping any inside strings.
    private static func endOfObject(in bytes: [UInt8], from start: Int) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        for i in start..<bytes.count {
            let byte = bytes[i]
            if escaped {
                escaped = false
            } else if inString {
                if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "{") {
                depth += 1
            } else if byte == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { return i }
            }
        }
        return nil
    }
}

extension LibraryIndex {
    /// Files anything whose folder isn't listed at the top level, where it can
    /// be found. Changes nothing in a library that is whole.
    mutating func refileLostItems() {
        let known = Set(folders.map(\.id))
        for i in folders.indices where folders[i].parentID.map({ !known.contains($0) }) ?? false {
            folders[i].parentID = nil
        }
        for i in notes.indices where notes[i].folderID.map({ !known.contains($0) }) ?? false {
            notes[i].folderID = nil
        }
    }
}
