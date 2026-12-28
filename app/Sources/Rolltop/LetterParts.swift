import RolltopNotes
import SwiftUI

/// What the main window needs for letters besides the notes.
struct LetterParts {
    let letters: LettersModel
    let composer: LetterComposer
    let account: AccountFlow
}

/// Opens the letter window or the account window from any view or menu.
@MainActor
struct LetterActions {
    let parts: LetterParts
    let openWindow: OpenWindowAction

    func compose(_ source: LetterComposer.Source) {
        parts.composer.start(source)
        if parts.composer.source != nil { openWindow(id: ComposeWindow.id) }
    }

    func openAccount(_ screen: AccountFlow.Screen) {
        parts.account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}
