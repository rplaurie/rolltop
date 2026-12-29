//! The titles of notes and letters, as they are shown.
//!
//! The app makes a title from the first line of the Markdown and stores it with the text.
//! Older versions left some of the marks in it, such as the backticks of code. The vault shows
//! those titles without marks, but doesn't store them again: that would send every such record
//! to the server, and make a conflict wherever another Mac has edited the note meanwhile.
//! Editing a note stores its title as it is made now.
//!
//! A mark can't be told from a character that is meant, as in "2 * 3", by the title alone. The
//! text can tell, so the title is made from it again. That happens where a record gets into
//! memory, and only if there could be a mark in its title.
//!
//! A letter can be without a title. Lists then show how its text starts, which is kept in
//! memory in the same way, so that a list never has to read a letter.

use std::sync::Arc;

use crate::{Payload, RecordKind, Vault};

/// Reads the Markdown of notes and letters for lists. It is called on any thread, with the vault
/// locked, so it must not use the vault.
pub trait TitleReader: Send + Sync {
    /// The title. `start` has only the lines that a title can depend on.
    fn title(&self, start: &str) -> String;
    /// How a letter without a title starts, short and without marks. `start` has its first lines.
    fn preview(&self, start: &str) -> String;
}

/// The reader of a vault, if it has one.
pub(crate) type Reader = Option<Arc<dyn TitleReader>>;

/// How much of a first line the reader gets. In a line of more than 8,000 characters the app
/// takes marks for text, so it has to see that a line is that long.
const LONGEST_LINE: usize = 32 * 1024;

/// A preview is made of the lines that begin in this many bytes. Anyone can send a megabyte.
const PREVIEW_BYTES: usize = 512;

/// Without one of these, a title has no marks: older versions knew lists and headings.
fn may_have_marks(title: &str) -> bool {
    title.contains(['*', '_', '`', '~', '[', ']', '<', '>', '#', '\\', '!'])
}

/// The first line that isn't blank, and the one after it, which can underline a heading.
fn title_lines(body: &str) -> &str {
    let body = body.trim_start();
    let end_of_line = |from: usize| {
        body[from..]
            .find(['\n', '\r'])
            .map_or(body.len(), |length| from + length)
    };
    let first = end_of_line(0);
    if first > LONGEST_LINE {
        return &body[..body.floor_char_boundary(LONGEST_LINE)];
    }
    let line_break = if body[first..].starts_with("\r\n") {
        2
    } else {
        1
    };
    let next = (first + line_break).min(body.len());
    let end = end_of_line(next);
    // One that is long is no underline.
    &body[..if end - next > LONGEST_LINE {
        first
    } else {
        end
    }]
}

/// Whole lines from the start of the text, because half a link would show its marks.
fn preview_lines(body: &str) -> &str {
    let body = body.trim_start();
    let long = &body[..body.floor_char_boundary(LONGEST_LINE)];
    let enough = long.floor_char_boundary(PREVIEW_BYTES);
    match long[enough..].find(['\n', '\r']) {
        Some(length) => &long[..enough + length],
        None if long.len() == body.len() => body,
        // The last line is too long, so do without it, unless it is the only one.
        None => &long[..long[..enough].rfind(['\n', '\r']).unwrap_or(long.len())],
    }
}

pub(crate) fn shown_title(reader: &Reader, title: &str, body: &str) -> String {
    let Some(reader) = reader.as_ref().filter(|_| may_have_marks(title)) else {
        return title.to_owned();
    };
    let shown = reader.title(title_lines(body));
    // The text has no title, so it can't say what this one means.
    if shown.is_empty() {
        title.to_owned()
    } else {
        shown
    }
}

/// Empty if the letter has a title, which lists show instead.
fn preview(reader: &Reader, title: &str, body: &str) -> String {
    match reader {
        Some(reader) if title.is_empty() => reader.preview(preview_lines(body)),
        _ => String::new(),
    }
}

