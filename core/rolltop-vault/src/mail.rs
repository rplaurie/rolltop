//! Letters and contacts. They are records like notes and folders, so they sync by the same
//! rules, except that two versions never conflict.
//!
//! # Letters
//!
//! A letter is in the Inbox or in Sent. Its text can't be changed: nothing here does, and
//! [`Vault`]'s methods for notes don't find letters.
//!
//! - **Read** only goes from no to yes, by [`Vault::mark_letter_read`]. When two versions
//!   meet, the letter is read if it is in either.
//! - **Deleting** removes a letter from all of the user's own Macs, and from nobody else's.
//!   It wins against a change that another Mac made without knowing of it. That can only be
//!   that the letter was read.
//! - **One letter is one record.** Each of the user's Macs receives its own copy. The record's
//!   id is computed from the letter with the vault key, so all of them make the same record.
//!   A copy that arrives after the letter was deleted doesn't bring it back.
//!
//! # Contacts
//!
//! There is one contact for each account that the user has written to or got a letter from.
//! Its id is computed from the account id with the vault key. [`Vault::change_key`] therefore
//! gives contacts new ids.
//!
//! - **The key** is the account key that the user trusts. All of the
//!   user's Macs go by it, so only the first one takes the server's word for it. If the user
//!   accepts another key, the contact counts that. Where two versions meet, the higher count wins, and otherwise the
//!   one on the server.
//! - **The name** is what the user typed to find the person, if they did: together with the
//!   address it led to this account. So did the name and address in a letter, once
//!   `rolltop-letters` has checked them. Until then it is what the first letter said.
//! - **The address** is the one that led to the account with that name. One that the user typed
//!   takes the place of one from a letter, and never the other way round. It is missing until
//!   there is either.
//! - **The first letter** is the one that made the contact, if the user hadn't written to them
//!   before. If another Mac made the contact without one, the user had.

use std::collections::HashMap;
use std::time::SystemTime;

use rolltop_crypto::{RecordKey, derive_record_id};
use rolltop_wire::Name;
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::PublicKey;
use rusqlite::{OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::history::History;
use crate::sync::{self, Marker};
use crate::{
    Millis, Payload, RecordKind, Result, Vault, VaultError, decrypt_payload, seal_payload, write_in,
};

/// Where a letter is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mailbox {
    Inbox,
    Sent,
}

/// A letter without its text: what a list shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LetterEntry {
    pub id: Uuid,
    pub mailbox: Mailbox,
    /// Whom it is from or to. The name in it never changes, although the contact's may.
    pub account: AccountId,
    pub name: String,
    pub title: String,
    /// How the text starts, short and without marks, if the letter has no title. Empty if it
    /// has one, or if the vault was opened without a [`TitleReader`](crate::TitleReader).
    pub preview: String,
    /// When the server took it. For a received letter that is the server's word.
    pub date: SystemTime,
    /// Always true in Sent.
    pub is_read: bool,
    /// The sender had already taken the Mac that sent it off their account. It may have been
    /// sent before that, or by whoever has that Mac now.
    pub from_removed_device: bool,
}

/// A letter with its Markdown text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Letter {
    pub entry: LetterEntry,
    pub body: String,
}

/// Someone the user has written to or got a letter from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Contact {
    pub id: Uuid,
    pub account: AccountId,
    pub name: String,
    /// Whether this name and their address lead to the account. Otherwise it is only what a
    /// letter says.
    pub is_name_confirmed: bool,
    /// The address that leads to the account with the name, as the user or the person typed it.
    pub address: Option<String>,
    /// Whether that is from a letter, and not from the user.
    pub is_address_from_letter: bool,
    /// The letter in the Inbox that made them a contact. `None` if the user wrote to them first,
    /// and for contacts from before this was kept. The letter may have been deleted.
    pub first_letter: Option<Uuid>,
    /// The account key that the user trusts.
    pub key: PublicKey,
}

