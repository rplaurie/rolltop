//! Letters and contacts, for Swift. `rolltop-letters` has the rules.
//!
//! Received and sent letters and the contacts are in the [`Vault`], and sync like notes.
//! [`Letters`] writes, sends and receives them.

use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rolltop_client::{self as client, SignedInServer};
use rolltop_letters as core;
use rolltop_vault::mail::{self, Mailbox as LetterMailbox};
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{self as vault, Note, SharedVault, drafts};
use rolltop_wire::account::{AccountId, Session};
use rolltop_wire::letters::LetterId;
use rolltop_wire::{ApiError, Identity};
use zeroize::Zeroizing;

use crate::account::{AccountClient, AccountError, AccountSession, in_background, token_of};
use crate::sync::{ObservedVault, SyncObserver, VaultChanges};
use crate::vault::{Vault, VaultError};

// ---- What is in the vault ----

#[uniffi::remote(Enum)]
pub enum LetterMailbox {
    Inbox,
    Sent,
}

/// A letter without its text: a row in the Inbox or in Sent. Letters can't be edited.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LetterEntry {
    pub id: Uuid,
    pub mailbox: LetterMailbox,
    /// Who wrote it, or for Sent, who got it. If the server has found them by a name and address,
    /// it is that name, whatever the letter says. Can be empty.
    pub name: String,
    /// Whether this is the first letter that the user got from them, without having sent them
    /// one before. Always false in Sent.
    pub is_first_from_sender: bool,
    /// Empty if the letter has none.
    pub title: String,
    /// How the text starts, on one line and without marks, if there is no title.
    pub preview: String,
    /// When the server accepted it.
    pub date: SystemTime,
    /// Always true in Sent. The sender isn't told.
    pub is_read: bool,
    /// The sender had taken the Mac that it came from off their list. It may be from before
    /// that, or from whoever has the Mac now. Say so.
    pub from_removed_mac: bool,
}

/// A letter with its Markdown.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Letter {
    pub entry: LetterEntry,
    pub body: String,
}

/// Someone the user has written to or got a letter from.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Contact {
    pub id: Uuid,
    /// Can be empty.
    pub name: String,
    /// Whether the server has found them by `name` and an address: the user has written to them,
    /// or has got a letter with both (see `check_addresses`). If not, it is only what a letter
    /// says.
    pub is_name_confirmed: bool,
    /// The address that the user wrote to them with, on one or more lines. If they never did, the
    /// one from a letter, once `check_addresses` has found that it is theirs. Nil if neither is
    /// known.
    #[uniffi(default = None)]
    pub address: Option<String>,
}

impl From<mail::Contact> for Contact {
    fn from(contact: mail::Contact) -> Self {
        Self {
            id: contact.id,
            name: contact.name,
            is_name_confirmed: contact.is_name_confirmed,
            address: contact.address,
        }
    }
}

fn entry(vault: &vault::Vault, letter: mail::LetterEntry) -> LetterEntry {
    let contact = vault.contact_of(&letter.account);
    let first_letter = contact.as_ref().and_then(|contact| contact.first_letter);
    let name = match contact {
        Some(contact) if contact.is_name_confirmed || letter.name.is_empty() => contact.name,
        _ => letter.name,
    };
    LetterEntry {
        id: letter.id,
        mailbox: letter.mailbox,
        name,
        is_first_from_sender: first_letter == Some(letter.id),
        title: letter.title,
        preview: letter.preview,
        date: letter.date,
        is_read: letter.is_read,
        from_removed_mac: letter.from_removed_device,
    }
}

#[uniffi::export]
impl Vault {
    /// The letters in a mailbox, newest first.
    pub fn letters(&self, mailbox: LetterMailbox) -> Result<Vec<LetterEntry>, VaultError> {
        let vault = self.lock()?;
        let letters = vault.letters(mailbox).into_iter();
        Ok(letters.map(|letter| entry(&vault, letter)).collect())
    }

    /// Reads a letter with its text. This doesn't mark it as read.
    pub fn letter(&self, id: Uuid) -> Result<Letter, VaultError> {
        let mut vault = self.lock()?;
        let letter = vault.letter(id)?;
        Ok(Letter {
            entry: entry(&vault, letter.entry),
            body: letter.body,
        })
    }

