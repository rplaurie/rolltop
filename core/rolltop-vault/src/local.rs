//! What stays on this Mac: private keys and sessions for letters, letters that haven't been
//! sent yet, and the words that the user taught the spelling checker.
//!
//! This is a table of its own, and [`crate::sync`] reads only `records`. So nothing here can
//! reach a server, or the user's other Macs. Each item has a name and contents. Both are
//! sealed with the vault key, because names contain contacts' account ids. The row's id is
//! computed from the name with the same key, so the file shows only how many items there are,
//! how large they are, and in which [`Area`].
//!
//! Except for the words, the vault doesn't know what the items mean: `rolltop-letters` does.
//! [`Vault::commit`] saves them together with a letter and a contact, all or nothing.
//!
//! A deleted item can leave remains in the file until SQLite reuses the space, as with
//! [`Vault::change_key`]. They are encrypted, but the vault key opens them.

use rolltop_crypto::{CryptoError, RecordKey, derive_record_id, open_record, seal_record};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::mail::{Mailbox, NewContact, NewLetter};
use crate::{Result, Vault, VaultError};

pub(crate) const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS local_items (
    id BLOB PRIMARY KEY NOT NULL CHECK (length(id) = 16),
    area INTEGER NOT NULL,
    ciphertext BLOB NOT NULL
) WITHOUT ROWID;";

/// The version that items are sealed as. No record has it, so neither opens as the other.
const SEALED_AS: u64 = u64::MAX;

/// Contents of an item. Wiped from memory when dropped.
pub type Secret = Zeroizing<Vec<u8>>;

/// Groups items, so that one group can be listed without decrypting the others.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Area {
    /// Keys and sessions.
    Sessions = 0,
    /// What else has to be remembered about them.
    Notes = 1,
    /// Letters to send.
    Outbox = 2,
    /// The same letters, encrypted for their recipients.
    Envelopes = 3,
    /// Words that aren't misspelled. Each is the name of an item without contents.
    Words = 4,
}

/// Sets an item, or deletes it if `contents` is `None`.
pub struct Change {
    pub area: Area,
    pub name: String,
    pub contents: Option<Secret>,
}

/// What [`Vault::commit`] saves.
#[derive(Default)]
pub struct Commit {
    /// At most one for each item.
    pub items: Vec<Change>,
    pub letter: Option<NewLetter>,
    pub contact: Option<NewContact>,
}

/// What [`Vault::commit`] did.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Committed {
    /// The new letter. `None` if there was none, or if the vault has it already or had it
    /// before the user deleted it.
    pub letter: Option<Uuid>,
    /// The contact, if it is new or looks different.
    pub contact: Option<Uuid>,
}

fn id_of(key: &RecordKey, area: Area, name: &str) -> [u8; 16] {
    derive_record_id(key, &[b"local item", &[area as u8], name.as_bytes()])
}

/// The plaintext is the length of the name (4 bytes, big-endian), the name and the contents.
fn seal(key: &RecordKey, id: &[u8; 16], name: &str, contents: &[u8]) -> Vec<u8> {
    let len = u32::try_from(name.len()).expect("names are short");
    let mut plain = Zeroizing::new(Vec::with_capacity(4 + name.len() + contents.len()));
    plain.extend(len.to_be_bytes());
    plain.extend(name.as_bytes());
    plain.extend(contents);
    seal_record(key, id, SEALED_AS, &plain)
}

fn open(key: &RecordKey, id: &[u8; 16], sealed: &[u8]) -> Result<(String, Secret), CryptoError> {
    let plain = Zeroizing::new(open_record(key, id, SEALED_AS, sealed)?);
    let parts = plain.split_first_chunk::<4>().and_then(|(len, rest)| {
        rest.split_at_checked(usize::try_from(u32::from_be_bytes(*len)).ok()?)
    });
    let (name, contents) = parts.ok_or(CryptoError::Malformed)?;
    let name = String::from_utf8(name.to_vec()).map_err(|_| CryptoError::Malformed)?;
    Ok((name, Zeroizing::new(contents.to_vec())))
}

/// Seals every item again with `new_key`. One that `old_key` doesn't open is of no use to
/// anyone and stays as it is.
pub(crate) fn reseal(tx: &Transaction<'_>, old_key: &RecordKey, new_key: &RecordKey) -> Result<()> {
    let rows: Vec<([u8; 16], u8)> = tx
        .prepare("SELECT id, area FROM local_items")?
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (id, area) in rows {
        let sealed: Vec<u8> = tx
            .prepare_cached("SELECT ciphertext FROM local_items WHERE id = ?1")?
            .query_row(params![id], |row| row.get(0))?;
        let Ok((name, contents)) = open(old_key, &id, &sealed) else {
            continue;
        };
        // An area of a newer app moves along too.
        let new_id = derive_record_id(new_key, &[b"local item", &[area], name.as_bytes()]);
        tx.prepare_cached("DELETE FROM local_items WHERE id = ?1")?
            .execute(params![id])?;
        tx.prepare_cached("INSERT INTO local_items (id, area, ciphertext) VALUES (?1, ?2, ?3)")?
            .execute(params![
                new_id,
                area,
                seal(new_key, &new_id, &name, &contents)
            ])?;
    }
    Ok(())
}