/// A letter to save with [`Vault::commit`].
pub struct NewLetter {
    pub mailbox: Mailbox,
    pub account: AccountId,
    pub name: String,
    pub title: String,
    pub body: String,
    pub date: SystemTime,
    pub from_removed_device: bool,
    /// What makes it this letter and no other: everything the sender encrypted, with a random
    /// id in it. The same on each of the user's Macs.
    pub source: Vec<u8>,
}

/// A contact to add or bring up to date with [`Vault::commit`].
pub struct NewContact {
    pub account: AccountId,
    pub name: String,
    pub is_name_confirmed: bool,
    /// Only used if the contact has none yet, or if the user typed this one and not that.
    pub address: Option<String>,
    pub is_address_from_letter: bool,
    /// Only used if the contact is new.
    pub key: PublicKey,
}

/// The part of a payload that only letters have.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct LetterPart {
    mailbox: Mailbox,
    account: AccountId,
    name: String,
    #[serde(default)]
    is_read: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    from_removed_device: bool,
}

/// The part of a payload that only contacts have. The name is the payload's title.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ContactPart {
    account: AccountId,
    is_name_confirmed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    address: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    is_address_from_letter: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    first_letter: Option<Uuid>,
    key: PublicKey,
    /// How often the user has accepted another key.
    #[serde(default)]
    key_changes: u32,
}

/// What is in memory of letters and contacts.
#[derive(Default)]
pub(crate) struct Mail {
    letters: HashMap<Uuid, (LetterEntry, u64)>,
    contacts: HashMap<Uuid, (Contact, u64)>,
}

/// A record that was stored, for [`Vault::show`].
type Stored = (Uuid, Payload, u64);

/// Both versions have the same text, because the id depends on it.
pub(crate) fn merge_letters(ours: &Payload, theirs: &Payload) -> Payload {
    let mut merged = theirs.clone();
    if let (Some(merged), Some(ours)) = (&mut merged.letter, &ours.letter) {
        merged.is_read |= ours.is_read;
        merged.from_removed_device |= ours.from_removed_device;
    }
    merged
}

pub(crate) fn merge_contacts(ours: &Payload, theirs: &Payload) -> Payload {
    let mut merged = theirs.clone();
    if let (Some(merged_part), Some(ours_part)) = (&mut merged.contact, &ours.contact) {
        if ours_part.is_name_confirmed && !merged_part.is_name_confirmed {
            merged_part.is_name_confirmed = true;
            merged.title.clone_from(&ours.title);
        }
        if is_better_address(
            (&ours_part.address, ours_part.is_address_from_letter),
            (&merged_part.address, merged_part.is_address_from_letter),
        ) {
            merged_part.address.clone_from(&ours_part.address);
            merged_part.is_address_from_letter = ours_part.is_address_from_letter;
        }
        if ours_part.first_letter.is_none() {
            merged_part.first_letter = None;
        }
        if ours_part.key_changes > merged_part.key_changes {
            merged_part.key_changes = ours_part.key_changes;
            merged_part.key = ours_part.key.clone();
        }
    }
    merged
}

fn payload(kind: RecordKind, title: String, body: String, date: Option<SystemTime>) -> Payload {
    Payload {
        kind,
        parent_id: None,
        title,
        body,
        created_at: date.map(Into::into),
        edited_at: None,
        conflict_of: None,
        letter: None,
        contact: None,
        answers: None,
        history: History::default(),
    }
}

fn uuid(bytes: [u8; 16]) -> Uuid {
    uuid::Builder::from_custom_bytes(bytes).into_uuid()
}

fn contact_id(key: &RecordKey, account: &AccountId) -> Uuid {
    uuid(derive_record_id(key, &[b"contact", account.as_bytes()]))
}

