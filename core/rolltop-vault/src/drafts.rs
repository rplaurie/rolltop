//! Letters that the user hasn't sent yet. A draft is a record like a note, and syncs by the same
//! rules, so no text is lost when two Macs edit it. It is in no folder, can be without a title,
//! and [`Vault`]'s methods for notes don't find it.
//!
//! - **The server can't tell a draft from a note,** because the kind is only in the ciphertext.
//! - **Moving a draft to the desk** makes a note of the record, with [`Vault::move_draft`]. If
//!   another Mac has edited the draft meanwhile, the note stays, and what doesn't fit into it is
//!   still a draft. The only way back is that the note is deleted: then the edit on the other
//!   Mac brings back the draft.
//! - **A reply** remembers the letter it answers, and who wrote that, in case the letter is
//!   deleted before the draft is sent.
//! - **An older version of the app** doesn't know this kind. It keeps a draft from the server
//!   as it is and shows nothing of it, until an update can read it or until it has become a
//!   note. So the marker of a deleted draft says that a note was deleted: that one it can read,
//!   and then forgets the draft.

use std::cmp::Reverse;
use std::collections::HashMap;
use std::time::SystemTime;

use rolltop_wire::account::AccountId;
use rusqlite::params;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::sync::{self, Marker};
use crate::{Kind, Millis, Note, Payload, RecordKind, Result, Vault, VaultError, check_size};

/// The letter that a draft answers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Answer {
    /// It may be deleted by now.
    pub letter: Uuid,
    /// Who wrote it.
    pub account: AccountId,
    /// The name on it.
    pub name: String,
}

/// A draft without its text: what a list shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftEntry {
    pub id: Uuid,
    /// Can be empty.
    pub title: String,
    /// As in [`LetterEntry`](crate::mail::LetterEntry::preview).
    pub preview: String,
    pub created_at: Option<SystemTime>,
    pub edited_at: Option<SystemTime>,
    pub answers: Option<Answer>,
    /// For a conflict copy: the draft it is a copy of, which may be gone or a note by now.
    pub conflict_of: Option<Uuid>,
}

/// A draft with its Markdown text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Draft {
    pub entry: DraftEntry,
    pub body: String,
}

/// What [`Vault::save_draft`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SavedDraft {
    /// Its id is another one if the text needed a new draft.
    pub draft: Draft,
    /// The draft that keeps the text a sync had put into this one meanwhile.
    pub conflict_copy: Option<Uuid>,
}

/// What is in memory of drafts, with the version of each.
#[derive(Default)]
pub(crate) struct Drafts(HashMap<Uuid, (DraftEntry, u64)>);

impl Drafts {
    pub fn len(&self) -> usize {
        self.0.len()
    }

    /// `title` is [`Payload::shown_title`], and `preview` is [`Payload::preview`].
    pub fn show(
        &mut self,
        id: Uuid,
        payload: &Payload,
        title: String,
        preview: String,
        version: u64,
    ) {
        let entry = DraftEntry {
            id,
            title,
            preview,
            created_at: payload.created_at.map(Into::into),
            edited_at: payload.edited_at.map(Into::into),
            answers: payload.answers.clone(),
            conflict_of: payload.conflict_of,
        };
        self.0.insert(id, (entry, version));
    }

    pub fn hide(&mut self, id: Uuid) {
        self.0.remove(&id);
    }

    pub fn contains(&self, id: Uuid) -> bool {
        self.0.contains_key(&id)
    }

    pub fn version(&self, id: Uuid) -> Option<u64> {
        self.0.get(&id).map(|(_, version)| *version)
    }

    pub fn edited_at(&self, id: Uuid) -> Option<Millis> {
        let (entry, _) = self.0.get(&id)?;
        entry.edited_at.map(Into::into)
    }
}

impl Payload {
    fn draft(title: &str, body: &str, answers: Option<&Answer>) -> Self {
        Self {
            kind: RecordKind::Draft,
            body: body.to_owned(),
            answers: answers.cloned(),
            ..Self::new(Kind::Note, None, title)
        }
    }
}

impl Vault {
    /// All drafts, with the last edited first.
    pub fn drafts(&self) -> Vec<DraftEntry> {
        let mut drafts: Vec<_> = (self.drafts.0.values())
            .map(|(entry, _)| entry.clone())
            .collect();
        drafts.sort_by_key(|entry| (Reverse(entry.edited_at), entry.id));
        drafts
    }

    pub fn draft_entry(&self, id: Uuid) -> Result<DraftEntry> {
        match self.drafts.0.get(&id) {
            Some((entry, _)) => Ok(entry.clone()),
            None if self.unreadable.contains(&id) => Err(VaultError::Tampered(id)),
            None => Err(VaultError::NotFound(id)),
        }
    }

    /// Reads a draft with its text.
    pub fn draft(&mut self, id: Uuid) -> Result<Draft> {
        let entry = self.draft_entry(id)?;
        let body = self.read_payload(id)?.body;
        Ok(Draft { entry, body })
    }

    /// What a draft that answers this letter has to remember.
    pub fn answer_to(&self, letter: Uuid) -> Result<Answer> {
        let entry = self.letter_entry(letter)?;
        Ok(Answer {
            letter,
            account: entry.account,
            name: entry.name,
        })
    }

