import SwiftUI

/// Deleted notes and folders, to restore or delete for good.
struct RecentlyDeletedView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<UUID> = []
    /// Entries waiting for the user to confirm deleting them for good.
    @State private var doomed: [DeletedEntry] = []

    var body: some View {
        let entries = store.recentlyDeleted
        NavigationStack {
            List(entries, selection: $selection) { entry in
                row(entry)
            }
            .overlay {
                if entries.isEmpty {
                    ContentUnavailableView("Nothing Here", systemImage: "trash",
                                           description: Text("Notes and folders you delete stay here for \(DeletedEntry.daysKept) days."))
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("Recently Deleted")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !entries.isEmpty || editMode.isEditing {
                        Button(editMode.isEditing ? "Cancel" : "Select") {
                            selection = []
                            withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                if !entries.isEmpty {
                    ToolbarItemGroup(placement: .bottomBar) {
                        // With nothing ticked, the buttons are for everything.
                        let picked = editMode.isEditing ? entries.filter { selection.contains($0.id) } : entries
                        Button(editMode.isEditing ? "Restore" : "Restore All") { restore(picked) }
                            .disabled(picked.isEmpty)
                        Spacer()
                        Button(editMode.isEditing ? "Delete" : "Delete All", role: .destructive) { doomed = picked }
                            .tint(.red)
                            .disabled(picked.isEmpty)
                    }
                }
            }
            .alert(doomedTitle, isPresented: Binding(get: { !doomed.isEmpty }, set: { if !$0 { doomed = [] } })) {
                Button("Cancel", role: .cancel) { doomed = [] }
                Button("Delete", role: .destructive) {
                    let ids = Set(doomed.map(\.id))
                    withAnimation { store.deleteForGood(ids) }
                    finish()
                }
            } message: {
                Text("This can’t be undone.")
            }
        }
    }

    private func row(_ entry: DeletedEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.isFolder ? "folder.fill" : "doc.text")
                .foregroundStyle(entry.isFolder ? Color.accentColor : .secondary)
                .imageScale(.large)
                .accessibilityLabel(entry.isFolder ? "Folder" : "Note")
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                Text(detail(entry))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !editMode.isEditing {
                Button("Restore") { restore([entry]) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Restore \(entry.title)")
            }
        }
        .swipeActions(edge: .trailing) {
            Button("Delete") { doomed = [entry] }.tint(.red)
        }
        .accessibilityAction(named: "Delete") { doomed = [entry] }
    }

    private func detail(_ entry: DeletedEntry) -> String {
        let days = entry.daysLeft()
        let left = days == 1 ? "1 day left" : "\(days) days left"
        guard entry.isFolder else { return left }
        return "\(entry.notes.count) note\(entry.notes.count == 1 ? "" : "s") · \(left)"
    }

    private var doomedTitle: String {
        if doomed.count == 1, let only = doomed.first { return "Delete “\(only.title)” for good?" }
        return "Delete \(doomed.count) items for good?"
    }

    private func restore(_ entries: [DeletedEntry]) {
        withAnimation { store.restoreDeleted(Set(entries.map(\.id))) }
        finish()
    }

    private func finish() {
        doomed = []
        selection = []
        editMode = .inactive
    }
}
