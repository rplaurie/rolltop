import RolltopEditor
import RolltopNotes
import SwiftUI

/// The navigation pane: the Desk section with the folder tree, and the
/// Mailbox section. It never lists single notes.
struct SidebarView: View {
    @Bindable var model: NotesModel
    var focusedPane: FocusState<Pane?>.Binding
    @State private var dropRows = EntryDropRows()

    var body: some View {
        VStack(spacing: 0) {
            SidebarSearchField(text: $model.searchText, focusedPane: focusedPane)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            list
        }
        .onLeavingSearchField(isFocused: focusedPane.wrappedValue == .search) {
            // On to the results. Otherwise the down arrow goes to the folders,
            // which ends the search.
            guard !model.notes.isEmpty, !model.isListCovered else { return model.isSearching }
            if model.listSelection == nil { model.moveSelection(by: 1) }
            focusedPane.wrappedValue = .noteList
            return true
        }
    }

    private var list: some View {
        List(selection: selection) {
            Section {
                Label { Text("All Notes").rowTitleColor() } icon: { Image(systemName: "note.text") }
                    .entryDropRow(dropRows, folder: nil)
                    .tag(SidebarItem.allNotes)
                    .contextMenu {
                        Button("New Note") { model.createNote(in: nil) }
                        Button("New Folder") { model.createFolder(in: nil) }
                    }
                Label { Text("Recent Notes").rowTitleColor() } icon: { Image(systemName: "clock") }
                    .tag(SidebarItem.recentNotes)
                ForEach(model.folders) { FolderRow(model: model, dropRows: dropRows, folder: $0) }
            } header: {
                sectionTitle("Desk")
            }
            Section {
                Label { Text("Inbox").rowTitleColor() } icon: { Image(systemName: "tray") }
                    .badge(unreadCount)
                    .tag(SidebarItem.inbox)
                Label { Text("Drafts").rowTitleColor() } icon: { Image(systemName: "square.and.pencil") }
                    .tag(SidebarItem.drafts)
                Label { Text("Sent").rowTitleColor() } icon: { Image(systemName: "paperplane") }
                    .tag(SidebarItem.sent)
            } header: {
                sectionTitle("Mailbox")
            }
        }
        .listStyle(.sidebar)
        .entryDropArea(model, rows: dropRows)
        .scrollContentBackground(.hidden)
        // The list reports only clicks that change the selection. This one returns
        // from the open note, or from a search.
        .onClickOfSelectedRow(isIgnored: model.renamingID != nil) { model.selectSidebar(model.sidebarSelection) }
        .focused(focusedPane, equals: .sidebar)
    }

    private var unreadCount: Text? {
        let count = model.mailbox.unreadCount
        guard count > 0 else { return nil }
        return Text("\(count)").foregroundStyle(Color(nsColor: Palette.text)).accessibilityLabel(count == 1 ? "1 unread letter" : "\(count) unread letters")
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).foregroundStyle(Color(nsColor: Palette.secondaryText))
    }

    private var selection: Binding<SidebarItem?> {
        // The list reports nil when a row goes away or the user clicks below the
        // last one. Neither changes what's shown.
        Binding(get: { model.sidebarHighlight }, set: { if let item = $0 { model.selectSidebar(item) } })
    }
}

/// A folder with its subfolders.
private struct FolderRow: View {
    @Bindable var model: NotesModel
    let dropRows: EntryDropRows
    let folder: FolderNode

    var body: some View {
        if folder.children.isEmpty {
            label
        } else {
            DisclosureGroup(isExpanded: isExpanded) {
                ForEach(folder.children) { FolderRow(model: model, dropRows: dropRows, folder: $0) }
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
        .entryDropRow(dropRows, folder: folder.id)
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