/// Whether an address takes the place of `old`. Each comes with whether it is from a letter.
fn is_better_address(new: (&Option<String>, bool), old: (&Option<String>, bool)) -> bool {
    match (new, old) {
        ((None, _), _) => false,
        (_, (None, _)) => true,
        ((_, is_from_letter), (_, was_from_letter)) => was_from_letter && !is_from_letter,
    }
}

/// Whether two names are the same by the rules for accounts, as "Ada" and "ada" are.
fn is_same_name(a: &str, b: &str) -> bool {
    matches!((Name::new(a), Name::new(b)), (Ok(a), Ok(b)) if a.as_str() == b.as_str())
}

impl NewLetter {
    pub(crate) fn id(&self, key: &RecordKey) -> Uuid {
        let mailbox: &[u8] = match self.mailbox {
            Mailbox::Inbox => b"received letter",
            Mailbox::Sent => b"sent letter",
        };
        uuid(derive_record_id(
            key,
            &[mailbox, self.account.as_bytes(), &self.source],
        ))
    }

    /// Returns `None` if the vault has the letter, or had it.
    pub(crate) fn store(self, tx: &Transaction<'_>, key: &RecordKey) -> Result<Option<Stored>> {
        let id = self.id(key);
        if sync::own_version(tx, id)?.is_some() {
            return Ok(None);
        }
        let mut payload = Payload {
            letter: Some(LetterPart {
                mailbox: self.mailbox,
                account: self.account,
                name: self.name,
                is_read: self.mailbox == Mailbox::Sent,
                from_removed_device: self.from_removed_device,
            }),
            ..payload(RecordKind::Letter, self.title, self.body, Some(self.date))
        };
        let version = write_in(tx, key, id, None, &mut payload)?;
        Ok(Some((id, payload, version)))
    }
}

impl Mail {
    /// How many letters and contacts there are.
    pub fn len(&self) -> usize {
        self.letters.len() + self.contacts.len()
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
        if let Some(letter) = &payload.letter {
            let date = payload.created_at.unwrap_or(Millis(0));
            let entry = LetterEntry {
                id,
                mailbox: letter.mailbox,
                account: letter.account.clone(),
                name: letter.name.clone(),
                title,
                preview,
                date: date.into(),
                is_read: letter.is_read,
                from_removed_device: letter.from_removed_device,
            };
            self.letters.insert(id, (entry, version));
        }
        if let Some(contact) = &payload.contact {
            let contact = Contact {
                id,
                account: contact.account.clone(),
                name: payload.title.clone(),
                is_name_confirmed: contact.is_name_confirmed,
                address: contact.address.clone(),
                is_address_from_letter: contact.is_address_from_letter,
                first_letter: contact.first_letter,
                key: contact.key.clone(),
            };
            self.contacts.insert(id, (contact, version));
        }
    }

    pub fn hide(&mut self, id: Uuid) {
        self.letters.remove(&id);
        self.contacts.remove(&id);
    }

    pub fn kind(&self, id: Uuid) -> Option<RecordKind> {
        if self.letters.contains_key(&id) {
            Some(RecordKind::Letter)
        } else {
            (self.contacts.contains_key(&id)).then_some(RecordKind::Contact)
        }
    }

    pub fn mailbox(&self, id: Uuid) -> Option<Mailbox> {
        self.letters.get(&id).map(|(letter, _)| letter.mailbox)
    }

    /// The date of a letter.
    pub fn date(&self, id: Uuid) -> Option<Millis> {
        self.letters.get(&id).map(|(letter, _)| letter.date.into())
    }

    pub fn version(&self, id: Uuid) -> Option<u64> {
        let letter = self.letters.get(&id).map(|(_, version)| *version);
        letter.or_else(|| self.contacts.get(&id).map(|(_, version)| *version))
    }

    pub fn rename_contacts(&mut self, new_ids: &[(Uuid, Uuid)]) {
        for (old, new) in new_ids {
            if let Some((mut contact, version)) = self.contacts.remove(old) {
                contact.id = *new;
                self.contacts.insert(*new, (contact, version));
            }
        }
    }

