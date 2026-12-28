//! What becomes of a note or folder that two Macs changed at the same time. The crate
//! documentation of `rolltop-sync` explains the rules.

use crate::mail::{merge_contacts, merge_letters};
use crate::{Millis, Payload, RecordKind};

/// How far ahead of this Mac's clock a date can be and still be believed.
const CLOCK_TOLERANCE_MS: u64 = 5 * 60 * 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Side {
    Ours,
    Theirs,
}

pub(crate) struct Merged {
    /// Its history isn't set yet.
    pub payload: Payload,
    /// Whose text isn't in `payload` and needs a conflict copy.
    pub needs_copy: Option<Side>,
    /// The name this Mac gave a folder, if another Mac's won.
    pub lost_name: Option<String>,
}

impl Merged {
    fn without_conflict(payload: Payload) -> Self {
        Self {
            payload,
            needs_copy: None,
            lost_name: None,
        }
    }
}

impl Payload {
    pub fn same_text(&self, other: &Self) -> bool {
        self.title == other.title && self.body == other.body
    }

    /// Whether a user would see no difference, apart from dates.
    pub fn same_contents(&self, other: &Self) -> bool {
        self.kind == other.kind
            && self.parent_id == other.parent_id
            && self.same_text(other)
            && self.letter == other.letter
            && self.contact == other.contact
    }
}

/// Merges this Mac's version with the server's. `base` is the version both were made
/// from, or `None` if that isn't known; then every difference is a conflict.
pub(crate) fn merge(
    base: Option<&Payload>,
    ours: &Payload,
    theirs: &Payload,
    now: Millis,
) -> Merged {
    if ours.kind != theirs.kind {
        // No Mac does this. Keep a note's text anyway.
        return Merged {
            payload: theirs.clone(),
            needs_copy: (ours.kind == RecordKind::Note).then_some(Side::Ours),
            lost_name: None,
        };
    }
    match ours.kind {
        RecordKind::Letter => return Merged::without_conflict(merge_letters(ours, theirs)),
        RecordKind::Contact => return Merged::without_conflict(merge_contacts(ours, theirs)),
        RecordKind::Note | RecordKind::Folder => {}
    }
    let mut payload = theirs.clone();
    payload.created_at = theirs.created_at.or(ours.created_at);
    payload.conflict_of = theirs.conflict_of.or(ours.conflict_of);
    if base.is_some_and(|base| base.parent_id == theirs.parent_id) {
        payload.parent_id = ours.parent_id;
    }

    let mut needs_copy = None;
    let mut lost_name = None;
    let text_from = if ours.same_text(theirs) || base.is_some_and(|base| base.same_text(ours)) {
        Side::Theirs
    } else if base.is_some_and(|base| base.same_text(theirs)) {
        Side::Ours
    } else if ours.kind == RecordKind::Folder {
        lost_name = Some(ours.title.clone());
        Side::Theirs
    } else if is_newer(ours, theirs, base, now) {
        needs_copy = Some(Side::Theirs);
        Side::Ours
    } else {
        needs_copy = Some(Side::Ours);
        Side::Theirs
    };
    if text_from == Side::Ours {
        payload.title.clone_from(&ours.title);
        payload.body.clone_from(&ours.body);
        payload.edited_at = ours.edited_at;
    }
    Merged {
        payload,
        needs_copy,
        lost_name,
    }
}

