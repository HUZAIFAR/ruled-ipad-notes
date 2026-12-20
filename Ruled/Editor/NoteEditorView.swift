import SwiftUI

struct NoteEditorView: View {
    @StateObject private var model: NoteEditorModel
    @StateObject private var audio: AudioNotesController
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmDeletePage = false
    @State private var showPages = false
    @State private var showAudio = false
    @State private var showPageBadge = false
    @State private var hideBadgeWork: DispatchWorkItem?

    init(note: NoteMeta, store: LibraryStore) {
        _model = StateObject(wrappedValue: NoteEditorModel(note: note, store: store))
        _audio = StateObject(wrappedValue: AudioNotesController(noteID: note.id, store: store))
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorToolbar(model: model,
                          audio: audio,
                          onClose: close,
                          onRename: { renameText = model.title; renaming = true },
                          onDeletePage: { confirmDeletePage = true },
                          onShowPages: { showPages = true },
                          onShowAudio: { showAudio = true })
            ZStack(alignment: .bottom) {
                CanvasRepresentable(model: model)
                    .ignoresSafeArea(edges: .bottom)

                VStack(spacing: 10) {
                    if let toast = model.statusToast {
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.black.opacity(0.75)))
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                            .allowsHitTesting(false)
                    }

                    if audio.isRecording {
                        Button { showAudio = true } label: {
                            HStack(spacing: 6) {
                                Circle().fill(Color.white).frame(width: 8, height: 8)
                                Text("Recording audio · Tap to view")
                                    .font(.system(size: 13.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.red))
                            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if model.annotationsHidden || model.inkHidden {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                model.annotationsHidden = false
                                model.inkHidden = false
                            }
                        } label: {
                            Label(model.annotationsHidden ? "Writing hidden · Show" : "Handwriting hidden · Show",
                                  systemImage: "eye.slash.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.orange))
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if model.arrangingImages {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                model.arrangingImages = false
                            }
                        } label: {
                            Label("Done arranging images", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.accentColor))
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if model.tool == .tape || model.tool == .laser || model.tool == .space {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                model.backToInk()
                            }
                        } label: {
                            let label = model.tool == .tape ? "Study Tape · Done"
                                      : model.tool == .laser ? "Laser Pointer · Done"
                                      : "Insert Space · Done"
                            Label(label, systemImage: "checkmark.circle.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.accentColor))
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if showPageBadge {
                        Text("\(model.currentPage) / \(model.pageCount)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.bottom, 18)
                .animation(.easeInOut(duration: 0.18), value: model.statusToast)
                .animation(.easeInOut(duration: 0.18), value: model.annotationsHidden)
                .animation(.easeInOut(duration: 0.18), value: model.inkHidden)
                .animation(.easeInOut(duration: 0.18), value: model.tool)
                .animation(.easeInOut(duration: 0.18), value: model.arrangingImages)
                .animation(.easeInOut(duration: 0.18), value: audio.isRecording)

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
        .onDisappear {
            audio.stopRecording()
            audio.stopPlayback()
        }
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
        .sheet(isPresented: $showAudio) {
            NavigationStack {
                AudioNotesPanel(audio: audio)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showAudio = false }
                        }
                    }
            }
            .presentationDetents([.medium])
        }
    }

    private func close() {
        audio.stopRecording()
        audio.stopPlayback()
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
