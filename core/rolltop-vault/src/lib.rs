//! Local SQLite store of encrypted records.
//!
//! Each note, folder, draft, letter and contact is one row `{id, kind, version, ciphertext}`. The
//! ciphertext is a [`rolltop_crypto::seal_record`] of a JSON payload holding the
//! title, the parent folder and, for notes, the Markdown body and the created and
//! edited dates. Nothing else about a record is stored in the clear. [`mail`] describes
//! letters and contacts, and [`drafts`] letters that haven't been sent.
//!
//! Opening a vault decrypts every record once to build the folder tree and the
//! search index in memory. Note bodies are read from SQLite and decrypted on
//! demand.
//!
//! [`Vault::change_key`] moves a vault to another key. Its docs say how to switch
//! the key in the Keychain along with it.
//!
//! [`sync`] keeps track of what an account's server has, and takes in what other Macs
//! changed. Without an account it stores nothing and changes nothing. What must stay on this
//! Mac, such as the private keys for letters, is in a table of its own; see [`local`].

pub mod drafts;
mod history;
pub mod local;
pub mod mail;
mod merge;
mod search;
pub mod sync;
mod titles;

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};
use std::num::NonZero;
use std::path::Path;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rolltop_crypto::{CryptoError, RecordKey, open_record, reseal_record, seal_record};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub use rolltop_crypto::{KEY_LEN, RecordKey as VaultKey};
pub use uuid;

use crate::drafts::{Answer, Drafts};
use crate::history::History;
use crate::mail::{ContactPart, LetterPart, Mail};
use crate::search::{SearchIndex, Words};
use crate::titles::Reader;
pub use crate::titles::TitleReader;

/// Most bytes of UTF-8 text a note may hold, title and body together (1 MiB).
/// Folder titles have the same limit.
pub const MAX_NOTE_BYTES: usize = 1024 * 1024;

/// SQLite `user_version` of the current schema.
const SCHEMA_VERSION: i64 = 3;
/// Record id and version under which the key check value is sealed. Real records
/// use random v4 ids, which are never nil.
const KEY_CHECK_ID: Uuid = Uuid::nil();
const KEY_CHECK_PLAINTEXT: &[u8] = b"rolltop vault key check v1";

/// Errors from vault operations.
#[derive(Debug, thiserror::Error)]
pub enum VaultError {
    /// The key doesn't open this vault.
    #[error("the key doesn't open this vault")]
    WrongKey,
    /// No record has this id.
    #[error("no note or folder has id {0}")]
    NotFound(Uuid),
    /// The record is a note, but a folder was needed.
    #[error("{0} is not a folder")]
    NotAFolder(Uuid),
    /// The record is a folder, but a note was needed.
    #[error("{0} is not a note")]
    NotANote(Uuid),
    /// Moving `id` under `parent_id` would put a folder inside itself.
    #[error("moving {id} under {parent_id} would put a folder inside itself")]
    Cycle { id: Uuid, parent_id: Uuid },
    /// The text is larger than [`MAX_NOTE_BYTES`].
    #[error("the text is {size} bytes, over the limit of {limit}")]
    TooLarge { size: usize, limit: usize },
    /// The record's stored data failed authentication or doesn't parse: it was
    /// changed outside the app or is damaged.
    #[error("record {0} is damaged or was changed outside the app")]
    Tampered(Uuid),
    /// The vault isn't syncing with this account, or no longer: its key changed, for
    /// example.
    #[error("the vault isn't syncing with this account")]
    NotSyncing,
    /// SQLite failed.
    #[error("storage error: {0}")]
    Storage(#[from] rusqlite::Error),
}

pub type Result<T, E = VaultError> = std::result::Result<T, E>;

/// Whether a record is a note or a folder.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Note,
    Folder,
}

/// What a record is. A version of the app that doesn't know a kind keeps such a record from
/// the server as it is, until an update can read it; see [`sync::SyncStatus::unreadable`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum RecordKind {
    Note,
    Folder,
    Draft,
    Letter,
    Contact,
}

impl From<Kind> for RecordKind {
    fn from(kind: Kind) -> Self {
        match kind {
            Kind::Note => Self::Note,
            Kind::Folder => Self::Folder,
        }
    }
}

impl RecordKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Note => "note",
            Self::Folder => "folder",
            Self::Draft => "draft",
            Self::Letter => "letter",
            Self::Contact => "contact",
        }
    }

    /// `None` for what isn't in the folder tree.
    fn in_tree(self) -> Option<Kind> {
        match self {
            Self::Note => Some(Kind::Note),
            Self::Folder => Some(Kind::Folder),
            Self::Draft | Self::Letter | Self::Contact => None,
        }
    }
}

/// A note or folder without the note body: what the sidebar and search show.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub id: Uuid,
    pub kind: Kind,
    /// The containing folder, or `None` at the top level.
    pub parent_id: Option<Uuid>,
    pub title: String,
    pub version: u64,
    /// When the note was created. `None` for folders and for notes made before the
    /// vault stored dates.
    pub created_at: Option<SystemTime>,
    /// When the note's title or body last changed; the created date if they never
    /// have. `None` for folders and for notes last edited before the vault stored
    /// dates.
    pub edited_at: Option<SystemTime>,
    /// For a conflict copy: the note it is a copy of, which may be deleted by now.
    pub conflict_of: Option<Uuid>,
}