    /// The address of who wrote a letter in the Inbox, as in `Contact`. Nil if it isn't known.
    pub fn writer_address(&self, letter: Uuid) -> Result<Option<String>, VaultError> {
        let vault = self.lock()?;
        let entry = vault.letter_entry(letter)?;
        if entry.mailbox != LetterMailbox::Inbox {
            return Ok(None);
        }
        Ok((vault.contact_of(&entry.account)).and_then(|contact| contact.address))
    }

    /// Marks a letter as read, on all of the user's Macs. There is no way back.
    pub fn mark_letter_read(&self, id: Uuid) -> Result<(), VaultError> {
        Ok(self.lock()?.mark_letter_read(id)?)
    }

    /// Deletes a letter from the Inbox or from Sent, on all of the user's Macs. The other
    /// person keeps theirs, and isn't told.
    pub fn delete_letter(&self, id: Uuid) -> Result<(), VaultError> {
        Ok(self.lock()?.delete_letter(id)?)
    }

    /// How many letters in the Inbox haven't been read.
    pub fn unread_letters(&self) -> Result<u32, VaultError> {
        Ok(count(self.lock()?.unread_letters()))
    }

    /// Everyone the user has written to or got a letter from, by name.
    pub fn contacts(&self) -> Result<Vec<Contact>, VaultError> {
        let contacts = self.lock()?.contacts().into_iter();
        Ok(contacts.map(Contact::from).collect())
    }
}

// ---- Drafts ----

/// The letter that a draft answers. Give it back to `save_draft` as it is.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LetterAnswer {
    pub letter: Uuid,
    /// Who wrote it, for when the letter isn't there any more. Nil if their contact is damaged.
    pub contact: Option<Uuid>,
    /// Their name, as in `LetterEntry`. Can be empty.
    pub name: String,
    /// The id of their account.
    pub account_id: String,
}

/// A letter that the user hasn't sent yet, without its text. Drafts sync like notes, but aren't
/// among them.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DraftEntry {
    pub id: Uuid,
    /// Can be empty.
    pub title: String,
    /// As in `LetterEntry`.
    pub preview: String,
    pub created_at: Option<SystemTime>,
    pub edited_at: Option<SystemTime>,
    /// Nil if it isn't a reply.
    pub answers: Option<LetterAnswer>,
    /// For a conflict copy: the draft it is a copy of, which may be gone by now.
    pub conflict_of: Option<Uuid>,
}

/// A draft with its Markdown.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Draft {
    pub entry: DraftEntry,
    pub body: String,
}

fn answer(vault: &vault::Vault, answer: drafts::Answer) -> LetterAnswer {
    let contact = vault.contact_of(&answer.account);
    let contact_id = contact.as_ref().map(|contact| contact.id);
    LetterAnswer {
        letter: answer.letter,
        contact: contact_id,
        name: match contact {
            Some(contact) if contact.is_name_confirmed || answer.name.is_empty() => contact.name,
            _ => answer.name,
        },
        account_id: answer.account.to_text(),
    }
}

fn draft_entry(vault: &vault::Vault, draft: drafts::DraftEntry) -> DraftEntry {
    DraftEntry {
        id: draft.id,
        title: draft.title,
        preview: draft.preview,
        created_at: draft.created_at,
        edited_at: draft.edited_at,
        answers: draft.answers.map(|a| answer(vault, a)),
        conflict_of: draft.conflict_of,
    }
}

#[uniffi::export]
impl Vault {
    /// All drafts, with the last edited first.
    pub fn drafts(&self) -> Result<Vec<DraftEntry>, VaultError> {
        let vault = self.lock()?;
        let drafts = vault.drafts().into_iter();
        Ok(drafts.map(|draft| draft_entry(&vault, draft)).collect())
    }

    /// Reads a draft with its text.
    pub fn draft(&self, id: Uuid) -> Result<Draft, VaultError> {
        let mut vault = self.lock()?;
        let draft = vault.draft(id)?;
        Ok(Draft {
            entry: draft_entry(&vault, draft.entry),
            body: draft.body,
        })
    }

