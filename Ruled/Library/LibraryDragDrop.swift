import SwiftUI
import UniformTypeIdentifiers

// Dragging notes and folders around the library to move them.
//
// A drag carries only a ticket (which items, nothing of their contents), in
// a type of Ruled's own that is offered to this process alone: other apps
// see nothing they can take, so a dragged note never leaves the app.
// What is being dragged lives in `LibraryDragSession`, which the drop
// targets read while a drag hovers over them, to refuse a folder going into
// itself and to ignore a drop where the items already are.

extension UTType {
    /// A folder or note being dragged inside the library. Declared in Ruled-Info.plist.
    static let ruledLibraryItem = UTType(exportedAs: "app.ruled.notes.library-item")
}

/// A note or folder being dragged.
struct LibraryDragItem: Codable, Hashable {
    enum Kind: String, Codable { case note, folder }
    let kind: Kind
    let id: UUID

    static func note(_ id: UUID) -> LibraryDragItem { LibraryDragItem(kind: .note, id: id) }
    static func folder(_ id: UUID) -> LibraryDragItem { LibraryDragItem(kind: .folder, id: id) }
}

/// What a library drag hands over: which items, nothing of their contents.
struct LibraryDragPayload: Codable, Transferable {
    let items: [LibraryDragItem]

    /// The payload for a drag that is starting now.
    static func starting(_ items: [LibraryDragItem]) -> LibraryDragPayload {
        LibraryDragSession.shared.begin(items)
        return LibraryDragPayload(items: items)
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .ruledLibraryItem).visibility(.ownProcess)
    }

    /// Everything these dropped providers carry, or nil if any of them can't
    /// be read. `completion` is called on main.
    static func load(from providers: [NSItemProvider], completion: @escaping ([LibraryDragItem]?) -> Void) {
        var loaded = [[LibraryDragItem]?](repeating: nil, count: providers.count)
        let group = DispatchGroup()
        for (i, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.ruledLibraryItem.identifier) { data, _ in
                let items = data.flatMap { try? JSONDecoder().decode(LibraryDragPayload.self, from: $0) }?.items
                DispatchQueue.main.async {
                    loaded[i] = items
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            let lists = loaded.compactMap { $0 }
            guard !lists.isEmpty, lists.count == loaded.count else { return completion(nil) }
            var seen = Set<LibraryDragItem>()
            completion(lists.joined().filter { seen.insert($0).inserted })
        }
    }
}

/// The library drag under way, if any. Only the drop bar observes it; the
/// grid never does, so a drag doesn't redraw it.
///
/// SwiftUI says when a drag starts (it asks for the payload) but not when
/// one is cancelled. A drop target hears from a drag over it many times a
/// second, though, even while it is held still, so the drop bar shows
/// while those updates keep coming (the whole grid is a target) and hides
/// once they stop: the drag has left the library, been dropped or been
/// cancelled.
final class LibraryDragSession: ObservableObject {
    static let shared = LibraryDragSession()

    /// A drag is moving over the library. Not set by just lifting a card: a
    /// long press that opens the context menu lifts it too.
    @Published private(set) var isActive = false
    /// What the latest drag carries. Read only while a drag is over a drop
    /// target, which always comes after that drag's `begin`.
    private(set) var items: [LibraryDragItem] = []
    private var lastSeen: TimeInterval = 0
    /// Tells the current watch apart from one a quick hide-and-show left behind.
    private var watch = 0

    /// How long a drag can go unheard before the bar hides.
    private static let quiet: TimeInterval = 0.4

    /// A drag is starting with these items. It replaces any earlier one,
    /// except that a card picked up while a drag is over the library right
    /// now (iPadOS lets you tap more items into a drag) joins that drag. A
    /// drag that ended a moment ago has gone quiet, so it is replaced.
    func begin(_ items: [LibraryDragItem]) {
        if isActive, ProcessInfo.processInfo.systemUptime - lastSeen < 0.15 {
            self.items += items.filter { !self.items.contains($0) }
        } else {
            self.items = items
        }
    }

    /// A drop target heard from the drag.
    func seen() {
        lastSeen = ProcessInfo.processInfo.systemUptime
        guard !isActive, !items.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.2)) { isActive = true }
        watch &+= 1
        check(watch)
    }

    /// The items were dropped.
    func end() {
        items = []
        hide()
    }

    private func check(_ watch: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.isActive, self.watch == watch else { return }
            if ProcessInfo.processInfo.systemUptime - self.lastSeen > Self.quiet {
                self.hide()
            } else {
                self.check(watch)
            }
        }
    }

    private func hide() {
        if isActive { withAnimation(.easeOut(duration: 0.2)) { isActive = false } }
    }
}

enum LibraryDropRules {
    /// What dropping the dragged items on `destination` (nil: the top level) would do.
    /// - `.move` if at least one of them would move.
    /// - `.forbidden` if a folder would go into one of its own subfolders.
    /// - `.cancel` (nothing to show) if nothing would move: everything is
    ///   already there, a folder is over its own card, or no drag of ours is
    ///   under way.
    static func operation(_ items: [LibraryDragItem], into destination: UUID?, store: LibraryStore) -> DropOperation {
        if let destination, store.folder(destination) == nil { return .cancel }
        var moves = false
        for item in items {
            switch item.kind {
            case .folder:
                guard let folder = store.folder(item.id) else { continue }
                if item.id == destination { return .cancel }
                if !store.canMove(folder: item.id, to: destination) { return .forbidden }
                if folder.parentID != destination { moves = true }
            case .note:
                if let note = store.note(item.id), note.folderID != destination { moves = true }
            }
        }
        return moves ? .move : .cancel
    }
}