/// A note with its Markdown body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Note {
    pub id: Uuid,
    pub parent_id: Option<Uuid>,
    pub title: String,
    pub body: String,
    pub version: u64,
    /// See [`Entry::created_at`].
    pub created_at: Option<SystemTime>,
    /// See [`Entry::edited_at`].
    pub edited_at: Option<SystemTime>,
    /// See [`Entry::conflict_of`].
    pub conflict_of: Option<Uuid>,
}

/// What [`Vault::save_note`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SavedNote {
    pub note: Note,
    /// The conflict copy that keeps the text a sync had put into the note meanwhile.
    pub conflict_copy: Option<Uuid>,
}

/// The plaintext inside the ciphertext of a record that isn't deleted.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Payload {
    kind: RecordKind,
    parent_id: Option<Uuid>,
    title: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    body: String,
    /// Missing for folders and in records written before the vault stored dates.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    created_at: Option<Millis>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    edited_at: Option<Millis>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    conflict_of: Option<Uuid>,
    /// Only a letter has this, and every letter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    letter: Option<LetterPart>,
    /// Only a contact has this, and every contact.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    contact: Option<ContactPart>,
    /// Only a draft can have this.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    answers: Option<Answer>,
    /// Empty until the record has been sent to a server.
    #[serde(default, skip_serializing_if = "History::is_empty")]
    history: History,
}

impl Payload {
    /// One without a body or dates.
    fn new(kind: Kind, parent_id: Option<Uuid>, title: &str) -> Self {
        Self {
            kind: kind.into(),
            parent_id,
            title: title.to_owned(),
            body: String::new(),
            created_at: None,
            edited_at: None,
            conflict_of: None,
            letter: None,
            contact: None,
            answers: None,
            history: History::default(),
        }
    }

    fn parse(plaintext: &[u8]) -> Result<Self, CryptoError> {
        let payload: Self =
            serde_json::from_slice(plaintext).map_err(|_| CryptoError::Malformed)?;
        let is_complete = payload.letter.is_some() == (payload.kind == RecordKind::Letter)
            && payload.contact.is_some() == (payload.kind == RecordKind::Contact)
            && (payload.answers.is_none() || payload.kind == RecordKind::Draft);
        is_complete.then_some(payload).ok_or(CryptoError::Malformed)
    }
}

/// A date as stored: whole milliseconds since the Unix epoch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
struct Millis(u64);

impl From<SystemTime> for Millis {
    fn from(time: SystemTime) -> Self {
        let since_epoch = time.duration_since(UNIX_EPOCH).unwrap_or_default();
        Self(u64::try_from(since_epoch.as_millis()).unwrap_or(u64::MAX))
    }
}

impl From<Millis> for SystemTime {
    fn from(millis: Millis) -> Self {
        UNIX_EPOCH + Duration::from_millis(millis.0)
    }
}

/// In-memory metadata for one readable note or folder.
struct Node {
    kind: Kind,
    /// The parent as stored in the payload. Kept so rewriting a record doesn't
    /// silently change it.
    stored_parent: Option<Uuid>,
    /// The parent used for listing: `stored_parent` if it is a readable folder and
    /// doesn't form a cycle, else `None` (the top level).
    parent: Option<Uuid>,
    title: String,
    version: u64,
    created_at: Option<Millis>,
    edited_at: Option<Millis>,
    conflict_of: Option<Uuid>,
}

impl Node {
    /// Shows the record in its stored parent. [`Vault::repair_tree`] checks that. `title` is
    /// [`Payload::shown_title`].
    fn new(kind: Kind, payload: &Payload, title: String, version: u64) -> Self {
        Self {
            kind,
            stored_parent: payload.parent_id,
            parent: payload.parent_id,
            title,
            version,
            created_at: payload.created_at,
            edited_at: payload.edited_at,
            conflict_of: payload.conflict_of,
        }
    }
}

/// An open, unlocked vault.
pub struct Vault {
    conn: Connection,
    key: RecordKey,
    nodes: HashMap<Uuid, Node>,
    drafts: Drafts,
    mail: Mail,
    /// Records whose ciphertext failed authentication when the vault opened or
    /// when read later.
    unreadable: HashSet<Uuid>,
    index: SearchIndex,
    titles: Reader,
    /// The current time. Tests replace it.
    clock: Box<dyn Fn() -> SystemTime + Send>,
    /// Makes the ids of new records. Tests replace it.
    new_id: Box<dyn FnMut() -> Uuid + Send>,
    /// For tests: how many more commits of [`Vault::commit`] work.
    commits_left: Option<u32>,
}

/// The vault on this Mac, for syncing and letters. They never hold it while they wait for
/// the server, so the user can go on writing.
pub trait SharedVault {
    /// Runs `work` on the vault while nothing else uses it. `None` if it is closed.
    fn with<T>(&self, work: impl FnOnce(&mut Vault) -> T) -> Option<T>;
}

impl std::fmt::Debug for Vault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Vault")
            .field("records", &self.nodes.len())
            .finish_non_exhaustive()
    }
}

fn check_size(title: &str, body: &str) -> Result<()> {
    let size = title.len() + body.len();
    if size > MAX_NOTE_BYTES {
        return Err(VaultError::TooLarge {
            size,
            limit: MAX_NOTE_BYTES,
        });
    }
    Ok(())
}

fn version_to_sql(version: u64) -> i64 {
    i64::try_from(version).expect("record versions stay below 2^63")
}

impl Vault {
    /// Opens the vault at `path`, creating it if the file doesn't exist.
    ///
    /// Fails with [`VaultError::WrongKey`] if the vault was created with another
    /// key. Records that fail authentication don't stop the vault from opening:
    /// they are left out and listed by [`Vault::unreadable_records`].
    pub fn open(path: impl AsRef<Path>, key: RecordKey) -> Result<Self> {
        Self::from_connection(Connection::open(path)?, key, None)
    }

