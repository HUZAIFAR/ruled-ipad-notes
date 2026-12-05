import SwiftUI

/// Cards share the page's A4 proportions so notes, folders and the "new" tile line up.
private let cardAspect: CGFloat = PageLayout.pageSize.width / PageLayout.pageSize.height

struct NewNoteCard: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor.opacity(0.55), style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.06)))
                    .aspectRatio(cardAspect, contentMode: .fit)
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "plus")
                                .font(.system(size: 30, weight: .medium))
                            Text("New Note")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                CardCaption(title: " ", subtitle: " ")
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New Note")
    }
}

struct FolderCard: View {
    let folder: Folder
    let itemCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                .aspectRatio(cardAspect, contentMode: .fit)
                .overlay {
                    Image(systemName: "folder.fill")
                        .resizable()
                        .scaledToFit()
                        .padding(28)
                        .foregroundStyle(
                            LinearGradient(colors: [Color(red: 0.42, green: 0.62, blue: 0.98),
                                                    Color(red: 0.24, green: 0.45, blue: 0.92)],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                }
                .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
            CardCaption(title: folder.name, subtitle: itemCount == 1 ? "1 item" : "\(itemCount) items")
        }
        .contentShape(Rectangle())
    }
}

struct NoteCard: View {
    let note: NoteMeta
    let version: Int
    let thumbnailURL: URL
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.white
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    BlankPagePreview()
                }
            }
            .aspectRatio(cardAspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.black.opacity(0.08)))
            .shadow(color: .black.opacity(0.10), radius: 6, y: 3)

            CardCaption(title: note.title, subtitle: subtitle)
        }
        .contentShape(Rectangle())
        .task(id: version) {
            image = ThumbnailCache.shared.image(for: note.id, url: thumbnailURL)
        }
    }

    private var subtitle: String {
        let date = note.modified.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        return note.pageCount > 1 ? "\(date) · \(note.pageCount) pp" : date
    }
}

private struct BlankPagePreview: View {
    var body: some View {
        GeometryReader { geo in
            let scale = geo.size.width / PageLayout.pageSize.width
            Path { path in
                var y = PageLayout.firstLineY
                while y <= PageLayout.pageSize.height - PageLayout.bottomPadding {
                    path.move(to: CGPoint(x: 0, y: y * scale))
                    path.addLine(to: CGPoint(x: geo.size.width, y: y * scale))
                    y += PageLayout.lineSpacing
                }
            }
            .stroke(Color(uiColor: PaperRenderer.ruleColor), lineWidth: 0.75)
            Path { path in
                path.move(to: CGPoint(x: PageLayout.marginLineX * scale, y: 0))
                path.addLine(to: CGPoint(x: PageLayout.marginLineX * scale, y: geo.size.height))
            }
            .stroke(Color(uiColor: PaperRenderer.marginColor), lineWidth: 0.75)
        }
    }
}

private struct CardCaption: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
