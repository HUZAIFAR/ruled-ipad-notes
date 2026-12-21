import ImageIO
import PencilKit
import SwiftUI

/// Every page of the note as a grid of thumbnails, with PDF backgrounds,
/// bookmark indicators, and a filter for bookmarked pages.
struct PagesOverview: View {
    @ObservedObject var model: NoteEditorModel
    @StateObject private var thumbnails: PageThumbnails
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var pageToDelete = 0
    @State private var tab: OverviewTab = .all
    @State private var outline: [PDFOutlineEntry] = []
    /// Page changes made here that Undo can still take back.
    @State private var changes = 0

    private enum OverviewTab: Hashable {
        case all, bookmarked, outline
    }

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 180), spacing: 18)]

    init(model: NoteEditorModel) {
        self.model = model
        // The editor makes this view again whenever it updates; the note is
        // only read for the first one, when SwiftUI asks for the object.
        _thumbnails = StateObject(wrappedValue: PageThumbnails(drawing: model.canvas?.activeDrawing ?? PKDrawing(),
                                                               style: model.paperStyle,
                                                               paperColor: model.paperColor,
                                                               pdfURL: model.pdfURL,
                                                               pdfPageMap: model.pdfPageMap,
                                                               layers: model.canvas?.pageLayersNow,
                                                               imagesFolder: model.store.imagesFolderURL(for: model.noteID)))
    }

    var body: some View {
        let indices = (0..<model.pageCount).filter { tab != .bookmarked || model.bookmarkedPages.contains($0) }

        NavigationStack {
            VStack(spacing: 0) {
                if !model.bookmarkedPages.isEmpty || !outline.isEmpty {
                    Picker("View", selection: $tab) {
                        Text("All (\(model.pageCount))").tag(OverviewTab.all)
                        if !model.bookmarkedPages.isEmpty {
                            Text("Bookmarked (\(model.bookmarkedPages.count))").tag(OverviewTab.bookmarked)
                        }
                        if !outline.isEmpty {
                            Text("Outline").tag(OverviewTab.outline)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: PaperRenderer.deskColor))
                }

                if tab == .outline {
                    // PDF page -> note page, built once per render rather than
                    // searched for again by every row. First match wins, as before.
                    let notePage = Dictionary(
                        (model.pdfPageMap ?? []).enumerated().compactMap { offset, pdf in pdf.map { ($0, offset) } },
                        uniquingKeysWith: { first, _ in first })
                    List(outline) { entry in
                        let mappedIndex = notePage[entry.pdfPageIndex]
                        let targetPage = model.hasPDF ? mappedIndex : entry.pdfPageIndex
                        Button {
                            if let page = targetPage, model.pageCount > 0 {
                                open(min(max(0, page), model.pageCount - 1))
                            }
                        } label: {
                            HStack {
                                Text(entry.title)
                                    .font(entry.depth == 0 ? .subheadline.weight(.semibold) : .subheadline)
                                    .padding(.leading, CGFloat(entry.depth) * 16)
                                    .lineLimit(2)
                                Spacer()
                                if let page = targetPage {
                                    Text("\(page + 1)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Removed")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .disabled(targetPage == nil)
                        .foregroundStyle(targetPage == nil ? Color.secondary : Color.primary)
                    }
                    .listStyle(.plain)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            if indices.isEmpty {
                                Text("No bookmarked pages yet.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 48)
                            } else {
                                LazyVGrid(columns: columns, spacing: 18) {
                                    ForEach(indices, id: \.self) { index in
                                        cell(index)
                                    }
                                }
                                .padding(20)
                            }
                        }
                        .onAppear { proxy.scrollTo(model.currentPage - 1, anchor: .center) }
                    }
                }
            }
            .background(Color(uiColor: PaperRenderer.deskColor))
            .navigationTitle("Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                // Only for what was changed here, not for ink written before.
                if changes > 0 {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { model.canvas?.undo() } label: {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                        }
                        // Not under the question whether to delete a page:
                        // undoing could change which page that is.
                        .disabled(!model.canUndo || confirmDelete)
                        .keyboardShortcut("z", modifiers: .command)
                    }
                }
            }
        }
        .preferredColorScheme(.light)
        .onAppear {
            if let pdfURL = model.pdfURL, outline.isEmpty {
                DispatchQueue.global(qos: .userInitiated).async {
                    let entries = PDFBackdrop.outlineEntries(of: pdfURL)
                    DispatchQueue.main.async { outline = entries }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { undone($0, by: -1) }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange)) { undone($0, by: 1) }
        .onChange(of: model.bookmarkedPages) { _, new in
            if tab == .bookmarked && new.isEmpty { tab = .all }
        }
        .alert("Delete page \(pageToDelete + 1)?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Page", role: .destructive) { delete(pageToDelete) }
        } message: {
            Text("Everything on this page is removed, and the pages after it move up. You can undo this.")
        }
    }

    private func cell(_ index: Int) -> some View {
        let current = index == model.currentPage - 1
        let bookmarked = model.bookmarkedPages.contains(index)
        return Button { open(index) } label: {
            PageThumbnail(index: index, current: current, bookmarked: bookmarked, thumbnails: thumbnails)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { toggleBookmark(index) } label: {
                Label(bookmarked ? "Remove Bookmark" : "Bookmark Page",
                      systemImage: bookmarked ? "bookmark.slash" : "bookmark")
            }
            Button { duplicate(index) } label: {
                Label("Duplicate Page", systemImage: "plus.square.on.square")
            }
            .disabled(model.pageCount >= PageLayout.maxPages)
            Button { insert(after: index) } label: {
                Label("Insert Page After", systemImage: "plus.rectangle.on.rectangle")
            }
            .disabled(model.pageCount >= PageLayout.maxPages)
            Button(role: .destructive) {
                pageToDelete = index
                confirmDelete = true
            } label: {
                Label("Delete Page", systemImage: "trash")
            }
            .disabled(model.pageCount <= 1 || model.canvas?.isKeptBlankPage(index) == true)
        }
        .accessibilityLabel("Page \(index + 1)\(bookmarked ? ", bookmarked" : "")")
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func open(_ index: Int) {
        model.canvas?.scrollToPage(index, animated: false)
        dismiss()
    }

    /// Goes through the canvas so the change is undoable, like the toolbar's
    /// bookmark button; otherwise undoing a page edit could bring back the
    /// bookmarks from before this change.
    private func toggleBookmark(_ index: Int) {
        if let canvas = model.canvas {
            canvas.toggleBookmark(index)
            changes += 1
            return
        }
        if model.bookmarkedPages.contains(index) {
            model.bookmarkedPages.remove(index)
        } else {
            model.bookmarkedPages.insert(index)
        }
        model.store.setBookmarkedPages(model.bookmarkedPages, for: model.noteID)
    }

    /// The note's last step was undone or redone (from here, or with a
    /// keyboard): any page may look different.
    private func undone(_ notification: Notification, by step: Int) {
        guard let canvas = model.canvas, notification.object as? UndoManager === canvas.noteUndoManager else { return }
        changes = max(0, changes + step)
        thumbnails.update(canvas.activeDrawing, pdfPageMap: model.pdfPageMap, layers: canvas.pageLayersNow, from: 0)
    }

    private func duplicate(_ index: Int) {
        guard let canvas = model.canvas else { return }
        canvas.duplicatePage(index)
        changes += 1
        thumbnails.update(canvas.activeDrawing, pdfPageMap: model.pdfPageMap, layers: canvas.pageLayersNow, from: index + 1)
    }

    private func insert(after index: Int) {
        guard let canvas = model.canvas else { return }
        canvas.insertPage(after: index)
        changes += 1
        thumbnails.update(canvas.activeDrawing, pdfPageMap: model.pdfPageMap, layers: canvas.pageLayersNow, from: index + 1)
    }

    private func delete(_ index: Int) {
        guard let canvas = model.canvas else { return }
        canvas.deletePage(index)
        changes += 1
        thumbnails.update(canvas.activeDrawing, pdfPageMap: model.pdfPageMap, layers: canvas.pageLayersNow, from: index)
    }
}

private struct PageThumbnail: View {
    let index: Int
    let current: Bool
    let bookmarked: Bool
    @ObservedObject var thumbnails: PageThumbnails
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    Color(uiColor: PaperRenderer.paperColor)
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                    }
                }
                .aspectRatio(PageLayout.pageSize.width / PageLayout.pageSize.height, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(current ? Color.accentColor : Color.black.opacity(0.12), lineWidth: current ? 3 : 1)
                )

                if bookmarked {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.orange)
                        .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                        .padding(6)
                }
            }

            Text("\(index + 1)")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(current ? Color.white : Color.secondary)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(Capsule().fill(current ? Color.accentColor : Color.clear))
        }
        .contentShape(Rectangle())
        .onAppear(perform: load)
        .onDisappear {
            thumbnails.cancel(index)
            image = nil
        }
        .onChange(of: thumbnails.revision) {
            if index >= thumbnails.changedFrom { image = nil }
            if image == nil { load() }
        }
    }

    private func load() {
        thumbnails.load(index) { image = $0 }
    }
}