    /// `received` is the letter from them that comes with it, if one does. Returns `None` if
    /// nothing changed.
    pub fn store_contact(
        &self,
        tx: &Transaction<'_>,
        key: &RecordKey,
        new: NewContact,
        received: Option<Uuid>,
    ) -> Result<Option<Stored>> {
        let id = contact_id(key, &new.account);
        // Not from memory, where a damaged contact isn't. This replaces it.
        let previous: Option<i64> = tx
            .query_row(
                "SELECT version FROM records WHERE id = ?1",
                params![id.as_bytes()],
                |row| row.get(0),
            )
            .optional()?;
        let known = self.contacts.get(&id);
        let mut payload = match known {
            None => {
                let part = ContactPart {
                    account: new.account,
                    is_name_confirmed: new.is_name_confirmed,
                    address: new.address,
                    is_address_from_letter: new.is_address_from_letter,
                    // A damaged contact doesn't say who wrote first.
                    first_letter: received.filter(|_| previous.is_none()),
                    key: new.key,
                    key_changes: 0,
                };
                Payload {
                    contact: Some(part),
                    ..payload(RecordKind::Contact, new.name, String::new(), None)
                }
            }
            Some((contact, _)) => {
                // A letter spells its writer's name as they do, which the user may not have.
                let is_better_name = if contact.is_name_confirmed {
                    !new.is_name_confirmed
                        && is_same_name(&contact.name, &new.name)
                        && contact.name != new.name
                } else {
                    new.is_name_confirmed
                };
                let is_better_address = is_better_address(
                    (&new.address, new.is_address_from_letter),
                    (&contact.address, contact.is_address_from_letter),
                );
                if !is_better_name && !is_better_address {
                    return Ok(None);
                }
                let mut payload = stored_contact(tx, key, id)?;
                if is_better_name {
                    payload.title = new.name;
                }
                if let Some(part) = &mut payload.contact {
                    part.is_name_confirmed |= is_better_name;
                    if is_better_address {
                        part.address = new.address;
                        part.is_address_from_letter = new.is_address_from_letter;
                    }
                }
                payload
            }
        };
        let previous = previous.and_then(|version| version.try_into().ok());
        let version = write_in(tx, key, id, previous, &mut payload)?;
        Ok(Some((id, payload, version)))
    }
}

fn stored_contact(tx: &Transaction<'_>, key: &RecordKey, id: Uuid) -> Result<Payload> {
    let (kind, version, sealed): (String, i64, Vec<u8>) = tx.query_row(
        "SELECT kind, version, ciphertext FROM records WHERE id = ?1",
        params![id.as_bytes()],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )?;
    let opened = decrypt_payload(key, id, &kind, version, &sealed);
    Ok(opened.map_err(|_| VaultError::Tampered(id))?.0)
}

/// Gives every contact the id that `key` makes for it. They are sealed with `key` already.
/// Returns the old and the new ids.
pub(crate) fn reseal_contacts(tx: &Transaction<'_>, key: &RecordKey) -> Result<Vec<(Uuid, Uuid)>> {
    let rows: Vec<([u8; 16], i64, Vec<u8>)> = tx
        .prepare("SELECT id, version, ciphertext FROM records WHERE kind = 'contact'")?
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
        .collect::<rusqlite::Result<_>>()?;
    let mut new_ids = Vec::new();
    for (id, version, sealed) in rows {
        let id = Uuid::from_bytes(id);
        // A damaged one stays as it is.
        let Ok((payload, version)) = decrypt_payload(key, id, "contact", version, &sealed) else {
            continue;
        };
        let Some(part) = &payload.contact else {
            continue;
        };
        let new_id = contact_id(key, &part.account);
        tx.execute(
            "UPDATE OR REPLACE records SET id = ?2, ciphertext = ?3 WHERE id = ?1",
            params![
                id.as_bytes(),
                new_id.as_bytes(),
                seal_payload(key, new_id, version, &payload)
            ],
        )?;
        new_ids.push((id, new_id));
    }
    Ok(new_ids)
}

