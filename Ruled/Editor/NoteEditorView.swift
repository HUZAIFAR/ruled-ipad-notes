import SwiftUI

struct NoteEditorView: View {
    @StateObject private var model: NoteEditorModel
    @StateObject private var audio: AudioNotesController
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmDeletePage = false
    /// The page (from 1) the user asked to delete.
    @State private var pageToDelete = 1
    @State private var showPages = false
    @State private var showAudio = false
    @State private var showPageBadge = false
    /// Counts the badge's flashes; each new one restarts its timer.
    @State private var badgeFlashes = 0
    @State private var unreadableAnswered = false
    @State private var holdingAlerts = false
    /// Parts that Start Fresh couldn't open for saving, to say so.
    @State private var stillReadOnly: Set<NoteLayer>?
    /// Waiting for the last changes to be saved before leaving.
    @State private var closing = false
    /// The note was to be closed, but these parts couldn't be saved.
    @State private var unsavedAtClose: NoteParts?

    private var unreadableTitle: String {
        model.unreadableLayers.contains(.drawing) ? "This note’s handwriting couldn’t be read"
                                                  : "Part of this note couldn’t be read"
    }

    private static func list(_ layers: Set<NoteLayer>) -> String {
        ListFormatter.localizedString(byJoining: NoteLayer.allCases.filter(layers.contains).map(\.label))
    }

    /// Unreadable parts of which no copy could be kept: Start Fresh can't
    /// open them for saving, so they stay read-only.
    private var unreadableWithoutCopy: Set<NoteLayer> {
        model.store.unreadableLayersWithoutCopy(for: model.noteID).intersection(model.unreadableLayers)
    }

    /// Unreadable parts of which some items could be read, and are shown.
    /// (Only a file read in part without a copy kept stays unreadable.)
    private var partlyReadLayers: Set<NoteLayer> {
        var shown: Set<NoteLayer> = []
        if !model.initialStickies.isEmpty { shown.insert(.stickies) }
        if !model.initialTextBoxes.isEmpty { shown.insert(.textBoxes) }
        if !model.initialImages.isEmpty { shown.insert(.images) }
        if !model.initialTapes.isEmpty { shown.insert(.tapes) }
        return shown.intersection(model.unreadableLayers)
    }

    /// Whether Start Fresh is offered: the handwriting, if unreadable, has a
    /// copy (without one the note can only be closed); otherwise some
    /// unreadable part has one.
    private var canStartFresh: Bool {
        let noCopy = unreadableWithoutCopy
        if model.unreadableLayers.contains(.drawing) { return !noCopy.contains(.drawing) }
        return !model.unreadableLayers.subtracting(noCopy).isEmpty
    }

    /// Unlike the other parts, recordings are still shown (and new ones kept)
    /// when their list can't be read: their files are found without it.
    private var unreadableRecordingsMessage: String {
        "The list of this note’s recordings couldn’t be fully read. The recordings themselves are kept, and any missing "
            + "from the list are shown as “(recovered)”, but none can be deleted"
            + (canStartFresh && !unreadableWithoutCopy.contains(.audio)
                ? " unless you choose Start Fresh, which makes a new list of them." : " for now.")
    }

    private var unreadableMessage: String {
        let others = model.unreadableLayers.subtracting([.audio])
        var parts: [String] = []
        if !others.isEmpty { parts.append(unreadableMessage(for: others)) }
        if model.unreadableLayers.contains(.audio) { parts.append(unreadableRecordingsMessage) }
        return parts.joined(separator: " ")
    }

