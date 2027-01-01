import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The two panes: navigation, and the main pane with the note list or the open
/// note, or the letter that the user is writing. Every window with notes shows this.
struct MainWindow: View {
    @Bindable var model: NotesModel
    let settings: AppearanceSettings
    let focusMode: FocusMode
    var syncStatus: SyncStatusView?
    var letters: LetterParts?
    /// Nil in tests that have only one window.
    var openInNewWindow: ((UUID) -> Void)?
    /// Where both panes are in the window.
    @State private var panesFrame = CGRect.zero
    @State private var windowWidth: CGFloat = 0
    /// How much of a further window shows already.
    @State private var opening = Opening.window
    @State private var controller = MarkdownEditorController()
    /// For the letter that the user is writing.
    @State private var letterController = MarkdownEditorController()
    /// For the open letter.
    @State private var readingController = MarkdownEditorController()
    @FocusState private var focusedPane: Pane?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow

    private var letterActions: LetterActions? { letters.map { LetterActions(parts: $0, window: model, openWindow: openWindow) } }
    /// Has the letter that the user is writing in this window.
    private var composer: LetterComposer? { letters?.composers.composer(in: model) }

    /// How long focus mode takes to start and end.
    private var focusDuration: TimeInterval { reduceMotion ? 0 : 0.3 }

    /// How long the sidebar takes to slide, and the main pane to fade to something else.
    private var transitionDuration: TimeInterval { reduceMotion ? 0 : 0.2 }

