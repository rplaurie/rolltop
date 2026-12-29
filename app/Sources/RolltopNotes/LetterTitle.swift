import RolltopEditor

/// A letter has a title only if its text starts with a heading. Its first line has no other
/// role, unlike a note's (see `NoteTitle`).
public enum LetterTitle {
    /// The heading that `body` starts with, without marks. Empty if it starts with something
    /// else, or if the heading has no text.
    public static func title(of body: String) -> String {
        NoteTitle.shortened(MarkdownText.openingHeading(of: body) ?? "")
    }

    /// What lists show of a letter without a title: how its text starts, on one line and
    /// without marks. As short as a title.
    static func preview(of start: String) -> String {
        NoteTitle.shortened(MarkdownText.summary(of: start))
    }

    /// The text of a note that was a letter. A letter without a title gets one, as a heading,
    /// because the first line of a note is always its title.
    static func textOfNote(from letter: String) -> String {
        guard title(of: letter).isEmpty else { return letter }
        let text = String(letter.trimmingPrefix(while: \.isWhitespace))
        // It may start with a heading that nothing was typed into.
        let isHeading = MarkdownText.openingHeading(of: text) != nil
        return NoteTitle.replacingTitle(of: isHeading ? text : "# \n\n" + text, with: "Untitled Letter")
    }
}
