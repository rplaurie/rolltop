//! What the vault knows about an account's server, and how it takes in changes from
//! there. `rolltop-sync` has the merge rules and talks to the server; `rolltop-wire` has
//! the protocol.
//!
//! A record that no server knows has no row in `sync_records`, so without an account that
//! table stays empty. For the others the row holds:
//!
//! | Columns | |
//! |---|---|
//! | `server_version` | The version the server has, as far as this Mac knows. 0: none. |
//! | `base_version`, `base` | The version that this Mac's own was made from. `base` is null if this Mac's own is that very version. |
//! | `sent_…` | The version that was sent and not answered yet, exactly as it was sent. `sent_refused`: the server answered that it has another one, which hasn't been pulled yet. |
//! | `marker_…` | The deletion marker, if this Mac has deleted the record or knows that it is deleted. |
//! | `held_…` | A version from the server that this Mac can't read. Until it can, or gets a newer one, it doesn't push this record. |
//!
//! A record has to be pushed if its version is above `server_version`. `meta` holds the
//! account, which vault the server has for it, and the cursor.
//!
//! Each step is one transaction, so a crash between any two of them leaves a state that
//! the next sync goes on from. The user can also change notes between any two steps.

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};

use rolltop_crypto::{CryptoError, RecordKey, derive_record_id, open_record};
use rolltop_wire::account::AccountId;
use rolltop_wire::vault::{
    Ciphertext, CursorTag, MAX_BATCH_BYTES, MAX_PUSH_RECORDS, PullResponse, PushRecord,
    PushRequest, PushResult, RecordId, STORED_OVERHEAD, Storage, VaultId,
};
use rusqlite::{Connection, OptionalExtension, Row, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::history::{History, Includes, Rev};
use crate::mail::Mailbox;
use crate::merge::{Side, merge};
use crate::{
    Kind, Millis, Note, Payload, RecordKind, Result, Vault, VaultError, seal_payload,
    version_to_sql,
};

pub(crate) const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS sync_records (
    id BLOB PRIMARY KEY NOT NULL CHECK (length(id) = 16),
    server_version INTEGER NOT NULL DEFAULT 0,
    base_version INTEGER NOT NULL DEFAULT 0,
    sent_base_version INTEGER,
    sent_version INTEGER,
    sent_deleted INTEGER NOT NULL DEFAULT 0,
    sent_refused INTEGER NOT NULL DEFAULT 0,
    marker_version INTEGER,
    held_version INTEGER,
    base BLOB,
    sent BLOB,
    marker BLOB,
    held BLOB
) WITHOUT ROWID;";

/// What a sync changed in this vault. Other records can have moved too: whatever was in a
/// folder that is gone now is at the top level. So read the tree again.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Changes {
    /// Notes and folders that are new or look different.
    pub changed: Vec<Uuid>,
    /// Those of `changed` that are notes this Mac already had, with another text now. An
    /// editor that shows one has to load it again.
    pub rewritten: Vec<Uuid>,
    /// Notes and folders that are gone.
    pub deleted: Vec<Uuid>,
    pub conflicts: Vec<Conflict>,
    pub lost_names: Vec<LostName>,
    /// Letters that are new, look different or are gone.
    pub letters: Vec<Uuid>,
    /// The same for contacts.
    pub contacts: Vec<Uuid>,
    /// The same for drafts, also for those that are notes now.
    pub drafts: Vec<Uuid>,
}

impl Changes {
    pub fn is_empty(&self) -> bool {
        self.changed.is_empty()
            && self.deleted.is_empty()
            && self.letters.is_empty()
            && self.contacts.is_empty()
            && self.drafts.is_empty()
    }
}

/// Two Macs edited a note at the same time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Conflict {
    pub note: Uuid,
    /// The new note with the text that didn't stay in `note`.
    pub copy: Uuid,
}

/// Two Macs renamed a folder at the same time, and this Mac's name didn't stay.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LostName {
    pub folder: Uuid,
    pub name: String,
}

/// The result of [`Vault::apply_page`].
#[derive(Debug, Default)]
pub struct AppliedPage {
    pub changes: Changes,
    /// The cursor is from another vault than the one that the server has now, or describes a
    /// different write there. Nothing was applied.
    pub is_cursor_void: bool,
    /// The server sent an older version of something than this Mac got from it before.
    pub server_went_back: bool,
}

/// The result of [`Vault::next_push`].
#[derive(Debug, Default, PartialEq, Eq)]
pub struct NextPush {
    pub request: Option<PushRequest>,
    /// Whether changes were left out because there is no room for them.
    pub lacks_room: bool,
}

/// The result of [`Vault::finish_push`].
#[derive(Debug, Default, PartialEq, Eq)]
pub struct FinishedPush {
    /// The server has something newer. Pull it.
    pub is_stale: bool,
    /// The server lost a version that it had confirmed.
    pub server_went_back: bool,
    /// Records that the account has no room for.
    pub no_room: Vec<Uuid>,
}

/// How far syncing has come.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct SyncStatus {
    /// How many changes the server doesn't have yet, including those in `too_large`.
    pub waiting: u32,
    /// Notes, folders and letters that are too large for the server. A note within
    /// [`crate::MAX_NOTE_BYTES`] can be, if most of it is line breaks, quotes and
    /// backslashes.
    pub too_large: Vec<Uuid>,
    /// How many of the server's records this Mac can't read. They may be damaged, or
    /// from a newer version of the app.
    pub unreadable: u32,
}

/// How much of a vault an account's server has.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Backup {
    /// Notes, folders and letters whose current version the server has confirmed. One that was
    /// edited since doesn't count, and neither does one of which the server now has a version
    /// that this Mac can't read. Drafts count as letters.
    pub notes: u32,
    pub folders: u32,
    pub letters: u32,
    /// How many changes the server hasn't confirmed, as in [`SyncStatus::waiting`]. Deletions
    /// and contacts are changes too.
    pub waiting: u32,
}

/// The plaintext of a deletion marker. Only a Mac with the vault key can make one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Marker {
    /// What was deleted. A record that isn't deleted doesn't have this field.
    deleted: RecordKind,
    /// Where it was and when it was made, in case it comes back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    parent_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    created_at: Option<Millis>,
    #[serde(default, skip_serializing_if = "History::is_empty")]
    history: History,
}

impl Marker {
    pub fn new(deleted: RecordKind, parent_id: Option<Uuid>, created_at: Option<Millis>) -> Self {
        Self {
            deleted,
            parent_id,
            created_at,
            history: History::default(),
        }
    }
}

/// How far a page goes.
struct PageEnd {
    vault_id: VaultId,
    /// `None` if the page is empty.
    cursor: Option<(u64, CursorTag)>,
}

