import PencilKit
import SwiftUI

/// Every page of the note as a grid of thumbnails. Tap a page to jump to it;
/// touch and hold for Insert Page After and Delete Page.
struct PagesOverview: View {
    @ObservedObject var model: NoteEditorModel
    @StateObject private var thumbnails: PageThumbnails
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    /// The page the delete alert is asking about (0-based).
    @State private var pageToDelete = 0

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 180), spacing: 18)]

    init(model: NoteEditorModel) {
        self.model = model
        _thumbnails = StateObject(wrappedValue: PageThumbnails(drawing: model.canvas?.canvasView.drawing ?? PKDrawing(),
                                                               style: model.paperStyle))
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(0..<model.pageCount, id: \.self) { index in
                            cell(index)
                        }
                    }
                    .padding(20)
                }
                .onAppear { proxy.scrollTo(model.currentPage - 1, anchor: .center) }
            }
            .background(Color(uiColor: PaperRenderer.deskColor))
            .navigationTitle("Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.light) // matches the editor: white paper on a light desk
        .alert("Delete page \(pageToDelete + 1)?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Page", role: .destructive) { delete(pageToDelete) }
        } message: {
            Text("The ink on this page is removed and the pages after it move up. You can undo this.")
        }
    }

    private func cell(_ index: Int) -> some View {
        let current = index == model.currentPage - 1
        return Button { open(index) } label: {
            PageThumbnail(index: index, current: current, thumbnails: thumbnails)
        }
        .buttonStyle(.plain)
        .contextMenu {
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
        }
        .accessibilityLabel("Page \(index + 1)")
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func open(_ index: Int) {
        model.canvas?.scrollToPage(index, animated: false)
        dismiss()
    }

    private func insert(after index: Int) {
        guard let canvas = model.canvas else { return }
        canvas.insertPage(after: index)
        thumbnails.update(canvas.canvasView.drawing, from: index + 1)
    }

    private func delete(_ index: Int) {
        guard let canvas = model.canvas else { return }
        canvas.deletePage(index)
        thumbnails.update(canvas.canvasView.drawing, from: index)
    }
}

/// One page in the grid: its picture, with its number underneath.
private struct PageThumbnail: View {
    let index: Int
    let current: Bool
    @ObservedObject var thumbnails: PageThumbnails
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Color(uiColor: PaperRenderer.paperColor) // blank paper until the picture is ready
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
            // Only the pages on screen keep a picture; the rest come back from the cache.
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

/// Renders page thumbnails off the main thread, one at a time and only for the
/// pages the grid is showing: a note can have 500 pages.
final class PageThumbnails: ObservableObject {
    /// Goes up when an insert or delete changes the pages from `changedFrom` on.
    @Published private(set) var revision = 0
    private(set) var changedFrom = 0

    private var drawing: PKDrawing
    private let style: PaperStyle
    private let cache = NSCache<NSNumber, UIImage>()
    /// Pages with a cell on screen. A render whose cell has scrolled away by
    /// the time its turn comes is skipped.
    private var wanted = Set<Int>()
    private let queue = DispatchQueue(label: "ruled.page-thumbnails", qos: .userInitiated)

    init(drawing: PKDrawing, style: PaperStyle) {
        self.drawing = drawing
        self.style = style
        cache.countLimit = 60
    }

    /// Calls `completion` on the main thread with the page's picture: at once
    /// if it is cached, otherwise when it has been rendered.
    func load(_ page: Int, completion: @escaping (UIImage) -> Void) {
        let key = page as NSNumber
        if let hit = cache.object(forKey: key) {
            completion(hit)
            return
        }
        wanted.insert(page)
        let drawing = drawing
        let style = style
        let revision = revision
        queue.async { [weak self] in
            let current = DispatchQueue.main.sync { self?.revision == revision && self?.wanted.contains(page) == true }
            guard current, let cache = self?.cache else { return }
            // A cell that left the screen and came back asks twice; render once.
            let image = cache.object(forKey: key) ?? Self.render(page, of: drawing, style: style)
            DispatchQueue.main.async {
                guard let self, self.revision == revision else { return }
                self.cache.setObject(image, forKey: key)
                if self.wanted.contains(page) { completion(image) }
            }
        }
    }

    func cancel(_ page: Int) {
        wanted.remove(page)
    }

    /// The note changed: pages from `page` on need new pictures.
    func update(_ drawing: PKDrawing, from page: Int) {
        self.drawing = drawing
        for stale in page..<PageLayout.maxPages {
            cache.removeObject(forKey: stale as NSNumber)
        }
        changedFrom = page
        revision += 1
    }

    /// One page, paper and ink, 180 points wide.
    private static func render(_ page: Int, of drawing: PKDrawing, style: PaperStyle) -> UIImage {
        let width: CGFloat = 180
        let scale = width / PageLayout.pageSize.width
        let size = CGSize(width: width, height: PageLayout.pageSize.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let rect = PageLayout.pageRect(page)
        var ink: UIImage?
        // A blank page needs no ink rendering.
        if drawing.strokes.contains(where: { $0.renderBounds.intersects(rect) }) {
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                ink = drawing.image(from: rect, scale: scale * 2)
            }
        }
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.scaleBy(x: scale, y: scale)
            PaperRenderer.drawPaper(in: ctx.cgContext, style: style, lineWidth: 1.5)
            ink?.draw(in: CGRect(origin: .zero, size: PageLayout.pageSize))
        }
    }
}
