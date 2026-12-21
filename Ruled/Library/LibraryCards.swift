import SwiftUI
import ImageIO
import os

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
                CardCaption.placeholder
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New Note")
    }
}

struct FolderCard: View {
    let folder: Folder
    let itemCount: Int
    /// Search results show where the folder lives instead of its item count.
    var location: String?
    /// Dragged notes or folders are over this folder and would move into it.
    var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 12)
                .fill(dropTargeted ? Color.accentColor.opacity(0.16) : Color(uiColor: .secondarySystemGroupedBackground))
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
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(dropTargeted ? Color.accentColor : Color.black.opacity(0.06),
                                  lineWidth: dropTargeted ? 3 : 0.5))
                .shadow(color: .black.opacity(0.07), radius: 8, y: 3)
                .scaleEffect(dropTargeted ? 1.05 : 1)
                .animation(.snappy(duration: 0.2), value: dropTargeted)
            CardCaption(title: folder.name,
                        subtitle: location ?? (itemCount == 1 ? "1 item" : "\(itemCount) items"))
        }
        .contentShape(Rectangle())
    }
}

struct NoteCard: View {
    let note: NoteMeta
    let version: Int
    let thumbnailURL: URL
    /// Search results show where the note lives instead of its date.
    var location: String?
    /// Session this note is shared with live, if any.
    var sharedWith: String?
    var sharedProvider: AgentProvider? = nil
    var hasAudio: Bool = false
    /// The date shown is when the note was made, not when it last changed.
    var showsCreated = false
    @State private var image: UIImage?
    @ScaledMetric(relativeTo: .caption2) private var badgeSize: CGFloat = 9.5

    init(note: NoteMeta, version: Int, thumbnailURL: URL, location: String? = nil,
         sharedWith: String? = nil, sharedProvider: AgentProvider? = nil, hasAudio: Bool = false,
         showsCreated: Bool = false) {
        self.note = note
        self.version = version
        self.thumbnailURL = thumbnailURL
        self.location = location
        self.sharedWith = sharedWith
        self.sharedProvider = sharedProvider
        self.hasAudio = hasAudio
        self.showsCreated = showsCreated
        // A card made again (scrolled back into view, or after the library
        // changes mode) starts with the thumbnail it had, without a blank frame.
        _image = State(initialValue: CardThumbnails.cached(id: note.id, version: version))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.white
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    PaperPreview(style: note.paperStyle, color: note.paperColor)
                }
            }
            .aspectRatio(cardAspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5))
            .overlay(alignment: .topLeading) {
                if note.hasPDF || hasAudio {
                    HStack(spacing: 4) {
                        if note.hasPDF {
                            Text("PDF")
                                .font(.system(size: badgeSize, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color(red: 0.85, green: 0.22, blue: 0.22)))
                        }
                        if hasAudio {
                            Image(systemName: "waveform")
                                .font(.system(size: badgeSize, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.accentColor))
                        }
                    }
                    .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
                    .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !note.bookmarkedPages.isEmpty {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: badgeSize * 1.42))
                        .foregroundStyle(.orange)
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let sharedWith {
                    HStack(spacing: 4) {
                        Image(systemName: sharedProvider?.symbol ?? "dot.radiowaves.left.and.right")
                            .font(.system(size: badgeSize, weight: .semibold))
                            .foregroundStyle(sharedProvider?.accentColor ?? .accentColor)
                        Text(sharedWith)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.6), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                    .padding(6)
                }
            }
            .background {
                // Shadow cast by a plain rounded rect: far cheaper than
                // shadowing the clipped, overlaid card content.
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.09), radius: 5, y: 3)
            }

            CardCaption(title: note.title, subtitle: subtitle)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .task(id: version) {
            let loaded = await CardThumbnails.load(id: note.id, version: version, url: thumbnailURL)
            // A newer version's task replaced this one: don't let a late,
            // older decode overwrite the newer thumbnail.
            if !Task.isCancelled { image = loaded }
        }
        // The grid keeps cards that scrolled away alive: only the cache, which
        // has a limit, holds their pictures.
        .onAppear { if image == nil { image = CardThumbnails.cached(id: note.id, version: version) } }
        .onDisappear { image = nil }
    }

    private var accessibilityText: String {
        var parts = [note.title, subtitle]
        if note.hasPDF { parts.append("PDF") }
        if hasAudio { parts.append("Has audio notes") }
        if !note.bookmarkedPages.isEmpty { parts.append("Bookmarked") }
        if let sharedWith { parts.append("Shared with \(sharedWith)") }
        return parts.joined(separator: ", ")
    }

    private static let dateStyle = Date.FormatStyle().month(.abbreviated).day().hour().minute()
    /// For other years, where the day says more than the hour.
    private static let yearStyle = Date.FormatStyle().month(.abbreviated).day().year()

    private var subtitle: String {
        if let location { return location }
        let day = showsCreated ? note.created : note.modified
        let isThisYear = Calendar.current.isDate(day, equalTo: Date(), toGranularity: .year)
        let date = day.formatted(isThisYear ? Self.dateStyle : Self.yearStyle)
        return note.pageCount > 1 ? "\(date) · \(note.pageCount) pp" : date
    }
}