/// Whether our text was edited after theirs, as far as both dates can be believed.
fn is_newer(ours: &Payload, theirs: &Payload, base: Option<&Payload>, now: Millis) -> bool {
    let earliest = base.and_then(|base| base.edited_at).unwrap_or(Millis(0));
    let latest = Millis(now.0.saturating_add(CLOCK_TOLERANCE_MS));
    let believable =
        |payload: &Payload| (payload.edited_at).filter(|date| (earliest..=latest).contains(date));
    match (believable(ours), believable(theirs)) {
        (Some(ours), Some(theirs)) => ours > theirs,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use uuid::Uuid;

    use super::*;
    use crate::Kind;

    const NOW: u64 = 1_800_000_000_000;

    fn note(title: &str, folder: u128, edited_at: u64) -> Payload {
        Payload {
            parent_id: Some(Uuid::from_u128(folder)),
            body: format!("# {title}"),
            edited_at: Some(Millis(edited_at)),
            ..Payload::new(Kind::Note, None, title)
        }
    }

    fn merged(base: Option<&Payload>, ours: &Payload, theirs: &Payload) -> Merged {
        merge(base, ours, theirs, Millis(NOW))
    }

    #[test]
    fn changes_to_different_things_are_both_kept() {
        let base = note("a", 1, 10);
        let (moved, edited) = (note("a", 2, 10), note("b", 1, 20));
        for (ours, theirs) in [(&moved, &edited), (&edited, &moved)] {
            let merged = merged(Some(&base), ours, theirs);
            assert!(merged.payload.same_contents(&note("b", 2, 20)));
            assert_eq!(merged.payload.edited_at, Some(Millis(20)));
            assert_eq!(merged.needs_copy, None);
        }
    }

    #[test]
    fn the_newer_text_wins_if_both_dates_are_believable() {
        let base = note("base", 1, 1000);
        let ahead = NOW + CLOCK_TOLERANCE_MS;
        for (ours, theirs, winner) in [
            (2000, 3000, Side::Theirs),
            (3000, 2000, Side::Ours),
            (2000, 2000, Side::Theirs),
            (ahead, 2000, Side::Ours),
            // A date that can't be right: the server's version stays.
            (ahead + 1, 2000, Side::Theirs),
            (2000, ahead + 1, Side::Theirs),
            (2000, 999, Side::Theirs),
            (999, 500, Side::Theirs),
        ] {
            let (ours, theirs) = (note("ours", 1, ours), note("theirs", 1, theirs));
            let merged = merged(Some(&base), &ours, &theirs);
            let (kept, copied) = match winner {
                Side::Ours => (&ours, Side::Theirs),
                Side::Theirs => (&theirs, Side::Ours),
            };
            assert!(merged.payload.same_contents(kept));
            assert_eq!(merged.payload.edited_at, kept.edited_at);
            assert_eq!(merged.needs_copy, Some(copied));
        }
    }

    #[test]
    fn a_new_title_against_a_new_body_is_a_conflict() {
        let base = note("a", 1, 10);
        let mut title = base.clone();
        title.title = "b".into();
        let mut body = base.clone();
        body.body = "# a\n\nmore".into();
        assert!(merged(Some(&base), &title, &body).needs_copy.is_some());
    }

    #[test]
    fn without_a_common_version_every_difference_is_a_conflict() {
        let (ours, theirs) = (note("a", 1, 10), note("b", 2, 20));
        let result = merged(None, &ours, &theirs);
        assert!(result.payload.same_contents(&theirs));
        assert_eq!(result.needs_copy, Some(Side::Ours));
        assert_eq!(merged(None, &ours, &note("a", 2, 5)).needs_copy, None);
    }

    #[test]
    fn folders_keep_the_name_and_place_the_server_has() {
        let folder = |title: &str, parent: u128| {
            Payload::new(Kind::Folder, Some(Uuid::from_u128(parent)), title)
        };
        let base = folder("a", 1);
        let result = merged(Some(&base), &folder("b", 2), &folder("c", 3));
        assert!(result.payload.same_contents(&folder("c", 3)));
        assert_eq!(result.lost_name.as_deref(), Some("b"));
        assert_eq!(result.needs_copy, None);

        let result = merged(Some(&base), &folder("b", 1), &folder("a", 3));
        assert!(result.payload.same_contents(&folder("b", 3)));
        assert_eq!(result.lost_name, None);
    }
}
