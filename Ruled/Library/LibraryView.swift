import SwiftUI

struct OpenNote: Identifiable, Equatable {
    let id: UUID
}

/// Root of the app: a folder browser with notes opened full screen.
struct LibraryRootView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var path: [UUID] = []
    @State private var openNote: OpenNote?

    var body: some View {
        NavigationStack(path: $path) {
            FolderView(folderID: nil, openNote: $openNote)
                .navigationDestination(for: UUID.self) { id in
                    FolderView(folderID: id, openNote: $openNote)
                }
        }
        .fullScreenCover(item: $openNote) { request in
            if let note = store.note(request.id) {
                NoteEditorView(note: note, store: store)
            }
        }
    }
}

private enum LibraryItem: Identifiable, Equatable {
    case folder(Folder)
    case note(NoteMeta)

    var id: UUID {
        switch self {
        case .folder(let f): return f.id
        case .note(let n): return n.id
        }
    }

    var name: String {
        switch self {
        case .folder(let f): return f.name
        case .note(let n): return n.title
        }
    }
}

struct FolderView: View {
    let folderID: UUID?
    @Binding var openNote: OpenNote?
    @EnvironmentObject private var store: LibraryStore
    @AppStorage("library.sort") private var sort: LibrarySort = .modified

    @State private var newFolderPrompt = false
    @State private var newFolderName = ""
    @State private var renameTarget: LibraryItem?
    @State private var renameText = ""
    @State private var deleteTarget: LibraryItem?
    @State private var moveTarget: LibraryItem?

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 210), spacing: 26, alignment: .top)]

    var body: some View {
        let folders = store.folders(in: folderID, sort: sort == .modified ? .name : sort)
        let notes = store.notes(in: folderID, sort: sort)

        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 30) {
                NewNoteCard { createNote() }

                ForEach(folders) { folder in
                    NavigationLink(value: folder.id) {
                        FolderCard(folder: folder, itemCount: store.itemCount(in: folder.id))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { contextMenu(for: .folder(folder)) }
                }

                ForEach(notes) { note in
                    Button { openNote = OpenNote(id: note.id) } label: {
                        NoteCard(note: note, version: store.thumbnailVersions[note.id] ?? 0,
                                 thumbnailURL: store.thumbnailURL(for: note.id))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { contextMenu(for: .note(note)) }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 12)
            .padding(.bottom, 40)

            if folders.isEmpty && notes.isEmpty {
                Text(folderID == nil ? "Tap New Note to start writing, or make a folder to organize." : "This folder is empty.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(store.folder(folderID)?.name ?? "Notes")
        .navigationBarTitleDisplayMode(folderID == nil ? .large : .inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort By", selection: $sort) {
                        ForEach(LibrarySort.allCases) { Text($0.label).tag($0) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .accessibilityLabel("Sort")

                Button {
                    newFolderName = ""
                    newFolderPrompt = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("New Folder")

                Button { createNote() } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("New Note")
            }
        }
        .alert("New Folder", isPresented: $newFolderPrompt) {
            TextField("Folder name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { store.createFolder(name: newFolderName, in: folderID) }
        }
        .alert("Rename", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Save") {
                switch renameTarget {
                case .folder(let f): store.renameFolder(f.id, to: renameText)
                case .note(let n): store.renameNote(n.id, to: renameText)
                case nil: break
                }
                renameTarget = nil
            }
        }
        .alert(deleteTitle, isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })) {
            Button("Cancel", role: .cancel) { deleteTarget = nil }
            Button("Delete", role: .destructive) {
                switch deleteTarget {
                case .folder(let f): store.deleteFolder(f.id)
                case .note(let n): store.deleteNote(n.id)
                case nil: break
                }
                deleteTarget = nil
            }
        } message: {
            Text(deleteMessage)
        }
        .sheet(item: $moveTarget) { item in
            MoveSheet(item: item)
        }
    }

    private func createNote() {
        let note = store.createNote(in: folderID)
        openNote = OpenNote(id: note.id)
    }

    @ViewBuilder
    private func contextMenu(for item: LibraryItem) -> some View {
        Button {
            renameText = item.name
            renameTarget = item
        } label: { Label("Rename", systemImage: "pencil") }

        Button { moveTarget = item } label: { Label("Move…", systemImage: "folder") }

        if case .note(let n) = item {
            Button { store.duplicateNote(n.id) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
        }

        Divider()
        Button(role: .destructive) { deleteTarget = item } label: { Label("Delete", systemImage: "trash") }
    }

    private var deleteTitle: String {
        guard let deleteTarget else { return "Delete" }
        return "Delete “\(deleteTarget.name)”?"
    }

    private var deleteMessage: String {
        switch deleteTarget {
        case .folder(let f):
            let count = store.noteCount(inTreeOf: f.id)
            return count == 0
                ? "This folder and its subfolders will be deleted."
                : "This folder, its subfolders and \(count) note\(count == 1 ? "" : "s") inside will be deleted. This can't be undone."
        case .note:
            return "This note will be deleted. This can't be undone."
        case nil:
            return ""
        }
    }
}

// MARK: - Move

private struct MoveSheet: View {
    let item: LibraryItem
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id: UUID?
        let name: String
        let depth: Int
        var rowID: String { id?.uuidString ?? "root" }
    }

    var body: some View {
        NavigationStack {
            List(rows, id: \.rowID) { row in
                let enabled = canMove(to: row.id)
                Button {
                    move(to: row.id)
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: row.id == nil ? "tray.full" : "folder.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(row.name)
                        Spacer()
                        if currentParent == row.id {
                            Text("Current").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, CGFloat(row.depth) * 22)
                }
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.4)
            }
            .navigationTitle("Move “\(item.name)”")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var rows: [Row] {
        var result = [Row(id: nil, name: "Notes", depth: 0)]
        func walk(_ parent: UUID?, depth: Int) {
            for folder in store.folders(in: parent) {
                result.append(Row(id: folder.id, name: folder.name, depth: depth))
                walk(folder.id, depth: depth + 1)
            }
        }
        walk(nil, depth: 1)
        return result
    }

    private var currentParent: UUID? {
        switch item {
        case .folder(let f): return f.parentID
        case .note(let n): return n.folderID
        }
    }

    private func canMove(to target: UUID?) -> Bool {
        guard target != currentParent else { return false }
        if case .folder(let f) = item { return store.canMove(folder: f.id, to: target) }
        return true
    }

    private func move(to target: UUID?) {
        switch item {
        case .folder(let f): store.moveFolder(f.id, to: target)
        case .note(let n): store.moveNote(n.id, to: target)
        }
    }
}