enum Contents {
    Live(Payload),
    Deleted(Marker),
}

/// A decrypted version of a record.
struct Opened {
    contents: Contents,
    rev: Rev,
}

impl Opened {
    fn new(key: &RecordKey, id: Uuid, sealed: &Sealed) -> Result<Self, CryptoError> {
        let plain = open_record(key, id.as_bytes(), sealed.version, &sealed.bytes)?;
        let contents = match Payload::parse(&plain) {
            Ok(payload) => Contents::Live(payload),
            Err(_) => Contents::Deleted(
                serde_json::from_slice(&plain).map_err(|_| CryptoError::Malformed)?,
            ),
        };
        Ok(Self {
            contents,
            rev: Rev::of(id, sealed.version, &plain),
        })
    }

    fn history(&self) -> &History {
        match &self.contents {
            Contents::Live(payload) => &payload.history,
            Contents::Deleted(marker) => &marker.history,
        }
    }

    fn payload(&self) -> Option<&Payload> {
        match &self.contents {
            Contents::Live(payload) => Some(payload),
            Contents::Deleted(_) => None,
        }
    }
}

/// One version of a record, as it is stored and sent.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Sealed {
    version: u64,
    bytes: Vec<u8>,
}

struct Sent {
    base_version: u64,
    sealed: Sealed,
    is_deleted: bool,
    is_refused: bool,
}

/// A row of `sync_records`.
#[derive(Default)]
struct SyncRow {
    server_version: u64,
    base_version: u64,
    base: Option<Vec<u8>>,
    sent: Option<Sent>,
    marker: Option<Sealed>,
    held: Option<Sealed>,
}

fn version_from_sql(version: i64) -> u64 {
    version.try_into().unwrap_or(0)
}

impl SyncRow {
    fn load(conn: &Connection, id: Uuid) -> Result<Option<Self>> {
        let version = |row: &Row<'_>, column: &str| -> rusqlite::Result<Option<u64>> {
            Ok(row.get::<_, Option<i64>>(column)?.map(version_from_sql))
        };
        let sealed = |row: &Row<'_>, version_column: &str, column: &str| {
            let bytes: Option<Vec<u8>> = row.get(column)?;
            Ok::<_, rusqlite::Error>(
                version(row, version_column)?
                    .zip(bytes)
                    .map(|(version, bytes)| Sealed { version, bytes }),
            )
        };
        let mut query = conn.prepare_cached("SELECT * FROM sync_records WHERE id = ?1")?;
        let row = query.query_row(params![id.as_bytes()], |row| {
            Ok(Self {
                server_version: version(row, "server_version")?.unwrap_or(0),
                base_version: version(row, "base_version")?.unwrap_or(0),
                base: row.get("base")?,
                sent: match sealed(row, "sent_version", "sent")? {
                    Some(sealed) => Some(Sent {
                        base_version: version(row, "sent_base_version")?.unwrap_or(0),
                        sealed,
                        is_deleted: row.get("sent_deleted")?,
                        is_refused: row.get("sent_refused")?,
                    }),
                    None => None,
                },
                marker: sealed(row, "marker_version", "marker")?,
                held: sealed(row, "held_version", "held")?,
            })
        });
        Ok(row.optional()?)
    }

    /// Whether the server never had the record and hasn't been asked to store it.
    fn says_nothing(&self) -> bool {
        self.server_version == 0
            && self.base_version == 0
            && self.sent.is_none()
            && self.held.is_none()
            // Of a letter that was deleted before the first sync.
            && self.marker.is_none()
    }

    /// Stores the row, or removes it if it says nothing.
    fn save(&self, tx: &Transaction<'_>, id: Uuid) -> Result<()> {
        if self.says_nothing() {
            tx.prepare_cached("DELETE FROM sync_records WHERE id = ?1")?
                .execute(params![id.as_bytes()])?;
            return Ok(());
        }
        let version = |sealed: Option<&Sealed>| sealed.map(|sealed| version_to_sql(sealed.version));
        let sent = self.sent.as_ref();
        tx.prepare_cached(
            "REPLACE INTO sync_records
               (id, server_version, base_version, sent_base_version, sent_version, sent_deleted,
                sent_refused, marker_version, held_version, base, sent, marker, held)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
        )?
        .execute(params![
            id.as_bytes(),
            version_to_sql(self.server_version),
            version_to_sql(self.base_version),
            sent.map(|sent| version_to_sql(sent.base_version)),
            version(sent.map(|sent| &sent.sealed)),
            sent.is_some_and(|sent| sent.is_deleted),
            sent.is_some_and(|sent| sent.is_refused),
            version(self.marker.as_ref()),
            version(self.held.as_ref()),
            self.base,
            sent.map(|sent| &sent.sealed.bytes),
            self.marker.as_ref().map(|marker| &marker.bytes),
            self.held.as_ref().map(|held| &held.bytes),
        ])?;
        Ok(())
    }
}

/// This Mac's own version of a record: the stored note or folder, or its marker.
pub(crate) fn own_version(conn: &Connection, id: Uuid) -> Result<Option<Sealed>> {
    let sealed = |row: &Row<'_>| {
        Ok(Sealed {
            version: version_from_sql(row.get(0)?),
            bytes: row.get(1)?,
        })
    };
    let live = conn
        .prepare_cached("SELECT version, ciphertext FROM records WHERE id = ?1")?
        .query_row(params![id.as_bytes()], sealed)
        .optional()?;
    if live.is_some() {
        return Ok(live);
    }
    Ok(conn
        .prepare_cached(
            "SELECT marker_version, marker FROM sync_records
             WHERE id = ?1 AND marker IS NOT NULL",
        )?
        .query_row(params![id.as_bytes()], sealed)
        .optional()?)
}

// ---- What the user's own changes do ----