    private var sidebarAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: transitionDuration) }

    private static let leastPaneWidth: CGFloat = 380

    /// Making all of a window takes longer than opening it may. So a further one comes in steps, with
    /// a frame after each. The first window has the time that unlocking takes.
    private enum Opening: Int {
        /// Empty paper, with the sidebar's button, which gives the toolbar its height.
        case window
        case text
        /// The list under the note.
        case list
        /// The editor's buttons, and then the other ones. They take longer than everything else.
        case textButtons
        case all
    }

    private func shows(_ step: Opening) -> Bool { model.isFirst || opening.rawValue >= step.rawValue }

    private func showRest() {
        guard !shows(.all) else { return }
        // Later than the next turn of the run loop, which can come before the frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(5)) {
            opening = Opening(rawValue: opening.rawValue + 1) ?? .all
            showRest()
        }
    }

    /// How wide the sidebar can be in this window.
    private var sidebarLimit: CGFloat {
        let widths = SidebarState.widths
        guard windowWidth > 0 else { return widths.upperBound }
        return max(windowWidth - Self.leastPaneWidth - SidebarColumn<EmptyView>.lineWidth, widths.lowerBound)
    }

    /// How narrow the window can be.
    private var leastWidth: CGFloat {
        guard model.sidebar.isShown else { return Self.leastPaneWidth }
        return SidebarState.widths.lowerBound + SidebarColumn<EmptyView>.lineWidth + Self.leastPaneWidth
    }

    private var sidebarWidth: CGFloat { min(model.sidebar.width, sidebarLimit) }

    /// Where the main pane is in the window, or on its way to while the sidebar slides. It
    /// isn't measured, because that would come after the change that starts the slide.
    private var pane: CGRect {
        guard panesFrame.width > 0 else { return .zero }
        var pane = panesFrame
        if model.sidebar.isShown { pane.origin.x += sidebarWidth + SidebarColumn<EmptyView>.lineWidth }
        pane.size.width = max(panesFrame.maxX - pane.minX, Self.leastPaneWidth)
        return pane
    }

    var body: some View {
        content
            .onChange(of: focusMode.isOn) {
                // Writing is what's left to do, so put the cursor there.
                if focusMode.isOn { controller.focus() }
            }
            .onChange(of: model.isWritingLetter) {
                if model.isWritingLetter {
                    focusMode.leave()
                    return
                }
                // What the letter covered goes on, unless the user went somewhere else. SwiftUI
                // can have put the focus into the empty search field by itself.
                DispatchQueue.main.async {
                    let isElsewhere = focusedPane == .search ? model.isSearching : focusedPane != nil
                    if !isElsewhere, model.renamingID == nil { focusMainPane() }
                }
            }
            .onChange(of: model.openNoteID) {
                guard model.openNoteID == nil else { return }
                focusMode.leave()
                // Unless the user closed the note from the sidebar or by searching. The
                // focus is still moving there now.
                DispatchQueue.main.async { if focusedPane == nil, !model.isWritingLetter { focusedPane = .noteList } }
            }
            .onChange(of: model.mailbox.openLetter == nil) {
                guard model.mailbox.openLetter == nil else { return }
                DispatchQueue.main.async { if focusedPane == nil, !model.isListCovered { focusedPane = .noteList } }
            }
            .onChange(of: model.renamingID) { old, new in
                // Folders are named in the sidebar, which may be hidden.
                if let new, new != model.openNoteID, !model.notes.contains(where: { $0.id == new }) { model.sidebar.isShown = true }
                if new == nil, model.notes.contains(where: { $0.id == old }) { focusedPane = .noteList }
                // Return and Escape go back to the notes after moving one to a new folder.
                // A click somewhere else has already moved the focus.
                if new == nil, model.isNamingForMove, NSApp.currentEvent?.type == .keyDown {
                    DispatchQueue.main.async { focusMainPane() }
                }
            }
            .onChange(of: focusedPane) { model.focusedPane = focusedPane }
            .onChange(of: focusedPane != nil || model.renamingID != nil) { _, isInChrome in
                focusMode.hasKeyboardInChrome = isInChrome
            }
            .onChange(of: model.searchFocusRequest) {
                // The search field sits in the sidebar, which may be hidden.
                model.sidebar.isShown = true
                DispatchQueue.main.async { focusedPane = .search }
            }
            // Nothing else says so to someone who can't see that the letter has closed.
            // The letter's own window may have closed with it.
            .onChange(of: composer?.sentCount) {
                if model.isFirstOnScreen { AccessibilityNotification.Announcement("Sending your letter").post() }
            }
            .modifier(NotesAlerts(model: model))
            .modifier(MailboxAlerts(window: model.id, mailbox: model.mailbox, letters: letters?.letters, settings: settings))
    }

    /// Puts the keyboard focus in what the main pane shows.
    private func focusMainPane() {
        if model.isWritingLetter {
            letterController.focus()
        } else if model.openNoteID != nil {
            controller.focus()
        } else if model.isLetterOpen {
            readingController.focus()
        } else {
            focusedPane = .noteList
        }
    }

    /// Both panes with everything around and above them.
    private var content: some View {
        panes
            .onChange(of: model.sidebar.isShown) {
                // The keyboard focus can't stay in a hidden sidebar.
                guard !model.sidebar.isShown, focusedPane != .noteList else { return }
                if focusedPane != nil || !model.isListCovered { focusMainPane() }
            }
            // From right to left. With an `if` inside a toolbar, opening and closing a note would take
            // 10 ms longer. Hidden buttons aren't enough, because SwiftUI makes views for them too.
            .background { if shows(.all) { Color.clear.toolbar { otherButtons } } }
            .background { if shows(.textButtons) { Color.clear.toolbar { textButtons } } }
            .background { if shows(.all) { Color.clear.toolbar { backButton } } }
            .toolbar { sidebarButton }
            .navigationTitle(model.windowTitle)
            .toolbar(removing: .title)
            .background(WindowCloseGuard { saveBeforeClosing(model) && composer.map { saveBeforeClosing($0) } ?? true })
            .toolbarBackground(.hidden, for: .windowToolbar)
            .background(PaneFade(content: PaneContent(model), duration: transitionDuration))
            .focusModeChrome(focusMode, pane: pane, duration: focusDuration)
            .overlay { openNote }
            .overlay(alignment: .trailing) { letter }
            .overlay(alignment: .bottomTrailing) { returnedLetter }
            .environment(\.spelling, Spelling(
                isOn: settings.checksSpelling, learnedWords: model.learnedWords,
                turn: { [settings] in settings.checksSpelling = $0 }, setLearned: { [model] in model.setLearned($0, $1) }
            ))
            .onExitCommand { focusMode.leave() }
            .onAppear {
                model.editor = controller
                controller.onEscape = { [focusMode] in focusMode.leave() }
                focusedPane = .noteList
                showRest()
            }
    }

    /// The sidebar and the main pane next to it.
    private var panes: some View {
        HStack(spacing: 0) {
            SidebarColumn(isShown: model.sidebar.isShown, width: sidebarWidth) {
                if model.sidebar.hasBeenShown { sidebar.transition(.identity) } else { Color.clear }
            }
            // Stays in place under the open note or a new letter, so it keeps its scroll position.
            Group { if shows(.list) { list } else { Color.clear } }
                .opacity(model.isListCovered ? 0 : 1)
                .disabled(model.isListCovered)
                .accessibilityHidden(model.isListCovered)
                .frame(minWidth: Self.leastPaneWidth, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
                .background(Color(nsColor: Palette.paper))
        }
        // The window can be narrower than what the sidebar's width would leave room for.
        // The sidebar gives way then.
        .frame(minWidth: leastWidth, maxWidth: .infinity, alignment: .leading)
        .animation(sidebarAnimation, value: model.sidebar.isShown)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { panesFrame = $0 }
        .overlay(alignment: .leading) {
            SidebarEdge(
                sidebar: model.sidebar, width: sidebarWidth, limit: sidebarLimit,
                isActive: model.sidebar.isShown && !focusMode.hidesChrome
            )
        }
    }

    private var sidebar: some View {
        ScrollViewReader { proxy in
            SidebarView(model: model, focusedPane: $focusedPane)
                // Naming a folder can be what shows the sidebar for the first time.
                .onChange(of: model.renamingID, initial: true) {
                    // A new folder may be out of sight, and its name can't take the
                    // focus there. The list has its row only after this update.
                    guard let id = model.renamingID else { return }
                    DispatchQueue.main.async { proxy.scrollTo(id) }
                }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { SidebarFooter(syncStatus: syncStatus) }
    }

    /// The notes, or the letters if the Inbox, Drafts or Sent is selected.
    @ViewBuilder private var list: some View {
        if let letters, model.isMailboxShown {
            let mailbox = model.mailbox
            MailboxView(model: model, parts: letters, style: settings.editorStyle, focusedPane: $focusedPane)
                .disabled(mailbox.openLetter != nil)
                .accessibilityHidden(mailbox.openLetter != nil)
                .overlay {
                    if let open = mailbox.openLetter {
                        LetterPane(
                            open: open, model: model, parts: letters, style: settings.editorStyle, controller: readingController
                        )
                    }
                }
        } else {
            NoteListView(
                model: model, style: settings.editorStyle, focusedPane: $focusedPane,
                send: letterActions.map { actions in { actions.compose(.note($0)) } }, openInNewWindow: openInNewWindow
            )
        }
    }

    /// The open note, above both panes so that focus mode can centre it in the
    /// window. Otherwise it covers exactly the main pane.
    private var openNote: some View {
        Color.clear
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
            .overlay(alignment: .topLeading) {
                if let noteID = model.openNoteID, pane.width > 0, shows(.text) {
                    let placement = EditorPlacement(
                        paneX: pane.minX,
                        paneWidth: pane.width,
                        windowWidth: windowWidth,
                        isCentered: focusMode.isOn,
                        // While the sidebar shows in focus mode, it goes over the text.
                        coversWindow: focusMode.hidesChrome,
                        hasSidebar: model.sidebar.isShown,
                        duration: focusDuration
                    )
                    PlacedEditor(placement: placement, y: pane.minY, height: pane.height) {
                        EditorPane(
                            model: model,
                            noteID: noteID,
                            controller: controller,
                            style: settings.editorStyle,
                            placement: $0
                        )
                    }
                    .animation(sidebarAnimation, value: model.sidebar.isShown)
                    .opacity(model.isWritingLetter ? 0 : 1)
                    .disabled(model.isWritingLetter)
                    .accessibilityHidden(model.isWritingLetter)
                }
            }
            .ignoresSafeArea()
    }

    /// The letter that the user is writing, above everything in the main pane.
    @ViewBuilder private var letter: some View {
        if let letters, let composer, model.isWritingLetter, pane.width > 0, shows(.text) {
            ComposePane(
                composer: composer, account: letters.account, settings: settings, controller: letterController
            )
            .frame(width: pane.width)
        }
    }

    @ViewBuilder private var returnedLetter: some View {
        // Once, and somewhere where the user sees it.
        if let letters, model.isFirstOnScreen {
            ReturnedLetter(letters: letters.letters, settings: settings) {
                letterActions?.compose(.waiting($0))
            } showSent: {
                model.selectSidebar(.sent)
            }
            // Not on the buttons of a letter.
            .padding(.bottom, model.isWritingLetter ? LetterBar.room(settings) - LetterBar.margin : 0)
        }
    }

    private var sidebarToggle: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            SidebarToggle(isShown: model.sidebar.isShown, sidebarWidth: sidebarWidth, duration: transitionDuration) {
                model.sidebar.isShown.toggle()
            }
        }
    }

    /// The open letter, if it's one from someone else.
    private func received(_ open: MailboxModel.OpenLetter?) -> LetterEntry? {
        if case .letter(let letter)? = open?.row, letter.mailbox == .inbox { return letter }
        return nil
    }

    /// Whether it has been sent or received. One that waits has its buttons above its text.
    private func isLetter(_ open: MailboxModel.OpenLetter?) -> Bool {
        if case .letter? = open?.row { return true }
        return false
    }

    private func reply() {
        if let letter = received(model.mailbox.openLetter) { letterActions?.compose(.reply(letter)) }
    }

    /// Closes what is on top in the main pane.
    private func goBack() {
        if let leaveLetter = model.leaveLetter {
            _ = leaveLetter()
        } else if model.openNoteID != nil {
            model.closeNote()
        } else {
            model.mailbox.closeLetter()
        }
    }

    /// Whether an open note's buttons fit above the main pane, with New Note next to them.
    private var hasRoomForButtons: Bool { pane.width == 0 || pane.width >= 680 }

    @ToolbarContentBuilder
    private var sidebarButton: some ToolbarContent {
        if #available(macOS 26, *) {
            // No glass above the sidebar.
            sidebarToggle.sharedBackgroundVisibility(.hidden)
        } else {
            sidebarToggle
        }
    }

    /// The open letter, if its buttons are in the toolbar.
    private var letterInToolbar: MailboxModel.OpenLetter? {
        model.isLetterOpen && letterActions != nil ? model.mailbox.openLetter : nil
    }

    @ToolbarContentBuilder
    private var backButton: some ToolbarContent {
        let hasNote = model.isNoteShown, isWriting = model.isWritingLetter, letter = letterInToolbar
        ToolbarItem(placement: .navigation) {
            Button { goBack() } label: {
                Label(hasNote ? "Close Note" : "Close Letter", systemImage: "chevron.left")
            }
            .help(isWriting ? "Close the letter (⌘[)" : "Back to the list (⌘[)")
            .invisible(!hasNote && !isWriting && letter == nil)
        }
        .glass(hasNote || isWriting || letter != nil)
        .hidden(!hasNote && !isWriting && letter == nil && !hasRoomForButtons)
    }

    /// The editor's buttons.
    ///
    /// These and the back button keep their places while the list shows, and only can't be seen.
    /// If they came and went with the note, AppKit would add their views again each time, which
    /// took longer than everything else about opening a note. In a narrow window they do come
    /// and go, or they would push New Note into the menu for what doesn't fit.
    @ToolbarContentBuilder
    private var textButtons: some ToolbarContent {
        let hasNote = model.isNoteShown, isWriting = model.isWritingLetter
        let hasText = hasNote || (isWriting && composer?.canEdit == true)
        let letter = letterInToolbar
        ToolbarItemGroup {
            MarkdownToolbar(controller: isWriting ? letterController : controller).invisible(!hasText)
        }
        .glass(hasText)
        // An open letter's own buttons need the room.
        .hidden(letter != nil || (!hasText && !hasRoomForButtons))
    }

    /// The buttons of an open note or letter, and New Note.
    ///
    /// The ones of a note or letter always come and go. They share their glass with New Note, and AppKit
    /// updates the glass of the others only when an item comes or goes.
    @ToolbarContentBuilder
    private var otherButtons: some ToolbarContent {
        let isWriting = model.isWritingLetter, letter = letterInToolbar
        ToolbarItem {
            Button { reply() } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .help("Reply (⌘R)")
        }
        .hidden(received(letter) == nil)
        ToolbarItem {
            Button { if let letter { model.mailbox.requestDeletion(of: letter.row) } } label: {
                Label("Delete Letter", systemImage: "trash")
            }
            .help("Delete the letter (⌘⌫)")
        }
        .hidden(!isLetter(letter))
        ToolbarItem { Spacer() }
        ToolbarItem {
            Button { if let note = model.openNoteID { letterActions?.compose(.note(note)) } } label: {
                Label("Send…", systemImage: "paperplane")
            }
            .help("Send as a letter (⌘⇧D)")
            .disabled(isWriting)
        }
        // A letter that covers a note only turns off the note's buttons.
        .hidden(model.openNoteID == nil || letterActions == nil)
        ToolbarItem {
            Button { focusMode.toggle() } label: {
                Label(
                    focusMode.isOn ? "Leave Focus Mode" : "Enter Focus Mode",
                    systemImage: focusMode.isOn ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                )
            }
            .help("Focus mode (⌘⇧F)")
            .disabled(isWriting)
        }
        .hidden(model.openNoteID == nil)
        let newLetter = model.isMailboxShown && model.openNoteID == nil && letters != nil
        ToolbarItem {
            Button {
                if newLetter { letterActions?.compose(.blank) }
                else { model.createNote(in: model.selectedFolder) }
            } label: {
                Label(newLetter ? "New Letter" : "New Note", systemImage: "square.and.pencil")
            }
            .help(newLetter ? "Write a new letter (⌥⌘N)" : "New note (⌘N)")
            .disabled(newLetter && composer?.isSending == true)
        }
    }
}

