import RolltopCore
import RolltopNotes
import SwiftUI

/// The File menu's items for letters.
struct LetterCommands: Commands {
    let app: AppModel
    let parts: LetterParts
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(before: .saveItem) {
            Button("Send…") { app.notes?.moveTarget.map { actions.compose(.note($0)) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(app.notes?.moveTarget == nil)
            Button("Reply…") {
                if let letter { actions.compose(.reply(letter)) }
            }
            .keyboardShortcut("r")
            .disabled(letter == nil)
        }
    }

    private var actions: LetterActions { LetterActions(parts: parts, openWindow: openWindow) }

    /// The letter to reply to.
    private var letter: LetterEntry? {
        guard case .letter(let letter) = app.notes?.letterTarget, letter.mailbox == .inbox else { return nil }
        return letter
    }
}