    /// What a draft of an answer to this letter remembers.
    pub fn answer_to(&self, letter: Uuid) -> Result<LetterAnswer, VaultError> {
        let vault = self.lock()?;
        let stored = vault.answer_to(letter)?;
        Ok(answer(&vault, stored))
    }

    /// Saves what the user typed into a letter. `id` is its draft, or nil for a new one, and
    /// `loaded_body` what that draft's text was when the editor last loaded or saved it.
    ///
    /// If a sync has changed the draft since, the typed text keeps it and the other becomes a
    /// conflict copy. If it was deleted, it comes back. If it has become a note, the note stays
    /// as it is and there is a new draft, with another id.
    pub fn save_draft(
        &self,
        id: Option<Uuid>,
        loaded_body: String,
        title: String,
        body: String,
        answers: Option<LetterAnswer>,
    ) -> Result<Draft, VaultError> {
        let answers = answers.and_then(|answer| {
            Some(drafts::Answer {
                letter: answer.letter,
                account: AccountId::from_text(&answer.account_id)?,
                name: answer.name,
            })
        });
        let mut vault = self.lock()?;
        let saved = vault.save_draft(id, &loaded_body, &title, &body, answers.as_ref())?;
        Ok(Draft {
            entry: draft_entry(&vault, saved.draft.entry),
            body: saved.draft.body,
        })
    }

    /// Makes a note of a draft, in `parent_id` or at the top level if nil. `title` and `body`
    /// are the note's text, made from `loaded_body`: a note has a title. Returns nil if a sync
    /// has changed the draft's text since. Read it again then.
    pub fn move_draft(
        &self,
        id: Uuid,
        parent_id: Option<Uuid>,
        loaded_body: String,
        title: String,
        body: String,
    ) -> Result<Option<Note>, VaultError> {
        Ok((self.lock()?).move_draft(id, parent_id, &loaded_body, &title, &body)?)
    }

    /// Deletes a draft on all of the user's Macs. With `known_body`, only if that is still its
    /// text, because another Mac may have changed it. Returns whether it is gone.
    pub fn delete_draft(&self, id: Uuid, known_body: Option<String>) -> Result<bool, VaultError> {
        Ok(self.lock()?.delete_draft(id, known_body.as_deref())?)
    }
}

fn count(number: usize) -> u32 {
    u32::try_from(number).unwrap_or(u32::MAX)
}

// ---- Sending and receiving ----

/// Why something with letters failed. Nothing is lost by any of these.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum LettersError {
    /// Letters aren't turned on on this Mac, or another Mac has turned them off here. Ask for
    /// the password, call `turn_on` and exchange again.
    #[error("turning on letters needs the password")]
    NeedsPassword,
    #[error("the password is wrong")]
    WrongPassword,
    /// The account has letters on as many Macs as it can. Another Mac has to remove one.
    #[error("the account has letters on too many Macs")]
    TooManyMacs,
    /// No answer from the server. Letters wait.
    #[error("the server can't be reached: {message}")]
    Offline { message: String },
    /// The user must sign in again.
    #[error("the session has ended")]
    SignedOut,
    #[error("too many requests; wait {retry_after_seconds} seconds")]
    RateLimited { retry_after_seconds: u32 },
    /// The server has a problem.
    #[error("letters aren't available right now")]
    Unavailable,
    /// The server's answer made no sense, perhaps because this app is too old.
    #[error("the server gave an unexpected answer")]
    UnexpectedAnswer,
    /// The observer asked for it, or the vault was closed.
    #[error("the exchange was stopped")]
    Stopped,
    /// The vault failed, for example because the disk is full.
    #[error("the vault failed: {message}")]
    Vault { message: String },

    /// The session has no address, or another account's. Every letter says its writer's. See
    /// `session_with_address`.
    #[error("the user's address isn't known")]
    NeedsAddress,
    /// Nobody can have the recipient's name or address. It is one of the first three cases of
    /// `AccountError`.
    #[error("{problem}")]
    Recipient { problem: AccountError },
    /// The recipient is the user.
    #[error("a letter can't go to its writer")]
    ToYourself,
    /// Letters have the same limit as notes.
    #[error("the letter is too large")]
    TooLarge,
    /// The letter, the contact or the key change isn't there any more.
    #[error("there is nothing like that any more")]
    NotFound,
    /// The server may have the letter already, although its answer got lost. The next exchange
    /// finds out.
    #[error("the letter may have been sent already")]
    MayBeSent,
}