impl Payload {
    /// The names of folders and contacts were never Markdown.
    pub(crate) fn shown_title(&self, reader: &Reader) -> String {
        match self.kind {
            RecordKind::Note | RecordKind::Draft | RecordKind::Letter => {
                shown_title(reader, &self.title, &self.body)
            }
            RecordKind::Folder | RecordKind::Contact => self.title.clone(),
        }
    }

    /// See [`LetterEntry::preview`](crate::mail::LetterEntry::preview). Only letters and drafts have one.
    pub(crate) fn preview(&self, reader: &Reader) -> String {
        match self.kind {
            RecordKind::Letter | RecordKind::Draft => preview(reader, &self.title, &self.body),
            _ => String::new(),
        }
    }
}

impl Vault {
    /// How to show the title that was stored with the Markdown `body`.
    pub fn shown_title(&self, title: &str, body: &str) -> String {
        shown_title(&self.titles, title, body)
    }

    /// The [`LetterEntry::preview`](crate::mail::LetterEntry::preview) of a letter that isn't in
    /// a mailbox yet.
    pub fn letter_preview(&self, title: &str, body: &str) -> String {
        preview(&self.titles, title, body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_reader_gets_two_lines() {
        for (body, lines) in [
            ("", ""),
            (" \n\n a", "a"),
            ("a\nb\nc", "a\nb"),
            ("\r\na\r\nb\r\nc", "a\r\nb"),
            ("a\n\nc", "a\n"),
            ("a\n", "a\n"),
            ("é", "é"),
        ] {
            assert_eq!(title_lines(body), lines, "{body:?}");
        }
        let long = "é".repeat(LONGEST_LINE);
        assert_eq!(title_lines(&format!("a{long}\nb")).len(), LONGEST_LINE - 1);
        assert_eq!(title_lines(&format!("a\n{long}")), "a");
    }

    #[test]
    fn a_preview_has_whole_lines_and_a_bounded_length() {
        for (body, lines) in [("", ""), (" \n\n a\n\nb\n", "a\n\nb\n"), ("é", "é")] {
            assert_eq!(preview_lines(body), lines, "{body:?}");
        }
        let line = "é".repeat(PREVIEW_BYTES);
        assert_eq!(
            preview_lines(&format!("a\n{line}\nb")),
            format!("a\n{line}")
        );
        let long = "é".repeat(LONGEST_LINE);
        assert_eq!(preview_lines(&format!("a\nb\n{long}")), "a\nb");
        assert_eq!(preview_lines(&format!("a{long}")).len(), LONGEST_LINE - 1);
        assert!(preview_lines(&"a\n".repeat(LONGEST_LINE)).len() <= PREVIEW_BYTES + 1);
    }

    /// Takes away asterisks.
    struct Plain;

    impl TitleReader for Plain {
        fn title(&self, start: &str) -> String {
            start.replace('*', "")
        }
        fn preview(&self, start: &str) -> String {
            start.replace('*', "").replace('\n', " ")
        }
    }

    #[test]
    fn only_a_letter_without_a_title_has_a_preview() {
        let reader: Reader = Some(Arc::new(Plain));
        assert_eq!(preview(&reader, "", "*a*\nb"), "a b");
        assert_eq!(preview(&reader, "Title", "*a*\nb"), "");
        assert_eq!(preview(&None, "", "a"), "");
    }

    #[test]
    fn only_titles_that_may_have_marks_are_read_again() {
        let reader: Reader = Some(Arc::new(Plain));
        let shown = |title, body| shown_title(&reader, title, body);
        assert_eq!(shown("Plain", "*Other*"), "Plain");
        assert_eq!(shown("*a*", "*a*"), "a");
        assert_eq!(shown("a*", "*"), "a*");
        assert_eq!(shown_title(&None, "*a*", "*a*"), "*a*");
    }
}
