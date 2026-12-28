import RolltopEditor
import RolltopNotes
import SwiftUI

/// The three columns: sidebar, note list and editor.
struct MainWindow: View {
    @Bindable var model: NotesModel
    @State private var controller = MarkdownEditorController()
    @State private var columns = NavigationSplitViewVisibility.all
    @FocusState private var focusedPane: Pane?

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(model: model, focusedPane: $focusedPane)
                .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 340)
        } content: {
            NoteListView(model: model, focusedPane: $focusedPane)
                .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 380)
        } detail: {
            EditorPane(model: model, controller: controller)
                .frame(minWidth: 380, minHeight: 360)
                .toolbar { editorToolbar }
        }
        .navigationTitle("Rolltop")
        .toolbar(removing: .title)
        .background(WindowCloseGuard { saveBeforeClosing(model) })
        .onChange(of: focusedPane) { model.focusedPane = focusedPane }
        .onChange(of: model.searchFocusRequest) {
            // The search field sits in the sidebar, which may be hidden.
            columns = .all
            DispatchQueue.main.async { focusedPane = .search }
        }
        .modifier(NotesAlerts(model: model))
    }

    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        if model.openNoteID != nil {
            ToolbarItemGroup {
                MarkdownToolbar(controller: controller)
            }
        }
    }
}

/// The delete confirmation and error messages.
private struct NotesAlerts: ViewModifier {
    @Bindable var model: NotesModel

    func body(content: Content) -> some View {
        content
            .alert(
                deletionTitle,
                isPresented: presence(of: model.pendingDeletion) { model.cancelDeletion() },
                presenting: model.pendingDeletion
            ) { _ in
                Button("Delete", role: .destructive) { model.confirmDeletion() }
                Button("Cancel", role: .cancel) { model.cancelDeletion() }
            } message: { deletion in
                Text(deletion.message)
            }
            .alert("This note has changes that couldn’t be saved", isPresented: $model.isLeavingBlocked) {
                Button("Keep Editing", role: .cancel) {}
                Button("Discard Changes", role: .destructive) { model.discardChanges() }
            } message: {
                Text(model.saveFailure ?? "")
            }
            .alert(
                "That didn’t work",
                isPresented: presence(of: model.errorMessage) { model.errorMessage = nil },
                presenting: model.errorMessage
            ) { _ in
                Button("OK") {}
            } message: { message in
                Text(message)
            }
    }

    private var deletionTitle: String {
        guard let deletion = model.pendingDeletion else { return "" }
        return "Delete “\(displayTitle(deletion.title))”?"
    }

    private func presence<Value>(of value: Value?, dismiss: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { value != nil }, set: { if !$0 { dismiss() } })
    }
}

/// What to call a note or folder in the UI.
func displayTitle(_ title: String) -> String {
    title.isEmpty ? "New Note" : title
}
