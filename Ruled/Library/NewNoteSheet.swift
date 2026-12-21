import SwiftUI

/// The popup shown for "New Note": title, paper tint, five templates
/// (Lined, Blank, Grid, Dotted, Cornell), and a button to import a PDF.
struct NewNoteSheet: View {
    let onCreate: (_ style: PaperStyle, _ color: PaperColor, _ title: String) -> Void
    /// Given the title typed so far.
    var onImportPDF: ((_ title: String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @AppStorage("newNote.style") private var lastStyle: PaperStyle = .lined
    @AppStorage("newNote.color") private var lastColor: PaperColor = .white
    @State private var title = ""

    private let pageAspect = PageLayout.pageSize.width / PageLayout.pageSize.height
    private let columns = [GridItem(.adaptive(minimum: 112, maximum: 150), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    TextField("Untitled", text: $title)
                        .font(.title3.weight(.semibold))
                        .submitLabel(.done)
                        .onSubmit { create(lastStyle) }
                        .padding(.horizontal, 16)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
                        .accessibilityLabel("Note title")

                    if let onImportPDF {
                        Button {
                            onImportPDF(title)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "doc.badge.plus")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Import PDF to Annotate")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text("Write, highlight, add sticky notes & hide ink")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }

                    // Paper tint selector
                    HStack(spacing: 0) {
                        Text("Paper color")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        ForEach(PaperColor.allCases) { tint in
                            Button { lastColor = tint } label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(uiColor: tint.uiColor))
                                        .frame(width: 28, height: 28)
                                    Circle()
                                        .strokeBorder(lastColor == tint ? Color.accentColor : Color.black.opacity(0.18),
                                                      lineWidth: lastColor == tint ? 2.5 : 1)
                                        .frame(width: 30, height: 30)
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(tint.label)
                            .accessibilityAddTraits(lastColor == tint ? .isSelected : [])
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Choose a template")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(PaperStyle.allCases) { style in
                                Button { create(style) } label: { tile(style) }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(style.label) pages")
                                    .accessibilityAddTraits(style == lastStyle ? .isSelected : [])
                            }
                        }
                    }
                }
                .padding(24)
            }
            .navigationTitle("New Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func tile(_ style: PaperStyle) -> some View {
        let isLast = style == lastStyle
        return VStack(spacing: 8) {
            PaperPreview(style: style, color: lastColor)
                .aspectRatio(pageAspect, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isLast ? Color.accentColor : Color.black.opacity(0.12),
                                      lineWidth: isLast ? 2.5 : 1)
                )
                .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
            VStack(spacing: 2) {
                Text(style.label)
                    .font(.subheadline.weight(.semibold))
                Text(style.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func create(_ style: PaperStyle) {
        lastStyle = style
        onCreate(style, lastColor, title)
        dismiss()
    }
}