/// Call this before changing or deleting a record. If a server knows it, this keeps the
/// version that the change is made from, and returns the history of the new one.
pub(crate) fn before_change(
    tx: &Transaction<'_>,
    key: &RecordKey,
    id: Uuid,
) -> Result<Option<History>> {
    let row: Option<(i64, bool, Option<i64>)> = tx
        .prepare_cached(
            "SELECT base_version, base IS NOT NULL, sent_version FROM sync_records WHERE id = ?1",
        )?
        .query_row(params![id.as_bytes()], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .optional()?;
    let Some((base_version, has_base, sent_version)) = row else {
        return Ok(None);
    };
    let Some(own) = own_version(tx, id)? else {
        return Ok(Some(History::default()));
    };
    let is_base = own.version == version_from_sql(base_version);
    if is_base && !has_base {
        tx.execute(
            "UPDATE sync_records SET base = ?2 WHERE id = ?1",
            params![id.as_bytes(), own.bytes],
        )?;
    }
    let Ok(opened) = Opened::new(key, id, &own) else {
        return Ok(Some(History::default()));
    };
    let history = opened.history().clone();
    let is_sent = sent_version.map(version_from_sql) == Some(own.version);
    Ok(Some(if is_base || is_sent {
        history.and(opened.rev)
    } else {
        // No other Mac ever saw that version.
        history
    }))
}

/// Call this before deleting version `version` of the record `id`. Leaves the marker if a
/// server knows the record, and always for a letter: another of the user's Macs may have got
/// the same letter, and will send it to the account.
pub(crate) fn before_delete(
    tx: &Transaction<'_>,
    key: &RecordKey,
    id: Uuid,
    version: u64,
    marker: Marker,
) -> Result<()> {
    let history = before_change(tx, key, id)?;
    if history.is_none() && marker.deleted != RecordKind::Letter {
        return Ok(());
    }
    let marker = Marker {
        history: history.unwrap_or_default(),
        ..marker
    };
    let version = version + 1;
    tx.execute(
        "INSERT INTO sync_records (id, marker_version, marker) VALUES (?1, ?2, ?3)
         ON CONFLICT (id) DO UPDATE
           SET marker_version = excluded.marker_version, marker = excluded.marker",
        params![
            id.as_bytes(),
            version_to_sql(version),
            seal_payload(key, id, version, &marker)
        ],
    )?;
    Ok(())
}

/// Call this before storing the record `id`, which doesn't exist. Returns the version of
/// its marker if it was deleted, or 0.
pub(crate) fn remove_marker(tx: &Transaction<'_>, id: Uuid) -> Result<u64> {
    let version: Option<i64> = tx
        .prepare_cached(
            "SELECT marker_version FROM sync_records WHERE id = ?1 AND marker IS NOT NULL",
        )?
        .query_row(params![id.as_bytes()], |row| row.get(0))
        .optional()?;
    let Some(version) = version else { return Ok(0) };
    tx.execute(
        "UPDATE sync_records SET marker = NULL, marker_version = NULL WHERE id = ?1",
        params![id.as_bytes()],
    )?;
    Ok(version_from_sql(version))
}

/// Forgets a damaged record that is being removed from this Mac only. If a server has it,
/// everything is pulled again, which brings back the good copy.
pub(crate) fn forget_record(tx: &Transaction<'_>, id: Uuid) -> Result<()> {
    let known = tx.execute(
        "DELETE FROM sync_records WHERE id = ?1",
        params![id.as_bytes()],
    )?;
    if known > 0 {
        start_over(tx)?;
    }
    Ok(())
}

/// Forgets the account and everything about its server.
pub(crate) fn forget_all(tx: &Transaction<'_>) -> Result<()> {
    tx.execute_batch(
        "DELETE FROM sync_records;
         DELETE FROM meta WHERE name IN ('sync_account', 'sync_vault', 'sync_cursor', 'sync_tag');",
    )?;
    Ok(())
}

/// Makes the next pull get everything. What it doesn't bring is missing on the server, and
/// gets pushed again.
fn start_over(tx: &Transaction<'_>) -> Result<()> {
    tx.execute(
        "DELETE FROM meta WHERE name IN ('sync_vault', 'sync_cursor', 'sync_tag')",
        [],
    )?;
    tx.execute_batch(
        "UPDATE sync_records SET sent = NULL, sent_version = NULL, sent_refused = 0
           WHERE sent_refused;
         UPDATE sync_records SET server_version = 0;",
    )?;
    Ok(())
}

/// Whether what this Mac knows about the server is about another vault than `current`: the
/// account's vault was lost, for example.
fn is_other_vault(conn: &Connection, current: &VaultId) -> Result<bool> {
    let known = conn
        .query_row(
            "SELECT value FROM meta WHERE name = 'sync_vault'",
            [],
            |row| row.get(0),
        )
        .optional()?
        .map(VaultId::from_bytes);
    if let Some(known) = known {
        return Ok(known != *current);
    }
    // Before the first pull there is nothing to know. If there is, an older version of the app
    // synced last, with a server that didn't have ids for vaults.
    Ok(conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM meta WHERE name = 'sync_cursor')
           OR EXISTS (SELECT 1 FROM sync_records WHERE server_version > 0)",
        [],
        |row| row.get(0),
    )?)
}

fn set_cursor(tx: &Transaction<'_>, cursor: u64, tag: &CursorTag) -> Result<()> {
    tx.execute(
        "REPLACE INTO meta (name, value) VALUES ('sync_tag', ?1)",
        params![tag.as_bytes()],
    )?;
    tx.execute(
        "REPLACE INTO meta (name, value) VALUES ('sync_cursor', ?1)",
        params![version_to_sql(cursor)],
    )?;
    Ok(())
}

