import RolltopCore
import RolltopNotes
import SwiftUI

/// The File menu's items for letters, which are about the window in front.
struct LetterCommands: Commands {
    let app: AppModel
    let parts: LetterParts
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(before: .saveItem) {
            Button("New Letter") { actions?.compose(.blank) }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(composer?.isSending != false)
            Button("Send…") {
                if let source { actions?.compose(source) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            // It only begins a letter. If it also sent one, pressing it twice would do both.
            .disabled(isWriting || source == nil)
            // Only while they work, so that they keep no keys from the text of a note.
            if let composer, isWriting {
                Button("Send Letter") { LetterBar.send(composer) }
                    .keyboardShortcut(.return)
                Button("Save Draft") { composer.saveDraft() }
                    .keyboardShortcut("s")
                Button("Discard Letter…") { composer.requestDiscard() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])
            }
            Button("Reply…") {
                if let letter { actions?.compose(.reply(letter)) }
            }
            .keyboardShortcut("r")
            .disabled(letter == nil)
            Button("Reply in New Window…") {
                if let letter { actions?.composeInNewWindow(.reply(letter)) }
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(letter == nil)
        }
    }

    private var actions: LetterActions? {
        app.frontNotes.map { LetterActions(parts: parts, window: $0, openWindow: openWindow) }
    }

    private var composer: LetterComposer? { app.frontNotes.map(parts.composers.composer) }

    private var isWriting: Bool { app.frontNotes?.isWritingLetter == true && composer?.isSending == false }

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
