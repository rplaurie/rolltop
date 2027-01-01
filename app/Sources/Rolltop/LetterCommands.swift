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
            Button("New Letter") { actions.compose(.blank) }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(app.frontNotes == nil || parts.composer.isSending)
            Button("Send…") {
                if let source { actions.compose(source) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            // It only begins a letter. If it also sent one, pressing it twice would do both.
            .disabled(isWriting || source == nil)
            // Only while they work, so that they keep no keys from the text of a note.
            if isWriting {
                Button("Send Letter") { LetterBar.send(parts.composer) }
                    .keyboardShortcut(.return)
                Button("Save Draft") { parts.composer.saveDraft() }
                    .keyboardShortcut("s")
                Button("Discard Letter…") { parts.composer.requestDiscard() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])
            }
            Button("Reply…") {
                if let letter { actions.compose(.reply(letter)) }
            }
            .keyboardShortcut("r")
            .disabled(letter == nil)
        }
    }

    private var actions: LetterActions { LetterActions(parts: parts, openWindow: openWindow) }

    private var isWriting: Bool { app.frontNotes?.isWritingLetter == true && !parts.composer.isSending }

    /// The note or draft to send.
    private var source: LetterComposer.Source? {
        if case .draft(let draft) = app.frontNotes?.letterTarget { return .draft(draft.id) }
        return app.frontNotes?.noteTarget.map { .note($0) }
    }

    /// The letter to reply to.
    private var letter: LetterEntry? {
        guard case .letter(let letter) = app.frontNotes?.letterTarget, letter.mailbox == .inbox else { return nil }
        return letter
    }
}
