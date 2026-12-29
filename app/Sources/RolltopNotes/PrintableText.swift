import Foundation
import RolltopCore

/// What Print… prints: the note or letter that the main pane shows, as it is in the editor now,
/// saved or not. Taking it changes nothing.
public struct PrintableText: Equatable, Sendable {
    /// Without marks. Can be empty.
    public let title: String
    /// For the print job, and so for a PDF: a name that a file can have.
    public let name: String
    /// Whom a letter is from and to, and when.
    public let facts: [String]
    /// Markdown.
    public let body: String
    /// As in `PrintedText`.
    public let hasTitle: Bool

    /// Whether there is something to print. Doesn't read the text, which changes with every key.
    @MainActor
    public static func isAvailable(in notes: NotesModel?, composer: LetterComposer) -> Bool {
        guard let notes else { return false }
        return notes.isWritingLetter || notes.openNoteID != nil || notes.isLetterOpen
    }

    /// Nil if nothing is open. `ownName` is that of the signed-in user.
    @MainActor
    public init?(
        openIn notes: NotesModel?, composer: LetterComposer, ownName: String?,
        date: (Date) -> String = { $0.formatted(date: .long, time: .shortened) }
    ) {
        guard Self.isAvailable(in: notes, composer: composer), let notes else { return nil }
        if notes.isWritingLetter {
            let name = composer.recipient == .person && composer.recipientName.isEmpty ? nil : composer.recipientName
            let facts = LetterFacts.facts(unsentTo: name, ownName: ownName, writtenAt: nil, mayBeSent: false, date: date)
            self.init(letter: composer.text, facts: facts)
        } else if notes.openNoteID != nil {
            let title = NoteTitle.title(of: notes.text)
            self.init(title: title, name: ExportNames.safeName(displayTitle(title)), facts: [], body: notes.text, hasTitle: true)
        } else if let letter = notes.mailbox.openLetter {
            let facts: [String] = switch letter.row {
            case .letter(let entry): LetterFacts.facts(of: entry, ownName: ownName, date: date)
            // `composer` has it.
            case .draft: []
            case .waiting(let entry):
                LetterFacts.facts(
                    unsentTo: entry.recipientName, ownName: ownName, writtenAt: entry.writtenAt, mayBeSent: entry.mayBeSent, date: date
                )
            }
            self.init(letter: letter.body, facts: facts)
        } else {
            return nil
        }
    }

    private init(letter body: String, facts: [String]) {
        let title = LetterTitle.title(of: body)
        self.init(
            title: title, name: ExportNames.safeName(title.isEmpty ? "Letter without a title" : title), facts: facts, body: body,
            hasTitle: false
        )
    }

    private init(title: String, name: String, facts: [String], body: String, hasTitle: Bool) {
        (self.title, self.name, self.facts, self.body, self.hasTitle) = (title, name, facts, body, hasTitle)
    }
}
