import SwiftUI

struct EditorToolbar: View {
    @ObservedObject var model: NoteEditorModel
    let onClose: () -> Void
    let onRename: () -> Void
    let onDeletePage: () -> Void

    var body: some View {
        // One row when it fits (landscape), two rows on a portrait iPad mini.
        // The single row shows less of a long title, so landscape stays one row.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                leading(titleWidth: 140)
                Spacer(minLength: 12)
                tools
                Spacer(minLength: 12)
                actions
            }
            .padding(.horizontal, 14)
            .frame(height: 54)

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    leading(titleWidth: 220)
                    Spacer(minLength: 12)
                    actions
                }
                .padding(.horizontal, 14)
                .frame(height: 46)
                tools
                    .frame(height: 44)
                    .padding(.bottom, 4)
            }
        }
        .background(
            Color.white
                .shadow(color: .black.opacity(0.08), radius: 0, y: 0.5)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: Groups

    private func leading(titleWidth: CGFloat) -> some View {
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
                    .frame(maxWidth: titleWidth, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Rename note")
        }
    }

    private var tools: some View {
        HStack(spacing: 6) {
            toolButton(.pen, icon: "pencil.tip", label: "Pen")
            toolButton(.eraser, icon: "eraser", label: "Eraser")
            toolButton(.box, icon: "rectangle.dashed", label: "Box select")

            divider

            // Each tool shows its own options. All three share one footprint, so
            // the toolbar keeps its width (and its row layout) when the tool changes.
            ZStack(alignment: .leading) {
                penOptions.shown(model.tool == .pen)
                eraserOptions.shown(model.tool == .eraser)
                boxOptions.shown(model.tool == .box)
            }
        }
    }

    private var penOptions: some View {
        HStack(spacing: 6) {
            ForEach(Array(PenColor.palette.enumerated()), id: \.element.id) { index, pen in
                Button { model.select(color: index) } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(pen.color, lineWidth: model.colorIndex == index ? 2 : 0)
                            .frame(width: 30, height: 30)
                        Circle()
                            .fill(pen.color)
                            .frame(width: 22, height: 22)
                    }
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pen.name)
            }

            divider

            ForEach(PenWidth.all) { width in
                Button { model.select(width: width.id) } label: {
                    Circle()
                        .fill(model.penColor.color)
                        .frame(width: width.dot, height: width.dot)
                        .frame(width: 32, height: 32)
                        .background(selection(model.widthIndex == width.id))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(width.name) pen")
            }
        }
    }

    private var eraserOptions: some View {
        HStack(spacing: 6) {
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

            divider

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

    private var actions: some View {
        HStack(spacing: 4) {
            iconButton("arrow.uturn.backward", label: "Undo", disabled: !model.canUndo) { model.canvas?.undo() }
            iconButton("arrow.uturn.forward", label: "Redo", disabled: !model.canRedo) { model.canvas?.redo() }
            iconButton("arrow.up.to.line", label: "First page", disabled: false) { model.canvas?.goToFirstPage() }
                .padding(.leading, 8)
            iconButton("arrow.down.to.line", label: "Last page", disabled: false) { model.canvas?.goToLastPage() }
            iconButton("doc.badge.plus", label: "Add page",
                       disabled: model.pageCount >= PageLayout.maxPages) { model.canvas?.addPage() }

            Menu {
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

    private var divider: some View {
        Rectangle()
            .fill(Color.black.opacity(0.12))
            .frame(width: 1, height: 24)
            .padding(.horizontal, 6)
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
