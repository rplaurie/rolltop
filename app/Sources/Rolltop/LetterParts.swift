import RolltopNotes
import SwiftUI

/// What the windows need for letters besides the notes.
struct LetterParts {
    let letters: LettersModel
    let composer: LetterComposer
    let account: AccountFlow
}

/// Starts a letter in the first window, or opens the account window, from any view or menu.
@MainActor
struct LetterActions {
    let parts: LetterParts
    let openWindow: OpenWindowAction

    func compose(_ source: LetterComposer.Source) {
        // From another window, this would stop a letter that is just being sent.
        if !parts.composer.isSending { parts.composer.start(source) }
        // It may be closed or behind the window that this was chosen in.
        if parts.composer.source != nil { openWindow(id: RootView.sceneID) }
    }

    /// Opens a row of a mailbox: a letter for reading, and a draft for writing.
    func open(_ id: UUID, in mailbox: MailboxModel) {
        guard case .draft? = mailbox.row(id) else { return mailbox.open(id) }
        mailbox.select(id)
        compose(.draft(id))
    }

    func openAccount(_ screen: AccountFlow.Screen) {
        parts.account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}
