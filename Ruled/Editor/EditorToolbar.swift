import SwiftUI

extension Color {
    /// Marks hidden layers: an orange dark enough for white text on it.
    static let hiddenLayers = Color(red: 0.72, green: 0.34, blue: 0)
}

struct EditorToolbar: View {
    @ObservedObject var model: NoteEditorModel
    @ObservedObject var audio: AudioNotesController
    /// Where an iPhone Duo's fold crosses the toolbar, which is as wide as the editor.
    let fold: CGRect?
    let onClose: () -> Void
    let onRename: () -> Void
    let onDeletePage: () -> Void
    let onShowPages: () -> Void
    let onShowAudio: () -> Void

    @State private var cornerInset = CGSize.zero
    /// Lives here, not in the button: ViewThatFits rebuilds the button when the
    /// layout variant changes, which used to close the open Live popover.
    @State private var showLive = false
    @State private var barWidth: CGFloat = 0

    var body: some View {
        Group {
            if let fold {
                rows(beside: fold)
            } else {
                ViewThatFits(in: .horizontal) {
                    singleRow(titleWidth: 160)
                    singleRow(titleWidth: 100)
                    twoRows(titleWidth: 240)
                    twoRows(titleWidth: 160)
                    // iPad mini portrait: a shorter title keeps the First/Last page
                    // arrows, which the chip-only rows below drop.
                    twoRows(titleWidth: 90)
                    narrowRows
                    narrowestRows
                }
            }
        }
        .background(
            Color.white
                .shadow(color: .black.opacity(0.08), radius: 0, y: 0.5)
                .ignoresSafeArea(edges: .top)
        )
        .background { cornerInsetReader }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { barWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in barWidth = width }
            }
        }
        .onChange(of: model.tool) { _, tool in
            // The long hint lives in a toast so the options row stays narrow.
            if tool == .tape { model.showToast("Drag over answers · tap to peel · hold to delete") }
        }
    }

    // MARK: Variants

    private func singleRow(titleWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            leading(titleWidth: titleWidth)
            Spacer(minLength: 10)
            tools(tight: true, toggles: false)
            Spacer(minLength: 10)
            actions(pages: .buttons, tight: true)
        }
        .padding(.horizontal, 12)
        .padding(.leading, cornerPadding(rowTop: 0))
        .frame(height: 54)
    }

    private func twoRows(titleWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                leading(titleWidth: titleWidth)
                Spacer(minLength: 12)
                actions(pages: .buttons)
            }
            .padding(.horizontal, 14)
            .padding(.leading, cornerPadding(rowTop: 0))
            .frame(height: 46)
            tools(tight: true)
                .padding(.horizontal, 14)
                .padding(.leading, cornerPadding(rowTop: 46))
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 44)
                .padding(.bottom, 4)
        }
    }

    /// As tall as `twoRows`, with the title and tools on one side of the fold
    /// and the actions on the other.
    private func rows(beside fold: CGRect) -> some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                leading(titleWidth: nil)
                    .padding(.horizontal, 8)
                    .padding(.leading, cornerPadding(rowTop: 0))
                    .frame(height: 46)
                scrollingTools
                    .padding(.leading, cornerPadding(rowTop: 46))
            }
            .frame(width: fold.minX)
            ViewThatFits(in: .horizontal) {
                actions(pages: .buttons)
                actions(pages: .buttons, tight: true)
                actions(pages: .chip, tight: true)
            }
            .padding(.trailing, 14)
            .frame(height: 46)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, fold.width)
        }
    }

    private var narrowRows: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                leading(titleWidth: nil)
                actions(pages: .chip)
            }
            .padding(.horizontal, 8)
            .padding(.leading, cornerPadding(rowTop: 0))
            .frame(height: 46)
            scrollingTools
                .padding(.leading, cornerPadding(rowTop: 46))
        }
    }

    private var narrowestRows: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                leading(titleWidth: nil)
                pageChip
            }
            .padding(.horizontal, 8)
            .padding(.leading, cornerPadding(rowTop: 0))
            .frame(height: 46)
            ViewThatFits(in: .horizontal) {
                narrowestActions()
                narrowestActions(tight: true)
                ScrollView(.horizontal, showsIndicators: false) { narrowestActions(tight: true) }
            }
            .padding(.leading, cornerPadding(rowTop: 46))
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
            .frame(height: 44)
            scrollingTools
        }
    }

    private func narrowestActions(tight: Bool = false) -> some View {
        HStack(spacing: tight ? 1 : 4) {
            history(tight: tight)
            Spacer(minLength: 0)
            actions(history: false, pages: .none, tight: tight)
        }
        .padding(.horizontal, 8)
    }

    private var scrollingTools: some View {
        ViewThatFits(in: .horizontal) {
            tools().padding(.horizontal, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                tools().padding(.horizontal, 8)
            }
        }
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: 44)
        .padding(.bottom, 4)
    }

    // MARK: Window controls

    private func cornerPadding(rowTop: CGFloat) -> CGFloat {
        cornerInset.height > rowTop ? cornerInset.width : 0
    }

    @ViewBuilder private var cornerInsetReader: some View {
        if #available(iOS 26.0, *) {
            GeometryReader { geo in
                let inset = geo.containerCornerInsets.topLeading
                Color.clear
                    .onAppear { cornerInset = inset }
                    .onChange(of: inset) { _, inset in cornerInset = inset }
            }
        }
    }

    /// A popover can't be wider than its window, less a small margin.
    private var livePanelWidth: CGFloat {
        barWidth > 0 ? min(400, max(280, barWidth - 20)) : 400
    }

    // MARK: Groups

    private enum PageControls {
        case buttons, chip, none
    }

    private func leading(titleWidth: CGFloat?) -> some View {
        HStack(spacing: 6) {
            Button(action: onClose) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Back to library")

            Button(action: onRename) {
                HStack(spacing: 5) {
                    if model.hasPDF {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(model.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(idealWidth: titleWidth == nil ? 60 : nil, maxWidth: titleWidth ?? .infinity,
                       alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.title)
            .accessibilityHint("Rename")
        }
    }

    /// Minimalist primary tool strip: Pen, Highlighter, Eraser, Lasso/Box.
    /// All secondary tools live neatly inside the ••• menu.
    /// `toggles: false` leaves the inline Ruler and Scribble to Erase toggles
    /// out (both are also in the ••• menu), so the single-row toolbar still
    /// fits an iPad mini or 11-inch iPad in landscape.
    private func tools(tight: Bool = false, toggles: Bool = true) -> some View {
        HStack(spacing: toolSpacing(tight)) {
            toolButton(.pen, icon: "pencil.tip", label: "Pen", tight: tight)
            toolButton(.highlighter, icon: "highlighter", label: "Highlighter", tight: tight)
            toolButton(.eraser, icon: "eraser", label: "Eraser", tight: tight)
            toolButton(.box, icon: model.selectionMode.symbol, label: "Select (\(model.selectionMode.label))", tight: tight)

            divider(tight: tight)

            options(tight: tight, toggles: toggles)
        }
    }

    /// The options beside the tool buttons. Every tool's options are laid out
    /// (invisibly) at once, so the section is always as wide as the widest and
    /// the tool buttons, and the rest of the toolbar, never shift or re-wrap
    /// when the tool changes.
    private func options(tight: Bool, toggles: Bool = true) -> some View {
        ZStack(alignment: .leading) {
            Group {
                inkOptions(.pen, tight: tight, toggles: toggles)
                inkOptions(.highlighter, tight: tight, toggles: toggles)
                eraserOptions(tight: tight)
                selectionOptions(tight: tight)
                tapeOptions(tight: tight)
            }
            .hidden()
            .accessibilityHidden(true)

            switch model.tool {
            case .pen:
                inkOptions(.pen, tight: tight, toggles: toggles)
            case .highlighter:
                inkOptions(.highlighter, tight: tight, toggles: toggles)
            case .eraser:
                eraserOptions(tight: tight)
            case .box:
                selectionOptions(tight: tight)
            case .tape:
                tapeOptions(tight: tight)
            case .space:
                hint("Touch, then drag down")
            case .laser:
                hint("Point to show a fading trail")
            }
        }
    }

    private func inkOptions(_ tool: EditorTool, tight: Bool, toggles: Bool = true) -> some View {
        let pen = tool == .pen
        let palette = pen ? PenColor.palette : Highlighter.palette
        let widths = pen ? PenWidth.all : Highlighter.widths
        let colorIndex = pen ? model.colorIndex : model.highlighterColorIndex
        let widthIndex = pen ? model.widthIndex : model.highlighterWidthIndex
        return HStack(spacing: toolSpacing(tight)) {
            ForEach(Array(palette.enumerated()), id: \.element.id) { index, ink in
                Button {
                    if pen { model.select(color: index) } else { model.select(highlighterColor: index) }
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(ink.color, lineWidth: colorIndex == index ? 2 : 0)
                            .frame(width: 30, height: 30)
                        Circle()
                            .fill(ink.color)
                            .frame(width: 22, height: 22)
                    }
                    .frame(width: tight ? 32 : 36, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pen ? ink.name : "\(ink.name) highlighter")
                .accessibilityAddTraits(colorIndex == index ? .isSelected : [])
            }

            divider(tight: tight)

            ForEach(widths) { width in
                Button {
                    if pen { model.select(width: width.id) } else { model.select(highlighterWidth: width.id) }
                } label: {
                    Circle()
                        .fill(palette[colorIndex].color)
                        .frame(width: width.dot, height: width.dot)
                        .frame(width: 32, height: 32)
                        .background(selection(widthIndex == width.id))
                        .frame(width: tight ? 34 : 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(width.name) \(pen ? "pen" : "highlighter")")
                .accessibilityAddTraits(widthIndex == width.id ? .isSelected : [])
            }

            if toggles {
            divider(tight: tight)
            Button {
                model.rulerActive.toggle()
                model.showToast(model.rulerActive ? "Ruler on" : "Ruler off")
            } label: {
                Image(systemName: "ruler")
                    .font(.system(size: 16, weight: model.rulerActive ? .semibold : .regular))
                    .foregroundStyle(model.rulerActive ? Color.accentColor : Color.secondary.opacity(0.6))
                    .frame(width: 32, height: 32)
                    .background(selection(model.rulerActive))
                    .frame(width: tight ? 34 : 38, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Ruler")
            .accessibilityValue(model.rulerActive ? "On" : "Off")
            .accessibilityAddTraits(model.rulerActive ? .isSelected : [])

            if pen {
                divider(tight: tight)
                Button {
                    model.scribbleToErase.toggle()
                    model.showToast(model.scribbleToErase ? "Scribble to Erase on" : "Scribble to Erase off")
                } label: {
                    Image(systemName: "scribble.variable")
                        .font(.system(size: 16, weight: model.scribbleToErase ? .semibold : .regular))
                        .foregroundStyle(model.scribbleToErase ? Color.accentColor : Color.secondary.opacity(0.6))
                        .frame(width: 32, height: 32)
                        .background(selection(model.scribbleToErase))
                        .frame(width: tight ? 34 : 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Scribble to Erase")
                .accessibilityValue(model.scribbleToErase ? "On" : "Off")
                .accessibilityAddTraits(model.scribbleToErase ? .isSelected : [])
            }
            }
        }
    }

    private func eraserOptions(tight: Bool) -> some View {
        HStack(spacing: toolSpacing(tight)) {
            HStack(spacing: 2) {
                ForEach(EraserMode.allCases) { mode in
                    let selected = model.eraserMode == mode
                    Button { model.select(eraserMode: mode) } label: {
                        Text(mode.label)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 30)
                            .background(Capsule().fill(selected ? Color.accentColor : Color.clear))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Erase by \(mode.label.lowercased())")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Capsule().fill(Color.black.opacity(0.06)))

            divider(tight: tight)

            ForEach(EraserSize.all) { size in
                Button { model.select(eraserSize: size.id) } label: {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.75), lineWidth: 1.5)
                        .frame(width: size.dot, height: size.dot)
                        .frame(width: 32, height: 32)
                        .background(selection(model.eraserSizeIndex == size.id))
                        .frame(width: tight ? 34 : 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(size.name) eraser")
                .accessibilityAddTraits(model.eraserSizeIndex == size.id ? .isSelected : [])
            }
        }
    }

    private func tapeOptions(tight: Bool) -> some View {
        HStack(spacing: tight ? 4 : 8) {
            ForEach(TapeColor.allCases) { choice in
                Button { model.tapeColor = choice } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(choice.color, lineWidth: model.tapeColor == choice ? 2 : 0)
                            .frame(width: 28, height: 28)
                        Circle()
                            .fill(choice.color)
                            .frame(width: 20, height: 20)
                    }
                    .frame(width: tight ? 32 : 36, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(choice.label) tape")
                .accessibilityAddTraits(model.tapeColor == choice ? .isSelected : [])
            }
        }
    }

    private func selectionOptions(tight: Bool) -> some View {
        HStack(spacing: tight ? 6 : 10) {
            HStack(spacing: 2) {
                ForEach(SelectionMode.allCases) { mode in
                    let selected = model.selectionMode == mode
                    Button { model.select(selectionMode: mode) } label: {
                        Label(mode.label, systemImage: mode.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(Capsule().fill(selected ? Color.accentColor : Color.clear))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Capsule().fill(Color.black.opacity(0.06)))

            hint(model.selectionMode == .lasso ? "Circle ink to select" : "Drag a box to select")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    @ViewBuilder private func history(tight: Bool = false) -> some View {
        iconButton("arrow.uturn.backward", label: "Undo", disabled: !model.canUndo, tight: tight) { model.canvas?.undo() }
        iconButton("arrow.uturn.forward", label: "Redo", disabled: !model.canRedo, tight: tight) { model.canvas?.redo() }
    }

    /// Minimalist primary actions: Undo/Redo, Eye, Bookmark, First/Page/Last, •••, Live, Share.
    private func actions(history showsHistory: Bool = true, pages: PageControls, tight: Bool = false) -> some View {
        HStack(spacing: tight ? 1 : 4) {
            if showsHistory { history(tight: tight) }

            // Eye toggle: hides every layer, or brings back whichever are hidden.
            let anyHidden = model.isAnyLayerHidden
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if anyHidden { model.showAllLayers() } else { model.annotationsHidden = true }
                }
            } label: {
                Image(systemName: anyHidden ? "eye.slash.fill" : "eye")
                    .font(.system(size: 17, weight: anyHidden ? .semibold : .regular))
                    .foregroundStyle(anyHidden ? Color.white : Color.accentColor)
                    .frame(width: 34, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(anyHidden ? Color.hiddenLayers : Color.clear)
                    )
                    .frame(width: tight ? 36 : 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(anyHidden ? "Show hidden layers" : "Hide writing")

            // Bookmark current page
            Button { model.toggleCurrentPageBookmark() } label: {
                Image(systemName: model.isCurrentPageBookmarked ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(model.isCurrentPageBookmarked ? Color.orange : Color.accentColor)
                    .frame(width: tight ? 36 : 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isCurrentPageBookmarked ? "Remove bookmark" : "Bookmark page")

            if pages == .buttons {
                iconButton("arrow.up.to.line", label: "First page", disabled: false, tight: tight) { model.canvas?.goToFirstPage() }
                    .padding(.leading, tight ? 1 : 2)
                pageChip
                iconButton("arrow.down.to.line", label: "Last page", disabled: false, tight: tight) { model.canvas?.goToLastPage() }
            } else if pages == .chip {
                pageChip
            }

            moreMenu(pages: pages, tight: tight)

            ToolbarLiveButton(isPresented: $showLive, width: tight ? 36 : 44, panelWidth: livePanelWidth)

            Menu {
                Section("Share whole note") {
                    Button { model.canvas?.share(.pdf) } label: {
                        Label("PDF (with writing)", systemImage: "doc.richtext")
                    }
                    Button { model.canvas?.share(.pdfClean) } label: {
                        Label("Clean PDF (without writing)", systemImage: "doc")
                    }
                    Button { model.canvas?.share(.png) } label: {
                        Label("PNG Images", systemImage: "photo.on.rectangle")
                    }
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 18, weight: .regular))
                    .frame(width: tight ? 36 : 44, height: 44)
                    .contentShape(Rectangle())
            }
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { model.shareButtonFrame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, frame in model.shareButtonFrame = frame }
            })
            .accessibilityLabel("Share")
        }
    }

    // MARK: Layers

    /// Shows the layer a tool works on: on a hidden one it would do nothing.
    private func show(_ hidden: ReferenceWritableKeyPath<NoteEditorModel, Bool>) {
        model.annotationsHidden = false
        model[keyPath: hidden] = false
    }

    /// A per-layer toggle. While Hide All is on every layer is hidden anyway, so
    /// the switch reads on and is locked until Hide All is turned off.
    private func layerToggle(_ title: String, symbol: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: Binding(get: { model.annotationsHidden || isOn.wrappedValue },
                             set: { isOn.wrappedValue = $0 })) {
            Label(title, systemImage: symbol)
        }
        .disabled(model.annotationsHidden)
    }

    // MARK: Secondary Tools & Options Menu (•••)

    /// A layer whose file couldn't be read, and that the user left as it is:
    /// nothing new in it would be saved, so nothing new can be added.
    private func isReadOnly(_ layer: NoteLayer) -> Bool {
        model.unreadableLayers.contains(layer)
    }

    @ViewBuilder private func insertLabel(_ title: String, symbol: String, layer: NoteLayer) -> some View {
        if isReadOnly(layer) {
            Image(systemName: symbol)
            Text(title)
            Text("Couldn’t be read in this note")
        } else {
            Label(title, systemImage: symbol)
        }
    }

    private func moreMenu(pages: PageControls, tight: Bool = false) -> some View {
        Menu {
            // Insert
            Section("Insert") {
                Button { model.canvas?.addTextBox() } label: {
                    insertLabel("Text Box", symbol: "textbox", layer: .textBoxes)
                }
                .disabled(isReadOnly(.textBoxes))
                Button { model.canvas?.pickImage() } label: {
                    insertLabel("Image from Photos", symbol: "photo.badge.plus", layer: .images)
                }
                .disabled(isReadOnly(.images))
                Button { model.canvas?.addStickyNote() } label: {
                    insertLabel("Sticky Note", symbol: "note.text.badge.plus", layer: .stickies)
                }
                .disabled(isReadOnly(.stickies))
                Button { model.canvas?.selectAll() } label: {
                    Label("Select All Ink", systemImage: "checkmark.rectangle")
                }
                Button {
                    show(\.inkHidden)
                    model.tool = .space
                } label: {
                    Label("Insert Space", systemImage: "arrow.up.and.down.text.horizontal")
                }
            }

            // Tools
            Section("Tools") {
                Button {
                    show(\.tapesHidden)
                    model.tool = .tape
                } label: {
                    insertLabel("Study Tape", symbol: "rectangle.fill.on.rectangle.angled.fill", layer: .tapes)
                }
                .disabled(isReadOnly(.tapes))
                if model.tapeCount > 0 {
                    Button { model.canvas?.coverAllTapes() } label: {
                        Label("Cover All Tape", systemImage: "eye.slash")
                    }
                    Button { model.canvas?.revealAllTapes() } label: {
                        Label("Reveal All Tape", systemImage: "eye")
                    }
                }
                Button {
                    model.annotationsHidden = false
                    model.tool = .laser
                } label: {
                    Label("Laser Pointer", systemImage: "cursorarrow.rays")
                }
                Toggle(isOn: $model.rulerActive) {
                    Label("Ruler", systemImage: "ruler")
                }
                Toggle(isOn: Binding(get: { model.arrangingImages },
                                     set: { on in
                    // Arranging is its own mode: leave Tape, Select, Space or
                    // Laser first so only one exit is ever needed.
                    if on {
                        show(\.imagesHidden)
                        model.backToInk()
                    }
                    model.arrangingImages = on
                })) {
                    Label("Arrange Images", systemImage: "photo.on.rectangle.angled")
                }
                .disabled(model.imageCount == 0)
                Button(action: onShowAudio) {
                    Label(audio.isPaused ? "Audio Notes (Paused)" : audio.isRecording ? "Audio Notes (Recording…)" : "Audio Notes",
                          systemImage: audio.isRecording ? "waveform" : "mic")
                }
            }

            // Overlays & Layers
            Section("Organize") {
                Menu {
                    Toggle(isOn: $model.annotationsHidden) {
                        Label("Hide All Layers", systemImage: "eye.slash")
                    }
                    Divider()
                    layerToggle("Hide Handwriting", symbol: "pencil.tip", isOn: $model.inkHidden)
                    layerToggle("Hide Sticky Notes", symbol: "note.text", isOn: $model.stickiesHidden)
                    layerToggle("Hide Text Boxes", symbol: "textbox", isOn: $model.textBoxesHidden)
                    layerToggle("Hide Images", symbol: "photo", isOn: $model.imagesHidden)
                    layerToggle("Hide Study Tape", symbol: "rectangle.fill.on.rectangle.angled.fill",
                                isOn: $model.tapesHidden)
                } label: {
                    Label("Layers", systemImage: "square.3.layers.3d")
                }

                Menu {
                    ForEach(StickyColor.allCases) { color in
                        Button {
                            model.stickyDefaultColor = color
                            model.canvas?.addStickyNote(color: color)
                        } label: {
                            Text("New \(color.label) Note")
                        }
                        .disabled(isReadOnly(.stickies))
                    }
                    Divider()
                    Button { model.canvas?.collapseAllStickies() } label: {
                        Label("Collapse All Notes", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .disabled(model.stickyCount == 0)
                    Button { model.canvas?.expandAllStickies() } label: {
                        Label("Expand All Notes", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .disabled(model.stickyCount == 0)
                } label: {
                    Label("Sticky Notes", systemImage: "note.text")
                }

                Menu {
                    Picker("Style", selection: $model.paperStyle) {
                        ForEach(PaperStyle.allCases) { style in
                            Label(style.label, systemImage: style.symbol).tag(style)
                        }
                    }
                    Divider()
                    Picker("Paper Color", selection: $model.paperColor) {
                        ForEach(PaperColor.allCases) { tint in
                            Text(tint.label).tag(tint)
                        }
                    }
                } label: {
                    Label("Page Template", systemImage: "doc.text")
                }

                Menu {
                    Toggle(isOn: $model.scribbleToErase) {
                        Label("Scribble to Erase", systemImage: "scribble.variable")
                    }
                    Toggle(isOn: $model.shapeSnapping) {
                        Label("Hold to Snap Shapes", systemImage: "square.on.circle")
                    }
                    Toggle(isOn: $model.circleToLasso) {
                        Label("Circle to Lasso", systemImage: "lasso")
                    }
                } label: {
                    Label("Pen Gestures", systemImage: "hand.point.up.left")
                }

                Toggle(isOn: $model.fingerDrawing) {
                    Label("Draw with Finger", systemImage: "hand.draw")
                }
            }

            // Pages
            Section("Pages") {
                Button { model.canvas?.goToFirstPage() } label: {
                    Label("First Page", systemImage: "arrow.up.to.line")
                }
                Button { model.canvas?.goToLastPage() } label: {
                    Label("Last Page", systemImage: "arrow.down.to.line")
                }
                Button { model.canvas?.addPage() } label: {
                    Label("Add Page at End", systemImage: "doc.badge.plus")
                }
                .disabled(model.pageCount >= PageLayout.maxPages)
                Button { model.canvas?.duplicatePage(model.currentPage - 1) } label: {
                    Label("Duplicate Page \(model.currentPage)", systemImage: "plus.square.on.square")
                }
                .disabled(model.pageCount >= PageLayout.maxPages)
                Button { model.canvas?.insertPage(after: model.currentPage - 1) } label: {
                    Label("Insert Page After Page \(model.currentPage)", systemImage: "plus.rectangle.on.rectangle")
                }
                .disabled(model.pageCount >= PageLayout.maxPages)
                Button { onRename() } label: { Label("Rename Note", systemImage: "pencil") }
                Button(role: .destructive) { onDeletePage() } label: {
                    Label("Delete Page \(model.currentPage)", systemImage: "trash")
                }
                .disabled(model.pageCount <= 1)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 19, weight: .regular))
                .frame(width: tight ? 36 : 44, height: 44)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if audio.isRecording {
                        Circle()
                            .fill(audio.isPaused ? Color.orange : Color.red)
                            .frame(width: 8, height: 8)
                            .offset(x: -4, y: 7)
                    }
                }
                .overlay(alignment: .topLeading) {
                    // The ruler only draws with the pen or highlighter, but the
                    // setting stays on across other tools: show that it is.
                    if model.rulerActive && model.tool != .pen && model.tool != .highlighter {
                        Image(systemName: "ruler.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                            .offset(x: 4, y: 6)
                    }
                }
        }
        .accessibilityLabel("More tools and options")
        .accessibilityValue(menuBadges)
    }

    /// What the badges on the ••• button show, for VoiceOver.
    private var menuBadges: String {
        var badges: [String] = []
        if audio.isRecording { badges.append(audio.isPaused ? "Recording paused" : "Recording") }
        if model.rulerActive && model.tool != .pen && model.tool != .highlighter { badges.append("Ruler on") }
        return badges.joined(separator: ", ")
    }

    // MARK: Pieces

    private var pageChip: some View {
        Button(action: onShowPages) {
            Text("\(model.pageCount) / \(model.pageCount)")
                .hidden()
                .overlay { Text("\(model.currentPage) / \(model.pageCount)") }
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(Capsule().fill(Color.black.opacity(0.06)))
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pages")
        .accessibilityValue("Page \(model.currentPage) of \(model.pageCount)")
    }

    private func toolSpacing(_ tight: Bool) -> CGFloat {
        tight ? 3 : 6
    }

    private func divider(tight: Bool) -> some View {
        Rectangle()
            .fill(Color.black.opacity(0.12))
            .frame(width: 1, height: 24)
            .padding(.horizontal, tight ? 4 : 6)
    }

    private func selection(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.accentColor.opacity(0.14) : .clear)
    }

    private func toolButton(_ tool: EditorTool, icon: String, label: String, tight: Bool = false) -> some View {
        toolIcon(icon, label: label, selected: model.tool == tool, tight: tight) { model.tool = tool }
    }

    private func toolIcon(_ icon: String, label: String, selected: Bool, tight: Bool = false,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(width: 38, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(selected ? Color.accentColor : Color.clear)
                )
                .frame(width: tight ? 40 : 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconButton(_ icon: String, label: String, disabled: Bool, tight: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .frame(width: tight ? 36 : 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

/// The Live button with its popover state held by the toolbar, so the popover
/// survives a change of toolbar layout.
private struct ToolbarLiveButton: View {
    @Binding var isPresented: Bool
    var width: CGFloat = 44
    let panelWidth: CGFloat
    @ObservedObject private var live = LiveShareService.shared

    var body: some View {
        Button { isPresented = true } label: {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 18, weight: .regular))
                .frame(width: width, height: 44)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if let color = indicatorColor {
                        Circle()
                            .fill(color)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                            .offset(x: -3, y: 6)
                    }
                }
        }
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            LivePanel(width: panelWidth)
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel("Live to Computer")
        .accessibilityValue(accessibilityStatus)
    }

    private var indicatorColor: Color? {
        switch live.indicator {
        case .off: return nil
        case .upToDate: return .green
        case .sending: return .blue
        case .problem: return .orange
        }
    }

    private var accessibilityStatus: String {
        guard let session = live.currentSession else { return "Offline" }
        let name = "\(session.title) (\(session.provider.label))"
        switch live.indicator {
        case .off, .upToDate: return "Shared with \(name), up to date"
        case .sending: return "Shared with \(name), sending"
        case .problem: return live.lastError ?? "Shared with \(name), needs attention"
        }
    }
}