impl Vault {
    /// A transaction of a sync with `account`.
    fn sync_transaction(&mut self, account: &AccountId) -> Result<Transaction<'_>> {
        if self.sync_account()?.as_ref() != Some(account) {
            return Err(VaultError::NotSyncing);
        }
        Ok(self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?)
    }

    fn sync_account(&self) -> Result<Option<AccountId>> {
        let query = "SELECT value FROM meta WHERE name = 'sync_account'";
        let id = self
            .conn
            .query_row(query, [], |row| row.get(0))
            .optional()?;
        Ok(id.map(AccountId::from_bytes))
    }

    /// Call this first. The other methods for syncing fail with
    /// [`VaultError::NotSyncing`] for any other account.
    ///
    /// If the vault last synced with another account, or never did, this forgets
    /// everything about that account's server, but no notes or folders.
    pub fn start_sync(&mut self, account: &AccountId) -> Result<Changes> {
        let last = self.sync_account()?;
        if last.as_ref() != Some(account) {
            let tx = self.conn.transaction()?;
            // Before the first sync, all there can be is markers of deleted letters.
            if last.is_some() {
                forget_all(&tx)?;
            }
            tx.execute(
                "INSERT INTO meta (name, value) VALUES ('sync_account', ?1)",
                params![account.as_bytes()],
            )?;
            tx.commit()?;
        }
        self.retry_held_records(account)
    }

    /// Takes in the server's records that couldn't be read before and now can, because
    /// the app was updated.
    fn retry_held_records(&mut self, account: &AccountId) -> Result<Changes> {
        let held: Vec<(Uuid, Sealed)> = self
            .conn
            .prepare("SELECT id, held_version, held FROM sync_records WHERE held IS NOT NULL")?
            .query_map([], |row| {
                let version = version_from_sql(row.get(1)?);
                let bytes = row.get(2)?;
                Ok((Uuid::from_bytes(row.get(0)?), Sealed { version, bytes }))
            })?
            .collect::<rusqlite::Result<_>>()?;
        let readable: Vec<_> = (held.into_iter())
            .filter(|(id, sealed)| Opened::new(&self.key, *id, sealed).is_ok())
            .collect();
        if readable.is_empty() {
            return Ok(Changes::default());
        }
        Ok(self.take_in(account, None, readable)?.changes)
    }

    /// Where the next pull starts.
    pub fn sync_cursor(&self) -> Result<u64> {
        let query = "SELECT value FROM meta WHERE name = 'sync_cursor'";
        let cursor = self
            .conn
            .query_row(query, [], |row| row.get(0))
            .optional()?;
        Ok(cursor.map_or(0, version_from_sql))
    }

    /// Makes the next pull start from the beginning, because the server went back to an
    /// earlier state. Changes that it lost are pushed again after that pull.
    pub fn restart_pull(&mut self, account: &AccountId) -> Result<()> {
        let tx = self.sync_transaction(account)?;
        start_over(&tx)?;
        tx.commit()?;
        Ok(())
    }

    /// Takes in a page that was pulled from `cursor`, and merges it with this Mac's own
    /// changes. Does nothing if the pull has started over since.
    pub fn apply_page(
        &mut self,
        account: &AccountId,
        cursor: u64,
        page: PullResponse,
    ) -> Result<AppliedPage> {
        if self.sync_cursor()? != cursor {
            return Ok(AppliedPage::default());
        }
        let is_reused = match page.at_cursor {
            Some(tag) => self.conn.query_row(
                "SELECT EXISTS (SELECT 1 FROM meta WHERE name = 'sync_tag' AND value != ?1)",
                params![tag.as_bytes()],
                |row| row.get(0),
            )?,
            None => false,
        };
        if is_reused || is_other_vault(&self.conn, &page.vault_id)? {
            return Ok(AppliedPage {
                is_cursor_void: true,
                ..Default::default()
            });
        }
        let tag = page
            .records
            .last()
            .map(|record| record.ciphertext.cursor_tag());
        let records = (page.records.into_iter())
            .map(|record| {
                let sealed = Sealed {
                    version: record.version,
                    bytes: record.ciphertext.as_bytes().to_vec(),
                };
                (Uuid::from_bytes(*record.id.as_bytes()), sealed)
            })
            .collect();
        let end = PageEnd {
            vault_id: page.vault_id,
            cursor: tag.map(|tag| (page.cursor, tag)),
        };
        self.take_in(account, Some(end), records)
    }

    /// Takes in records, and stores where the page with them ends.
    fn take_in(
        &mut self,
        account: &AccountId,
        end: Option<PageEnd>,
        records: Vec<(Uuid, Sealed)>,
    ) -> Result<AppliedPage> {
        let key = self.key.clone();
        let now = self.now();
        let tx = self.sync_transaction(account)?;
        let mut incoming = Incoming {
            tx: &tx,
            key,
            now,
            touched: HashMap::new(),
            page: AppliedPage::default(),
        };
        for (id, sealed) in records {
            incoming.take_in(id, sealed)?;
        }
        let Incoming {
            touched, mut page, ..
        } = incoming;
        if let Some(end) = end {
            tx.execute(
                "REPLACE INTO meta (name, value) VALUES ('sync_vault', ?1)",
                params![end.vault_id.as_bytes()],
            )?;
            if let Some((cursor, tag)) = end.cursor {
                set_cursor(&tx, cursor, &tag)?;
            }
        }
        tx.commit()?;

        for (id, touched) in touched {
            self.unreadable.remove(&id);
            let existed = self.nodes.contains_key(&id);
            let mail_before = self.mail.kind(id);
            let was_draft = self.drafts.contains(id);
            self.hide(id);
            let kind = touched.now.as_ref().map(|(payload, _)| payload.kind);
            if let Some((payload, version)) = &touched.now {
                self.show(id, payload, *version);
            }
            let changes = &mut page.changes;
            let is_draft = kind == Some(RecordKind::Draft);
            if (was_draft || is_draft) && touched.looks_different {
                changes.drafts.push(id);
            }
            if is_draft && existed {
                // The note was deleted, and its text came back from a Mac where it was still a
                // draft.
                changes.deleted.push(id);
            }
            match kind.or(mail_before) {
                Some(RecordKind::Letter) if touched.looks_different => changes.letters.push(id),
                Some(RecordKind::Contact) if touched.looks_different => changes.contacts.push(id),
                Some(RecordKind::Letter | RecordKind::Contact | RecordKind::Draft) => {}
                Some(RecordKind::Note | RecordKind::Folder) => {
                    if touched.looks_different {
                        changes.changed.push(id);
                    }
                    if touched.is_rewritten && existed {
                        changes.rewritten.push(id);
                    }
                }
                None if existed => changes.deleted.push(id),
                None => {}
            }
        }
        self.repair_tree();
        Ok(page)
    }

    /// The push that hasn't been answered yet, with exactly the bytes that were sent.
    /// Send it again before anything else.
    pub fn unanswered_push(&mut self, account: &AccountId) -> Result<Option<PushRequest>> {
        let tx = self.sync_transaction(account)?;
        let records = tx
            .prepare(
                "SELECT id, sent_base_version, sent_version, sent_deleted, sent
                 FROM sync_records WHERE sent IS NOT NULL AND NOT sent_refused",
            )?
            .query_map([], |row| {
                Ok(PushRecord {
                    id: RecordId::from_bytes(row.get(0)?),
                    base_version: version_from_sql(row.get(1)?),
                    version: version_from_sql(row.get(2)?),
                    deleted: row.get(3)?,
                    ciphertext: Ciphertext::new(row.get(4)?)
                        .ok_or(rusqlite::Error::InvalidQuery)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok((!records.is_empty()).then_some(PushRequest { records }))
    }

    /// Whether the server refused something for a newer version that hasn't come. After a
    /// complete pull that can't be, unless the server lost it.
    pub fn is_missing_versions(&mut self, account: &AccountId) -> Result<bool> {
        let tx = self.sync_transaction(account)?;
        let query = "SELECT EXISTS (SELECT 1 FROM sync_records WHERE sent_refused)";
        Ok(tx.query_row(query, [], |row| row.get(0))?)
    }

    /// Chooses changes for a push and keeps them as sent. Deletions come first, because
    /// they make room. Then come folders and contacts, which are small, then notes with the
    /// last edited first, then letters.
    ///
    /// `skip` has records that the server has refused for lack of room. What doesn't fit
    /// into `storage`, the server's latest word on it, isn't sent either.
    ///
    /// **Letters from others may take up only half of the account's storage,** counting those
    /// that are there already. Otherwise a stranger could write so much that there is no room
    /// left for the user's notes. The server can't enforce this, because it can't tell a
    /// letter from a note. Letters that the user has sent are their own words, and nobody else
    /// can make more of them, so they may use all of it, like notes.
    ///
    /// Call it only after a complete pull, and only if [`Vault::unanswered_push`] returns
    /// `None`. Fails with [`VaultError::WrongKey`] if this Mac can't read anything the
    /// server has: then no other Mac could read what this one sends.
    pub fn next_push(
        &mut self,
        account: &AccountId,
        skip: &HashSet<Uuid>,
        storage: Option<Storage>,
    ) -> Result<NextPush> {
        if self.sync_account()?.as_ref() != Some(account) {
            return Err(VaultError::NotSyncing);
        }
        let key = self.key.clone();
        let (nodes, mail, drafts) = (&self.nodes, &self.mail, &self.drafts);
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let (held, read): (i64, i64) = tx.query_row(
            "SELECT count(held), count(CASE WHEN base_version > 0 THEN 1 END) FROM sync_records",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if held > 0 && read == 0 && !opens_any_held(&tx, &key)? {
            return Err(VaultError::WrongKey);
        }

        let is_received = |id: &Uuid| mail.mailbox(*id) == Some(Mailbox::Inbox);
        let mut waiting = waiting(&tx, false)?;
        waiting.sort_by_cached_key(|waiting| {
            let edited = nodes.get(&waiting.id).and_then(|node| node.edited_at);
            let edited = edited.or_else(|| drafts.edited_at(waiting.id));
            let date = edited.or_else(|| mail.date(waiting.id));
            let place = if is_received(&waiting.id) {
                Place::ReceivedLetter
            } else {
                waiting.place
            };
            (place, Reverse(date), waiting.id)
        });
        let limit = storage.map(|storage| match storage.server_is_full {
            true => 0,
            false => storage.limit,
        });
        let mut room = limit
            .zip(storage)
            .map(|(limit, storage)| limit.saturating_sub(storage.used));
        let has_received = waiting.iter().any(|waiting| is_received(&waiting.id));
        let mut letter_room = match limit.filter(|_| has_received) {
            Some(limit) => Some((limit / 2).saturating_sub(synced_len(&tx, is_received)?)),
            None => None,
        };
        let mut lacks_room = false;
        let mut records = Vec::new();
        let mut total = 0;
        for waiting in waiting {
            if waiting.len > Ciphertext::MAX_LEN {
                continue;
            }
            let grows = waiting.grows();
            let is_received = is_received(&waiting.id);
            let fits = |room: Option<u64>| room.is_none_or(|room| grows <= room);
            let has_room = fits(room) && (!is_received || fits(letter_room));
            if skip.contains(&waiting.id) || (!waiting.is_deleted && grows > 0 && !has_room) {
                lacks_room = true;
                continue;
            }
            if records.len() == MAX_PUSH_RECORDS || total + waiting.len > MAX_BATCH_BYTES {
                break;
            }
            let Some(own) = own_version(&tx, waiting.id)? else {
                continue;
            };
            // A damaged record must not reach the other Macs.
            if Opened::new(&key, waiting.id, &own).is_err() {
                continue;
            }
            let mut row = SyncRow::load(&tx, waiting.id)?.unwrap_or_default();
            let Some(ciphertext) = Ciphertext::new(own.bytes.clone()) else {
                continue;
            };
            total += waiting.len;
            room = room.map(|room| room.saturating_sub(grows));
            if is_received {
                letter_room = letter_room.map(|room| room.saturating_sub(grows));
            }
            records.push(PushRecord {
                id: RecordId::from_bytes(*waiting.id.as_bytes()),
                base_version: row.server_version,
                version: own.version,
                deleted: waiting.is_deleted,
                ciphertext,
            });
            row.sent = Some(Sent {
                base_version: row.server_version,
                sealed: own,
                is_deleted: waiting.is_deleted,
                is_refused: false,
            });
            row.save(&tx, waiting.id)?;
        }
        tx.commit()?;
        Ok(NextPush {
            request: (!records.is_empty()).then_some(PushRequest { records }),
            lacks_room,
        })
    }

    /// Notes the server's answer to a push, which has as many results as `request` has
    /// records. A [`PushResult::Unknown`] counts as no answer.
    pub fn finish_push(
        &mut self,
        account: &AccountId,
        request: &PushRequest,
        results: &[PushResult],
    ) -> Result<FinishedPush> {
        let mut cursor = self.sync_cursor()?;
        let tx = self.sync_transaction(account)?;
        let mut finished = FinishedPush::default();
        let mut seqs = Vec::new();
        for (record, result) in request.records.iter().zip(results) {
            let id = Uuid::from_bytes(*record.id.as_bytes());
            let Some(mut row) = SyncRow::load(&tx, id)? else {
                continue;
            };
            let is_this = |sent: &mut Sent| {
                sent.sealed.version == record.version
                    && sent.sealed.bytes == record.ciphertext.as_bytes()
            };
            let Some(mut sent) = row.sent.take_if(is_this) else {
                continue;
            };
            match *result {
                PushResult::Accepted { seq } => {
                    seqs.push((seq, record.ciphertext.cursor_tag()));
                    row.server_version = record.version;
                    row.base_version = record.version;
                    // The user may have gone on editing.
                    let is_own = own_version(&tx, id)?.is_some_and(|own| own == sent.sealed);
                    row.base = (!is_own).then_some(sent.sealed.bytes);
                }
                PushResult::Stale { current_version } => {
                    finished.is_stale = true;
                    if current_version < sent.base_version {
                        finished.server_went_back = true;
                    } else {
                        // Kept until the server's version arrives: that may include it.
                        sent.is_refused = true;
                        row.sent = Some(sent);
                    }
                }
                PushResult::StorageFull => finished.no_room.push(id),
                PushResult::Unknown => row.sent = Some(sent),
            }
            row.save(&tx, id)?;
        }
        // If the next change on the server is one of these, a pull would only bring it
        // back.
        seqs.sort_unstable_by_key(|(seq, _)| *seq);
        let mut last = None;
        for (seq, tag) in seqs {
            if seq == cursor + 1 {
                cursor = seq;
                last = Some(tag);
            }
        }
        if let Some(tag) = last {
            set_cursor(&tx, cursor, &tag)?;
        }
        tx.commit()?;
        Ok(finished)
    }

    pub fn sync_status(&mut self, account: &AccountId) -> Result<SyncStatus> {
        let tx = self.sync_transaction(account)?;
        let waiting = waiting(&tx, true)?;
        let (sent, held): (u32, u32) = tx.query_row(
            "SELECT count(sent), count(held) FROM sync_records",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        Ok(SyncStatus {
            waiting: sent + u32::try_from(waiting.len()).unwrap_or(u32::MAX),
            too_large: (waiting.iter())
                .filter(|record| record.len > Ciphertext::MAX_LEN)
                .map(|record| record.id)
                .collect(),
            unreadable: held,
        })
    }

    /// What `account`'s server has of this vault, as far as this Mac knows, without asking it.
    /// Before the first sync with that account, everything waits.
    ///
    /// The app reads this again and again while it shows it. So it compares the versions in
    /// memory with the small rows of `sync_records`, and doesn't go through the notes in the
    /// database as [`Vault::sync_status`] does.
    pub fn backup(&self, account: &AccountId) -> Result<Backup> {
        if self.sync_account()?.as_ref() != Some(account) {
            return Ok(self.nothing_backed_up());
        }
        let mut backup = self.nothing_backed_up();
        let mut query = self.conn.prepare_cached(
            "SELECT id, server_version, sent IS NOT NULL, held IS NOT NULL,
                    coalesce(marker_version, 0)
             FROM sync_records",
        )?;
        let mut rows = query.query([])?;
        while let Some(row) = rows.next()? {
            let id = Uuid::from_bytes(row.get(0)?);
            let server_version = version_from_sql(row.get(1)?);
            let (is_sent, is_held): (bool, bool) = (row.get(2)?, row.get(3)?);
            let own_version = match self.unreadable.contains(&id) {
                true => own_version(&self.conn, id)?.map(|own| own.version),
                false => self.version(id),
            };
            let Some(own_version) = own_version else {
                let marker_version = version_from_sql(row.get(4)?);
                let is_waiting = server_version > 0 && marker_version > server_version;
                backup.waiting += u32::from(is_sent || is_waiting);
                continue;
            };
            if is_sent || own_version > server_version {
                continue;
            }
            backup.waiting -= 1;
            if is_held || own_version < server_version {
                continue;
            }
            if let Some(node) = self.nodes.get(&id) {
                match node.kind {
                    Kind::Note => backup.notes += 1,
                    Kind::Folder => backup.folders += 1,
                }
            } else if self.drafts.contains(id) || self.mail.kind(id) == Some(RecordKind::Letter) {
                backup.letters += 1;
            }
        }
        Ok(backup)
    }

    /// The same for an account whose server knows nothing of this vault.
    pub fn nothing_backed_up(&self) -> Backup {
        let records =
            self.nodes.len() + self.drafts.len() + self.mail.len() + self.unreadable.len();
        Backup {
            waiting: u32::try_from(records).unwrap_or(u32::MAX),
            ..Backup::default()
        }
    }

    /// Keeps the current text of note `id` as a conflict copy beside it, before other text
    /// replaces it. Returns the copy, or `None` if it was made before and then deleted.
    pub(crate) fn keep_conflict_copy(&mut self, id: Uuid) -> Result<Option<Uuid>> {
        let sealed = own_version(&self.conn, id)?.ok_or(VaultError::NotFound(id))?;
        let opened = Opened::new(&self.key, id, &sealed).map_err(|_| VaultError::Tampered(id))?;
        let Contents::Live(payload) = opened.contents else {
            return Err(VaultError::NotFound(id));
        };
        let place = place_for_copy(&self.conn, &self.key, id, &payload, opened.rev)?;
        if let CopyPlace::New(copy_id) = place {
            let copy = conflict_copy(id, &payload, payload.parent_id);
            self.write(copy_id, copy)?;
            self.repair_tree();
        }
        Ok(match place {
            CopyPlace::New(copy_id) | CopyPlace::Exists(copy_id) => Some(copy_id),
            CopyPlace::Deleted => None,
        })
    }

    fn marker(&self, id: Uuid) -> Result<Option<Marker>> {
        let sealed = own_version(&self.conn, id)?;
        let opened = sealed.and_then(|sealed| Opened::new(&self.key, id, &sealed).ok());
        Ok(match opened.map(|opened| opened.contents) {
            Some(Contents::Deleted(marker)) => Some(marker),
            _ => None,
        })
    }

    /// If this Mac knows that `id` is a note or draft that was deleted, when it was made.
    pub(crate) fn deleted_note(&self, id: Uuid) -> Result<Option<Option<Millis>>> {
        let marker = self.marker(id)?;
        let marker = marker.filter(|marker| marker.deleted == RecordKind::Note);
        Ok(marker.map(|marker| marker.created_at))
    }

    /// Makes the deleted note `id` again with this text, where it was.
    pub(crate) fn bring_back(&mut self, id: Uuid, title: &str, body: &str) -> Result<Note> {
        let marker = self.marker(id)?.ok_or(VaultError::NotFound(id))?;
        if marker.deleted != RecordKind::Note {
            return Err(VaultError::NotANote(id));
        }
        let payload = Payload {
            body: body.to_owned(),
            created_at: marker.created_at,
            edited_at: Some(self.now()),
            ..Payload::new(Kind::Note, marker.parent_id, title)
        };
        self.write(id, payload)?;
        self.repair_tree();
        self.note_with_text(id, body)
    }
}

/// Whether the key fits, although this Mac can't read any of the server's records: they are
/// all of kinds from a newer version of the app.
fn opens_any_held(conn: &Connection, key: &RecordKey) -> Result<bool> {
    let mut query =
        conn.prepare("SELECT id, held_version, held FROM sync_records WHERE held IS NOT NULL")?;
    let mut rows = query.query([])?;
    while let Some(row) = rows.next()? {
        let (id, held): ([u8; 16], Vec<u8>) = (row.get(0)?, row.get(2)?);
        if open_record(key, &id, version_from_sql(row.get(1)?), &held).is_ok() {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The order in which changes are sent.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Place {
    Deletion,
    /// Folders and contacts.
    Small,
    Note,
    Letter,
    /// [`waiting`] doesn't tell these from the other letters.
    ReceivedLetter,
}

/// A change that the server doesn't have, isn't on its way there and may be pushed.
struct Waiting {
    id: Uuid,
    place: Place,
    is_deleted: bool,
    /// Bytes of ciphertext.
    len: usize,
    /// The same for the version on the server, or 0 if that isn't known.
    server_len: usize,
}

impl Waiting {
    /// By how much the account's storage grows with this, as the server counts it.
    fn grows(&self) -> u64 {
        let overhead = if self.server_len == 0 {
            STORED_OVERHEAD
        } else {
            0
        };
        (self.len + overhead).saturating_sub(self.server_len) as u64
    }
}

/// How much the letters that `is_counted` accepts take up in the account's storage.
fn synced_len(conn: &Connection, is_counted: impl Fn(&Uuid) -> bool) -> Result<u64> {
    let mut query = conn.prepare_cached(
        "SELECT id, length(ciphertext) FROM records JOIN sync_records USING (id)
         WHERE kind = 'letter' AND server_version > 0",
    )?;
    let mut rows = query.query([])?;
    let mut total = 0;
    while let Some(row) = rows.next()? {
        if is_counted(&Uuid::from_bytes(row.get(0)?)) {
            total += u64::from(row.get::<_, u32>(1)?) + STORED_OVERHEAD as u64;
        }
    }
    Ok(total)
}

/// In no particular order. Changes blocked by an unreadable server record count as waiting
/// but must never be sent.
fn waiting(conn: &Connection, include_held: bool) -> Result<Vec<Waiting>> {
    let mut query = conn.prepare_cached(
        "SELECT id, 1, length(marker), 0, 'deletion'
           FROM sync_records
           WHERE marker_version > server_version AND server_version > 0
             AND (?1 OR held IS NULL) AND sent IS NULL
         UNION ALL
         SELECT id, 0, length(ciphertext),
             CASE WHEN server_version = base_version THEN coalesce(length(base), 0) ELSE 0 END,
             kind
           FROM records LEFT JOIN sync_records USING (id)
           WHERE version > coalesce(server_version, 0) AND (?1 OR held IS NULL) AND sent IS NULL",
    )?;
    let waiting = query.query_map([include_held], |row| {
        Ok(Waiting {
            id: Uuid::from_bytes(row.get(0)?),
            is_deleted: row.get(1)?,
            len: row.get::<_, u32>(2)? as usize,
            server_len: row.get::<_, u32>(3)? as usize,
            place: match row.get_ref(4)?.as_str()? {
                "deletion" => Place::Deletion,
                "folder" | "contact" => Place::Small,
                "letter" => Place::Letter,
                _ => Place::Note,
            },
        })
    })?;
    Ok(waiting.collect::<rusqlite::Result<_>>()?)
}

/// Where a conflict copy goes.
enum CopyPlace {
    /// In a new record with this id.
    New(Uuid),
    /// This record already is such a copy.
    Exists(Uuid),
    /// There was one for this very version, and the user deleted it.
    Deleted,
}

/// Finds the place for a copy of version `rev` of a note, which has this text.
///
/// The id is computed from the text, so that Macs that notice the same conflict make the
/// same record. If the user has edited or deleted that copy, the same text needs another
/// one, whose id is computed from the version.
fn place_for_copy(
    conn: &Connection,
    key: &RecordKey,
    note: Uuid,
    text: &Payload,
    rev: Rev,
) -> Result<CopyPlace> {
    let derive = |input: &[&[u8]]| {
        let bytes = derive_record_id(key, input);
        uuid::Builder::from_custom_bytes(bytes).into_uuid()
    };
    let note = note.as_bytes();
    let by_text = derive(&[b"text", note, text.title.as_bytes(), text.body.as_bytes()]);
    let Some(copy) = own_version(conn, by_text)? else {
        return Ok(CopyPlace::New(by_text));
    };
    let copy = Opened::new(key, by_text, &copy).ok();
    let copy = copy.as_ref().and_then(Opened::payload);
    if copy.is_some_and(|copy| copy.same_text(text)) {
        return Ok(CopyPlace::Exists(by_text));
    }
    let by_version = derive(&[b"version", note, rev.as_bytes()]);
    Ok(match own_version(conn, by_version)? {
        None => CopyPlace::New(by_version),
        Some(copy) => match Opened::new(key, by_version, &copy) {
            Ok(copy) if copy.payload().is_none() => CopyPlace::Deleted,
            _ => CopyPlace::Exists(by_version),
        },
    })
}

fn conflict_copy(note: Uuid, text: &Payload, parent_id: Option<Uuid>) -> Payload {
    Payload {
        parent_id,
        conflict_of: Some(note),
        history: History::default(),
        ..text.clone()
    }
}

// ---- What the server's records do ----

/// What became of one of this Mac's records.
struct Touched {
    now: Option<(Payload, u64)>,
    looks_different: bool,
    is_rewritten: bool,
}

/// Takes in records from the server, inside one transaction.
struct Incoming<'a> {
    tx: &'a Transaction<'a>,
    key: RecordKey,
    now: Millis,
    touched: HashMap<Uuid, Touched>,
    page: AppliedPage,
}

impl Incoming<'_> {
    /// Takes in the server's current version of a record. `rolltop-sync` explains the
    /// rules.
    fn take_in(&mut self, id: Uuid, sealed: Sealed) -> Result<()> {
        let mut row = SyncRow::load(self.tx, id)?.unwrap_or_default();
        let Ok(theirs) = Opened::new(&self.key, id, &sealed) else {
            row.held = Some(sealed);
            return row.save(self.tx, id);
        };
        row.held = None;

        let Some(own) = own_version(self.tx, id)? else {
            return self.adopt(id, row, None, theirs, sealed);
        };
        let Ok(ours) = Opened::new(&self.key, id, &own) else {
            // Damaged on this Mac. This is the only good copy.
            return self.adopt(id, row, None, theirs, sealed);
        };
        let version = sealed.version;
        let is_old = version < row.base_version;
        let is_base = version == row.base_version;
        let own_is_base = own.version == row.base_version;

        // Nothing new: the version that this Mac's own is, or was made from.
        if is_base
            && if own_is_base {
                own == sealed
            } else {
                row.base.as_ref() == Some(&sealed.bytes)
            }
        {
            row.server_version = version;
            row.sent.take_if(|sent| sent.is_refused);
            return row.save(self.tx, id);
        }
        if ours.history().includes(theirs.rev) == Includes::Yes {
            row.server_version = version;
            row.sent = None;
            if is_old {
                self.page.server_went_back = true;
            } else {
                row.base_version = version;
                row.base = Some(sealed.bytes);
            }
            return row.save(self.tx, id);
        }

        // Theirs was made from ours.
        let includes_ours = theirs.history().includes(ours.rev);
        if ours.rev == theirs.rev
            || includes_ours == Includes::Yes
            || (own_is_base && !is_old && !is_base && includes_ours == Includes::Unknown)
        {
            return self.adopt(id, row, Some(&ours), theirs, sealed);
        }

        // Both sides changed it.
        self.page.server_went_back |= is_old;
        let base = self.common_version(id, &row, own_is_base, &theirs, version);
        let base = base.as_ref().and_then(Opened::payload);
        let history = History::joined(ours.history(), theirs.history());
        let mut needs_copy = None;
        let merged = match (&ours.contents, &theirs.contents) {
            (Contents::Deleted(_), Contents::Deleted(_)) => {
                if version >= own.version {
                    return self.adopt(id, row, Some(&ours), theirs, sealed);
                }
                row.server_version = version;
                row.base_version = version;
                row.base = Some(sealed.bytes);
                row.sent = None;
                return row.save(self.tx, id);
            }
            (Contents::Live(ours_live), Contents::Deleted(_)) => {
                // Nothing is lost with a letter, because it can't have been edited.
                if ours_live.kind == RecordKind::Letter
                    || base.is_some_and(|base| base.same_contents(ours_live))
                {
                    return self.adopt(id, row, Some(&ours), theirs, sealed);
                }
                ours_live.clone()
            }
            (Contents::Deleted(marker), Contents::Live(theirs_live)) => {
                if theirs_live.kind == RecordKind::Letter {
                    row.marker = Some(if own.version > version {
                        own
                    } else {
                        Sealed {
                            version: version + 1,
                            bytes: seal_payload(&self.key, id, version + 1, marker),
                        }
                    });
                    row.server_version = version;
                    row.base_version = version;
                    row.base = Some(sealed.bytes);
                    row.sent = None;
                    return row.save(self.tx, id);
                }
                theirs_live.clone()
            }
            (Contents::Live(ours_live), Contents::Live(theirs_live)) => {
                let merged = merge(base, ours_live, theirs_live, self.now);
                needs_copy = merged.needs_copy.map(|side| match side {
                    Side::Ours => (ours_live, ours.rev),
                    Side::Theirs => (theirs_live, theirs.rev),
                });
                if let Some(name) = merged.lost_name {
                    (self.page.changes.lost_names).push(LostName { folder: id, name });
                }
                merged.payload
            }
        };
        if let Some((text, rev)) = needs_copy {
            self.add_conflict_copy(id, text, rev, merged.parent_id)?;
        }
        if theirs.payload() == Some(&merged) && !is_old {
            return self.adopt(id, row, Some(&ours), theirs, sealed);
        }
        // A sent version can be known to other Macs, although this Mac isn't sure.
        let own_was_sent = own_is_base
            || (row.sent.as_ref()).is_some_and(|sent| sent.sealed.version == own.version);
        let history = if own_was_sent {
            history.and(ours.rev)
        } else {
            history
        };
        let merged = Payload {
            history: history.and(theirs.rev),
            ..merged
        };
        let merged_version = own.version.max(version) + 1;
        let bytes = seal_payload(&self.key, id, merged_version, &merged);
        row.server_version = version;
        row.base_version = version;
        row.base = Some(sealed.bytes);
        row.sent = None;
        row.marker = None;
        row.save(self.tx, id)?;
        self.store(id, ours.payload(), merged, merged_version, &bytes)
    }

    /// The version that both ours and theirs were made from. `None` if that can't be
    /// told.
    fn common_version(
        &self,
        id: Uuid,
        row: &SyncRow,
        own_is_base: bool,
        theirs: &Opened,
        version: u64,
    ) -> Option<Opened> {
        // What this Mac sent did arrive, although the answer got lost.
        if let Some(sent) = &row.sent {
            if let Ok(sent) = Opened::new(&self.key, id, &sent.sealed) {
                if sent.rev == theirs.rev || theirs.history().includes(sent.rev) == Includes::Yes {
                    return Some(sent);
                }
            }
        }
        if own_is_base || row.base_version >= version {
            return None;
        }
        let base = Sealed {
            version: row.base_version,
            bytes: row.base.clone()?,
        };
        let base = Opened::new(&self.key, id, &base).ok()?;
        (theirs.history().includes(base.rev) != Includes::No).then_some(base)
    }

    /// Takes the server's version as it is.
    fn adopt(
        &mut self,
        id: Uuid,
        mut row: SyncRow,
        ours: Option<&Opened>,
        theirs: Opened,
        sealed: Sealed,
    ) -> Result<()> {
        row.server_version = sealed.version;
        row.base_version = sealed.version;
        row.base = None;
        row.sent = None;
        row.marker = None;
        match theirs.contents {
            Contents::Live(payload) => {
                row.save(self.tx, id)?;
                let ours = ours.and_then(Opened::payload);
                self.store(id, ours, payload, sealed.version, &sealed.bytes)
            }
            Contents::Deleted(_) => {
                row.marker = Some(sealed);
                row.save(self.tx, id)?;
                self.tx
                    .prepare_cached("DELETE FROM records WHERE id = ?1")?
                    .execute(params![id.as_bytes()])?;
                let gone = Touched {
                    now: None,
                    looks_different: true,
                    is_rewritten: false,
                };
                self.touched.insert(id, gone);
                Ok(())
            }
        }
    }

    /// Adds a conflict copy with the losing text of note `id`, unless there is one
    /// already.
    fn add_conflict_copy(
        &mut self,
        id: Uuid,
        text: &Payload,
        rev: Rev,
        parent_id: Option<Uuid>,
    ) -> Result<()> {
        let place = place_for_copy(self.tx, &self.key, id, text, rev)?;
        let CopyPlace::New(copy_id) = place else {
            return Ok(());
        };
        let copy = conflict_copy(id, text, parent_id);
        let bytes = seal_payload(&self.key, copy_id, 1, &copy);
        self.store(copy_id, None, copy, 1, &bytes)?;
        self.page.changes.conflicts.push(Conflict {
            note: id,
            copy: copy_id,
        });
        Ok(())
    }

    /// Stores a note or folder in place of `old`.
    fn store(
        &mut self,
        id: Uuid,
        old: Option<&Payload>,
        payload: Payload,
        version: u64,
        sealed: &[u8],
    ) -> Result<()> {
        self.tx
            .prepare_cached(
                "REPLACE INTO records (id, kind, version, ciphertext) VALUES (?1, ?2, ?3, ?4)",
            )?
            .execute(params![
                id.as_bytes(),
                payload.kind.as_str(),
                version_to_sql(version),
                sealed
            ])?;
        let visible = |payload: &Payload| Payload {
            history: History::default(),
            ..payload.clone()
        };
        let looks_different = old.is_none_or(|old| visible(old) != visible(&payload));
        let is_rewritten =
            payload.kind == RecordKind::Note && old.is_none_or(|old| !old.same_text(&payload));
        let before = self.touched.get(&id);
        let touched = Touched {
            looks_different: looks_different || before.is_some_and(|b| b.looks_different),
            is_rewritten: is_rewritten || before.is_some_and(|b| b.is_rewritten),
            now: Some((payload, version)),
        };
        self.touched.insert(id, touched);
        Ok(())
    }
}