impl From<core::Error> for LettersError {
    fn from(error: core::Error) -> Self {
        use core::Error as E;
        match error {
            E::NeedsPassword => Self::NeedsPassword,
            E::TooManyMacs => Self::TooManyMacs,
            E::Offline(message) => Self::Offline { message },
            E::SignedOut => Self::SignedOut,
            E::RateLimited {
                retry_after_seconds,
            } => Self::RateLimited {
                retry_after_seconds,
            },
            E::Unavailable => Self::Unavailable,
            E::UnexpectedAnswer => Self::UnexpectedAnswer,
            E::Closed => Self::Stopped,
            E::NotFound | E::Vault(vault::VaultError::NotFound(_)) => Self::NotFound,
            E::Vault(error) => Self::Vault {
                message: error.to_string(),
            },
            E::Sessions(message) => Self::Vault { message },
            E::Rule(error) => Self::Recipient {
                problem: error.into(),
            },
            E::NeedsAddress => Self::NeedsAddress,
            E::ToYourself => Self::ToYourself,
            E::TooLarge => Self::TooLarge,
            E::MayBeSent => Self::MayBeSent,
        }
    }
}

type Result<T, E = LettersError> = std::result::Result<T, E>;

/// Whom to write to.
#[derive(Clone, uniffi::Enum)]
pub enum LetterRecipient {
    Contact {
        id: Uuid,
    },
    /// Whoever wrote or got this letter.
    Reply {
        letter: Uuid,
    },
    /// Someone new. Capitals and spaces don't matter, as when signing in.
    Person {
        name: String,
        address: String,
    },
}

/// Why a letter hasn't been sent yet.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LetterStatus {
    /// It goes out with the next exchange, once the server can be reached.
    Waiting,
    /// Tried too often. It is tried again by the first exchange after `until`.
    TooManyTries { until: SystemTime },
    /// Too many letters are waiting for the recipient. The same goes for `until`.
    MailboxFull { until: SystemTime },
    /// Nobody has this name and address, or they haven't turned on letters. The server
    /// doesn't say which. It is tried again only after `retry`.
    NoSuchPerson,
    /// The recipient's key has changed: see `key_changes`.
    KeyChanged,
}

impl From<core::Status> for LetterStatus {
    fn from(status: core::Status) -> Self {
        let time = |until: u64| UNIX_EPOCH + Duration::from_secs(until.min(u32::MAX.into()));
        match status {
            core::Status::Waiting => Self::Waiting,
            core::Status::TooManyTries { until } => Self::TooManyTries { until: time(until) },
            core::Status::MailboxFull { until } => Self::MailboxFull { until: time(until) },
            core::Status::NoSuchPerson => Self::NoSuchPerson,
            core::Status::KeyChanged => Self::KeyChanged,
        }
    }
}

/// A letter that hasn't been sent yet. It is only on this Mac.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WaitingLetter {
    /// Not the id that the letter will have in Sent.
    pub id: Uuid,
    pub recipient_name: String,
    pub title: String,
    /// See `LetterEntry`.
    pub preview: String,
    pub written_at: SystemTime,
    pub status: LetterStatus,
    /// The server may have it already. Then it can't be discarded.
    pub may_be_sent: bool,
}

impl From<core::Waiting> for WaitingLetter {
    fn from(letter: core::Waiting) -> Self {
        Self {
            id: Uuid::from_bytes(*letter.id.as_bytes()),
            recipient_name: letter.name,
            title: letter.title,
            preview: letter.preview,
            written_at: letter.written_at,
            status: letter.status.into(),
            may_be_sent: letter.may_be_sent,
        }
    }
}

/// What a look at the outbox has found.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Outbox {
    /// Oldest first.
    pub letters: Vec<WaitingLetter>,
    /// How many letters are damaged, also of other accounts. While there are any, a letter that
    /// isn't in `letters` may still be here.
    pub unreadable: u32,
}

