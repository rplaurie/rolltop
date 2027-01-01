import RolltopNotes
import SwiftUI

/// What the windows need for letters besides the notes.
struct LetterParts {
    let letters: LettersModel
    let composers: LetterComposers
    let account: AccountFlow
}

/// Opens and starts letters in `window` or in a new one, or opens the account window, from any view or menu.
@MainActor
struct LetterActions {
    let parts: LetterParts
    let window: NotesModel
    let openWindow: OpenWindowAction

    func compose(_ source: LetterComposer.Source) {
        guard parts.composers.start(source, in: window), window.isWritingLetter else { return }
        // This may have been chosen from the menu, with Settings in front. The first window may even be closed.
        if window.isFirst { openWindow(id: RootView.sceneID) } else { window.bringToFront() }
    }

    func composeInNewWindow(_ source: LetterComposer.Source) {
        open(parts.composers.startInNewWindow(source, from: window))
    }

    /// Opens a row of the window's mailbox: a letter for reading, and a draft for writing.
    func open(_ id: UUID) {
        guard case .draft? = window.mailbox.row(id) else { return window.openLetter(id) }
        window.mailbox.select(id)
        compose(.draft(id))
    }

    func openInNewWindow(_ id: UUID) {
        window.mailbox.select(id)
        if case .draft? = window.mailbox.row(id) { return composeInNewWindow(.draft(id)) }
        open(parts.composers.app.addWindow(showingLetter: id, from: window))
    }

    private func open(_ window: NotesModel.ID?) {
        if let window { openWindow(id: FurtherWindow.sceneID, value: window) }
    }

    func openAccount(_ screen: AccountFlow.Screen) {
        parts.account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}
