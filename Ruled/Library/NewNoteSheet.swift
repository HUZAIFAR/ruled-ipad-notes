import SwiftUI

/// The popup shown for "New Note": an optional title and the three page styles.
/// Tapping a style creates the note straight away.
struct NewNoteSheet: View {
    let onCreate: (_ style: PaperStyle, _ title: String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("newNote.style") private var lastStyle: PaperStyle = .lined
    @State private var title = ""

    private let pageAspect = PageLayout.pageSize.width / PageLayout.pageSize.height

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 24) {
                TextField("Untitled", text: $title)
                    .font(.title3.weight(.semibold))
                    .submitLabel(.done)
                    .padding(.horizontal, 16)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
                    .accessibilityLabel("Note title")

                VStack(alignment: .leading, spacing: 12) {
                    Text("Choose a page style")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(PaperStyle.allCases) { style in
                            Button { create(style) } label: { tile(style) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(style.label) pages")
                        }
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(24)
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
        return VStack(spacing: 10) {
            PaperPreview(style: style)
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
                    .font(.headline)
                Text(style.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func create(_ style: PaperStyle) {
        lastStyle = style
        onCreate(style, title)
        dismiss()
    }
}