/// Someone's key isn't the one that this user trusts. Either they had to start their letters
/// anew, or someone is posing as them. Nothing is sent to them or shown from them until the
/// user has accepted it, after asking the person some other way.
#[derive(uniffi::Object)]
pub struct KeyChange(core::KeyChange);

#[uniffi::export]
impl KeyChange {
    /// Whose key it is. Empty if they aren't a contact yet.
    pub fn name(&self) -> String {
        self.0.name.clone()
    }
}

/// One of the user's Macs that has letters turned on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct MacWithLetters {
    /// 1 for the first Mac of the account, and so on. Numbers aren't used again.
    pub number: u8,
    pub is_this_mac: bool,
}

/// What is left to say after an exchange. Everything received or sent is in the vault already, and
/// `key_changes` says whose letters wait until the user accepts their new key.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LettersReport {
    /// Why the exchange stopped early or left something out. Nil if all went well. What it did
    /// until then is kept, and in this report.
    pub error: Option<LettersError>,
    /// Macs that have turned on letters for this account since the last time. Tell the user: if
    /// it wasn't them, someone else can read their letters from now on.
    pub added_macs: Vec<u8>,
    /// How many letters wait on the server because their sender can't be verified. They may
    /// be forged.
    pub unverified: u32,
    /// How many can't be decrypted on this Mac. They may still arrive from another one.
    pub unreadable: u32,
    /// How many need a newer version of the app.
    pub too_new: u32,
    /// How many were sent with a version of the app that didn't say in the letter whom it is
    /// from. Nobody can check what the server says about that, so don't name anyone. The sender
    /// has to update the app and send them again.
    pub too_old: u32,
    /// How many letters made no sense, although they were decrypted. They are gone.
    pub malformed: u32,
}

/// Letters of the signed-in account on this Mac.
///
/// Make one after signing in and when the app starts, and another when the session or the
/// vault changes. Call [`exchange`](Self::exchange) then, after [`write`](Self::write), and
/// whenever a `LiveConnection` says that there may be letters.
///
/// The methods that aren't `async` don't wait for the network or for an exchange.
#[derive(uniffi::Object)]
pub struct Letters {
    client: Arc<AccountClient>,
    vault: Arc<Vault>,
    session: Session,
    identity: Identity,
    letters: core::Letters,
}

/// The vault for the calls that nobody has to be able to stop.
pub(crate) struct Quick<'a>(pub &'a Vault);

impl SharedVault for Quick<'_> {
    fn with<T>(&self, work: impl FnOnce(&mut vault::Vault) -> T) -> Option<T> {
        self.0.lock_any().as_mut().map(work)
    }
}

fn letter_id(id: Uuid) -> LetterId {
    LetterId::from_bytes(id.into_bytes())
}

