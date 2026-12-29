import RolltopNotes
import SwiftUI

/// What the main window needs for letters besides the notes.
struct LetterParts {
    let letters: LettersModel
    let composer: LetterComposer
    let account: AccountFlow
}

/// Starts a letter in the main window, or opens the account window, from any view or menu.
@MainActor
struct LetterActions {
    let parts: LetterParts
    let openWindow: OpenWindowAction

    func compose(_ source: LetterComposer.Source) {
        parts.composer.start(source)
        // The menu works without it, too.
        if parts.composer.source != nil { openWindow(id: "main") }
    }

    /// Opens a row of a mailbox: a letter for reading, and a draft for writing.
    func open(_ id: UUID, in mailbox: MailboxModel) {
        guard case .draft? = mailbox.rows.first(where: { $0.id == id }) else { return mailbox.open(id) }
        mailbox.select(id)
        compose(.draft(id))
    }

    func openAccount(_ screen: AccountFlow.Screen) {
        parts.account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}
