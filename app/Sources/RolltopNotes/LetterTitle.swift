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
}
