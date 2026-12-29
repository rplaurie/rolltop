//! Syncs a vault with an account's server. [`sync`] is one complete sync: it sends what
//! was sent but never answered, gets everything new, merges, and sends this Mac's
//! changes. `rolltop-wire` documents the protocol, and `rolltop_vault::sync` what the
//! vault stores for it.
//!
//! # How Macs come to agree
//!
//! For each record, the server takes one version after another, each made from the one
//! before. Whoever is too late gets `Stale`, pulls the server's version, merges, and
//! sends the result as the next version. So only one Mac at a time settles a conflict,
//! and once every Mac has pushed and pulled, all have the server's records. What isn't
//! in a record, such as where a folder of a deleted folder is shown, is worked out from
//! the records alone, the same way on every Mac. The outcome can depend on which Mac
//! syncs first, but it is the same outcome everywhere.
//!
//! **What was made from what** decides whether two versions are in conflict. Version
//! numbers don't tell, because two Macs that both edit version 4 both make a version 5.
//! So each synced record also holds, encrypted, short hashes of the last 64 synced
//! versions it was made from:
//!
//! - The server's version was made from this Mac's: it replaces it.
//! - This Mac's was made from the server's: it is newer and gets pushed.
//! - Neither: they are merged, by comparing both with the last version they share.
//!
//! This also settles lost answers. If this Mac's push did arrive and another Mac went on
//! from it, the server's version names it, and there is no conflict.
//!
//! # Merge rules
//!
//! | What happened | Result |
//! |---|---|
//! | The same note was edited on two Macs | The newer edit keeps the note. The other becomes a conflict copy: a new note in the same folder with the unchanged text, which names the note it belongs to. |
//! | A new title and a new text | The same. The app takes the title from the first line, so the two are one text. |
//! | The same edit on both | No conflict. |
//! | A move and an edit | Both are kept. |
//! | Two moves of a note or folder | The one that reached the server first stays. |
//! | Two names for a folder | The same. The other name is reported in [`Changes::lost_names`]. |
//! | A was moved into B, and B into A | The one with the lowest id is shown at the top level, with the other inside. Moving either one out settles it. |
//! | A note or folder was changed on one Mac and deleted on another | It comes back, with the change. |
//! | A folder was deleted while another Mac put something in it | The folder stays deleted. What was put in it is shown at the top level. |
//!
//! **One conflict makes one copy.** The copy's id is computed from the losing text, with
//! the vault key, so two Macs that make a copy of the same text make the same record.
//!
//! **Which edit is newer** goes by the edited dates, which come from the Macs' clocks. A
//! date is believed only if it isn't before the one of the version that both edits were
//! made from, and not more than five minutes ahead of the clock of the Mac that merges.
//! If either isn't believed, or both are the same, the version on the server keeps the
//! note. A clock can be wrong without tripping these checks. That can swap which text
//! becomes the copy. Both texts survive.
//!
//! # When not everything fits
//!
//! What an account can store grows with its age, so a big vault doesn't fit at first. A
//! sync sends what there is room for, the most recently edited notes first, and
//! [`Report::is_storage_full`] says that something was left out. Nothing remembers what that
//! was: the next sync looks at what the server doesn't have, as always. `Vault::next_push`
//! has the order, and what letters from others may take up.
//!
//! # What the server can and can't do
//!
//! Only a marker that opens with the vault key deletes anything; the server's `deleted`
//! flag is never looked at. A record that this Mac can't read changes nothing here. It is
//! kept, counted in [`Report::unreadable`] and tried again after an app update, and until
//! then this Mac's version of it isn't pushed.
//!
//! Each vault on the server has an id. If it isn't the one that this Mac's cursor is from,
//! the vault was lost, and the server has an empty one or what other Macs have sent since.
//! Everything is then pulled from the start, and whatever is missing is pushed again. Notes
//! that didn't change are recognized on every Mac, so they make no copies. A deletion marker
//! isn't pushed until the note comes back from a Mac that hadn't heard of it.
//!
//! A cursor beyond the end of the server's changes, or a different ciphertext at the
//! saved cursor, does the same. If that record has changed again, the server no longer has
//! the old sequence to compare. So a vault that is restored has to get a new id.
//!
//! If the server has an older version of a record than this Mac has seen, the older one is
//! ignored and [`Report::server_went_back`] is set. This happens if its database was
//! restored from a backup. Everything is then pulled from the start, and this Mac's newer
//! versions and whatever is missing are pushed again. If the older version isn't among
//! the 64 that this Mac's was made from, it is treated as an edit, because it can be one:
//! at worst that makes a conflict copy that nobody needed.
//!
//! # The first sync, another account and another key
//!
//! A vault that never synced, or last synced with another account, starts from nothing:
//! it gets everything the account has and pushes everything it holds itself. Notes on both
//! sides are put together. Folders are compared by id and not by name, so there can be two
//! called "Work".
//!
//! `Vault::change_key` also makes syncing start from nothing, because it changes every
//! ciphertext. It is only needed when a Mac signs in to an account with another vault key:
//!
//! - **First sign-in with existing notes:** nothing was pushed yet, so nothing is lost.
//!   The notes join the account's under its key.
//! - **Signing out and in to the same account:** the key is the same, so it isn't called,
//!   and syncing goes on where it was.
//! - **Signing in to another account:** the notes on this Mac join that one too. The old
//!   account keeps what was pushed to it, under its own key. Deletions that weren't
//!   pushed are forgotten, so signing in to the old account again brings those notes back.
//!   Notes that didn't change meanwhile are recognized and make no conflict copies.

