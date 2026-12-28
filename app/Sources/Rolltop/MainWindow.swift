import RolltopEditor
import RolltopNotes
import SwiftUI

/// The two panes: navigation, and the main pane with the note list or the open
/// note.
struct MainWindow: View {
    @Bindable var model: NotesModel
    let settings: AppearanceSettings
    let focusMode: FocusMode
    var syncStatus: SyncStatusView?
    var letters: LetterParts?
    /// Where the main pane is in the window.
    @State private var pane = CGRect.zero
    @State private var windowWidth: CGFloat = 0
    @State private var controller = MarkdownEditorController()
    @State private var columns = NavigationSplitViewVisibility.all
    @FocusState private var focusedPane: Pane?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow

    private var letterActions: LetterActions? { letters.map { LetterActions(parts: $0, openWindow: openWindow) } }

    /// How long focus mode takes to start and end.
    private var focusDuration: TimeInterval { reduceMotion ? 0 : 0.3 }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            ScrollViewReader { proxy in
                SidebarView(model: model, focusedPane: $focusedPane)
                    .onChange(of: model.renamingID) {
                        // A new folder may be out of sight, and its name can't take the
                        // focus there. The list has its row only after this update.
                        guard let id = model.renamingID else { return }
                        DispatchQueue.main.async { proxy.scrollTo(id) }
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { syncStatus }
            .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 340)
        } detail: {
            // Stays in place under the open note, so it keeps its scroll position.
            list
                .opacity(model.openNoteID == nil ? 1 : 0)
                .disabled(model.openNoteID != nil)
                .accessibilityHidden(model.openNoteID != nil)
                .frame(minWidth: 380, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
                .background(Color(nsColor: Palette.paper))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pane = $0 }
                .toolbar { toolbar }
        }
        .navigationTitle("Rolltop")
        .toolbar(removing: .title)
        .background(WindowCloseGuard { saveBeforeClosing(model) })
        .toolbarBackground(.hidden, for: .windowToolbar)
        .focusModeChrome(focusMode, pane: pane, duration: focusDuration)
        .overlay { openNote }
        .onExitCommand { focusMode.leave() }
        .onAppear {
            model.editor = controller
            controller.onEscape = { [focusMode] in focusMode.leave() }
            focusedPane = .noteList
        }
        .onChange(of: focusMode.isOn) {
            // Writing is what's left to do, so put the cursor there.
            if focusMode.isOn { controller.focus() }
        }
        .onChange(of: model.openNoteID) {
            guard model.openNoteID == nil else { return }
            focusMode.leave()
            // Unless the user closed the note from the sidebar or by searching. The
            // focus is still moving there now.
            DispatchQueue.main.async { if focusedPane == nil { focusedPane = .noteList } }
        }
        .onChange(of: model.mailbox.openLetter == nil) {
            guard model.mailbox.openLetter == nil else { return }
            DispatchQueue.main.async { if focusedPane == nil, model.openNoteID == nil { focusedPane = .noteList } }
        }
        .onChange(of: model.renamingID) { old, new in
            // Folders are named in the sidebar, which may be hidden.
            if let new, new != model.openNoteID, !model.notes.contains(where: { $0.id == new }) { columns = .all }
            if new == nil, model.notes.contains(where: { $0.id == old }) { focusedPane = .noteList }
            // Return and Escape go back to the notes after moving one to a new folder.
            // A click somewhere else has already moved the focus.
            if new == nil, model.isNamingForMove, NSApp.currentEvent?.type == .keyDown {
                DispatchQueue.main.async {
                    if model.openNoteID == nil { focusedPane = .noteList } else { controller.focus() }
                }
            }
        }
        .onChange(of: focusedPane) { model.focusedPane = focusedPane }
        .onChange(of: focusedPane != nil || model.renamingID != nil) { _, isInChrome in
            focusMode.hasKeyboardInChrome = isInChrome
        }
        .onChange(of: model.searchFocusRequest) {
            // The search field sits in the sidebar, which may be hidden.
            columns = .all
            DispatchQueue.main.async { focusedPane = .search }
        }
        .modifier(NotesAlerts(model: model))
        .modifier(MailboxAlerts(mailbox: model.mailbox, letters: letters?.letters, settings: settings))
    }

    /// The notes, or the letters if the Inbox or Sent is selected.
    @ViewBuilder private var list: some View {
        if let letters, model.isMailboxShown {
            let mailbox = model.mailbox
            MailboxView(mailbox: mailbox, parts: letters, style: settings.editorStyle, focusedPane: $focusedPane)
                .disabled(mailbox.openLetter != nil)
                .accessibilityHidden(mailbox.openLetter != nil)
                .overlay {
                    if let open = mailbox.openLetter {
                        LetterPane(open: open, mailbox: mailbox, parts: letters, style: settings.editorStyle)
                    }
                }
        } else {
            NoteListView(
                model: model, style: settings.editorStyle, focusedPane: $focusedPane,
                send: letterActions.map { actions in { actions.compose(.note($0)) } }
            )
        }
    }

    /// The open note, above both panes so that focus mode can centre it in the
    /// window. Otherwise it covers exactly the main pane.
    private var openNote: some View {
        Color.clear
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
            .overlay(alignment: .topLeading) {
                if let noteID = model.openNoteID, pane.width > 0 {
                    let placement = EditorPlacement(
                        paneX: pane.minX,
                        paneWidth: pane.width,
                        windowWidth: windowWidth,
                        isCentered: focusMode.isOn,
                        // While the sidebar shows in focus mode, it goes over the text.
                        coversWindow: focusMode.hidesChrome,
                        duration: focusDuration
                    )
                    EditorPane(
                        model: model,
                        noteID: noteID,
                        controller: controller,
                        style: settings.editorStyle,
                        placement: placement
                    )
                    .frame(width: placement.width, height: pane.height)
                    .offset(x: placement.x, y: pane.minY)
                }
            }
            .ignoresSafeArea()
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.openNoteID != nil {
            ToolbarItem(placement: .navigation) {
                Button { model.closeNote() } label: {
                    Label("Close Note", systemImage: "chevron.left")
                }
                .help("Back to the list (⌘[)")
            }
            ToolbarItemGroup {
                MarkdownToolbar(controller: controller)
            }
        }
        if model.isLetterOpen, let open = model.mailbox.openLetter, let letterActions {
            ToolbarItem(placement: .navigation) {
                Button { model.mailbox.closeLetter() } label: {
                    Label("Close Letter", systemImage: "chevron.left")
                }
                .help("Back to the list (⌘[)")
            }
            if case .letter(let letter) = open.row {
                ToolbarItemGroup {
                    if letter.mailbox == .inbox {
                        Button { letterActions.compose(.reply(letter)) } label: {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                        }
                        .help("Reply (⌘R)")
                    }
                    Button { model.mailbox.requestDeletion(of: open.row) } label: {
                        Label("Delete Letter", systemImage: "trash")
                    }
                    .help("Delete the letter (⌘⌫)")
                }
            }
        }
        ToolbarItem { Spacer() }
        if let note = model.openNoteID, let letterActions {
            ToolbarItem {
                Button { letterActions.compose(.note(note)) } label: {
                    Label("Send…", systemImage: "paperplane")
                }
                .help("Send as a letter (⌘⇧D)")
            }
        }
        if model.openNoteID != nil {
            ToolbarItem {
                Button { focusMode.toggle() } label: {
                    Label(
                        focusMode.isOn ? "Leave Focus Mode" : "Enter Focus Mode",
                        systemImage: focusMode.isOn ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                    )
                }
                .help("Focus mode (⌘⇧F)")
            }
        }
        ToolbarItem {
            Button { model.createNote(in: model.selectedFolder) } label: {
                Label("New Note", systemImage: "square.and.pencil")
            }
            .help("New note (⌘N)")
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

}

/// The same for letters, and what `LettersModel` asks.
private struct MailboxAlerts: ViewModifier {
    @Bindable var mailbox: MailboxModel
    let letters: LettersModel?
    let settings: AppearanceSettings

    func body(content: Content) -> some View {
        content
            .alert(
                deletionTitle,
                isPresented: presence(of: mailbox.pendingDeletion) { mailbox.cancelDeletion() },
                presenting: mailbox.pendingDeletion
            ) { row in
                Button(isWaiting(row) ? "Discard" : "Delete", role: .destructive) { mailbox.confirmDeletion() }
                Button("Cancel", role: .cancel) { mailbox.cancelDeletion() }
            } message: { row in
                Text(isWaiting(row)
                    ? "It hasn’t been sent, and won’t be. If you sent it from a note, the note stays."
                    : "This deletes it on all your Macs. The other person keeps theirs. You can’t undo this.")
            }
            .alert(
                "That didn’t work",
                isPresented: presence(of: mailbox.errorMessage) { mailbox.errorMessage = nil },
                presenting: mailbox.errorMessage
            ) { _ in
                Button("OK") {}
            } message: { message in
                Text(message)
            }
            .sheet(item: Binding(get: { letters?.sheet }, set: { letters?.sheet = $0 })) { sheet in
                if let letters {
                    LettersSheet(sheet: sheet, letters: letters, settings: settings) { letters.sheet = nil }
                }
            }
    }

    private var deletionTitle: String {
        guard let row = mailbox.pendingDeletion else { return "" }
        return "\(isWaiting(row) ? "Discard" : "Delete") “\(letterTitle(row.title))”?"
    }

    private func isWaiting(_ row: MailboxModel.Row) -> Bool {
        if case .waiting = row { return true }
        return false
    }
}

@MainActor
private func presence<Value>(of value: Value?, dismiss: @escaping () -> Void) -> Binding<Bool> {
    Binding(get: { value != nil }, set: { if !$0 { dismiss() } })
}