/// Puts the editor where its placement says. SwiftUI calls this for each frame while the sidebar
/// slides, with `movingX` on its way, so that the text moves with the sidebar.
private struct PlacedEditor<Content: View>: View, Animatable {
    var placement: EditorPlacement
    let y: CGFloat
    let height: CGFloat
    let content: (EditorPlacement) -> Content

    nonisolated var animatableData: CGFloat {
        get { placement.movingX }
        set { placement.movingX = newValue }
    }

    var body: some View {
        content(placement)
            .frame(width: placement.width, height: height)
            .offset(x: placement.x, y: y)
    }
}

private extension View {
    /// Leaves its place empty.
    func invisible(_ isInvisible: Bool) -> some View {
        opacity(isInvisible ? 0 : 1).disabled(isInvisible).accessibilityHidden(isInvisible)
    }
}

private extension ToolbarContent {
    /// Whether macOS 26 draws its glass behind this.
    @ToolbarContentBuilder
    func glass(_ isShown: Bool) -> some ToolbarContent {
        if #available(macOS 26, *) { sharedBackgroundVisibility(isShown ? .automatic : .hidden) } else { self }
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
    let window: NotesModel.ID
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
                switch row {
                case .waiting: Text("It hasn’t been sent, and won’t be. If you sent it from a note, the note stays.")
                case .draft: Text("You can’t undo this.")
                case .letter: Text("This deletes it on all your Macs. The other person keeps theirs. You can’t undo this.")
                }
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
            .sheet(item: Binding(get: { letters?.sheetWindow == window ? letters?.sheet : nil }, set: { letters?.sheet = $0 })) { sheet in
                if let letters {
                    LettersSheet(sheet: sheet, letters: letters, settings: settings) { letters.sheet = nil }
                }
            }
    }

    private var deletionTitle: String {
        guard let row = mailbox.pendingDeletion else { return "" }
        return "\(isWaiting(row) ? "Discard" : "Delete") “\(row.shownTitle)”?"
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