#[uniffi::export]
impl Letters {
    /// The vault must have the account's key. Fails with `SignedOut` if the stored session
    /// can't be used.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<AccountClient>,
        vault: Arc<Vault>,
        session: AccountSession,
    ) -> Result<Arc<Self>> {
        let account = AccountId::from_text(&session.account_id).ok_or(LettersError::SignedOut)?;
        let identity = Identity::from_text(&session.identity).ok_or(LettersError::SignedOut)?;
        let token = token_of(&session).map_err(|_| LettersError::SignedOut)?;
        Ok(Arc::new(Self {
            client,
            vault,
            letters: core::Letters::new(
                account.clone(),
                identity.clone(),
                session.name,
                session.address,
            ),
            session: Session {
                account_id: account,
                token,
            },
            identity,
        }))
    }

    /// Puts a snapshot of a note into the outbox, as Markdown. The next exchange sends it. The
    /// letter also says the user's name and address. Fails with `NeedsAddress` if the session
    /// has none.
    pub fn write(&self, to: LetterRecipient, title: String, body: String) -> Result<Uuid> {
        let to = match to {
            LetterRecipient::Contact { id } => core::To::Contact(id),
            LetterRecipient::Reply { letter } => core::To::Reply(letter),
            LetterRecipient::Person { name, address } => core::To::Person { name, address },
        };
        let id = self
            .letters
            .write(&Quick(&self.vault), &to, &title, &body)?;
        Ok(Uuid::from_bytes(*id.as_bytes()))
    }

    /// The letters that haven't been sent. This decrypts them all, so don't call it on the
    /// main thread.
    pub fn outbox(&self) -> Result<Outbox> {
        let outbox = self.letters.outbox(&Quick(&self.vault))?;
        let letters = outbox.letters.into_iter();
        Ok(Outbox {
            letters: letters.map(WaitingLetter::from).collect(),
            unreadable: count(outbox.unreadable),
        })
    }

    /// The Markdown of a letter in the outbox.
    pub fn outbox_body(&self, id: Uuid) -> Result<String> {
        let quick = Quick(&self.vault);
        Ok(self.letters.outbox_body(&quick, &letter_id(id))?)
    }

    /// Deletes a letter from the outbox, so it is never sent.
    pub fn discard(&self, id: Uuid) -> Result<()> {
        let quick = Quick(&self.vault);
        Ok(self.letters.discard(&quick, &letter_id(id))?)
    }

    /// Lets the next exchange try a letter again at once, whatever its status.
    pub fn retry(&self, id: Uuid) -> Result<()> {
        let quick = Quick(&self.vault);
        Ok(self.letters.retry(&quick, &letter_id(id))?)
    }

    /// Whose key has changed, for the user to decide.
    pub fn key_changes(&self) -> Result<Vec<Arc<KeyChange>>> {
        let changes = self.letters.key_changes(&Quick(&self.vault))?.into_iter();
        Ok(changes.map(|change| Arc::new(KeyChange(change))).collect())
    }

    /// Trusts someone's new key, on all of the user's Macs. Exchange after that: letters may
    /// have waited for it. Fails with `NotFound` if the key has changed once more.
    pub fn accept_key(&self, change: Arc<KeyChange>) -> Result<()> {
        Ok(self.letters.accept_key(&Quick(&self.vault), &change.0)?)
    }

    /// The Macs that get the account's letters, as far as this one knows. Empty if letters
    /// aren't turned on here.
    pub fn macs(&self) -> Result<Vec<MacWithLetters>> {
        let macs = self.letters.macs(&Quick(&self.vault))?.into_iter();
        let macs = macs.map(|mac| MacWithLetters {
            number: mac.device,
            is_this_mac: mac.is_this,
        });
        Ok(macs.collect())
    }

    /// Sends what is waiting here and saves what is waiting on the server. The first one after
    /// signing in also turns on letters. If another one is running, this waits for it. To go on
    /// without waiting for one that was told to stop, use a new `Letters`: the old one can only
    /// wait for an answer that nobody needs any more.
    ///
    /// The observer is told once at the end if the vault has changed. Let it stop the exchange
    /// before the vault gets another account's key: letters that are saved after that would
    /// go to that account.
    pub async fn exchange(self: Arc<Self>, observer: Arc<dyn SyncObserver>) -> LettersReport {
        in_background(move || {
            let account = &self.session.account_id;
            let master_key = self.client.master_key.get(account);
            let vault = ObservedVault {
                vault: self.vault.clone(),
                observer: observer.clone(),
            };
            let (report, result) =
                (self.letters).exchange(&vault, &self.server(), master_key.as_ref());
            let is_turned_on = || self.macs().is_ok_and(|macs| !macs.is_empty());
            if result.is_ok() && is_turned_on() {
                self.client.master_key.clear_for(account);
            }
            let changes = VaultChanges {
                letters: !(report.received.is_empty() && report.sent.is_empty()),
                contacts: !report.contacts.is_empty(),
                ..Default::default()
            };
            if changes != VaultChanges::default() {
                observer.vault_changed(changes);
            }
            LettersReport {
                error: result.err().map(LettersError::from),
                unverified: report.unverified(),
                unreadable: report.unreadable(),
                too_new: report.too_new(),
                too_old: report.too_old(),
                malformed: report.malformed,
                added_macs: report.added_macs,
            }
        })
        .await
    }

    /// Looks up the addresses that letters say their writers have, and adds those that are true
    /// to the contacts. Call it after an exchange; nothing waits for it. Returns in how many
    /// seconds to call it again, or nil if there is nothing more to check. If it can't go on, the
    /// next exchange is soon enough.
    ///
    /// The observer is used as for an exchange.
    pub async fn check_addresses(self: Arc<Self>, observer: Arc<dyn SyncObserver>) -> Option<u32> {
        in_background(move || {
            let vault = ObservedVault {
                vault: self.vault.clone(),
                observer: observer.clone(),
            };
            let (checked, _) = self.letters.check_addresses(&vault, &self.server());
            if !checked.contacts.is_empty() {
                observer.vault_changed(VaultChanges {
                    contacts: true,
                    ..Default::default()
                });
            }
            let wait = checked.wait_seconds?;
            Some(u32::try_from(wait).unwrap_or(u32::MAX))
        })
        .await
    }

    /// After `NeedsPassword`: checks the password and keeps what the next exchange needs, in
    /// memory only.
    pub async fn turn_on(self: Arc<Self>, password: String) -> Result<()> {
        let password = Zeroizing::new(password);
        in_background(move || {
            let key = self.unlock(&password)?;
            let account = self.session.account_id.clone();
            self.client.master_key.set(account, key);
            Ok(())
        })
        .await
    }

    /// Turns off letters on one of the user's Macs and signs it out, for example because it
    /// was lost. If that is this Mac, it stays signed in. Letters that have already arrived
    /// there stay there.
    ///
    /// Offer this for this Mac before signing out for good, too: otherwise letters go on
    /// waiting for it on the server, 90 days each.
    pub async fn remove_mac(
        self: Arc<Self>,
        number: u8,
        password: String,
        observer: Arc<dyn SyncObserver>,
    ) -> Result<()> {
        let password = Zeroizing::new(password);
        in_background(move || {
            let key = self.unlock(&password)?;
            let vault = ObservedVault {
                vault: self.vault.clone(),
                observer,
            };
            (self.letters).remove_mac(&vault, &self.server(), &key, number)?;
            // If that was this Mac, the next exchange mustn't turn on letters again.
            self.client.master_key.clear_for(&self.session.account_id);
            Ok(())
        })
        .await
    }
}

