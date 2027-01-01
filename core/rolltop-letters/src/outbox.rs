//! Letters that haven't been sent yet.
//!
//! A letter is here from the moment the user sends it until the server has accepted it. Then
//! one commit removes it and saves the copy in Sent, so it is always in exactly one place.
//! The finished request is saved before the server first sees it, with the letter encrypted and
//! its key only in the envelopes. Until the server says what became of it, it is sent again as it
//! is.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rolltop_vault::Vault;
use rolltop_vault::local::{Area, Change, Commit, Secret};
use rolltop_vault::uuid::Uuid;
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::{LetterId, SendRequest};
use rolltop_wire::{Address, Identity, Name};
use serde::{Deserialize, Serialize};

use crate::claims::tidy_address;
use crate::contents::{Contents, fits_in_a_record};
use crate::sessions::prefix_of;
use crate::{Error, Result};

/// Whom to write to.
#[derive(Clone)]
pub enum To {
    /// A contact, by the id of its record.
    Contact(Uuid),
    /// Whoever wrote, or got, this letter.
    Reply(Uuid),
    /// Someone new. The server compares these as it does when they sign in.
    Person { name: String, address: String },
}

/// Why a letter is still here.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum Status {
    /// Not tried yet, or there was no answer. The next exchange tries.
    Waiting,
    /// Tried too often. Exchanges try again from then on, in Unix seconds.
    TooManyTries { until: u64 },
    /// Too many letters are waiting for the recipient. The same goes for `until`.
    MailboxFull { until: u64 },
    /// Nobody has this name and address, or they haven't turned on letters. The server
    /// doesn't say which. Not tried again before [`Letters::retry`](crate::Letters::retry).
    NoSuchPerson,
    /// The recipient's key has changed. Nothing is sent before the user has accepted it, or
    /// the server shows the earlier key again.
    KeyChanged,
}

/// A letter in the outbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Waiting {
    pub id: LetterId,
    /// The recipient's name, as the user or the contact has it.
    pub name: String,
    pub title: String,
    /// See [`LetterEntry`](rolltop_vault::mail::LetterEntry).
    pub preview: String,
    pub written_at: SystemTime,
    pub status: Status,
    /// The server may have accepted it already, although its answer got lost. The next
    /// exchange finds out. Until then, the letter can't be taken back.
    pub may_be_sent: bool,
}

/// What a look at the outbox has found.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Outbox {
    /// Oldest first.
    pub letters: Vec<Waiting>,
    /// How many letters are damaged. Some may be another account's, which nobody can tell. While
    /// there are any, a letter that isn't in `letters` may still be here.
    pub unreadable: usize,
}

/// A letter in the outbox with its text, for an export of the vault.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unsent {
    /// The recipient's name, as the user or the contact has it.
    pub name: String,
    pub title: String,
    /// Markdown.
    pub body: String,
    pub written_at: SystemTime,
    /// See [`Waiting`].
    pub may_be_sent: bool,
}

/// What is stored of a letter to send.
#[derive(Serialize, Deserialize)]
pub(crate) struct Entry {
    /// `None` until the server has said who has the name and address.
    pub to: Option<AccountId>,
    /// A hash of the name and address. The server gets nothing else of the address.
    pub identity: Option<Identity>,
    /// The address as the user typed it, for their contact. Missing if the letter goes to a
    /// contact already, or is from an older version of the app.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    pub name: String,
    pub is_name_confirmed: bool,
    /// In Unix milliseconds, so that letters keep their order.
    pub written_at: u64,
    /// The JSON of [`Contents`], the same in every attempt.
    pub contents: String,
    pub status: Status,
    pub may_be_sent: bool,
}

impl Entry {
    pub fn read_contents(&self) -> Result<Contents> {
        serde_json::from_str(&self.contents).map_err(|_| damaged())
    }

    /// Whether an exchange should try it now.
    pub fn is_due(&self, now: u64) -> bool {
        /// No wait is longer. If one is, the clock was wrong.
        const LONGEST: u64 = 24 * 60 * 60;
        match self.status {
            Status::Waiting | Status::KeyChanged => true,
            Status::NoSuchPerson => false,
            Status::TooManyTries { until } | Status::MailboxFull { until } => {
                now >= until || until - now > LONGEST
            }
        }
    }
}

/// A letter that is ready to send.
#[derive(Serialize, Deserialize)]
pub(crate) struct Envelopes {
    pub made_at: u64,
    /// The format of the letter. 0 stands for the first one, which wasn't noted.
    #[serde(default)]
    pub format: u8,
    pub request: SendRequest,
}

fn millis(time: SystemTime) -> u64 {
    let since = time.duration_since(UNIX_EPOCH).unwrap_or_default();
    u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
}