    /// Saves what the user typed into a letter. `id` is the draft that has it, or `None` for a
    /// new one, and `loaded_body` what the draft's text was when the editor last loaded or saved
    /// it. As with [`Vault::save_note`], nothing is lost if a sync changed the draft since:
    ///
    /// - Another Mac's text came in: the typed text keeps the draft, and the other becomes a
    ///   conflict copy, which is a draft too. If nothing was typed, the other text stays, and is
    ///   returned.
    /// - The draft was deleted: it comes back with the typed text.
    /// - The draft has become a note: the note stays as it is, and the typed text gets a new
    ///   draft. The same if the draft is damaged.
    ///
    /// `answers` is only used where this makes a draft.
    pub fn save_draft(
        &mut self,
        id: Option<Uuid>,
        loaded_body: &str,
        title: &str,
        body: &str,
        answers: Option<&Answer>,
    ) -> Result<SavedDraft> {
        check_size(title, body)?;
        let now = Some(self.now());
        let stored = match id.map(|id| (id, self.stored_payload(id))) {
            Some((id, Ok(payload))) if payload.kind == RecordKind::Draft => Some((id, payload)),
            Some((id, Err(VaultError::NotFound(_)))) if body == loaded_body => {
                return Err(VaultError::NotFound(id));
            }
            Some((_, Err(error @ VaultError::Storage(_)))) => return Err(error),
            _ => None,
        };
        let Some((id, stored)) = stored else {
            let deleted = match id {
                Some(id) => self.deleted_note(id)?.map(|created_at| (id, created_at)),
                None => None,
            };
            let (id, created_at) = match deleted {
                Some((id, created_at)) => (id, created_at.or(now)),
                None => ((self.new_id)(), now),
            };
            let payload = Payload {
                created_at,
                edited_at: now,
                ..Payload::draft(title, body, answers)
            };
            return self.stored_draft(id, payload, None);
        };
        let mut conflict_copy = None;
        if stored.body != loaded_body && stored.body != body {
            if body == loaded_body {
                let draft = self.draft(id)?;
                return Ok(SavedDraft {
                    draft,
                    conflict_copy,
                });
            }
            conflict_copy = self.keep_conflict_copy(id)?;
        }
        let is_same = stored.title == title && stored.body == body;
        let payload = Payload {
            title: title.to_owned(),
            body: body.to_owned(),
            edited_at: if is_same { stored.edited_at } else { now },
            ..stored
        };
        self.stored_draft(id, payload, conflict_copy)
    }

    fn stored_draft(
        &mut self,
        id: Uuid,
        payload: Payload,
        conflict_copy: Option<Uuid>,
    ) -> Result<SavedDraft> {
        let body = payload.body.clone();
        self.write(id, payload)?;
        let entry = self.draft_entry(id)?;
        Ok(SavedDraft {
            draft: Draft { entry, body },
            conflict_copy,
        })
    }

    /// Makes a note of a draft, in `parent_id` or at the top level if `None`. The caller gives
    /// the note a title if the draft has none: `title` and `body` are the note's text, made from
    /// `loaded_body`.
    ///
    /// Returns `None`, and changes nothing, if a sync has changed the text since. Read it again
    /// then.
    pub fn move_draft(
        &mut self,
        id: Uuid,
        parent_id: Option<Uuid>,
        loaded_body: &str,
        title: &str,
        body: &str,
    ) -> Result<Option<Note>> {
        check_size(title, body)?;
        self.draft_entry(id)?;
        self.require_folder(parent_id)?;
        let stored = self.read_payload(id)?;
        if stored.body != loaded_body {
            return Ok(None);
        }
        let is_same = stored.title == title && stored.body == body;
        let payload = Payload {
            body: body.to_owned(),
            created_at: stored.created_at,
            edited_at: if is_same {
                stored.edited_at
            } else {
                Some(self.now())
            },
            ..Payload::new(Kind::Note, parent_id, title)
        };
        self.write(id, payload)?;
        self.repair_tree();
        self.note_with_text(id, body).map(Some)
    }

    /// Makes a note of the draft `id`, which was one before, with the text from its editor.
    pub(crate) fn make_note_again(&mut self, id: Uuid, title: &str, body: &str) -> Result<Note> {
        let created_at = self.draft_entry(id)?.created_at.map(Into::into);
        let payload = Payload {
            body: body.to_owned(),
            created_at,
            edited_at: Some(self.now()),
            ..Payload::new(Kind::Note, None, title)
        };
        self.write(id, payload)?;
        self.note_with_text(id, body)
    }

    /// Deletes a draft on all of the user's Macs. With `known_body`, only if that is still its
    /// text: another Mac may have changed it. Returns whether it is gone.
    pub fn delete_draft(&mut self, id: Uuid, known_body: Option<&str>) -> Result<bool> {
        let created_at = self.draft_entry(id)?.created_at;
        if let Some(known_body) = known_body
            && self.read_payload(id)?.body != known_body
        {
            return Ok(false);
        }
        let version = self.drafts.version(id).ok_or(VaultError::NotFound(id))?;
        // Not `RecordKind::Draft`: the module documentation says why.
        let marker = Marker::new(RecordKind::Note, None, created_at.map(Into::into));
        let tx = self.conn.transaction()?;
        sync::before_delete(&tx, &self.key, id, version, marker)?;
        tx.execute("DELETE FROM records WHERE id = ?1", params![id.as_bytes()])?;
        tx.commit()?;
        self.hide(id);
        Ok(true)
    }
}