impl Letters {
    fn server(&self) -> SignedInServer<'_> {
        SignedInServer {
            client: &self.client.client,
            session: &self.session,
        }
    }

    fn unlock(&self, password: &str) -> Result<rolltop_crypto::AccountMasterKey> {
        let password = client::Password::new(password);
        let result = (self.client.client).master_key(&self.identity, &password);
        let (account, key) = result.map_err(|error| match error {
            client::Error::Api(ApiError::InvalidCredentials) => LettersError::WrongPassword,
            error => core::Error::from(error).into(),
        })?;
        // The name and address belong to another account by now.
        if account != self.session.account_id {
            return Err(LettersError::SignedOut);
        }
        Ok(key)
    }
}

#[cfg(test)]
mod tests {
    use futures_executor::block_on;
    use rolltop_wire::account::SessionToken;
    use rolltop_wire::{Address, Name};
    use tempfile::TempDir;

    use super::*;

    struct Observer {
        should_stop: bool,
    }

    impl SyncObserver for Observer {
        fn vault_changed(&self, _: VaultChanges) {
            panic!("nothing changes");
        }

        fn should_stop(&self) -> bool {
            self.should_stop
        }
    }

    /// Nothing listens at the server's address, so nothing leaves this Mac.
    #[test]
    fn writing_needs_no_server() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("vault").to_string_lossy().into_owned();
        let vault = Vault::open(path, vec![7; 32], None).unwrap();
        let client = AccountClient::with_server("http://127.0.0.1:1".into()).unwrap();
        let (name, address) = ("Ada Lovelace", "12 St James's Square");
        let identity = Identity::of(&Name::new(name).unwrap(), &Address::new(address).unwrap());
        let account = AccountId::from_bytes([1; 16]);
        let mut session = AccountSession {
            name: name.into(),
            account_id: account.to_text(),
            identity: identity.to_text(),
            token: SessionToken::from_bytes([2; 32]).to_text(),
            address: Some(address.into()),
        };
        let letters = Letters::new(client.clone(), vault.clone(), session.clone()).unwrap();
        let person = |name: &str| LetterRecipient::Person {
            name: name.into(),
            address: address.into(),
        };
        let write = |to| letters.write(to, "Title".into(), "# Text".into());

