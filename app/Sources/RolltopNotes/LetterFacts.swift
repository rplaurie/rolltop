import Foundation
import RolltopCore

/// The lines above a letter's text where it leaves the app: whom it is from and to, and when.
enum LetterFacts {
    /// `ownName` is the user's, and gets a line only if it's known.
    static func facts(of letter: LetterEntry, ownName: String? = nil, date: (Date) -> String) -> [String] {
        let name = person(letter.name)
        var facts: [String]
        if letter.mailbox == .inbox {
            facts = ["From: \(letter.isNameConfirmed ? name : "\(name) (what they call themselves)")"]
            if let ownName { facts.append("To: \(person(ownName))") }
        } else {
            facts = (ownName.map { ["From: \(person($0))"] } ?? []) + ["To: \(name)"]
        }
        facts.append("Date: \(date(letter.date))")
        if letter.fromRemovedMac {
            facts.append("This was sent from a Mac that the sender has since removed. It may be from before that, or from whoever has that Mac now.")
        }
        return facts
    }

    /// Of a letter that hasn't been sent. `name` is nil if it isn't for anyone yet.
    static func facts(
        unsentTo name: String?, ownName: String? = nil, writtenAt: Date?, mayBeSent: Bool, date: (Date) -> String
    ) -> [String] {
        var facts: [String] = []
        if let ownName { facts.append("From: \(person(ownName))") }
        if let name { facts.append("To: \(person(name))") }
        if let writtenAt { facts.append("Written: \(date(writtenAt))") }
        facts.append(mayBeSent ? "Not sent, as far as this Mac knows. It may have arrived already." : "Not sent yet")
        return facts
    }

    /// On one line, so that a name can't look like more of the letter's facts.
    private static func person(_ name: String) -> String {
        let name = NoteTitle.singleLine(name)
        return name.isEmpty ? "Someone without a name" : name
    }
}