fn damaged() -> Error {
    Error::Sessions("a letter in the outbox is damaged".into())
}

pub(crate) fn json<T: Serialize>(value: &T) -> Option<Secret> {
    Some(Secret::new(
        serde_json::to_vec(value).expect("these types are always valid JSON"),
    ))
}

fn name_of(me: &AccountId, id: &LetterId) -> String {
    format!("{}{}", prefix_of(me), id.to_text())
}

/// The change that stores an entry, or removes it.
pub(crate) fn entry_change(me: &AccountId, id: &LetterId, entry: Option<&Entry>) -> Change {
    Change {
        area: Area::Outbox,
        name: name_of(me, id),
        contents: entry.and_then(json),
    }
}

pub(crate) fn envelopes_change(
    me: &AccountId,
    id: &LetterId,
    envelopes: Option<&Envelopes>,
) -> Change {
    Change {
        area: Area::Envelopes,
        name: name_of(me, id),
        contents: envelopes.and_then(json),
    }
}

pub(crate) fn save(vault: &mut Vault, items: Vec<Change>) -> Result<()> {
    vault.commit(Commit {
        items,
        ..Commit::default()
    })?;
    Ok(())
}

pub(crate) fn load(vault: &Vault, me: &AccountId, id: &LetterId) -> Result<Option<Entry>> {
    let stored = vault.local_item(Area::Outbox, &name_of(me, id))?;
    let entry = stored.map(|stored| serde_json::from_slice(&stored).map_err(|_| damaged()));
    entry.transpose()
}

/// `None` if there are none, or if they can't be read and have to be made again. That goes for
/// those of an older app too, which had the letter in each envelope.
pub(crate) fn load_envelopes(vault: &Vault, me: &AccountId, id: &LetterId) -> Option<Envelopes> {
    let stored = vault.local_item(Area::Envelopes, &name_of(me, id)).ok()??;
    serde_json::from_slice(&stored).ok()
}

/// All of an account's letters, oldest first.
pub(crate) fn list(vault: &Vault, me: &AccountId) -> Result<Vec<(LetterId, Entry)>> {
    let prefix = prefix_of(me);
    let items = vault.local_items(Area::Outbox, &prefix)?;
    let mut entries: Vec<_> = items
        .into_iter()
        .filter_map(|(name, stored)| {
            let id = LetterId::from_text(&name[prefix.len()..])?;
            Some((id, serde_json::from_slice::<Entry>(&stored).ok()?))
        })
        .collect();
    entries.sort_by_key(|(_, entry)| entry.written_at);
    Ok(entries)
}

/// The letters of every account that was used with this vault, oldest first. Leaves out
/// damaged ones.
pub(crate) fn unsent(vault: &Vault) -> Result<Vec<Unsent>> {
    let items = vault.local_items(Area::Outbox, "")?;
    let mut letters: Vec<_> = items
        .into_iter()
        .filter_map(|(_, stored)| {
            let entry: Entry = serde_json::from_slice(&stored).ok()?;
            let contents = entry.read_contents().ok()?;
            Some(Unsent {
                name: entry.name,
                title: vault.shown_title(&contents.title, &contents.body),
                body: contents.body,
                written_at: UNIX_EPOCH + Duration::from_millis(entry.written_at),
                may_be_sent: entry.may_be_sent,
            })
        })
        .collect();
    letters.sort_by_key(|letter| letter.written_at);
    Ok(letters)
}

/// The writer of a letter.
pub(crate) struct Writer<'a> {
    pub account: &'a AccountId,
    pub identity: &'a Identity,
    pub name: &'a str,
    pub address: Option<&'a str>,
}

