import SwiftUI

struct EditorToolbar: View {
    @ObservedObject var model: NoteEditorModel
    let onClose: () -> Void
    let onRename: () -> Void
    let onDeletePage: () -> Void
    @State private var showEraserOptions = false

    var body: some View {
        // One row when it fits (landscape), two rows on a portrait iPad mini.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                leading
                Spacer(minLength: 12)
                tools
                Spacer(minLength: 12)
                actions
            }
            .padding(.horizontal, 14)
            .frame(height: 54)

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    leading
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

    private var leading: some View {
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
                    .frame(maxWidth: 220, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Rename note")
        }
    }

    private var tools: some View {
        HStack(spacing: 6) {
            toolButton(.pen, icon: "pencil.tip", label: "Pen")
            eraserButton
            toolButton(.box, icon: "rectangle.dashed", label: "Box select")

            divider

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
                .opacity(model.tool == .pen || model.colorIndex == index ? 1 : 0.55)
                .accessibilityLabel(pen.name)
            }

            divider

            ForEach(PenWidth.all) { width in
                Button { model.select(width: width.id) } label: {
                    Circle()
                        .fill(model.penColor.color)
                        .frame(width: width.dot, height: width.dot)
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(model.widthIndex == width.id ? Color.accentColor.opacity(0.14) : .clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(width.name)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            iconButton("arrow.uturn.backward", label: "Undo", disabled: !model.canUndo) { model.canvas?.undo() }
            iconButton("arrow.uturn.forward", label: "Redo", disabled: !model.canRedo) { model.canvas?.redo() }
            iconButton("doc.badge.plus", label: "Add page",
                       disabled: model.pageCount >= PageLayout.maxPages) { model.canvas?.addPage() }

            Menu {
                Toggle(isOn: $model.fingerDrawing) {
                    Label("Draw with Finger", systemImage: "hand.draw")
                }
                Button { onRename() } label: { Label("Rename", systemImage: "pencil") }
                Button { model.canvas?.scrollToPage(0, animated: true) } label: {
                    Label("Go to First Page", systemImage: "arrow.up.to.line")
                }
                Button(role: .destructive) { onDeletePage() } label: {
                    Label("Delete Page \(model.currentPage)", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 38, height: 38)
            }
            .accessibilityLabel("More")

            Menu {
                Section("Share whole note") {
                    Button { model.canvas?.share(.pdf) } label: { Label("PDF", systemImage: "doc.richtext") }
                    Button { model.canvas?.share(.png) } label: { Label("PNG (one image per page)", systemImage: "photo.on.rectangle") }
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

    private var eraserButton: some View {
        Button {
            if model.tool == .eraser { showEraserOptions = true } else { model.tool = .eraser }
        } label: {
            toolLabel(icon: "eraser", selected: model.tool == .eraser)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Eraser")
        .popover(isPresented: $showEraserOptions, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Eraser").font(.headline)
                Picker("Eraser", selection: $model.eraserMode) {
                    ForEach(EraserMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("Tip: double-tap your Apple Pencil to switch between pen and eraser.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(width: 300)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func toolButton(_ tool: EditorTool, icon: String, label: String) -> some View {
        Button { model.tool = tool } label: {
            toolLabel(icon: icon, selected: model.tool == tool)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func toolLabel(icon: String, selected: Bool) -> some View {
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
