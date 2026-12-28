import RolltopEditor
import RolltopNotes
import SwiftUI

/// The selected folder's notes, or the search results.
struct NoteListView: View {
    @Bindable var model: NotesModel
    var focusedPane: FocusState<Pane?>.Binding

    var body: some View {
        List(selection: selection) {
            ForEach(model.notes, id: \.id) { note in
                EditableTitle(model: model, id: note.id, title: note.title)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .itemProvider { DraggedEntry.provider(for: note.id) }
                    .tag(note.id)
                    .contextMenu {
                        Button("Rename") { model.beginRenaming(note.id) }
                        Button("Delete…", role: .destructive) { model.requestDeletion(of: note.id) }
                    }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: Palette.noteList))
        .focused(focusedPane, equals: .noteList)
        .overlay {
            if model.notes.isEmpty {
                Text(emptyMessage).foregroundStyle(Color(nsColor: Palette.secondaryText))
            }
        }
        .toolbar {
            ToolbarItem {
                Button { model.createNote(in: model.selectedFolder) } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
                .help("New note (⌘N)")
            }
        }
    }

    private var emptyMessage: String {
        if model.isSearching { return "No matches" }
        return model.showsMailbox ? "No letters" : "No notes"
    }

    private var selection: Binding<UUID?> {
        // The list reports nil when the open note's row goes away, for example
        // during a search. The note stays open.
        Binding(get: { model.listSelection }, set: { if let id = $0 { model.selectNote(id) } })
    }
}