impl Vault {
    /// The letters in a mailbox, newest first.
    pub fn letters(&self, mailbox: Mailbox) -> Vec<LetterEntry> {
        let letters = self.mail.letters.values().map(|(letter, _)| letter);
        let mut letters: Vec<_> = letters.filter(|l| l.mailbox == mailbox).cloned().collect();
        letters.sort_by(|a, b| b.date.cmp(&a.date).then(a.id.cmp(&b.id)));
        letters
    }

    /// How many letters in the Inbox haven't been read.
    pub fn unread_letters(&self) -> usize {
        let letters = self.mail.letters.values();
        letters.filter(|(letter, _)| !letter.is_read).count()
    }

    pub fn letter_entry(&self, id: Uuid) -> Result<LetterEntry> {
        match self.mail.letters.get(&id) {
            Some((letter, _)) => Ok(letter.clone()),
            None if self.unreadable.contains(&id) => Err(VaultError::Tampered(id)),
            None => Err(VaultError::NotFound(id)),
        }
    }

    /// Reads a letter with its text. This doesn't mark it as read.
    pub fn letter(&mut self, id: Uuid) -> Result<Letter> {
        let entry = self.letter_entry(id)?;
        let body = self.read_payload(id)?.body;
        Ok(Letter { entry, body })
    }

    /// Marks a letter as read, for good.
    pub fn mark_letter_read(&mut self, id: Uuid) -> Result<()> {
        if self.letter_entry(id)?.is_read {
            return Ok(());
        }
        let mut payload = self.read_payload(id)?;
        if let Some(letter) = &mut payload.letter {
            letter.is_read = true;
        }
        self.write(id, payload)?;
        Ok(())
    }

    /// Deletes a letter from the Inbox or from Sent, on all of the user's Macs. The other
    /// person keeps theirs, and isn't told.
    pub fn delete_letter(&mut self, id: Uuid) -> Result<()> {
        let date = self.letter_entry(id)?.date;
        let version = self.mail.version(id).ok_or(VaultError::NotFound(id))?;
        let marker = Marker::new(RecordKind::Letter, None, Some(date.into()));
        let tx = self.conn.transaction()?;
        sync::before_delete(&tx, &self.key, id, version, marker)?;
        tx.execute("DELETE FROM records WHERE id = ?1", params![id.as_bytes()])?;
        tx.commit()?;
        self.hide(id);
        Ok(())
    }

    /// Everyone the user has written to or got a letter from, by name.
    pub fn contacts(&self) -> Vec<Contact> {
        let contacts = self.mail.contacts.values();
        let mut contacts: Vec<_> = contacts.map(|(contact, _)| contact.clone()).collect();
        contacts.sort_by_cached_key(|contact| (contact.name.to_lowercase(), contact.id));
        contacts
    }

    pub fn contact(&self, id: Uuid) -> Result<Contact> {
        match self.mail.contacts.get(&id) {
            Some((contact, _)) => Ok(contact.clone()),
            None if self.unreadable.contains(&id) => Err(VaultError::Tampered(id)),
            None => Err(VaultError::NotFound(id)),
        }
    }

    pub fn contact_of(&self, account: &AccountId) -> Option<Contact> {
        self.contact(contact_id(&self.key, account)).ok()
    }

    /// Trusts another account key for a contact, on all of the user's Macs. Only after the
    /// user has agreed.
    pub fn change_contact_key(&mut self, id: Uuid, key: &PublicKey) -> Result<()> {
        if self.contact(id)?.key == *key {
            return Ok(());
        }
        let mut payload = self.read_payload(id)?;
        if let Some(contact) = &mut payload.contact {
            contact.key = key.clone();
            contact.key_changes = contact.key_changes.saturating_add(1);
        }
        self.write(id, payload)?;
        Ok(())
    }
}
