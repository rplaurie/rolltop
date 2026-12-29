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

use std::sync::Arc;

use crate::{Payload, RecordKind, Vault};

/// Finds the title in the Markdown of a note or letter. It gets only the lines that a title can
/// depend on. It is called on any thread, with the vault locked, so it must not use the vault.
pub type TitleReader = Arc<dyn Fn(&str) -> String + Send + Sync>;

/// How much of a first line the reader gets. In a line of more than 8,000 characters the app
/// takes marks for text, so it has to see that a line is that long.
const LONGEST_LINE: usize = 32 * 1024;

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

pub(crate) fn shown_title(reader: Option<&TitleReader>, title: &str, body: &str) -> String {
    let Some(reader) = reader.filter(|_| may_have_marks(title)) else {
        return title.to_owned();
    };
    let shown = reader(title_lines(body));
    // The text has no title, so it can't say what this one means.
    if shown.is_empty() {
        title.to_owned()
    } else {
        shown
    }
}

impl Payload {
    /// The names of folders and contacts were never Markdown.
    pub(crate) fn shown_title(&self, reader: Option<&TitleReader>) -> String {
        match self.kind {
            RecordKind::Note | RecordKind::Letter => shown_title(reader, &self.title, &self.body),
            RecordKind::Folder | RecordKind::Contact => self.title.clone(),
        }
    }
}

impl Vault {
    /// How to show the title that was stored with the Markdown `body`.
    pub fn shown_title(&self, title: &str, body: &str) -> String {
        shown_title(self.titles.as_ref(), title, body)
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
    fn only_titles_that_may_have_marks_are_read_again() {
        let reader: TitleReader = Arc::new(|text| text.replace('*', ""));
        let shown = |title, body| shown_title(Some(&reader), title, body);
        assert_eq!(shown("Plain", "*Other*"), "Plain");
        assert_eq!(shown("*a*", "*a*"), "a");
        assert_eq!(shown("a*", "*"), "a*");
        assert_eq!(shown_title(None, "*a*", "*a*"), "*a*");
    }
}
