import SwiftUI

struct NoteEditorView: View {
    @StateObject private var model: NoteEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmDeletePage = false
    @State private var showPages = false
    @State private var showPageBadge = false
    @State private var hideBadgeWork: DispatchWorkItem?

    init(note: NoteMeta, store: LibraryStore) {
        _model = StateObject(wrappedValue: NoteEditorModel(note: note, store: store))
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorToolbar(model: model,
                          onClose: close,
                          onRename: { renameText = model.title; renaming = true },
                          onDeletePage: { confirmDeletePage = true },
                          onShowPages: { showPages = true })
            ZStack(alignment: .bottom) {
                CanvasRepresentable(model: model)
                    .ignoresSafeArea(edges: .bottom)

                if showPageBadge {
                    Text("\(model.currentPage) / \(model.pageCount)")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(.bottom, 18)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }

                if let progress = model.exportProgress {
                    ExportProgressView(progress: progress)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.12))
                }
            }
        }
        .background(Color(uiColor: PaperRenderer.deskColor))
        .preferredColorScheme(.light)
        .statusBarHidden(false)
        .onChange(of: model.currentPage) { flashPageBadge() }
        .onChange(of: model.pageCount) { flashPageBadge() }
        .alert("Rename Note", isPresented: $renaming) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") { model.rename(to: renameText) }
        }
        .alert("Delete page \(model.currentPage)?", isPresented: $confirmDeletePage) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Page", role: .destructive) { model.canvas?.deleteCurrentPage() }
        } message: {
            Text("The ink on this page is removed and the pages after it move up. You can undo this.")
        }
        .sheet(isPresented: $showPages) {
            PagesOverview(model: model)
        }
    }

    private func close() {
        model.canvas?.flushSave()
        dismiss()
    }

    private func flashPageBadge() {
        withAnimation(.easeOut(duration: 0.15)) { showPageBadge = true }
        hideBadgeWork?.cancel()
        let work = DispatchWorkItem { withAnimation(.easeIn(duration: 0.3)) { showPageBadge = false } }
        hideBadgeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }
}

struct CanvasRepresentable: UIViewControllerRepresentable {
    let model: NoteEditorModel

    func makeUIViewController(context: Context) -> CanvasViewController {
        let controller = CanvasViewController(model: model)
        model.canvas = controller
        return controller
    }

    func updateUIViewController(_ controller: CanvasViewController, context: Context) {}
}

private struct ExportProgressView: View {
    let progress: Double

    var body: some View {
        VStack(spacing: 12) {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(width: 200)
            Text("Preparing export… \(Int(progress * 100))%")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 16).fill(.regularMaterial))
    }
}