final class PageThumbnails: ObservableObject {
    @Published private(set) var revision = 0
    private(set) var changedFrom = 0

    private var drawing: PKDrawing
    private let style: PaperStyle
    private let paperColor: PaperColor
    private let pdfURL: URL?
    private var pdfPageMap: [Int?]?
    /// Sticky notes, text boxes, images and tape.
    private var layers: CanvasViewController.NoteEdit?
    private let imagesFolder: URL?
    private let cache = NSCache<NSNumber, UIImage>()
    private var wanted = Set<Int>()
    private let queue = DispatchQueue(label: "ruled.page-thumbnails", qos: .userInitiated)

    // Touched only on `queue`.
    /// Built once per drawing revision rather than every cell scanning every
    /// stroke of the note.
    private var pageInk: (revision: Int, ink: PageInk)?
    /// The PDF background, open only while cells are being rendered.
    private var pdfReader: PDFBackdrop.PageReader?
    private var rendersSoFar = 0

    init(drawing: PKDrawing, style: PaperStyle, paperColor: PaperColor = .white,
         pdfURL: URL? = nil, pdfPageMap: [Int?]? = nil,
         layers: CanvasViewController.NoteEdit? = nil, imagesFolder: URL? = nil) {
        self.drawing = drawing
        self.style = style
        self.paperColor = paperColor
        self.pdfURL = pdfURL
        self.pdfPageMap = pdfPageMap
        self.layers = layers
        self.imagesFolder = imagesFolder
        cache.countLimit = 60
    }

