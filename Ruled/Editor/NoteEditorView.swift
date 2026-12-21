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
    @State private var unreadableAnswered = false
    @State private var holdingAlerts = false

    private var unreadableTitle: String {
        model.unreadableLayers.contains(.drawing) ? "This note’s handwriting couldn’t be read"
                                                  : "Part of this note couldn’t be read"
    }

    private var unreadableMessage: String {
        let parts = NoteLayer.allCases.filter(model.unreadableLayers.contains).map(\.label)
        let list = ListFormatter.localizedString(byJoining: parts)
        if model.unreadableLayers.contains(.drawing) {
            return "Ruled couldn’t read this note’s \(list), so it isn’t shown, and a copy of the file was kept. "
                + "Start Fresh lets you write in this note again (the copy stays beside it); anything written before is not shown."
        }
        return "Ruled couldn’t read this note’s \(list), so they aren’t shown, and a copy was kept. "
            + "Leave As Is keeps the file untouched (new ones you add won’t be saved). Start Fresh lets you add and save new ones."
    }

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

                    if audio.showsStatusPill {
                        AudioStatusPill(audio: audio) { showAudio = true }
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
                .animation(.easeInOut(duration: 0.18), value: audio.showsStatusPill)

                if let progress = model.exportProgress {
                    ExportProgressView(progress: progress) { model.exportCancellation?.cancel() }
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
        .editorAlerts(self, active: !showPages && !showAudio && !renaming && !confirmDeletePage)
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
                .editorAlerts(self, active: showPages)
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
            .editorAlerts(self, active: showAudio)
        }
    }

    // MARK: Alerts the editor raises

    /// What the editor has to tell the user (not alerts the user asked for,
    /// like Rename): shown over whichever sheet is up, one at a time.
    fileprivate enum EditorAlert {
        /// A part of the note couldn't be read. It is shown empty and never
        /// saved over; for handwriting, writing would otherwise be silently
        /// lost, so the only choices are to leave or start fresh.
        case unreadable
        case saveFailure(LibraryStore.SaveFailure)
    }

    fileprivate var editorAlert: EditorAlert? {
        if !model.unreadableLayers.isEmpty && !unreadableAnswered { return .unreadable }
        if let failure = model.saveFailure { return .saveFailure(failure) }
        return nil
    }

    /// Shows the editor's alerts on `content` while `active`: the editor
    /// itself, or the sheet that is up (an alert can't show from under one).
    /// An alert is only settled by its buttons, so one hidden by a sheet
    /// closing shows again on the editor.
    fileprivate func alertHost<Content: View>(_ content: Content, active: Bool) -> some View {
        let alert = editorAlert
        return content.alert(alert.map(alertTitle) ?? "", isPresented: Binding(
            get: { active && !holdingAlerts && editorAlert != nil },
            set: { _ in }), presenting: alert) { alert in
            alertActions(alert)
        } message: { alert in
            Text(alertMessage(alert))
        }
    }

    private func alertTitle(_ alert: EditorAlert) -> String {
        switch alert {
        case .unreadable: return unreadableTitle
        case .saveFailure: return "Couldn’t save"
        }
    }

    private func alertMessage(_ alert: EditorAlert) -> String {
        switch alert {
        case .unreadable:
            return unreadableMessage
        case .saveFailure(let failure):
            return failure.description
                + " Your changes are still here, and Ruled keeps trying to save them while this note is open."
        }
    }

    @ViewBuilder
    private func alertActions(_ alert: EditorAlert) -> some View {
        switch alert {
        case .unreadable:
            if model.unreadableLayers.contains(.drawing) {
                Button("Close Note", role: .cancel) {
                    settleAlert { unreadableAnswered = true }
                    close()
                }
            } else {
                Button("Leave As Is", role: .cancel) {
                    settleAlert { unreadableAnswered = true }
                }
            }
            Button("Start Fresh") {
                settleAlert { unreadableAnswered = true }
                let kept = model.startFresh(model.unreadableLayers)
                if kept.contains(.drawing) { close() }
            }
        case .saveFailure:
            Button("OK", role: .cancel) {
                settleAlert { model.saveFailure = nil }
            }
        }
    }

    /// Settles the alert on screen, and holds the next one back a moment so
    /// it presents as a new alert once this one has gone.
    private func settleAlert(_ settle: () -> Void) {
        holdingAlerts = true
        settle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { holdingAlerts = false }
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

private extension View {
    /// The editor's own alerts, shown here while `active`.
    func editorAlerts(_ editor: NoteEditorView, active: Bool) -> some View {
        editor.alertHost(self, active: active)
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
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(width: 200)
            Text("Preparing export… \(Int(progress * 100))%")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Button("Cancel", role: .cancel, action: onCancel)
                .font(.subheadline.weight(.medium))
        }
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 16).fill(.regularMaterial))
    }
}
