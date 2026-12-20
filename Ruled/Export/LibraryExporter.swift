import PencilKit
import SwiftUI
import UIKit

/// Runs library exports (whole folders, single notes) in the background,
/// publishes progress for the overlay, then opens the share sheet.
final class LibraryExporter: ObservableObject {
    struct Job: Equatable {
        var title: String
        var detail: String
        var progress: Double
    }

    enum FolderFormat {
        /// The folder itself, holding one PDF per note and the subfolders.
        case folder
        /// The same folder packed into a single .zip file.
        case zip
    }

    @Published private(set) var job: Job?
    @Published var errorMessage: String?

    /// Exports a folder (or the whole library when `folderID` is nil) as PDFs.
    func shareFolder(_ folderID: UUID?, format: FolderFormat, store: LibraryStore) {
        guard job == nil else { return }
        let name = store.folder(folderID)?.name ?? "Notes"
        let index = store.index
        job = Job(title: "Preparing “\(name)”", detail: "", progress: 0)
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            store.waitForPendingWrites() // make sure the latest ink is on disk
            do {
                let folder = try NoteExporter.exportFolder(
                    folderID, named: name, index: index,
                    loadDrawing: { store.loadDrawing(for: $0) },
                    pdfURL: { store.pdfURL(for: $0) },
                    loadStickies: { store.loadStickies(for: $0) },
                    loadTextBoxes: { store.loadTextBoxes(for: $0) },
                    loadPageImages: { store.loadPageImages(for: $0) },
                    imagesFolder: { store.imagesFolderURL(for: $0) },
                    loadTapes: { store.loadTapes(for: $0) },
                    progress: { fraction, title in
                        DispatchQueue.main.async {
                            self?.job?.progress = fraction
                            self?.job?.detail = title
                        }
                    })
                let url = format == .zip ? try NoteExporter.zip(folder) : folder
                self?.finish([url], started: started)
            } catch {
                self?.fail(error)
            }
        }
    }

    /// Exports one note as a PDF.
    func shareNote(_ note: NoteMeta, store: LibraryStore) {
        guard job == nil else { return }
        job = Job(title: "Preparing “\(note.title)”", detail: "", progress: 0)
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            store.waitForPendingWrites()
            do {
                let drawing = store.loadDrawing(for: note.id)
                let pdf = note.hasPDF ? store.pdfURL(for: note.id) : nil
                let stickies = store.loadStickies(for: note.id)
                let textBoxes = store.loadTextBoxes(for: note.id)
                let pageImages = store.loadPageImages(for: note.id)
                let imagesFolder = store.imagesFolderURL(for: note.id)
                let tapes = store.loadTapes(for: note.id)
                let url = try NoteExporter.makePDF(drawing: drawing,
                                                   title: note.title,
                                                   style: note.paperStyle,
                                                   paperColor: note.paperColor,
                                                   pdfURL: pdf,
                                                   pdfPageMap: note.pdfPageMap,
                                                   stickies: stickies,
                                                   textBoxes: textBoxes,
                                                   pageImages: pageImages,
                                                   imagesFolder: imagesFolder,
                                                   tapes: tapes,
                                                   pageCount: note.hasPDF ? note.pageCount : nil) { fraction in
                    DispatchQueue.main.async { self?.job?.progress = fraction }
                }
                self?.finish([url], started: started)
            } catch {
                self?.fail(error)
            }
        }
    }

    private func finish(_ urls: [URL], started: Date) {
        // Give a context menu time to finish closing before presenting.
        let wait = max(0, 0.45 - Date().timeIntervalSince(started))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.job = nil
            SharePresenter.present(urls)
        }
    }

    private func fail(_ error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.job = nil
            self?.errorMessage = error.localizedDescription
        }
    }
}

/// Presents the system share sheet (AirDrop, Files, Mail, …) from SwiftUI screens.
enum SharePresenter {
    static func present(_ urls: [URL], attempt: Int = 0) {
        guard let window = keyWindow(), var top = window.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        // Something is still animating away: try again shortly.
        if top.isBeingDismissed || top.presentedViewController != nil {
            guard attempt < 15 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { present(urls, attempt: attempt + 1) }
            return
        }
        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            // iPad shows the sheet as a popover; centre it on screen.
            popover.sourceView = window
            popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
    }
}

/// Progress card shown while an export runs.
struct ExportProgressCard: View {
    let job: LibraryExporter.Job

    var body: some View {
        VStack(spacing: 12) {
            Text(job.title)
                .font(.headline)
                .lineLimit(1)
            ProgressView(value: job.progress)
                .progressViewStyle(.linear)
                .frame(width: 240)
            Text(job.detail.isEmpty ? "\(Int(job.progress * 100))%" : "\(Int(job.progress * 100))% · \(job.detail)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 240)
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 18).fill(.regularMaterial))
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
    }
}