    private func unreadableMessage(for layers: Set<NoteLayer>) -> String {
        let noCopy = unreadableWithoutCopy.intersection(layers)
        if layers.contains(.drawing) {
            let list = Self.list(layers)
            guard noCopy.contains(.drawing) else {
                return "Ruled couldn’t read this note’s \(list), so it isn’t shown, and a copy of the file was kept. "
                    + "Start Fresh lets you write in this note again (the copy stays beside it); anything written before is not shown."
            }
            return "Ruled couldn’t read this note’s \(list), so it isn’t shown, and no copy of the file could be kept, "
                + "so the file is left as it is and the note can’t be written in. Close it and try again later."
        }
        let partial = partlyReadLayers
        let whole = layers.subtracting(partial)
        let withCopy = layers.subtracting(noCopy)
        var sentences: [String] = []
        if !whole.isEmpty {
            sentences.append("Ruled couldn’t read this note’s \(Self.list(whole)), so they aren’t shown.")
        }
        if !partial.isEmpty {
            sentences.append("Some of this note’s \(Self.list(partial)) couldn’t be read; the rest are shown.")
        }
        if !withCopy.isEmpty {
            sentences.append(withCopy.count == 1 ? "A copy of the \(Self.list(withCopy)) file was kept."
                                                 : "Copies of the \(Self.list(withCopy)) files were kept.")
        }
        if !noCopy.isEmpty {
            sentences.append((noCopy.count == 1
                ? "No copy of the \(Self.list(noCopy)) file could be kept, so it is left as it is: "
                : "No copies of the \(Self.list(noCopy)) files could be kept, so they are left as they are: ")
                + "changes to them, and new ones you add, won’t be saved.")
        }
        if !withCopy.isEmpty {
            sentences.append(noCopy.isEmpty
                ? "Leave As Is keeps the file untouched (new ones you add won’t be saved). Start Fresh lets you add and save new ones."
                : "Leave As Is keeps every file untouched. Start Fresh lets you add and save new \(Self.list(withCopy)).")
        }
        return sentences.joined(separator: " ")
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
                          onDeletePage: { pageToDelete = model.currentPage; confirmDeletePage = true },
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
        .task(id: badgeFlashes) { await hidePageBadge() }
        .onDisappear {
            audio.stopRecording()
            audio.stopPlayback()
            model.exportCancellation?.cancel() // nobody is left to share it with
        }
        .editorAlerts(self, active: !showPages && !showAudio && !renaming && !confirmDeletePage)
        .alert("Rename Note", isPresented: $renaming) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") { model.rename(to: renameText) }
        }
        .alert("Delete page \(pageToDelete)?", isPresented: $confirmDeletePage) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Page", role: .destructive) { model.canvas?.deletePage(pageToDelete - 1) }
        } message: {
            Text("The ink on this page is removed and the pages after it move up. You can undo this.")
        }
        .sheet(isPresented: $showPages, onDismiss: { model.canvas?.claimKeyboard() }) {
            PagesOverview(model: model)
                .editorAlerts(self, active: showPages)
        }
        .sheet(isPresented: $showAudio, onDismiss: { model.canvas?.claimKeyboard() }) {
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
            .editorAlerts(self, active: showAudio && audio.confirmingDelete == nil && audio.sharing == nil)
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
        /// Start Fresh left these parts read-only: no copy of them was kept.
        case stillReadOnly(Set<NoteLayer>)
        /// The note was to be closed with these parts not on disk.
        case unsavedAtClose(NoteParts)
        case saveFailure(LibraryStore.SaveFailure)
    }

    fileprivate var editorAlert: EditorAlert? {
        if !model.unreadableLayers.isEmpty && !unreadableAnswered { return .unreadable }
        if let layers = stillReadOnly { return .stillReadOnly(layers) }
        if let parts = unsavedAtClose { return .unsavedAtClose(parts) }
        if !closing, let failure = model.saveFailures.first { return .saveFailure(failure) }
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
        case .stillReadOnly: return "Part of this note stays read-only"
        case .unsavedAtClose: return "This note isn’t saved"
        case .saveFailure: return "Couldn’t save"
        }
    }

    private func alertMessage(_ alert: EditorAlert) -> String {
        switch alert {
        case .unreadable:
            return unreadableMessage
        case .stillReadOnly(let layers):
            return "No copy of this note’s \(Self.list(layers)) could be kept, so they can’t be started fresh: "
                + "changes to them, and new ones you add, won’t be saved."
        case .unsavedAtClose(let parts):
            return "Ruled couldn’t save the \(parts.label). The iPad may be out of space. "
                + "If you close the note, Ruled keeps your changes and tries again, but they are lost if the app quits first."
        case .saveFailure(let failure):
            return failure.description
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
                Button(canStartFresh ? "Leave As Is" : "OK", role: .cancel) {
                    settleAlert { unreadableAnswered = true }
                }
            }
            if canStartFresh {
                Button("Start Fresh") {
                    settleAlert {
                        unreadableAnswered = true
                        let kept = model.startFresh(model.unreadableLayers)
                        audio.saveListStartedFresh()
                        if kept.contains(.drawing) {
                            close()
                        } else if !kept.isEmpty {
                            stillReadOnly = kept
                        }
                    }
                }
            }
        case .stillReadOnly:
            Button("OK", role: .cancel) {
                settleAlert { stillReadOnly = nil }
            }
        case .unsavedAtClose:
            // Any of them also answers the alert about the failure itself.
            Button("Retry") {
                settleAlert { (unsavedAtClose, model.saveFailures) = (nil, []) }
                close()
            }
            Button("Export") {
                settleAlert { (unsavedAtClose, model.saveFailures) = (nil, []) }
                model.canvas?.share(.pdf)
            }
            Button("Close Anyway", role: .destructive) {
                settleAlert { (unsavedAtClose, model.saveFailures) = (nil, []) }
                leave()
            }
        case .saveFailure:
            Button("OK", role: .cancel) {
                settleAlert { model.saveFailures = Array(model.saveFailures.dropFirst()) }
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

    /// Closes the note once its last changes are on disk, which normally is
    /// at once. When they can't be saved the note stays open and asks.
    private func close() {
        guard !closing else { return }
        audio.stopRecording()
        audio.stopPlayback()
        model.canvas?.flushSave()
        let store = model.store, id = model.noteID
        guard store.hasUnsavedChanges(id) else { return leave() }
        closing = true
        store.finishSaving(id) { saved in
            guard closing else { return }
            if saved { return leave() }
            closing = false
            unsavedAtClose = store.failingParts[id] ?? .ink
        }
        // A long note may take longer than anyone should wait. The store has
        // the changes, and the library tells if they can't be saved after all.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if closing, store.failingParts[id] == nil { leave() }
        }
    }

    private func leave() {
        closing = false
        model.stopShowingSaveFailures()
        dismiss()
    }

    private func flashPageBadge() {
        withAnimation(.easeOut(duration: 0.15)) { showPageBadge = true }
        badgeFlashes &+= 1
    }

    /// Hides the badge a moment after its last flash. A view task, not a work
    /// item kept in `@State`: the item's closure would hold this view, which
    /// holds the item, and keep the closed note in memory for good.
    private func hidePageBadge() async {
        guard showPageBadge else { return }
        // Cancelled by the next flash, which hides the badge itself, or by
        // the note closing.
        do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
        withAnimation(.easeIn(duration: 0.3)) { showPageBadge = false }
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
