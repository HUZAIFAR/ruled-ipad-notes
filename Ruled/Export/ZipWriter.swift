import Foundation

/// Packs an export folder into a ZIP. The system's own (`NSFileCoordinator`)
/// doesn't say that file names are UTF-8, so Windows shows "Résumé" as
/// garbage, and it leaves out empty folders. Files are stored as they are:
/// they are PDFs, which are compressed already.
enum ZipWriter {
    /// The plain ZIP format holds sizes and offsets up to 4 GB.
    struct TooBig: Error {}

    /// Writes `folder`, with its name as the top folder, to a new file at
    /// `destination`. Leaves nothing there if it throws.
    static func write(_ folder: URL, to destination: URL, checkCancelled: () throws -> Void = {}) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let out = try FileHandle(forWritingTo: destination)
            defer { try? out.close() }
            var directory = Data()
            var count = 0
            var offset = 0

            func add(_ url: URL, as path: String) throws {
                try checkCancelled()
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                let isFolder = values.isDirectory == true
                // Accented letters as one character each, as Windows expects
                // (file URLs split them in two).
                let name = Data((path + (isFolder ? "/" : "")).precomposedStringWithCanonicalMapping.utf8)
                let stamp = dosTime(values.contentModificationDate ?? Date())
                let start = offset
                let (crc, size) = isFolder ? (0, 0) : try copy(url, to: out, at: start + 30 + name.count, checkCancelled)
                guard start + 30 + name.count + size < Int(UInt32.max), count < Int(UInt16.max) - 1 else { throw TooBig() }

                // Version, UTF-8 names, stored, time and date, CRC, sizes, name length, no extra field.
                var common = Data()
                for v in [20, 1 << 11, 0, stamp.time, stamp.date] { common.append16(v) }
                for v in [Int(crc), size, size] { common.append32(v) }
                for v in [name.count, 0] { common.append16(v) }

                try out.seek(toOffset: UInt64(start))
                var header = Data()
                header.append32(0x0403_4b50)
                try out.write(contentsOf: header + common + name)
                offset = start + 30 + name.count + size

                directory.append32(0x0201_4b50)
                directory.append16(3 << 8 | 20) // made on Unix: from MS-DOS, some tools convert the names again
                directory += common
                for v in [0, 0, 0] { directory.append16(v) } // comment, disk, internal attributes
                directory.append32(isFolder ? 0o040755 << 16 | 0x10 : 0o100644 << 16) // Unix mode, MS-DOS folder flag
                directory.append32(start)
                directory += name
                count += 1

                if isFolder {
                    let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    for child in children { try add(child, as: path + "/" + child.lastPathComponent) }
                }
            }
            try add(folder, as: folder.lastPathComponent)

            guard offset + directory.count < Int(UInt32.max) else { throw TooBig() }
            var end = Data()
            end.append32(0x0605_4b50)
            for v in [0, 0, count, count] { end.append16(v) }
            for v in [directory.count, offset] { end.append32(v) }
            end.append16(0)
            try out.seek(toOffset: UInt64(offset))
            try out.write(contentsOf: directory + end)
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    /// Copies a file into `out` at `offset`; returns its checksum and size.
    private static func copy(_ url: URL, to out: FileHandle, at offset: Int,
                             _ checkCancelled: () throws -> Void) throws -> (crc: UInt32, size: Int) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        try out.seek(toOffset: UInt64(offset))
        var crc: UInt32 = 0xFFFF_FFFF
        var size = 0
        while true {
            try checkCancelled()
            let more = try autoreleasepool { () -> Bool in
                guard let data = try input.read(upToCount: 1 << 20), !data.isEmpty else { return false }
                data.withUnsafeBytes { bytes in
                    crcTable.withUnsafeBufferPointer { table in
                        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
                    }
                }
                try out.write(contentsOf: data)
                size += data.count
                return true
            }
            if !more { return (crc ^ 0xFFFF_FFFF, size) }
        }
    }

    private static let crcTable: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    private static func dosTime(_ date: Date) -> (time: Int, date: Int) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(127, max(0, (c.year ?? 1980) - 1980))
        return ((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2,
                year << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
    }
}

private extension Data {
    mutating func append16(_ value: Int) {
        Swift.withUnsafeBytes(of: UInt16(value).littleEndian) { append(contentsOf: $0) }
    }

    mutating func append32(_ value: Int) {
        Swift.withUnsafeBytes(of: UInt32(value).littleEndian) { append(contentsOf: $0) }
    }
}
