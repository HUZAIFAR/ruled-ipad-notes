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
    /// Set after an export that went through but not completely (notes left
    /// out, exported without their PDF background, or with a part that
    /// couldn't be read), for the UI to show once the share sheet is up.
    /// The UI clears it to nil once shown.
    @Published var notice: String?
    /// Stops the export under way; set while `job` is.
    private var cancellation: ExportCancellation?

    /// Stops the export under way (the Cancel button on the progress card).
    /// Nothing is shared and no files are left behind.
    func cancel() {
        guard let cancellation, !cancellation.isCancelled else { return }
        cancellation.cancel()
        job?.detail = "Cancelling…"
    }

    /// Exports a folder (or the whole library when `folderID` is nil) as PDFs.
    func shareFolder(_ folderID: UUID?, format: FolderFormat, store: LibraryStore) {
        guard job == nil else { return }
        let name = store.folder(folderID)?.name ?? "Notes"
        let index = store.index
        job = Job(title: "Preparing “\(name)”", detail: "", progress: 0)
        let cancellation = ExportCancellation()
        self.cancellation = cancellation
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            store.waitForPendingWrites() // make sure the latest ink is on disk
            do {
                let export = try NoteExporter.exportFolder(
                    folderID, named: name, index: index,
                    loadDrawing: { store.loadDrawing(for: $0) },
                    pdfURL: { store.pdfURL(for: $0) },
                    loadStickies: { store.loadStickies(for: $0) },
                    loadTextBoxes: { store.loadTextBoxes(for: $0) },
                    loadPageImages: { store.loadPageImages(for: $0) },
                    imagesFolder: { store.imagesFolderURL(for: $0) },
                    loadTapes: { store.loadTapes(for: $0) },
                    isIncomplete: { !store.unreadableLayers(for: $0).isEmpty },
                    cancellation: cancellation,
                    progress: { fraction, title in
                        DispatchQueue.main.async {
                            guard self?.cancellation?.isCancelled == false else { return }
                            self?.job?.progress = fraction
                            self?.job?.detail = title
                        }
                    })
                if cancellation.isCancelled {
                    try? FileManager.default.removeItem(at: export.url.deletingLastPathComponent())
                    throw CancellationError()
                }
                let url = format == .zip ? try NoteExporter.zip(export.url) : export.url
                let notice = Self.notice(skipped: export.skipped, withoutBackground: export.withoutBackground,
                                         incomplete: export.incomplete)
                self?.finish([url], started: started, notice: notice)
            } catch is CancellationError {
                self?.cancelled()
            } catch {
                self?.fail(error)
            }
        }
    }

    /// Exports one note as a PDF.
    func shareNote(_ note: NoteMeta, store: LibraryStore) {
        guard job == nil else { return }
        job = Job(title: "Preparing “\(note.title)”", detail: "", progress: 0)
        let cancellation = ExportCancellation()
        self.cancellation = cancellation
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
                let incomplete = !store.unreadableLayers(for: note.id).isEmpty
                func make(background: URL?) throws -> URL {
                    try NoteExporter.makePDF(drawing: drawing,
                                             title: note.title,
                                             style: note.paperStyle,
                                             paperColor: note.paperColor,
                                             pdfURL: background,
                                             pdfPageMap: note.pdfPageMap,
                                             stickies: stickies,
                                             textBoxes: textBoxes,
                                             pageImages: pageImages,
                                             imagesFolder: imagesFolder,
                                             tapes: tapes,
                                             pageCount: note.hasPDF ? note.pageCount : nil,
                                             cancellation: cancellation) { fraction in
                        DispatchQueue.main.async {
                            guard self?.cancellation?.isCancelled == false else { return }
                            self?.job?.progress = fraction
                        }
                    }
                }
                let url: URL
                var withoutBackground: [String] = []
                do {
                    url = try make(background: pdf)
                } catch is NoteExporter.BackgroundUnavailable {
                    // Still share the writing, on plain paper.
                    url = try make(background: nil)
                    withoutBackground = [note.title]
                }
                let notice = Self.notice(skipped: [], withoutBackground: withoutBackground,
                                         incomplete: incomplete ? [note.title] : [])
                self?.finish([url], started: started, notice: notice)
            } catch is CancellationError {
                self?.cancelled()
            } catch {
                self?.fail(error)
            }
        }
    }

    private func finish(_ urls: [URL], started: Date, notice: String? = nil) {
        // Give a context menu time to finish closing before presenting.
        let wait = max(0, 0.45 - Date().timeIntervalSince(started))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            let wasCancelled = self.cancellation?.isCancelled == true
            self.job = nil
            self.cancellation = nil
            // Cancelled just as it finished: nothing to share after all.
            guard !wasCancelled else {
                for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                return
            }
            if let notice {
                // Say what's missing before the share sheet, so the user
                // doesn't take an incomplete export for a full backup.
                self.pendingShare = urls
                self.notice = notice
            } else {
                SharePresenter.present(urls)
            }
        }
    }

    /// Files waiting for the user to read `notice` first.
    private var pendingShare: [URL] = []

    /// Called when the user dismisses `notice`: shares the export, or not.
    func finishAfterNotice(share: Bool) {
        let urls = pendingShare
        pendingShare = []
        notice = nil
        if share, !urls.isEmpty {
            // Let the alert finish closing before presenting.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { SharePresenter.present(urls) }
        } else {
            // Not shared: don't leave the export lying in tmp until the next prune.
            for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
    }

    /// The export was cancelled: the exporter already removed its files.
    private func cancelled() {
        DispatchQueue.main.async { [weak self] in
            self?.job = nil
            self?.cancellation = nil
        }
    }

    /// What to tell the user about an export that went through incompletely, if anything.
    static func notice(skipped: [String], withoutBackground: [String], incomplete: [String]) -> String? {
        func list(_ titles: [String]) -> String {
            let quoted = titles.prefix(5).map { "“\($0)”" }
            let more = titles.count > 5 ? " and \(titles.count - 5) more" : ""
            return quoted.joined(separator: ", ") + more
        }
        var parts: [String] = []
        if !skipped.isEmpty {
            parts.append("Couldn’t export \(list(skipped)).")
        }
        if !withoutBackground.isEmpty {
            parts.append("Exported \(list(withoutBackground)) without the PDF background, which couldn’t be opened.")
        }
        if !incomplete.isEmpty {
            parts.append("Part of \(list(incomplete)) couldn’t be read and is missing from the export.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func fail(_ error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.job = nil
            self?.cancellation = nil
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

/// Progress card shown while an export runs, with a Cancel button when
/// `onCancel` is given.
struct ExportProgressCard: View {
    let job: LibraryExporter.Job
    var onCancel: (() -> Void)?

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
            if let onCancel {
                Button("Cancel", role: .cancel, action: onCancel)
                    .font(.subheadline.weight(.medium))
            }
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 18).fill(.regularMaterial))
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
    }
}