use std::collections::HashSet;

use rolltop_client::Client;
use rolltop_vault::{Vault, VaultError};
use rolltop_wire::ApiError;
use rolltop_wire::account::{AccountId, Session};
use rolltop_wire::vault::{
    MAX_VERSION, PullResponse, PushRequest, PushResponse, PushResult, Storage,
};

pub use rolltop_vault::sync::{Changes, Conflict, LostName};

/// How often to pull and push again because another Mac was faster. After that, the rest
/// waits for the next sync.
const MAX_ROUNDS: usize = 5;

/// Why a sync stopped. What it did until then is kept, and the next one goes on from
/// there. None of these loses anything.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// No answer from the server.
    #[error("the server can't be reached: {0}")]
    Offline(String),
    /// The session has ended: the password was changed on another Mac, for example.
    #[error("the session has ended")]
    SignedOut,
    #[error("too many requests; wait {retry_after_seconds} seconds")]
    RateLimited { retry_after_seconds: u32 },
    /// The server has a problem.
    #[error("syncing isn't available right now")]
    Unavailable,
    /// The server's answer made no sense, perhaps because this app is too old.
    #[error("the server gave an unexpected answer")]
    UnexpectedAnswer,
    /// The vault was closed during the sync.
    #[error("the vault is closed")]
    Closed,
    /// The vault failed. `WrongKey`: it has another key than the account's records.
    /// `NotSyncing`: its key was changed during the sync.
    #[error(transparent)]
    Vault(#[from] VaultError),
}

impl From<rolltop_client::Error> for Error {
    fn from(error: rolltop_client::Error) -> Self {
        use rolltop_client::Error as E;
        match error {
            E::Connection(message) => Self::Offline(message),
            E::Api(ApiError::Unauthorized) => Self::SignedOut,
            E::Api(ApiError::RateLimited {
                retry_after_seconds,
            }) => Self::RateLimited {
                retry_after_seconds,
            },
            E::Api(ApiError::Unavailable | ApiError::Internal) => Self::Unavailable,
            _ => Self::UnexpectedAnswer,
        }
    }
}

/// What is left to say after a sync that got through.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Report {
    /// How many of this Mac's changes the server doesn't have, whatever the reason. The
    /// next sync tries them again.
    pub waiting: u32,
    /// Notes that can't sync because they are too large. Included in `waiting`.
    pub too_large: Vec<rolltop_vault::uuid::Uuid>,
    /// There is no room in the account for some of the changes. [`Storage`] says whether
    /// that is the account's limit, which can grow, or the whole server. Deleting notes
    /// makes room below the limit.
    pub is_storage_full: bool,
    /// How much the account stores. `None` if an older server had nothing to say.
    pub storage: Option<Storage>,
    /// How many of the account's records this Mac can't read.
    pub unreadable: u32,
    /// The server had lost something that it had before. This Mac has put back what it
    /// could.
    pub server_went_back: bool,
}

/// The server, for one account.
pub trait Server {
    fn pull(&self, cursor: u64) -> rolltop_client::Result<PullResponse>;
    fn push(&self, request: &PushRequest) -> rolltop_client::Result<PushResponse>;
}

/// The real server, with the session of a signed-in account.
pub struct SignedInServer<'a> {
    pub client: &'a Client,
    pub session: &'a Session,
}

impl Server for SignedInServer<'_> {
    fn pull(&self, cursor: u64) -> rolltop_client::Result<PullResponse> {
        self.client.pull(&self.session.token, cursor)
    }

    fn push(&self, request: &PushRequest) -> rolltop_client::Result<PushResponse> {
        self.client.push(&self.session.token, request)
    }
}

/// The vault on this Mac. A sync never holds it while it waits for the server, so the
/// user can go on writing.
pub trait SharedVault {
    /// Runs `work` on the vault while nothing else uses it. `None` if it is closed.
    fn with<T>(&self, work: impl FnOnce(&mut Vault) -> T) -> Option<T>;
}

/// Syncs once. Only one sync of a vault may run at a time.
///
/// `on_change` is called right after another Mac's changes are in the vault, perhaps
/// several times, and also if the sync fails later. The vault isn't locked then.
pub fn sync(
    vault: &impl SharedVault,
    server: &impl Server,
    account: &AccountId,
    on_change: impl Fn(Changes),
) -> Result<Report, Error> {
    let mut run = Run {
        vault,
        server,
        account,
        on_change,
        report: Report::default(),
        no_room: HashSet::new(),
        lacks_room: false,
        has_restarted: false,
        is_pull_due: false,
    };
    run.run()?;
    let status = run.with(|vault| vault.sync_status(account))?;
    Ok(Report {
        waiting: status.waiting,
        too_large: status.too_large,
        unreadable: status.unreadable,
        is_storage_full: run.lacks_room,
        ..run.report
    })
}