    /// Does the same, and shows titles from older versions as `titles` reads them from the
    /// text. Nothing that is stored changes.
    pub fn open_reading_titles(
        path: impl AsRef<Path>,
        key: RecordKey,
        titles: Arc<dyn TitleReader>,
    ) -> Result<Self> {
        Self::from_connection(Connection::open(path)?, key, Some(titles))
    }

    fn from_connection(mut conn: Connection, key: RecordKey, titles: Reader) -> Result<Self> {
        conn.pragma_update(None, "journal_mode", "WAL")?;
        Self::migrate(&mut conn)?;
        Self::check_key(&conn, &key)?;

        let mut vault = Vault {
            conn,
            key,
            nodes: HashMap::new(),
            drafts: Drafts::default(),
            mail: Mail::default(),
            unreadable: HashSet::new(),
            index: SearchIndex::default(),
            titles,
            clock: Box::new(SystemTime::now),
            new_id: Box::new(Uuid::new_v4),
            commits_left: None,
        };
        vault.load()?;
        Ok(vault)
    }

    fn migrate(conn: &mut Connection) -> Result<()> {
        let version: i64 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
        if version >= SCHEMA_VERSION {
            return Ok(());
        }
        let tx = conn.transaction()?;
        // Up to version 2, the table allowed only notes and folders.
        let has_records: bool = tx.query_row(
            "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE name = 'records')",
            [],
            |row| row.get(0),
        )?;
        if has_records {
            tx.execute_batch("ALTER TABLE records RENAME TO old_records;")?;
        }
        tx.execute_batch(
            "CREATE TABLE records (
                 id BLOB PRIMARY KEY NOT NULL CHECK (length(id) = 16),
                 kind TEXT NOT NULL,
                 version INTEGER NOT NULL,
                 ciphertext BLOB NOT NULL
             ) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS meta (
                 name TEXT PRIMARY KEY NOT NULL,
                 value BLOB NOT NULL
             ) WITHOUT ROWID;",
        )?;
        if has_records {
            tx.execute_batch(
                "INSERT INTO records SELECT id, kind, version, ciphertext FROM old_records;
                 DROP TABLE old_records;",
            )?;
        }
        tx.execute_batch(sync::SCHEMA)?;
        tx.execute_batch(local::SCHEMA)?;
        tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        tx.commit()?;
        Ok(())
    }

    /// Verifies the key against the sealed check value, writing one if the vault
    /// is new.
    fn check_key(conn: &Connection, key: &RecordKey) -> Result<()> {
        let stored: Option<Vec<u8>> = conn
            .query_row(
                "SELECT value FROM meta WHERE name = 'key_check'",
                [],
                |row| row.get(0),
            )
            .optional()?;
        match stored {
            Some(sealed) => match open_record(key, KEY_CHECK_ID.as_bytes(), 0, &sealed) {
                Ok(plain) if plain == KEY_CHECK_PLAINTEXT => Ok(()),
                _ => Err(VaultError::WrongKey),
            },
            None => {
                let sealed = seal_record(key, KEY_CHECK_ID.as_bytes(), 0, KEY_CHECK_PLAINTEXT);
                conn.execute(
                    "INSERT INTO meta (name, value) VALUES ('key_check', ?1)",
                    params![sealed],
                )?;
                Ok(())
            }
        }
    }

    /// Moves the vault to `new_key`: for a Mac that has notes of its own and signs
    /// in to an account that already has a vault key.
    ///
    /// Every record is opened and sealed again with the same id, version and
    /// contents, dates included, in one SQLite transaction. If this fails or is
    /// interrupted, the vault still opens with the old key and only that one. Once it
    /// returns `Ok`, only the new key opens the vault, even after a power cut, and
    /// this `Vault` goes on working with it.
    ///
    /// What stays on this Mac ([`local`]) moves along in the same transaction, so letters go on
    /// as before with the same device keys.
    ///
    /// A damaged record can't be moved. It is kept as it is and stays in
    /// [`Vault::unreadable_records`], so one damaged note doesn't block signing in.
    ///
    /// **Syncing starts over.** The records are the same, but every ciphertext is new, so
    /// nothing on a server matches any more. Another key means another account, whose
    /// server has none of this. So this also forgets what was synced: the next sync gets
    /// everything the account has and sends every record of this vault. Deletions that no
    /// server has heard of yet are forgotten too.
    ///
    /// No other `Vault` may have the file open: it would go on writing records with
    /// the old key. This isn't a way to lock out someone who has the old key, because
    /// the file can hold remains of the old ciphertext until SQLite reuses the space.
    ///
    /// # Switching the key in the Keychain
    ///
    /// The Keychain and SQLite can't change together, so for a while the Keychain
    /// must hold both keys: the *current* item, which the app always uses, and a
    /// *next* item, which exists only during a change.
    ///
    /// 1. If there is a next item already, finish that change first, as below. Never
    ///    overwrite it: it may hold the only key to the vault.
    /// 2. Save the new key as the next item and read it back. Leave the current item
    ///    alone.
    /// 3. Call `change_key`.
    /// 4. Update the current item to the new key, in place. Don't delete it and add
    ///    it again.
    /// 5. Delete the next item.
    ///
    /// At launch, and after `change_key` returns an error (drop this `Vault` first),
    /// check for a next item. If there is one, open the vault with the current key:
    ///
    /// - **It opens.** Either the change never happened or all of it did except
    ///   step 5. Delete the next item. Signing in can start the change again.
    /// - **[`VaultError::WrongKey`].** Open the vault with the next key. If that
    ///   works, do steps 4 and 5. If it doesn't, keep both items and report the
    ///   error.
    /// - **Any other error** says nothing about the keys. Keep both items.
    ///
    /// | Interrupted | Current item | Next item | Vault opens with |
    /// |---|---|---|---|
    /// | Before step 2 | old | none | current |
    /// | After step 2, before the transaction commits | old | new | current |
    /// | After the commit, before step 4 | old | new | next |
    /// | Between steps 4 and 5 | new | new | either |
    /// | After step 5 | new | none | current |
    pub fn change_key(&mut self, new_key: RecordKey) -> Result<()> {
        // The caller drops the old key once this returns, so the commit must have
        // reached the disk by then. On macOS that takes F_FULLFSYNC: a plain fsync
        // can leave it in the drive's cache.
        let changed = self.durably(|vault| vault.reseal_in_transaction(&new_key));

        let (unreadable, new_ids) = changed?;
        self.key = new_key;
        self.mail.rename_contacts(&new_ids);
        for id in unreadable {
            self.mark_unreadable(id);
        }
        Ok(())
    }

    /// Runs `work`, and makes sure that what it commits survives a power cut once this
    /// returns.
    fn durably<T>(&mut self, work: impl FnOnce(&mut Self) -> Result<T>) -> Result<T> {
        self.conn.pragma_update(None, "synchronous", "FULL")?;
        self.conn.pragma_update(None, "fullfsync", true)?;
        let result = work(self);
        // Failing to go back to plain fsync only makes later saves slower.
        let _ = self.conn.pragma_update(None, "fullfsync", false);
        result
    }

    /// Commits the whole vault under `new_key`.
    fn reseal_in_transaction(&mut self, new_key: &RecordKey) -> Result<Resealed> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let resealed = reseal_all(&tx, &self.key, new_key)?;
        tx.commit()?;
        Ok(resealed)
    }

    /// Decrypts every record into the in-memory tree and search index. The user waits for
    /// this at launch, so all processor cores take part in it.
    fn load(&mut self) -> Result<()> {
        let mut stmt = self
            .conn
            .prepare("SELECT id, kind, version, ciphertext FROM records")?;
        let mut rows = stmt.query([])?;
        loop {
            // Not all at once, or a big vault would be in memory twice.
            let mut batch = Vec::new();
            let mut size = 0;
            while size < LOAD_BATCH_BYTES {
                let Some(row) = rows.next()? else { break };
                let id_bytes: Vec<u8> = row.get(0)?;
                let Ok(id) = Uuid::from_slice(&id_bytes) else {
                    continue;
                };
                let sealed: Vec<u8> = row.get(3)?;
                size += sealed.len();
                batch.push(StoredRecord {
                    id,
                    kind: row.get(1)?,
                    version: row.get(2)?,
                    sealed,
                });
            }
            if batch.is_empty() {
                break;
            }
            for (id, record) in read_records(&self.key, &self.titles, &batch) {
                match record {
                    // A borrow of `self.conn` is still in use, so neither uses `Vault::show`.
                    Some(ReadRecord::InTree(node, words)) => {
                        self.index.insert_words(id, words);
                        self.nodes.insert(id, node);
                    }
                    Some(ReadRecord::NotInTree(payload, title, preview, version)) => {
                        if payload.kind == RecordKind::Draft {
                            self.drafts.show(id, &payload, title, preview, version);
                        } else {
                            self.mail.show(id, &payload, title, preview, version);
                        }
                    }
                    None => {
                        self.unreadable.insert(id);
                    }
                }
            }
        }
        drop(rows);
        drop(stmt);
        self.repair_tree();
        Ok(())
    }

    /// Works out where each record is shown, in memory only. Records whose parent is
    /// missing or isn't a folder are at the top level. Of folders that are inside each
    /// other, the one with the lowest id is.
    ///
    /// This depends on the records alone, so Macs with the same records show the same
    /// tree.
    fn repair_tree(&mut self) {
        let is_folder = |id: &Uuid| self.nodes.get(id).is_some_and(|n| n.kind == Kind::Folder);
        let mut parents: HashMap<Uuid, Option<Uuid>> = (self.nodes.iter())
            .map(|(id, node)| (*id, node.stored_parent.filter(is_folder)))
            .collect();
        let mut at_top = Vec::new();
        let mut seen = HashSet::new();
        for start in parents.keys() {
            let mut path = Vec::new();
            let mut next = Some(*start);
            while let Some(id) = next {
                if !seen.insert(id) {
                    // Either an earlier path went on from here, or this one has come
                    // back to where it was.
                    if let Some(first) = path.iter().position(|p| *p == id) {
                        at_top.extend(path[first..].iter().min().copied());
                    }
                    break;
                }
                path.push(id);
                next = parents[&id];
            }
        }
        for id in at_top {
            parents.insert(id, None);
        }
        for (id, node) in &mut self.nodes {
            node.parent = parents[id];
        }
    }

    fn now(&self) -> Millis {
        (self.clock)().into()
    }

    fn entry(&self, id: Uuid, node: &Node) -> Entry {
        Entry {
            id,
            kind: node.kind,
            parent_id: node.parent,
            title: node.title.clone(),
            version: node.version,
            created_at: node.created_at.map(Into::into),
            edited_at: node.edited_at.map(Into::into),
            conflict_of: node.conflict_of,
        }
    }

    fn node(&self, id: Uuid) -> Result<&Node> {
        match self.nodes.get(&id) {
            Some(node) => Ok(node),
            None if self.unreadable.contains(&id) => Err(VaultError::Tampered(id)),
            None => Err(VaultError::NotFound(id)),
        }
    }

    fn require_folder(&self, id: Option<Uuid>) -> Result<()> {
        if let Some(id) = id {
            if self.node(id)?.kind != Kind::Folder {
                return Err(VaultError::NotAFolder(id));
            }
        }
        Ok(())
    }

    /// Reads and decrypts a record's payload from SQLite. A record that turns out
    /// to be damaged is marked unreadable.
    fn read_payload(&mut self, id: Uuid) -> Result<Payload> {
        let result = self.stored_payload(id);
        if let Err(VaultError::Tampered(_)) = result {
            self.mark_unreadable(id);
        }
        result
    }

    /// The version of any readable record.
    fn version(&self, id: Uuid) -> Option<u64> {
        let node = self.nodes.get(&id).map(|node| node.version);
        node.or_else(|| self.mail.version(id))
            .or_else(|| self.drafts.version(id))
    }

    fn stored_payload(&self, id: Uuid) -> Result<Payload> {
        let expected = match self.version(id) {
            Some(version) => version,
            None => self.node(id)?.version,
        };
        let row: Option<(String, i64, Vec<u8>)> = self
            .conn
            .query_row(
                "SELECT kind, version, ciphertext FROM records WHERE id = ?1",
                params![id.as_bytes()],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        let Some((kind, version, sealed)) = row else {
            return Err(VaultError::NotFound(id));
        };
        match decrypt_payload(&self.key, id, &kind, version, &sealed) {
            Ok((payload, version)) if version == expected => Ok(payload),
            _ => Err(VaultError::Tampered(id)),
        }
    }

    /// Puts a record into the in-memory state, in place of an earlier version. For a note or
    /// folder that may be in a new place, [`Vault::repair_tree`] has to follow.
    fn show(&mut self, id: Uuid, payload: &Payload, version: u64) {
        self.unreadable.remove(&id);
        let title = payload.shown_title(&self.titles);
        match payload.kind.in_tree() {
            Some(kind) => {
                // It may have been one until now.
                self.drafts.hide(id);
                self.index.insert(id, &title, &payload.body);
                self.nodes
                    .insert(id, Node::new(kind, payload, title, version));
            }
            None => {
                let preview = payload.preview(&self.titles);
                if payload.kind == RecordKind::Draft {
                    self.drafts.show(id, payload, title, preview, version);
                } else {
                    self.mail.show(id, payload, title, preview, version);
                }
            }
        }
    }

    fn hide(&mut self, id: Uuid) {
        self.nodes.remove(&id);
        self.index.remove(id);
        self.drafts.hide(id);
        self.mail.hide(id);
    }

    fn mark_unreadable(&mut self, id: Uuid) {
        self.hide(id);
        self.unreadable.insert(id);
        for node in self.nodes.values_mut() {
            if node.parent == Some(id) {
                node.parent = None;
            }
        }
    }

    /// Seals `payload` as the next version of `id` (version 1 for a new record)
    /// and writes it, then updates the in-memory state. Sets the payload's history.
    fn write(&mut self, id: Uuid, mut payload: Payload) -> Result<u64> {
        let previous = self.version(id);
        let tx = self.conn.transaction()?;
        let version = write_in(&tx, &self.key, id, previous, &mut payload)?;
        tx.commit()?;
        self.show(id, &payload, version);
        Ok(version)
    }

    /// Creates a folder under `parent_id`, or at the top level if `None`.
    pub fn create_folder(&mut self, parent_id: Option<Uuid>, title: &str) -> Result<Entry> {
        check_size(title, "")?;
        self.require_folder(parent_id)?;
        let id = (self.new_id)();
        self.write(id, Payload::new(Kind::Folder, parent_id, title))?;
        self.get_entry(id)
    }

    /// Creates a note under `parent_id`, or at the top level if `None`.
    pub fn create_note(
        &mut self,
        parent_id: Option<Uuid>,
        title: &str,
        body: &str,
    ) -> Result<Note> {
        check_size(title, body)?;
        self.require_folder(parent_id)?;
        let id = (self.new_id)();
        let now = Some(self.now());
        let payload = Payload {
            body: body.to_owned(),
            created_at: now,
            edited_at: now,
            ..Payload::new(Kind::Note, parent_id, title)
        };
        self.write(id, payload)?;
        self.note_with_text(id, body)
    }

    /// The note `id` as it is now, whose text is known to be this.
    fn note_with_text(&self, id: Uuid, body: &str) -> Result<Note> {
        let node = self.node(id)?;
        Ok(Note {
            id,
            parent_id: node.parent,
            title: node.title.clone(),
            body: body.to_owned(),
            version: node.version,
            created_at: node.created_at.map(Into::into),
            edited_at: node.edited_at.map(Into::into),
            conflict_of: node.conflict_of,
        })
    }

    /// Returns a note or folder without the note body.
    pub fn get_entry(&self, id: Uuid) -> Result<Entry> {
        let node = self.node(id)?;
        Ok(self.entry(id, node))
    }

    /// Reads a note with its body, decrypting it from storage.
    pub fn get_note(&mut self, id: Uuid) -> Result<Note> {
        if self.node(id)?.kind != Kind::Note {
            return Err(VaultError::NotANote(id));
        }
        let payload = self.read_payload(id)?;
        self.note_with_text(id, &payload.body)
    }

    /// Replaces a note's title and body. The edited date changes only if one of
    /// them does.
    ///
    /// This overwrites whatever is there. An editor in a vault that syncs must use
    /// [`Vault::save_note`] instead.
    pub fn update_note(&mut self, id: Uuid, title: &str, body: &str) -> Result<Note> {
        check_size(title, body)?;
        let node = self.node(id)?;
        if node.kind != Kind::Note {
            return Err(VaultError::NotANote(id));
        }
        let (stored_parent, parent) = (node.stored_parent, node.parent);
        let (created_at, last_edited_at) = (node.created_at, node.edited_at);
        let conflict_of = node.conflict_of;
        let edited_at = match self.stored_payload(id) {
            Ok(old) if old.title == title && old.body == body => last_edited_at,
            Err(VaultError::Storage(e)) => return Err(e.into()),
            // A damaged copy counts as a change: saving replaces it.
            _ => Some(self.now()),
        };
        let payload = Payload {
            body: body.to_owned(),
            created_at,
            edited_at,
            conflict_of,
            ..Payload::new(Kind::Note, stored_parent, title)
        };
        self.write(id, payload)?;
        self.nodes.get_mut(&id).unwrap().parent = parent;
        self.note_with_text(id, body)
    }

    /// Saves what the user typed into a note, whose body was `loaded_body` when the
    /// editor last loaded or saved it. Nothing is lost if a sync changed the note since:
    ///
    /// - The body is still `loaded_body`: this is [`Vault::update_note`].
    /// - Another Mac's text came in: the typed text keeps the note, and the other becomes
    ///   a conflict copy beside it. If nothing was typed, the other text stays, and is
    ///   returned.
    /// - The note was deleted: it comes back with the typed text.
    /// - The note was deleted, and came back as a draft from a Mac where it still was one: the
    ///   typed text makes it a note again, and the other becomes a draft of its own.
    pub fn save_note(
        &mut self,
        id: Uuid,
        loaded_body: &str,
        title: &str,
        body: &str,
    ) -> Result<SavedNote> {
        check_size(title, body)?;
        let mut conflict_copy = None;
        let note = match self.stored_payload(id) {
            Ok(stored) if stored.kind == RecordKind::Draft && body != loaded_body => {
                conflict_copy = self.keep_conflict_copy(id)?;
                self.make_note_again(id, title, body)?
            }
            Ok(stored) if stored.kind != RecordKind::Note => return Err(VaultError::NotANote(id)),
            Ok(stored) if stored.body != loaded_body && stored.body != body => {
                if body == loaded_body {
                    self.note_with_text(id, &stored.body)?
                } else {
                    conflict_copy = self.keep_conflict_copy(id)?;
                    self.update_note(id, title, body)?
                }
            }
            Err(VaultError::NotFound(_)) if body != loaded_body => {
                self.bring_back(id, title, body)?
            }
            // `update_note` replaces a damaged copy, and reports anything else.
            _ => self.update_note(id, title, body)?,
        };
        Ok(SavedNote {
            note,
            conflict_copy,
        })
    }

    /// Renames a folder.
    pub fn rename_folder(&mut self, id: Uuid, title: &str) -> Result<Entry> {
        check_size(title, "")?;
        let node = self.node(id)?;
        if node.kind != Kind::Folder {
            return Err(VaultError::NotAFolder(id));
        }
        let (stored_parent, parent) = (node.stored_parent, node.parent);
        self.write(id, Payload::new(Kind::Folder, stored_parent, title))?;
        self.nodes.get_mut(&id).unwrap().parent = parent;
        self.get_entry(id)
    }

    /// Moves a note or folder under `parent_id`, or to the top level if `None`.
    /// Refuses to move a folder into itself or into one of its descendants.
    pub fn move_entry(&mut self, id: Uuid, parent_id: Option<Uuid>) -> Result<Entry> {
        self.node(id)?;
        self.require_folder(parent_id)?;
        if let Some(target) = parent_id {
            let mut current = Some(target);
            while let Some(c) = current {
                if c == id {
                    return Err(VaultError::Cycle {
                        id,
                        parent_id: target,
                    });
                }
                current = self.nodes[&c].parent;
            }
        }
        let mut payload = self.read_payload(id)?;
        payload.parent_id = parent_id;
        self.settle_loop(id)?;
        self.write(id, payload)?;
        self.get_entry(id)
    }

    /// If folder `id` is in a loop, stores that the loop's top folder is at the top
    /// level. Otherwise that folder would jump back into the other once `id` leaves.
    fn settle_loop(&mut self, id: Uuid) -> Result<()> {
        let stored_parent = |id: Uuid| self.nodes.get(&id).and_then(|node| node.stored_parent);
        let mut top = None;
        let mut seen = HashSet::new();
        let mut next = stored_parent(id);
        while let Some(folder) = next.filter(|folder| *folder != id && seen.insert(*folder)) {
            if self.nodes.get(&folder).is_some_and(|n| n.parent.is_none()) {
                top = Some(folder);
            }
            next = stored_parent(folder);
        }
        if let (Some(top), true) = (top, next == Some(id)) {
            let mut payload = self.read_payload(top)?;
            payload.parent_id = None;
            self.write(top, payload)?;
        }
        Ok(())
    }

    /// Deletes a note, or a folder with everything inside it. Also removes records
    /// listed by [`Vault::unreadable_records`]; if an account has a good copy of such a
    /// record, the next sync brings it back.
    pub fn delete(&mut self, id: Uuid) -> Result<()> {
        if self.unreadable.contains(&id) {
            let tx = self.conn.transaction()?;
            tx.execute("DELETE FROM records WHERE id = ?1", params![id.as_bytes()])?;
            sync::forget_record(&tx, id)?;
            tx.commit()?;
            self.unreadable.remove(&id);
            return Ok(());
        }
        self.node(id)?;
        let mut doomed = vec![id];
        let mut i = 0;
        while i < doomed.len() {
            let parent = doomed[i];
            doomed.extend(
                self.nodes
                    .iter()
                    .filter(|(_, n)| n.parent == Some(parent))
                    .map(|(child, _)| *child),
            );
            i += 1;
        }
        let tx: Transaction<'_> = self.conn.transaction()?;
        {
            let mut stmt = tx.prepare("DELETE FROM records WHERE id = ?1")?;
            for d in &doomed {
                let node = &self.nodes[d];
                let marker =
                    sync::Marker::new(node.kind.into(), node.stored_parent, node.created_at);
                sync::before_delete(&tx, &self.key, *d, node.version, marker)?;
                stmt.execute(params![d.as_bytes()])?;
            }
        }
        tx.commit()?;
        for d in doomed {
            self.hide(d);
        }
        Ok(())
    }

    /// Replaces the clock and the source of new ids, so that a test can be repeated.
    #[doc(hidden)]
    pub fn replace_clock_and_ids(
        &mut self,
        clock: impl Fn() -> SystemTime + Send + 'static,
        new_id: impl FnMut() -> Uuid + Send + 'static,
    ) {
        self.clock = Box::new(clock);
        self.new_id = Box::new(new_id);
    }

    /// Every note and folder, in no particular order.
    pub fn entries(&self) -> Vec<Entry> {
        (self.nodes.iter())
            .map(|(id, node)| self.entry(*id, node))
            .collect()
    }

    /// Lists the notes and folders directly inside `parent_id`, or at the top level
    /// if `None`: folders first, then by title, ignoring case.
    pub fn list_children(&self, parent_id: Option<Uuid>) -> Result<Vec<Entry>> {
        self.require_folder(parent_id)?;
        let mut children: Vec<Entry> = self
            .nodes
            .iter()
            .filter(|(_, n)| n.parent == parent_id)
            .map(|(id, n)| self.entry(*id, n))
            .collect();
        sort_entries(&mut children);
        Ok(children)
    }

    /// The `limit` most recently edited notes across all folders, newest first.
    /// Notes without an edited date come last. Ties are ordered by title, ignoring
    /// case.
    pub fn recent_notes(&self, limit: usize) -> Vec<Entry> {
        let mut notes: Vec<Entry> = self
            .nodes
            .iter()
            .filter(|(_, n)| n.kind == Kind::Note)
            .map(|(id, n)| self.entry(*id, n))
            .collect();
        // `None` sorts below every date, so it ends up last.
        notes.sort_by(|a, b| {
            b.edited_at
                .cmp(&a.edited_at)
                .then_with(|| title_order(a, b))
        });
        notes.truncate(limit);
        notes
    }

    /// Full-text search over note titles and bodies and folder titles. Every word
    /// of the query must match the start of a word in the record. Records matching
    /// more query words in the title come first, then by title.
    pub fn search(&self, query: &str) -> Vec<Entry> {
        let mut hits: Vec<(usize, Entry)> = self
            .index
            .search(query)
            .into_iter()
            .filter_map(|(id, score)| self.nodes.get(&id).map(|n| (score, self.entry(id, n))))
            .collect();
        // Comparing titles in lowercase is slow, so each is made only once.
        hits.sort_by_cached_key(|(score, entry)| {
            (Reverse(*score), entry.title.to_lowercase(), entry.id)
        });
        hits.into_iter().map(|(_, e)| e).collect()
    }

    /// Ids of records that failed authentication: changed outside the app or
    /// damaged. They can be deleted with [`Vault::delete`].
    pub fn unreadable_records(&self) -> Vec<Uuid> {
        let mut ids: Vec<Uuid> = self.unreadable.iter().copied().collect();
        ids.sort();
        ids
    }
}

