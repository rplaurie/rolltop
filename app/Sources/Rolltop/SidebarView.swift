import RolltopEditor
import RolltopNotes
import SwiftUI

/// The Desktop section with the folder tree, and the Mailbox section.
struct SidebarView: View {
    @Bindable var model: NotesModel
    var focusedPane: FocusState<Pane?>.Binding

    var body: some View {
        List(selection: selection) {
            Section {
                Label { Text("All notes").rowTitleColor() } icon: { Image(systemName: "note.text") }
                    .modifier(EntryDropTarget(model: model, folder: nil))
                    .tag(SidebarItem.allNotes)
                    .contextMenu {
                        Button("New Note") { model.createNote(in: nil) }
                        Button("New Folder") { model.createFolder(in: nil) }
                    }
                ForEach(model.folders) { FolderRow(model: model, folder: $0) }
            } header: {
                sectionTitle("Desktop")
            }
            Section {
                Label { Text("Inbox").rowTitleColor() } icon: { Image(systemName: "tray") }
                    .tag(SidebarItem.inbox)
                Label { Text("Sent").rowTitleColor() } icon: { Image(systemName: "paperplane") }
                    .tag(SidebarItem.sent)
            } header: {
                sectionTitle("Mailbox")
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: Palette.sidebar))
        .focused(focusedPane, equals: .sidebar)
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search")
        .searchFocused(focusedPane, equals: .search)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).foregroundStyle(Color(nsColor: Palette.secondaryText))
    }

    private var selection: Binding<SidebarItem?> {
        // The list reports nil when a row goes away or the user clicks below the
        // last one. Neither changes what's shown.
        Binding(get: { model.sidebarSelection }, set: { if let item = $0 { model.selectSidebar(item) } })
    }
}

/// A folder with its subfolders.
private struct FolderRow: View {
    @Bindable var model: NotesModel
    let folder: FolderNode

    var body: some View {
        if folder.children.isEmpty {
            label
        } else {
            DisclosureGroup(isExpanded: isExpanded) {
                ForEach(folder.children) { FolderRow(model: model, folder: $0) }
            } label: {
                label
            }
        }
    }

    private var label: some View {
        Label {
            EditableTitle(model: model, id: folder.id, title: folder.title)
        } icon: {
            Image(systemName: "folder")
        }
        .modifier(EntryDropTarget(model: model, folder: folder.id))
        .itemProvider { DraggedEntry.provider(for: folder.id) }
        .tag(SidebarItem.folder(folder.id))
        .contextMenu {
            Button("New Note") { model.createNote(in: folder.id) }
            Button("New Folder") { model.createFolder(in: folder.id) }
            Divider()
            Button("Rename") { model.beginRenaming(folder.id) }
            Button("Delete…", role: .destructive) { model.requestDeletion(of: folder.id) }
        }
    }

    private var isExpanded: Binding<Bool> {
        Binding(
            get: { model.expandedFolders.contains(folder.id) },
            set: { expanded in
                if expanded { model.expandedFolders.insert(folder.id) } else { model.expandedFolders.remove(folder.id) }
            }
        )
    }
}

/// A row's title, or a text field while the user renames it.
struct EditableTitle: View {
    @Bindable var model: NotesModel
    let id: UUID
    let title: String
    @FocusState private var isFocused: Bool

    var body: some View {
        if model.renamingID == id {
            TextField("Name", text: $model.renameText)
                .labelsHidden()
                .focused($isFocused)
                // The row must be in the window before its field can take focus.
                .onAppear { DispatchQueue.main.async { isFocused = true } }
                .onSubmit { model.commitRenaming() }
                .onExitCommand { model.cancelRenaming() }
                .onChange(of: isFocused) { if !isFocused { model.commitRenaming() } }
        } else {
            Text(displayTitle(title))
                .lineLimit(1)
                .rowTitleColor(isPlaceholder: title.isEmpty)
        }
    }
}

extension View {
    /// The colour of a title in the sidebar or the note list.
    func rowTitleColor(isPlaceholder: Bool = false) -> some View {
        modifier(RowTitleColor(isPlaceholder: isPlaceholder))
    }
}

private struct RowTitleColor: ViewModifier {
    let isPlaceholder: Bool
    @Environment(\.backgroundProminence) private var backgroundProminence

    func body(content: Content) -> some View {
        content.foregroundStyle(style)
    }

    private var style: AnyShapeStyle {
        // On the selection's strong colour, the system's styles turn white.
        if backgroundProminence == .increased { return AnyShapeStyle(isPlaceholder ? .secondary : .primary) }
        return AnyShapeStyle(Color(nsColor: isPlaceholder ? Palette.secondaryText : Palette.text))
    }
}
