import SwiftUI
import UIKit

/// A temporary copy of a recording's file, named after the recording rather
/// than by its id, for the share sheet.
struct SharedRecording: Identifiable {
    let id = UUID()
    let url: URL

    /// Makes the copy, off the main thread; nil if it can't be made. Copies
    /// from earlier shares are removed first: a share still being sent when
    /// its sheet closed keeps its file until then.
    static func make(from source: URL, title: String) async -> SharedRecording? {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SharedRecordings", isDirectory: true)
        try? fm.removeItem(at: root)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let copy = folder.appendingPathComponent(NoteExporter.fileName(title) + "." + source.pathExtension)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: copy)
        } catch {
            NSLog("%@", "Ruled: couldn't copy a recording to share (\(error))")
            return nil
        }
        return SharedRecording(url: copy)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
