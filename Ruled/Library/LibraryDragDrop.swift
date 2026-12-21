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
}

/// The library drag under way, if any: what it carries, for the drop
/// targets to check while it hovers over them. Nothing observes it, so a
/// drag doesn't redraw the grid.
final class LibraryDragSession {
    static let shared = LibraryDragSession()

    /// What the latest drag carries. Read only while a drag is over a drop
    /// target, which always comes after that drag's `begin`.
    private(set) var items: [LibraryDragItem] = []

    /// A drag is starting with these items. It replaces any earlier one.
    func begin(_ items: [LibraryDragItem]) {
        self.items = items
    }

    /// The items were dropped.
    func end() {
        items = []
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
    @ViewBuilder let content: (_ targeted: Bool) -> Content

    @State private var hover: DropOperation?

    var body: some View {
        content(hover == .move)
            .overlay(alignment: .topTrailing) {
                let count = LibraryDragSession.shared.items.count
                if hover == .move, count > 1 {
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
        hover = operation()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: hover ?? operation())
    }

    func dropExited(info: DropInfo) {
        hover = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let operation = operation()
        let items = LibraryDragSession.shared.items
        hover = nil
        LibraryDragSession.shared.end()
        guard operation == .move else { return false }
        perform(items, destination)
        return true
    }

    private func operation() -> DropOperation {
        LibraryDropRules.operation(LibraryDragSession.shared.items, into: destination, store: store)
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