fn title_order(a: &Entry, b: &Entry) -> std::cmp::Ordering {
    a.title
        .to_lowercase()
        .cmp(&b.title.to_lowercase())
        .then_with(|| a.id.cmp(&b.id))
}

fn sort_entries(entries: &mut [Entry]) {
    entries.sort_by(|a, b| {
        let folder_first = (a.kind != Kind::Folder).cmp(&(b.kind != Kind::Folder));
        folder_first.then_with(|| title_order(a, b))
    });
}

/// How much ciphertext [`Vault::load`] reads before it decrypts it.
const LOAD_BATCH_BYTES: usize = 16 * 1024 * 1024;

/// A row of the table of records.
struct StoredRecord {
    id: Uuid,
    kind: String,
    version: i64,
    sealed: Vec<u8>,
}

/// What [`Vault::load`] needs of a record. The text of a note isn't kept.
enum ReadRecord {
    InTree(Node, Words),
    /// With its title and preview.
    NotInTree(Payload, String, String, u64),
}

/// Decrypts records on several threads. `None` stands for a damaged one.
fn read_records(
    key: &RecordKey,
    titles: &Reader,
    records: &[StoredRecord],
) -> Vec<(Uuid, Option<ReadRecord>)> {
    let read = |record: &StoredRecord| {
        let decrypted =
            decrypt_payload(key, record.id, &record.kind, record.version, &record.sealed);
        let record_read =
            decrypted
                .ok()
                .map(|(mut payload, version)| match payload.kind.in_tree() {
                    Some(kind) => {
                        let title = payload.shown_title(titles);
                        let words = Words::of(&title, &payload.body);
                        ReadRecord::InTree(Node::new(kind, &payload, title, version), words)
                    }
                    None => {
                        let (title, preview) =
                            (payload.shown_title(titles), payload.preview(titles));
                        // Only an open letter or draft needs its text.
                        payload.body = String::new();
                        ReadRecord::NotInTree(payload, title, preview, version)
                    }
                });
        (record.id, record_read)
    };
    let threads = thread::available_parallelism()
        .map_or(1, NonZero::get)
        .min(8);
    // A thread takes longer to start than a few notes take to read.
    let share = records.len().div_ceil(threads).max(32);
    if records.len() <= share {
        return records.iter().map(read).collect();
    }
    thread::scope(|scope| {
        let parts: Vec<_> = (records.chunks(share))
            .map(|part| scope.spawn(move || part.iter().map(read).collect::<Vec<_>>()))
            .collect();
        parts
            .into_iter()
            .flat_map(|part| part.join().expect("reading a record doesn't panic"))
            .collect()
    })
}