        let id = write(person("Ben Jonson")).unwrap();
        let waiting = letters.outbox().unwrap().letters;
        assert_eq!((waiting.len(), waiting[0].id), (1, id));
        assert_eq!(waiting[0].recipient_name, "Ben Jonson");
        assert_eq!(waiting[0].status, LetterStatus::Waiting);
        assert_eq!(letters.outbox_body(id).unwrap(), "# Text");
        assert_eq!(
            write(person("ada  lovelace")),
            Err(LettersError::ToYourself)
        );
        assert!(matches!(
            write(person("Ben")),
            Err(LettersError::Recipient {
                problem: AccountError::TooShort { .. }
            })
        ));
        let unknown = LetterRecipient::Reply { letter: id };
        assert_eq!(write(unknown), Err(LettersError::NotFound));

        let exchange = |should_stop| {
            let observer = Arc::new(Observer { should_stop });
            block_on(letters.clone().exchange(observer)).error
        };
        assert_eq!(exchange(true), Some(LettersError::Stopped));
        assert_eq!(exchange(false), Some(LettersError::NeedsPassword));
        let key = rolltop_crypto::AccountMasterKey::generate();
        client.master_key.set(account, key);
        assert!(matches!(
            exchange(false),
            Some(LettersError::Offline { .. })
        ));
        assert!(letters.macs().unwrap().is_empty());

        // Somebody who signed in with an older version of the app.
        session.address = None;
        let old = Letters::new(client.clone(), vault.clone(), session.clone()).unwrap();
        let error = old.write(person("Ben Jonson"), "Title".into(), "# Text".into());
        assert_eq!(error, Err(LettersError::NeedsAddress));
        assert_eq!(old.outbox().unwrap().letters.len(), 1);

        letters.retry(id).unwrap();
        letters.discard(id).unwrap();
        assert_eq!(letters.discard(id), Err(LettersError::NotFound));
        assert!(vault.contacts().unwrap().is_empty());
        assert!(vault.letters(LetterMailbox::Sent).unwrap().is_empty());
        vault.close();
        assert_eq!(letters.outbox(), Err(LettersError::Stopped));

        session.token = "x".into();
        let result = Letters::new(client, vault, session);
        assert_eq!(result.err(), Some(LettersError::SignedOut));
    }

    #[test]
    fn drafts_keep_what_they_answer() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("vault").to_string_lossy().into_owned();
        let vault = Vault::open(path, vec![7; 32], None).unwrap();
        assert_eq!(vault.drafts().unwrap(), []);

        let mut answers = LetterAnswer {
            letter: Uuid::from_u128(1),
            contact: None,
            name: "Ben".into(),
            account_id: AccountId::from_bytes([1; 16]).to_text(),
        };
        let save = |id, loaded: &str, body: &str, answers: &LetterAnswer| {
            let answers = Some(answers.clone());
            (vault.save_draft(id, loaded.into(), String::new(), body.into(), answers)).unwrap()
        };
        let saved = save(None, "", "One", &answers);
        let id = saved.entry.id;
        assert_eq!(saved.entry.answers, Some(answers.clone()));
        assert_eq!(vault.draft(id).unwrap(), saved);
        assert_eq!(vault.drafts().unwrap(), [saved.entry]);
        assert!(vault.answer_to(answers.letter).is_err());

        // Another Mac's text gets a draft of its own.
        assert_eq!(save(Some(id), "Zero", "Two", &answers).entry.id, id);
        let mut drafts = vault.drafts().unwrap().into_iter();
        let copy = drafts.find(|draft| draft.conflict_of == Some(id)).unwrap();
        assert_eq!(vault.draft(copy.id).unwrap().body, "One");
        assert!(!vault.delete_draft(id, Some("One".into())).unwrap());
        let moved =
            |loaded: &str| vault.move_draft(id, None, loaded.into(), "Two".into(), "# Two".into());
        assert_eq!(moved("One").unwrap(), None);
        assert_eq!(moved("Two").unwrap().unwrap().body, "# Two");
        assert!(vault.delete_draft(copy.id, None).unwrap());
        assert_eq!(vault.drafts().unwrap(), []);

        // Only made-up answers have such an id.
        answers.account_id = "x".into();
        assert_eq!(save(None, "", "Three", &answers).entry.answers, None);
    }
}
