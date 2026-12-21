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

    init() {
        NoteExporter.removeLeftovers()
    }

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
                let url: URL
                do {
                    try cancellation.check()
                    url = format == .zip ? try NoteExporter.zip(export.url) : export.url
                } catch {
                    NoteExporter.discard([export.url]) // cancelled, or no room for the ZIP
                    throw error
                }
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
                NoteExporter.discard(urls)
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
            SharePresenter.present(urls) // waits for the alert to finish closing
        } else {
            NoteExporter.discard(urls)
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

/// Presents the system share sheet (AirDrop, Files, Mail, …) for a finished
/// export, over whatever is on screen, and deletes the export afterwards.
enum SharePresenter {
    /// `anchor` is what the sheet points at on an iPad, in window coordinates;
    /// without one it is centred. With a `notice` (something is missing from
    /// the export) the user is told first and can choose not to share.
    static func present(_ urls: [URL], notice: String? = nil, anchor: CGRect = .zero) {
        guard let notice else {
            presentSheet(urls, anchor: anchor)
            return
        }
        let alert = UIAlertController(title: "Not everything was exported", message: notice, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Don’t Share", style: .cancel) { _ in NoteExporter.discard(urls) })
        alert.addAction(UIAlertAction(title: "Share Anyway", style: .default) { _ in presentSheet(urls, anchor: anchor) })
        show { _ in alert }
    }

    static func showError(_ title: String, _ error: Error) {
        let alert = UIAlertController(title: title, message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        show { _ in alert }
    }

    private static func presentSheet(_ urls: [URL], anchor: CGRect) {
        show { window in
            let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
            sheet.completionWithItemsHandler = { activity, completed, _, _ in
                if completed {
                    // The app it went to may still be reading the files.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 600) { NoteExporter.discard(urls) }
                } else if activity == nil {
                    NoteExporter.discard(urls) // closed without sharing
                }
                // Otherwise the user backed out of one activity and is still
                // choosing: the sheet needs the files.
            }
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = window
                if anchor.isEmpty || !window.bounds.intersects(anchor) {
                    popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
                    popover.permittedArrowDirections = []
                } else {
                    popover.sourceRect = anchor
                    popover.permittedArrowDirections = [.up, .down]
                }
            }
            return sheet
        }
    }

    /// Presents what `make` returns from the frontmost view controller. Waits
    /// while the app is in the background, something is animating on or off
    /// screen, or an alert is up: presenting then is refused, or the sheet
    /// would close with the alert.
    private static func show(_ make: @escaping (UIWindow) -> UIViewController) {
        func later() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { show(make) }
        }
        guard UIApplication.shared.applicationState != .background,
              let window = keyWindow(), var top = window.rootViewController else { return later() }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        guard top.presentedViewController == nil, !top.isBeingPresented, !top.isBeingDismissed,
              !(top is UIAlertController) else { return later() }
        top.present(make(window), animated: true)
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