/// Seals `payload` as the version after `previous` (`None` for a new record) and stores it.
/// Sets the payload's history. Returns the version.
fn write_in(
    tx: &Transaction<'_>,
    key: &RecordKey,
    id: Uuid,
    previous: Option<u64>,
    payload: &mut Payload,
) -> Result<u64> {
    payload.history = sync::before_change(tx, key, id)?.unwrap_or_default();
    let version = match previous {
        Some(version) => version,
        None => sync::remove_marker(tx, id)?,
    } + 1;
    let sealed = seal_payload(key, id, version, payload);
    match previous {
        None => {
            tx.execute(
                "INSERT INTO records (id, kind, version, ciphertext) VALUES (?1, ?2, ?3, ?4)",
                params![
                    id.as_bytes(),
                    payload.kind.as_str(),
                    version_to_sql(version),
                    sealed
                ],
            )?;
        }
        Some(prev) => {
            let changed = tx.execute(
                "UPDATE records SET version = ?2, ciphertext = ?3, kind = ?5
                 WHERE id = ?1 AND version = ?4",
                params![
                    id.as_bytes(),
                    version_to_sql(version),
                    sealed,
                    version_to_sql(prev),
                    payload.kind.as_str()
                ],
            )?;
            if changed != 1 {
                return Err(VaultError::Tampered(id));
            }
        }
    }
    Ok(version)
}