fn load(conn: &Connection, key: &RecordKey, area: Area, name: &str) -> Result<Option<Secret>> {
    let id = id_of(key, area, name);
    let sealed: Option<Vec<u8>> = conn
        .prepare_cached("SELECT ciphertext FROM local_items WHERE id = ?1")?
        .query_row(params![id], |row| row.get(0))
        .optional()?;
    let Some(sealed) = sealed else {
        return Ok(None);
    };
    match open(key, &id, &sealed) {
        Ok((stored, contents)) if stored == name => Ok(Some(contents)),
        _ => Err(VaultError::Tampered(Uuid::from_bytes(id))),
    }
}

impl Vault {
    /// The contents of an item, or `None` if there is no such item. Fails with
    /// [`VaultError::Tampered`] if it is damaged.
    pub fn local_item(&self, area: Area, name: &str) -> Result<Option<Secret>> {
        load(&self.conn, &self.key, area, name)
    }

    /// All items of an area with a name that starts with `prefix`, by name. Leaves out damaged
    /// ones.
    pub fn local_items(&self, area: Area, prefix: &str) -> Result<Vec<(String, Secret)>> {
        let mut query = self
            .conn
            .prepare_cached("SELECT id, ciphertext FROM local_items WHERE area = ?1")?;
        let mut rows = query.query(params![area as u8])?;
        let mut items = Vec::new();
        while let Some(row) = rows.next()? {
            let sealed: Vec<u8> = row.get(1)?;
            let item = open(&self.key, &row.get(0)?, &sealed).ok();
            items.extend(item.filter(|(name, _)| name.starts_with(prefix)));
        }
        items.sort_by(|a, b| a.0.cmp(&b.0));
        Ok(items)
    }

    /// How many items an area has, with those that [`local_items`](Self::local_items) leaves out.
    pub fn count_local_items(&self, area: Area) -> Result<usize> {
        let mut query = self
            .conn
            .prepare_cached("SELECT count(*) FROM local_items WHERE area = ?1")?;
        let count: u32 = query.query_row(params![area as u8], |row| row.get(0))?;
        Ok(count as usize)
    }

    /// The words that the user taught the spelling checker, sorted.
    pub fn learned_words(&self) -> Result<Vec<String>> {
        let items = self.local_items(Area::Words, "")?;
        Ok(items.into_iter().map(|(word, _)| word).collect())
    }

    /// Adds a word to those, or takes it away.
    pub fn set_word_learned(&mut self, word: &str, is_learned: bool) -> Result<()> {
        self.commit(Commit {
            items: vec![Change {
                area: Area::Words,
                name: word.to_owned(),
                contents: is_learned.then(Secret::default),
            }],
            ..Commit::default()
        })?;
        Ok(())
    }

    /// Saves all of it or nothing, for good: once this returns `Ok`, it survives a power cut.
    ///
    /// A letter that the vault already has isn't saved again, and one that the user has
    /// deleted doesn't come back. A contact is added, or brought up to date.
    pub fn commit(&mut self, commit: Commit) -> Result<Committed> {
        self.durably(|vault| vault.commit_in_transaction(commit))
    }

    fn commit_in_transaction(&mut self, commit: Commit) -> Result<Committed> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        for Change {
            area,
            name,
            contents,
        } in commit.items
        {
            let id = id_of(&self.key, area, &name);
            match contents {
                Some(contents) => tx
                    .prepare_cached(
                        "REPLACE INTO local_items (id, area, ciphertext) VALUES (?1, ?2, ?3)",
                    )?
                    .execute(params![
                        id,
                        area as u8,
                        seal(&self.key, &id, &name, &contents)
                    ])?,
                None => tx
                    .prepare_cached("DELETE FROM local_items WHERE id = ?1")?
                    .execute(params![id])?,
            };
        }
        let received = (commit.letter.as_ref())
            .filter(|letter| letter.mailbox == Mailbox::Inbox)
            .map(|letter| letter.id(&self.key));
        let letter = match commit.letter {
            Some(letter) => letter.store(&tx, &self.key)?,
            None => None,
        };
        let contact = match commit.contact {
            Some(contact) => self.mail.store_contact(&tx, &self.key, contact, received)?,
            None => None,
        };
        if let Some(left) = &mut self.commits_left {
            if *left == 0 {
                return Err(rusqlite::Error::SqliteSingleThreadedMode.into());
            }
            *left -= 1;
        }
        tx.commit()?;

        let mut committed = Committed::default();
        if let Some((id, payload, version)) = letter {
            self.show(id, &payload, version);
            committed.letter = Some(id);
        }
        if let Some((id, payload, version)) = contact {
            self.show(id, &payload, version);
            committed.contact = Some(id);
        }
        Ok(committed)
    }

    /// Makes [`Vault::commit`] fail after it has worked `commits` more times, as if the app
    /// had been stopped just before. For tests.
    #[doc(hidden)]
    pub fn fail_after_commits(&mut self, commits: u32) {
        self.commits_left = Some(commits);
    }
}