/// Puts a letter in the outbox.
pub(crate) fn write(
    vault: &mut Vault,
    writer: &Writer<'_>,
    to: &To,
    title: &str,
    body: &str,
    now: SystemTime,
) -> Result<LetterId> {
    let own_address = writer.address.ok_or(Error::NeedsAddress)?;
    let mut typed_address = None;
    let (account, identity, name, is_name_confirmed) = match to {
        To::Contact(id) => {
            let contact = vault.contact(*id)?;
            let is_confirmed = contact.is_name_confirmed;
            (Some(contact.account), None, contact.name, is_confirmed)
        }
        To::Reply(id) => {
            let letter = vault.letter_entry(*id)?;
            let contact = vault.contact_of(&letter.account);
            let is_confirmed = contact.as_ref().is_some_and(|c| c.is_name_confirmed);
            let name = contact.map_or(letter.name, |contact| contact.name);
            (Some(letter.account), None, name, is_confirmed)
        }
        To::Person { name, address } => {
            let identity = Identity::of(&Name::new(name)?, &Address::new(address)?);
            typed_address = Some(tidy_address(address));
            // The server knows them by exactly this name and address, or doesn't.
            (None, Some(identity), name.trim().to_owned(), true)
        }
    };
    if account.as_ref() == Some(writer.account) || identity.as_ref() == Some(writer.identity) {
        return Err(Error::ToYourself);
    }
    let id = LetterId::from_bytes(Uuid::new_v4().into_bytes());
    let contents = Contents {
        id: id.clone(),
        name: writer.name.to_owned(),
        address: own_address.to_owned(),
        title: title.to_owned(),
        body: body.to_owned(),
    };
    let contents = String::from_utf8(contents.to_json()).expect("JSON is UTF-8");
    if !fits_in_a_record(title, body, contents.len()) {
        return Err(Error::TooLarge);
    }
    let entry = Entry {
        to: account,
        identity,
        address: typed_address,
        name,
        is_name_confirmed,
        written_at: millis(now),
        contents,
        status: Status::Waiting,
        may_be_sent: false,
    };
    save(vault, vec![entry_change(writer.account, &id, Some(&entry))])?;
    Ok(id)
}

/// Reads a letter that is about to be sent. If it is from before the app kept the user's own
/// `address`, this adds it, which makes other JSON. So that is only for a letter that the server
/// certainly hasn't accepted. The recipient could otherwise get it twice, and the copy in Sent
/// wouldn't be theirs. Its envelopes have the earlier JSON, so they go.
///
/// One that the server may have accepted goes out as it is, and so do all while the address isn't
/// known: the user has sent them already, and isn't there to be asked.
pub(crate) fn load_to_send(
    vault: &mut Vault,
    me: &AccountId,
    id: &LetterId,
    address: Option<&str>,
) -> Result<Option<Entry>> {
    let Some(mut entry) = load(vault, me, id)? else {
        return Ok(None);
    };
    let Some(address) = address.filter(|_| !entry.may_be_sent) else {
        return Ok(Some(entry));
    };
    let mut contents = entry.read_contents()?;
    if !contents.address.is_empty() {
        return Ok(Some(entry));
    }
    address.clone_into(&mut contents.address);
    let json = String::from_utf8(contents.to_json()).expect("JSON is UTF-8");
    if fits_in_a_record(&contents.title, &contents.body, json.len()) {
        entry.contents = json;
        let items = vec![
            entry_change(me, id, Some(&entry)),
            envelopes_change(me, id, None),
        ];
        save(vault, items)?;
    }
    Ok(Some(entry))
}

pub(crate) fn waiting(vault: &Vault, me: &AccountId) -> Result<Outbox> {
    let read = |id: &str, stored: &[u8]| {
        let entry: Entry = serde_json::from_slice(stored).ok()?;
        let contents = entry.read_contents().ok()?;
        Some(Waiting {
            id: LetterId::from_text(id)?,
            title: vault.shown_title(&contents.title, &contents.body),
            preview: vault.letter_preview(&contents.title, &contents.body),
            name: entry.name,
            written_at: UNIX_EPOCH + Duration::from_millis(entry.written_at),
            status: entry.status,
            may_be_sent: entry.may_be_sent,
        })
    };
    let prefix = prefix_of(me);
    let items = vault.local_items(Area::Outbox, "")?;
    let mut outbox = Outbox {
        letters: Vec::new(),
        unreadable: vault.count_local_items(Area::Outbox)? - items.len(),
    };
    for (name, stored) in items {
        let Some(id) = name.strip_prefix(&prefix) else {
            continue;
        };
        match read(id, &stored) {
            Some(letter) => outbox.letters.push(letter),
            None => outbox.unreadable += 1,
        }
    }
    outbox.letters.sort_by_key(|letter| letter.written_at);
    Ok(outbox)
}

pub(crate) fn body(vault: &Vault, me: &AccountId, id: &LetterId) -> Result<String> {
    let entry = load(vault, me, id)?.ok_or(Error::NotFound)?;
    Ok(entry.read_contents()?.body)
}

pub(crate) fn discard(vault: &mut Vault, me: &AccountId, id: &LetterId) -> Result<()> {
    let entry = load(vault, me, id)?.ok_or(Error::NotFound)?;
    if entry.may_be_sent {
        return Err(Error::MayBeSent);
    }
    let changes = vec![entry_change(me, id, None), envelopes_change(me, id, None)];
    save(vault, changes)
}

pub(crate) fn retry(vault: &mut Vault, me: &AccountId, id: &LetterId) -> Result<()> {
    let mut entry = load(vault, me, id)?.ok_or(Error::NotFound)?;
    entry.status = Status::Waiting;
    save(vault, vec![entry_change(me, id, Some(&entry))])
}