/// Decodes card thumbnails off the main thread, already shrunk to card size.
/// One entry per note, holding the thumbnail version it was decoded from, so a
/// rewritten thumbnail is never served stale and autosaves don't pile up
/// copies of the same note's card.
enum CardThumbnails {
    private final class Entry {
        let version: Int
        let image: UIImage
        init(version: Int, image: UIImage) { self.version = version; self.image = image }
    }

    private static let cache: NSCache<NSUUID, Entry> = {
        let cache = NSCache<NSUUID, Entry>()
        cache.countLimit = 150
        cache.totalCostLimit = 64 * 1024 * 1024
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                cache.removeAllObjects()
            }
        }
        return cache
    }()
    /// Two at a time: a folder full of cards appearing at once would decode
    /// them all together, with the memory that takes.
    private static let decodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    /// Cards are at most about 210 pt wide: 640 px on the long side gives a
    /// 452 px wide A4 card, enough for 2x screens.
    private static let maxPixel = 640

    /// The decoded thumbnail, if one at least as new as `version` is cached.
    static func cached(id: UUID, version: Int) -> UIImage? {
        guard let hit = cache.object(forKey: id as NSUUID), hit.version >= version else { return nil }
        return hit.image
    }

    /// Forgets a note that was deleted.
    static func forget(_ id: UUID) {
        cache.removeObject(forKey: id as NSUUID)
    }

    static func load(id: UUID, version: Int, url: URL) async -> UIImage? {
        let key = id as NSUUID
        if let hit = cache.object(forKey: key), hit.version >= version { return hit.image }
        if Task.isCancelled { return nil }
        // A card that scrolled past before its turn is skipped, so the ones
        // where the scrolling stops don't wait for it.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let image = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                decodeQueue.addOperation {
                    let isNeeded = !cancelled.withLock { $0 }
                    continuation.resume(returning: isNeeded ? downsample(url) : nil)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        guard let image else { return nil }
        // Keep the newest decode; a slower, older one must not replace it.
        if let current = cache.object(forKey: key), current.version > version { return image }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(Entry(version: version, image: image), forKey: key, cost: cost)
        return image
    }

    private static func downsample(_ url: URL) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, // decode here, not on first draw
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: eightBit(cg) ?? cg)
    }

    /// Thumbnails saved by earlier versions can be 16 bits deep, which takes
    /// twice the memory: those come back as plain sRGB. Nil if it already is
    /// shallow enough.
    private static func eightBit(_ image: CGImage) -> CGImage? {
        guard image.bitsPerComponent > 8, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

/// A page of the given style, drawn by the same code as the real paper.
struct PaperPreview: View {
    let style: PaperStyle
    var color: PaperColor = .white

    var body: some View {
        Canvas { context, size in
            let scale = size.width / PageLayout.pageSize.width
            context.withCGContext { cg in
                cg.scaleBy(x: scale, y: scale)
                PaperRenderer.drawPaper(in: cg, style: style, color: color, lineWidth: max(1, 0.6 / scale))
            }
        }
    }
}

private struct CardCaption: View {
    let title: String
    let subtitle: String
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Takes the room of a real caption without showing any text, so the New
    /// Note tile lines up with the cards beside it.
    static var placeholder: some View {
        CardCaption(title: "Title", subtitle: "Subtitle")
            .hidden()
            .accessibilityHidden(true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(lines)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(lines)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// At the largest text sizes one line holds only a few letters.
    private var lines: Int { typeSize.isAccessibilitySize ? 3 : 1 }
}

/// The circle on a note card in merge mode: its place in the merge, or an
/// empty ring when it isn't picked.
struct MergeBadge: View {
    let position: Int?

    var body: some View {
        ZStack {
            Circle()
                .fill(position == nil ? Color.white.opacity(0.85) : Color.accentColor)
            Circle()
                .strokeBorder(position == nil ? Color.secondary.opacity(0.6) : Color.white, lineWidth: 2)
            if let position {
                Text("\(position)")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 30, height: 30)
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        .padding(8)
        .accessibilityHidden(true)
    }
}

/// The circle on a card in select mode: ticked, or an empty ring.
struct SelectionBadge: View {
    let selected: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(selected ? Color.accentColor : Color.white.opacity(0.85))
            Circle()
                .strokeBorder(selected ? Color.white : Color.secondary.opacity(0.6), lineWidth: 2)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 30, height: 30)
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        .padding(8)
        .accessibilityHidden(true)
    }
}