/// One sync.
struct Run<'a, V, S, F> {
    vault: &'a V,
    server: &'a S,
    account: &'a AccountId,
    on_change: F,
    report: Report,
    /// What the server had no room for.
    no_room: HashSet<rolltop_vault::uuid::Uuid>,
    /// Whether changes were left out for lack of room, the last time this chose some.
    lacks_room: bool,
    /// Whether this sync has already pulled from the start because the server went back.
    has_restarted: bool,
    /// Nothing may be pushed before the next pull.
    is_pull_due: bool,
}

impl<V: SharedVault, S: Server, F: Fn(Changes)> Run<'_, V, S, F> {
    fn with<T>(
        &self,
        work: impl FnOnce(&mut Vault) -> rolltop_vault::Result<T>,
    ) -> Result<T, Error> {
        Ok(self.vault.with(work).ok_or(Error::Closed)??)
    }

    fn tell(&self, changes: Changes) {
        if !changes.is_empty() {
            (self.on_change)(changes);
        }
    }

    fn run(&mut self) -> Result<(), Error> {
        let changes = self.with(|vault| vault.start_sync(self.account))?;
        self.tell(changes);
        for _ in 0..MAX_ROUNDS {
            // Before pulling: the answer says which changes the server already has.
            if let Some(push) = self.with(|vault| vault.unanswered_push(self.account))? {
                self.push(&push)?;
            }
            self.pull()?;
            // The server said it has a newer version of something, but didn't send it.
            if self.with(|vault| vault.is_missing_versions(self.account))? && !self.has_restarted {
                self.report.server_went_back = true;
                self.restart()?;
                self.pull()?;
            }
            if self.push_changes()? {
                return Ok(());
            }
        }
        Ok(())
    }

    /// Pulls until there is no more.
    fn pull(&mut self) -> Result<(), Error> {
        loop {
            let cursor = self.with(|vault| vault.sync_cursor())?;
            let page = match self.server.pull(cursor) {
                Err(rolltop_client::Error::Api(ApiError::CursorAhead)) if cursor > 0 => {
                    self.report.server_went_back = true;
                    self.restart()?;
                    continue;
                }
                result => result?,
            };
            let (next, more) = (page.cursor, page.more);
            self.report.storage = page.storage.or(self.report.storage);
            let has_records = !page.records.is_empty();
            if next > MAX_VERSION
                || next < cursor
                || (next > cursor) != has_records
                || (more && !has_records)
                || page
                    .records
                    .iter()
                    .any(|record| !(1..=MAX_VERSION).contains(&record.version))
            {
                return Err(Error::UnexpectedAnswer);
            }
            let applied = self.with(|vault| vault.apply_page(self.account, cursor, page))?;
            self.tell(applied.changes);
            if applied.is_cursor_void {
                self.report.server_went_back = true;
                self.restart()?;
                continue;
            }
            if applied.server_went_back {
                self.report.server_went_back = true;
                // It may have lost more than what this page shows.
                if !self.has_restarted {
                    self.restart()?;
                    continue;
                }
            }
            // The cursor is another one if the pull was started over meanwhile.
            if !more && self.with(|vault| vault.sync_cursor())? == next {
                self.is_pull_due = false;
                return Ok(());
            }
        }
    }

    fn restart(&mut self) -> Result<(), Error> {
        if self.has_restarted {
            return Err(Error::UnexpectedAnswer);
        }
        self.has_restarted = true;
        self.with(|vault| vault.restart_pull(self.account))
    }

    /// Pushes everything that is waiting. Returns whether that worked without another Mac
    /// having been faster.
    fn push_changes(&mut self) -> Result<bool, Error> {
        let mut is_done = true;
        loop {
            let next = self
                .with(|vault| vault.next_push(self.account, &self.no_room, self.report.storage))?;
            self.lacks_room = next.lacks_room;
            let Some(push) = next.request else {
                return Ok(is_done);
            };
            is_done &= self.push(&push)?;
            if self.is_pull_due {
                return Ok(false);
            }
        }
    }

    /// Sends one push. Returns whether the server had nothing newer.
    fn push(&mut self, push: &PushRequest) -> Result<bool, Error> {
        let answer = self.server.push(push)?;
        let invalid_sequence = answer.results.iter().any(|result| {
            matches!(result, PushResult::Accepted { seq } if !(1..=MAX_VERSION).contains(seq))
        });
        if invalid_sequence || answer.results.len() != push.records.len() {
            return Err(Error::UnexpectedAnswer);
        }
        let finished = self.with(|vault| vault.finish_push(self.account, push, &answer.results))?;
        self.report.storage = Some(answer.storage);
        self.no_room.extend(finished.no_room);
        if finished.server_went_back {
            self.report.server_went_back = true;
            self.is_pull_due = true;
            if !self.has_restarted {
                self.restart()?;
            }
        }
        if answer.results.contains(&PushResult::Unknown) {
            return Err(Error::UnexpectedAnswer);
        }
        Ok(!finished.is_stale)
    }
}