    func load(_ page: Int, completion: @escaping (UIImage) -> Void) {
        let key = page as NSNumber
        if let hit = cache.object(forKey: key) {
            completion(hit)
            return
        }
        stateLock.lock()
        wanted.insert(page)
        let currentRevision = revision
        stateLock.unlock()

        let drawing = drawing
        let style = style
        let paperColor = paperColor
        let pdfURL = pdfURL
        let pdfPageIndex: Int? = (pdfURL != nil && pdfPageMap != nil && page >= 0 && page < pdfPageMap!.count) ? pdfPageMap![page] : nil
        let stickies = layers?.stickies?.filter { $0.pageIndex == page } ?? []
        let textBoxes = layers?.textBoxes?.filter { $0.pageIndex == page } ?? []
        let images = layers?.images?.filter { $0.pageIndex == page } ?? []
        let tapes = layers?.tapes?.filter { $0.pageIndex == page } ?? []
        let imagesFolder = imagesFolder
        queue.async { [weak self] in
            guard let self, self.isStillWanted(page: page, revision: currentRevision) else { return }
            let image: UIImage
            if let hit = self.cache.object(forKey: key) {
                image = hit
            } else {
                image = Self.render(page, ink: self.pageInk(of: drawing, revision: currentRevision),
                                    style: style, paperColor: paperColor, hasPDF: pdfURL != nil,
                                    pdfReader: self.openPDFReader(pdfURL), pdfPageIndex: pdfPageIndex,
                                    stickies: stickies, textBoxes: textBoxes, images: images,
                                    imagesFolder: imagesFolder, tapes: tapes)
                self.closePDFWhenIdle()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let stillValid = self.revision == currentRevision
                let isWanted = self.wanted.contains(page)
                self.stateLock.unlock()
                guard stillValid else { return }
                self.cache.setObject(image, forKey: key)
                if isWanted { completion(image) }
            }
        }
    }