/// Makes its content a place to drop dragged notes and folders, moving them
/// into `destination` (nil: the top level). Whether a drag is over it is
/// kept here, so hovering redraws only this view.
struct LibraryDropZone<Content: View>: View {
    let destination: UUID?
    /// False while drops mustn't move anything (merging, busy, unreadable library).
    let accepts: Bool
    let store: LibraryStore
    let perform: (_ items: [LibraryDragItem], _ destination: UUID?) -> Void
    /// Badge how many items would move, when it's more than one.
    var showsCount = true
    @ViewBuilder let content: (_ targeted: Bool) -> Content

    @State private var hover: DropOperation?

    var body: some View {
        content(hover == .move)
            .overlay(alignment: .topTrailing) {
                let count = LibraryDragSession.shared.items.count
                if showsCount, hover == .move, count > 1 {
                    Text("\(count)")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .frame(minWidth: 28, minHeight: 28)
                        .background(Capsule().fill(Color.accentColor))
                        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                        .padding(6)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .onDrop(of: [.ruledLibraryItem],
                    delegate: LibraryDropDelegate(destination: destination, accepts: accepts, store: store,
                                                  hover: $hover, perform: perform))
    }
}

private struct LibraryDropDelegate: DropDelegate {
    let destination: UUID?
    let accepts: Bool
    let store: LibraryStore
    @Binding var hover: DropOperation?
    let perform: ([LibraryDragItem], UUID?) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        accepts && info.hasItemsConforming(to: [.ruledLibraryItem])
    }

    func dropEntered(info: DropInfo) {
        LibraryDragSession.shared.seen()
        hover = operation()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        LibraryDragSession.shared.seen()
        return DropProposal(operation: hover ?? operation())
    }

    func dropExited(info: DropInfo) {
        hover = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let operation = operation()
        let expected = LibraryDragSession.shared.items
        let providers = info.itemProviders(for: [.ruledLibraryItem])
        hover = nil
        LibraryDragSession.shared.end()
        guard operation == .move else { return false }
        // What the dropped drag itself carries: another drag may have
        // started, or been cancelled, since this one did.
        LibraryDragPayload.load(from: providers) { items in
            perform(items ?? expected, destination)
        }
        return true
    }

    private func operation() -> DropOperation {
        LibraryDropRules.operation(LibraryDragSession.shared.items, into: destination, store: store)
    }
}

/// Notices a library drag moving over the grid, so the drop bar can show.
/// It takes no drops itself.
struct LibraryDragPresence: DropDelegate {
    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.ruledLibraryItem])
    }

    func dropEntered(info: DropInfo) {
        LibraryDragSession.shared.seen()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        LibraryDragSession.shared.seen()
        return DropProposal(operation: .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        false
    }
}

/// Shown at the top of a folder while a drag is under way: the folders
/// above this one, from the top level down, to drop on to move things out.
struct MoveOutBar: View {
    let folderID: UUID
    let accepts: Bool
    let store: LibraryStore
    let perform: (_ items: [LibraryDragItem], _ destination: UUID?) -> Void
    @ObservedObject private var session = LibraryDragSession.shared

    var body: some View {
        if session.isActive {
            let above = Array(store.path(to: folderID).dropLast())
            // A deep folder shows the top level and the two folders just above it.
            let shown = above.count > 3 ? Array(above.suffix(2)) : above
            let count = session.items.count
            HStack(spacing: 8) {
                Text(count > 1 ? "Move \(count) items to" : "Move to")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                target(nil, name: "Notes", symbol: "tray.full")
                if shown.count < above.count {
                    separator
                    Text("…").foregroundStyle(.secondary)
                }
                ForEach(shown) { folder in
                    separator
                    target(folder.id, name: folder.name, symbol: "folder.fill")
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .padding(.horizontal, 28)
            .padding(.top, 10)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func target(_ id: UUID?, name: String, symbol: String) -> some View {
        LibraryDropZone(destination: id, accepts: accepts, store: store, perform: perform,
                        showsCount: false) { targeted in
            Label(name, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(targeted ? Color.white : Color.accentColor)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(Capsule().fill(targeted ? Color.accentColor : Color.accentColor.opacity(0.12)))
                .scaleEffect(targeted ? 1.06 : 1)
                .animation(.snappy(duration: 0.2), value: targeted)
                .contentShape(Capsule())
                .accessibilityLabel(id == nil ? "Notes, top level" : name)
        }
    }
}

extension View {
    /// Lets the view be dragged onto a folder (or the drop bar) to move
    /// `items`, which are read when the drag starts.
    func libraryDraggable(_ enabled: Bool, items: @escaping () -> [LibraryDragItem]) -> some View {
        modifier(LibraryDraggable(enabled: enabled, items: items))
    }
}

private struct LibraryDraggable: ViewModifier {
    let enabled: Bool
    let items: () -> [LibraryDragItem]

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.draggable(LibraryDragPayload.starting(items()))
        } else {
            content
        }
    }
}