/// The damaged records, and the contacts whose id changed, with the old id first.
type Resealed = (Vec<Uuid>, Vec<(Uuid, Uuid)>);

/// Seals the key check value, every record and what stays on this Mac again with `new_key`,
/// inside `tx`. Leaves records that `old_key` doesn't open as they are.
fn reseal_all(tx: &Transaction<'_>, old_key: &RecordKey, new_key: &RecordKey) -> Result<Resealed> {
    // If the file's key was changed behind our back, every record would look
    // damaged. Stop instead.
    Vault::check_key(tx, old_key)?;
    let key_check = seal_record(new_key, KEY_CHECK_ID.as_bytes(), 0, KEY_CHECK_PLAINTEXT);
    tx.execute(
        "UPDATE meta SET value = ?1 WHERE name = 'key_check'",
        params![key_check],
    )?;
    sync::forget_all(tx)?;

    // Collected first, because SQLite may return a row again if it changes during
    // the query.
    let ids: Vec<[u8; 16]> = tx
        .prepare("SELECT id FROM records")?
        .query_map([], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut select = tx.prepare("SELECT version, ciphertext FROM records WHERE id = ?1")?;
    let mut update = tx.prepare("UPDATE records SET ciphertext = ?2 WHERE id = ?1")?;
    let mut unreadable = Vec::new();
    for id in ids {
        let (version, sealed): (i64, Vec<u8>) =
            select.query_row(params![id], |row| Ok((row.get(0)?, row.get(1)?)))?;
        let resealed = u64::try_from(version)
            .map_err(|_| CryptoError::Malformed)
            .and_then(|version| reseal_record(old_key, new_key, &id, version, &sealed));
        match resealed {
            Ok(sealed) => {
                update.execute(params![id, sealed])?;
            }
            Err(_) => unreadable.push(Uuid::from_bytes(id)),
        }
    }
    drop((select, update));
    let new_ids = mail::reseal_contacts(tx, new_key)?;
    local::reseal(tx, old_key, new_key)?;
    Ok((unreadable, new_ids))
}

fn seal_payload(key: &RecordKey, id: Uuid, version: u64, payload: &impl Serialize) -> Vec<u8> {
    let plain = serde_json::to_vec(payload).expect("payload serializes");
    seal_record(key, id.as_bytes(), version, &plain)
}

/// Authenticates and parses one stored record. The kind column must match the
/// kind inside the ciphertext.
fn decrypt_payload(
    key: &RecordKey,
    id: Uuid,
    kind: &str,
    version: i64,
    sealed: &[u8],
) -> Result<(Payload, u64), CryptoError> {
    let version = u64::try_from(version).map_err(|_| CryptoError::Malformed)?;
    let plain = open_record(key, id.as_bytes(), version, sealed)?;
    let payload = Payload::parse(&plain)?;
    if kind != payload.kind.as_str() {
        return Err(CryptoError::Malformed);
    }
    Ok((payload, version))
}

#[cfg(test)]
mod tests;