    private let stateLock = NSLock()

    private func isStillWanted(page: Int, revision: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return self.revision == revision && self.wanted.contains(page)
    }

    func cancel(_ page: Int) {
        stateLock.lock()
        wanted.remove(page)
        stateLock.unlock()
    }

    func update(_ drawing: PKDrawing, pdfPageMap: [Int?]?, layers: CanvasViewController.NoteEdit, from page: Int) {
        self.drawing = drawing
        self.pdfPageMap = pdfPageMap
        self.layers = layers
        for stale in page..<PageLayout.maxPages {
            cache.removeObject(forKey: stale as NSNumber)
        }
        changedFrom = page
        stateLock.lock()
        revision += 1
        stateLock.unlock()
    }

    private func pageInk(of drawing: PKDrawing, revision: Int) -> PageInk {
        if let pageInk, pageInk.revision == revision { return pageInk.ink }
        let ink = PageInk(drawing)
        pageInk = (revision, ink)
        return ink
    }

    private func openPDFReader(_ url: URL?) -> PDFBackdrop.PageReader? {
        guard let url else { return nil }
        if pdfReader == nil { pdfReader = PDFBackdrop.PageReader(url: url, reopenEvery: 8) }
        return pdfReader
    }

    /// Lets the PDF (and the images it decoded) go once no cell has been
    /// rendered for a couple of seconds.
    private func closePDFWhenIdle() {
        rendersSoFar += 1
        let renders = rendersSoFar
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.rendersSoFar == renders else { return }
            self.pdfReader = nil
        }
    }

    /// A photo no bigger than a thumbnail needs, without decoding all of it.
    private static func photo(_ item: PageImage, in folder: URL, pixelsPerPoint: CGFloat) -> UIImage? {
        guard let url = SafeFileName.url(in: folder, item.fileName),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, max(item.width, item.height) * pixelsPerPoint),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// The page as it is on screen: paper or PDF page, images, ink, text
    /// boxes, tape (so an answer under it stays covered) and sticky notes.
    private static func render(_ page: Int, ink: PageInk, style: PaperStyle,
                               paperColor: PaperColor, hasPDF: Bool, pdfReader: PDFBackdrop.PageReader?,
                               pdfPageIndex: Int?, stickies: [StickyNote], textBoxes: [PageTextBox],
                               images: [PageImage], imagesFolder: URL?, tapes: [TapeStrip]) -> UIImage {
        let width: CGFloat = 180
        let scale = width / PageLayout.pageSize.width
        let size = CGSize(width: width, height: PageLayout.pageSize.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        format.preferredRange = .standard
        let ink = ink.image(ofPage: page, scale: scale * 2)
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.scaleBy(x: scale, y: scale)
            if hasPDF, let pdfPageIndex {
                ctx.cgContext.setFillColor(paperColor.uiColor.cgColor)
                ctx.cgContext.fill(CGRect(origin: .zero, size: PageLayout.pageSize))
                pdfReader?.draw(pageIndex: pdfPageIndex, in: ctx.cgContext)
            } else {
                PaperRenderer.drawPaper(in: ctx.cgContext, style: style, color: paperColor, lineWidth: 1.5)
            }
            if let imagesFolder {
                for item in images {
                    photo(item, in: imagesFolder, pixelsPerPoint: scale * 2)?
                        .draw(in: CGRect(x: item.x, y: item.y, width: item.width, height: item.height))
                }
            }
            ink?.draw(in: CGRect(origin: .zero, size: PageLayout.pageSize))
            for box in textBoxes { box.drawInExportContext(ctx.cgContext) }
            for tape in tapes { tape.drawInExportContext(ctx.cgContext) }
            for sticky in stickies { sticky.drawInExportContext(ctx.cgContext) }
        }
    }
}
