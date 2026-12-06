import SwiftUI

struct EditorToolbar: View {
    @ObservedObject var model: NoteEditorModel
    let onClose: () -> Void
    let onRename: () -> Void
    let onDeletePage: () -> Void
    let onShowPages: () -> Void

    /// The part of the toolbar's top-leading corner that the system covers:
    /// the window controls of a windowed app on iPadOS 26. Zero in full screen.
    @State private var cornerInset = CGSize.zero

    var body: some View {
        // The first variant that fits the width is used, so the order is the
        // order of preference: one row in landscape, two rows on a portrait
        // iPad mini, then the shapes for narrow windows. A variant with a
        // shorter title follows each, so a long title never costs a row.
        ViewThatFits(in: .horizontal) {
            singleRow(titleWidth: 140)
            singleRow(titleWidth: 96)
            twoRows(titleWidth: 220)
            twoRows(titleWidth: 160)
            narrowRows
            narrowestRows
        }
        .background(
            Color.white
                .shadow(color: .black.opacity(0.08), radius: 0, y: 0.5)
                .ignoresSafeArea(edges: .top)
        )
        .background { cornerInsetReader }
    }

    // MARK: Variants

    /// Landscape. Spaced more tightly than the other variants: at 1133 points
    /// the row has to hold everything.
    private func singleRow(titleWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            leading(titleWidth: titleWidth)
            Spacer(minLength: 8)
            tools(tight: true)
            Spacer(minLength: 8)
            actions(pages: .buttons, tight: true)
        }
        .padding(.horizontal, 10)
        .padding(.leading, cornerPadding(rowTop: 0))
        .frame(height: 54)
    }

    /// Portrait.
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
            tools()
                .padding(.leading, cornerPadding(rowTop: 46))
                .frame(height: 44)
                .padding(.bottom, 4)
        }
    }

    /// A window too narrow for the portrait rows: the page buttons move into
    /// the ••• menu (the chip stays), the title takes what is left and the
    /// tools scroll.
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

    /// The last resort, so it has to fit by itself: with the window controls
    /// in the corner even a 320 point window can't hold the title and every
    /// button in one row, so the buttons get a row of their own.
    private var narrowestRows: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                leading(titleWidth: nil)
                pageChip
            }
            .padding(.horizontal, 8)
            .padding(.leading, cornerPadding(rowTop: 0))
            .frame(height: 46)
            HStack(spacing: 4) {
                history
                Spacer(minLength: 0)
                actions(history: false, pages: .none)
            }
            .padding(.horizontal, 8)
            .padding(.leading, cornerPadding(rowTop: 46))
            .frame(height: 40)
            scrollingTools
        }
    }

    /// The tools, centred when they fit and scrolling sideways when they don't.
    private var scrollingTools: some View {
        ViewThatFits(in: .horizontal) {
            tools()
            ScrollView(.horizontal, showsIndicators: false) {
                tools().padding(.horizontal, 8)
            }
        }
        // No ideal width of its own, so the variant is chosen by its top row alone.
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
        .frame(height: 44)
        .padding(.bottom, 4)
    }

    // MARK: Window controls

    /// Leading padding for a row whose top edge is `rowTop` points down the
    /// toolbar, so nothing sits under the window controls.
    private func cornerPadding(rowTop: CGFloat) -> CGFloat {
        cornerInset.height > rowTop ? cornerInset.width : 0
    }

    /// Asks the system how much of the corner it covers; nothing here guesses a size.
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

    // MARK: Groups

    /// Which page controls a variant shows in its row of buttons: all of them,
    /// only the chip, or none. First, Last and Add page go in the ••• menu
    /// whenever they aren't buttons.
    private enum PageControls {
        case buttons, chip, none
    }

    /// Back and the title. A nil `titleWidth` lets the title take all the room
    /// that is left, however little.
    private func leading(titleWidth: CGFloat?) -> some View {
        HStack(spacing: 6) {
            Button(action: onClose) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("Back to library")

            Button(action: onRename) {
                Text(model.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(idealWidth: titleWidth == nil ? 60 : nil, maxWidth: titleWidth ?? .infinity,
                           alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Rename note")
        }
    }

    private func tools(tight: Bool = false) -> some View {
        HStack(spacing: toolSpacing(tight)) {
            toolButton(.pen, icon: "pencil.tip", label: "Pen")
            toolButton(.highlighter, icon: "highlighter", label: "Highlighter")
            toolButton(.eraser, icon: "eraser", label: "Eraser")
            toolButton(.box, icon: "rectangle.dashed", label: "Box select")

            divider(tight: tight)

            // Each tool shows its own options. All share the pen's footprint
            // (the highlighter's is identical), so the toolbar keeps its width
            // (and its row layout) when the tool changes. The box hint is laid
            // over it so its text can never widen it.
            ZStack(alignment: .leading) {
                inkOptions(.pen, tight: tight).shown(model.tool == .pen)
                inkOptions(.highlighter, tight: tight).shown(model.tool == .highlighter)
                eraserOptions(tight: tight).shown(model.tool == .eraser)
            }
            .overlay(alignment: .leading) {
                boxOptions.shown(model.tool == .box)
            }
        }
    }

    /// Colours and widths for the pen or the highlighter. Both have five
    /// colours and four widths in the same frames, so they take the same room.
    private func inkOptions(_ tool: EditorTool, tight: Bool) -> some View {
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
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pen ? ink.name : "\(ink.name) highlighter")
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
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(width.name) \(pen ? "pen" : "highlighter")")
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
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(size.name) eraser")
            }
        }
    }

    private var boxOptions: some View {
        Text("Draw a box around writing, then drag it to move")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    @ViewBuilder private var history: some View {
        iconButton("arrow.uturn.backward", label: "Undo", disabled: !model.canUndo) { model.canvas?.undo() }
        iconButton("arrow.uturn.forward", label: "Redo", disabled: !model.canRedo) { model.canvas?.redo() }
    }

    private func actions(history showsHistory: Bool = true, pages: PageControls, tight: Bool = false) -> some View {
        HStack(spacing: tight ? 0 : 4) {
            if showsHistory { history }
            if pages == .buttons {
                iconButton("arrow.up.to.line", label: "First page", disabled: false) { model.canvas?.goToFirstPage() }
                    .padding(.leading, tight ? 6 : 8)
                pageChip
                iconButton("arrow.down.to.line", label: "Last page", disabled: false) { model.canvas?.goToLastPage() }
                iconButton("doc.badge.plus", label: "Add page",
                           disabled: model.pageCount >= PageLayout.maxPages) { model.canvas?.addPage() }
            } else if pages == .chip {
                pageChip
            }

            Menu {
                if pages != .buttons {
                    Button { model.canvas?.goToFirstPage() } label: {
                        Label("First Page", systemImage: "arrow.up.to.line")
                    }
                    Button { model.canvas?.goToLastPage() } label: {
                        Label("Last Page", systemImage: "arrow.down.to.line")
                    }
                    Button { model.canvas?.addPage() } label: {
                        Label("Add Page", systemImage: "doc.badge.plus")
                    }
                    .disabled(model.pageCount >= PageLayout.maxPages)
                    Divider()
                }
                Picker(selection: $model.paperStyle) {
                    ForEach(PaperStyle.allCases) { style in
                        Label(style.label, systemImage: style.symbol).tag(style)
                    }
                } label: {
                    Label("Page Style", systemImage: "doc.text")
                }
                .pickerStyle(.menu)

                Toggle(isOn: $model.fingerDrawing) {
                    Label("Draw with Finger", systemImage: "hand.draw")
                }
                Button { onRename() } label: { Label("Rename", systemImage: "pencil") }
                Button { model.canvas?.insertPage(after: model.currentPage - 1) } label: {
                    Label("Insert Page After Page \(model.currentPage)", systemImage: "plus.rectangle.on.rectangle")
                }
                .disabled(model.pageCount >= PageLayout.maxPages)
                Button(role: .destructive) { onDeletePage() } label: {
                    Label("Delete Page \(model.currentPage)", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 38, height: 38)
            }
            .accessibilityLabel("More")

            LiveButton()

            Menu {
                Section("Share whole note") {
                    Button { model.canvas?.share(.pdf) } label: { Label("PDF", systemImage: "doc.richtext") }
                    Button { model.canvas?.share(.png) } label: { Label("PNG Images", systemImage: "photo.on.rectangle") }
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 38, height: 38)
            }
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { model.shareButtonFrame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, frame in model.shareButtonFrame = frame }
            })
            .accessibilityLabel("Share")
        }
    }

    // MARK: Pieces

    /// "3 / 6": where you are in the note. Opens the Pages overview.
    private var pageChip: some View {
        Button(action: onShowPages) {
            // Sized for the widest text this note can show, so the toolbar
            // doesn't shift (or change rows) as the page number changes.
            Text("\(model.pageCount) / \(model.pageCount)")
                .hidden()
                .overlay { Text("\(model.currentPage) / \(model.pageCount)") }
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                // Never squeezed: the row offers its buttons a share of the
                // width before the title, and text gives way where icons can't.
                .fixedSize()
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(Capsule().fill(Color.black.opacity(0.06)))
                .frame(height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pages")
        .accessibilityValue("Page \(model.currentPage) of \(model.pageCount)")
    }

    /// The gap between tools and between their options.
    private func toolSpacing(_ tight: Bool) -> CGFloat {
        tight ? 2 : 6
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

    private func toolButton(_ tool: EditorTool, icon: String, label: String) -> some View {
        let selected = model.tool == tool
        return Button { model.tool = tool } label: {
            Image(systemName: icon)
                .font(.system(size: 19, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(width: 40, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(selected ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconButton(_ icon: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .regular))
                .frame(width: 38, height: 38)
        }
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

private extension View {
    /// Keeps a view's size in the layout but hides it and its controls.
    func shown(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}
