//! The encrypted note vault, for Swift.
//!
//! Swift reads the vault key from the Keychain and passes it to [`Vault::open`];
//! Rust never touches the Keychain. Ids are `UUID` in Swift (see `uniffi.toml`).

use std::ops::{Deref, DerefMut};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::SystemTime;

use rolltop_vault::uuid::Uuid;
use rolltop_vault::{self as core, Entry, Kind as EntryKind, Note, SavedNote};
use zeroize::Zeroize;

uniffi::custom_type!(Uuid, String, {
    remote,
    lower: |id| id.to_string(),
    try_lift: |s| Ok(Uuid::parse_str(&s)?),
});

/// Errors from vault operations. Each case is a distinct failure the app can act on.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum VaultError {
    /// The key passed to `open` isn't 32 bytes.
    #[error("the vault key must be 32 bytes")]
    InvalidKey,
    /// The key doesn't open this vault.
    #[error("the key doesn't open this vault")]
    WrongKey,
    #[error("no note or folder has id {id}")]
    NotFound { id: Uuid },
    /// A folder was needed, but `id` is a note.
    #[error("{id} is not a folder")]
    NotAFolder { id: Uuid },
    /// A note was needed, but `id` is a folder.
    #[error("{id} is not a note")]
    NotANote { id: Uuid },
    /// Moving `id` under `parent_id` would put a folder inside itself.
    #[error("moving {id} under {parent_id} would put a folder inside itself")]
    Cycle { id: Uuid, parent_id: Uuid },
    /// Title and body together are over `limit` bytes of UTF-8.
    #[error("the text is {size} bytes, over the limit of {limit}")]
    TooLarge { size: u64, limit: u64 },
    /// The record was changed outside the app or is damaged.
    #[error("record {id} is damaged or was changed outside the app")]
    Tampered { id: Uuid },
    /// `close` was called before.
    #[error("the vault is closed")]
    Closed,
    /// Sync stopped because the vault changed accounts or keys.
    #[error("the vault isn't syncing with this account")]
    NotSyncing,
    /// SQLite failed, e.g. the disk is full or the file isn't a vault.
    #[error("storage error: {message}")]
    Storage { message: String },
}

impl From<core::VaultError> for VaultError {
    fn from(e: core::VaultError) -> Self {
        use core::VaultError as E;
        match e {
            E::WrongKey => Self::WrongKey,
            E::NotSyncing => Self::NotSyncing,
            E::NotFound(id) => Self::NotFound { id },
            E::NotAFolder(id) => Self::NotAFolder { id },
            E::NotANote(id) => Self::NotANote { id },
            E::Cycle { id, parent_id } => Self::Cycle { id, parent_id },
            E::TooLarge { size, limit } => Self::TooLarge {
                size: size as u64,
                limit: limit as u64,
            },
            E::Tampered(id) => Self::Tampered { id },
            E::Storage(e) => Self::Storage {
                message: e.to_string(),
            },
        }
    }
}

// `uniffi::remote` exports a type of another crate as it is, and drops the copy of its definition
// here. The build fails if a field is missing or has another type.

#[uniffi::remote(Enum)]
pub enum EntryKind {
    Note,
    Folder,
}

/// A note or folder without the note body: a sidebar row or search hit.
#[uniffi::remote(Record)]
pub struct Entry {
    pub id: Uuid,
    pub kind: EntryKind,
    /// The containing folder, or nil at the top level.
    pub parent_id: Option<Uuid>,
    pub title: String,
    /// Starts at 1 and goes up by one on every change.
    pub version: u64,
    /// When the note was created. Nil for folders and for notes made before the
    /// vault stored dates.
    pub created_at: Option<SystemTime>,
    /// When the note's title or body last changed; the created date if they never
    /// have. Nil for folders and for notes last edited before the vault stored
    /// dates.
    pub edited_at: Option<SystemTime>,
    /// For a conflict copy: the note it is a copy of, which may be deleted by now. It has
    /// the text that didn't stay in that note when two Macs edited it at the same time.
    pub conflict_of: Option<Uuid>,
}

/// A note with its Markdown body.
#[uniffi::remote(Record)]
pub struct Note {
    pub id: Uuid,
    pub parent_id: Option<Uuid>,
    pub title: String,
    pub body: String,
    pub version: u64,
    /// When the note was created. Nil if it was made before the vault stored dates.
    pub created_at: Option<SystemTime>,
    /// When the title or body last changed; the created date if they never have.
    /// Nil if that was before the vault stored dates.
    pub edited_at: Option<SystemTime>,
    /// See `Entry`.
    pub conflict_of: Option<Uuid>,
}

/// What `save_note` did.
#[uniffi::remote(Record)]
pub struct SavedNote {
    pub note: Note,
    /// The conflict copy that keeps the text a sync had put into the note meanwhile.
    pub conflict_copy: Option<Uuid>,
}

/// Reads the Markdown of notes and letters for lists. Can be called on any thread, and with the
/// vault locked, so don't use the vault here.
#[uniffi::export(with_foreign)]
pub trait TitleReader: Send + Sync {
    /// The title that this text is stored with now. Gets only its first lines.
    fn title(&self, start: String) -> String;
    /// `LetterEntry.preview` for a letter that starts with these lines.
    fn preview(&self, start: String) -> String;
}

/// The app's reader, for the core.
struct ForeignReader(Arc<dyn TitleReader>);

impl core::TitleReader for ForeignReader {
    fn title(&self, start: &str) -> String {
        self.0.title(start.to_owned())
    }
    fn preview(&self, start: &str) -> String {
        self.0.preview(start.to_owned())
    }
}

/// An open, unlocked vault. Safe to share between threads; calls are serialized.
#[derive(uniffi::Object)]
pub struct Vault {
    /// `None` once closed.
    inner: Mutex<Option<core::Vault>>,
}

/// An open vault, locked for one call.
pub(crate) struct OpenVault<'a>(MutexGuard<'a, Option<core::Vault>>);

impl Deref for OpenVault<'_> {
    type Target = core::Vault;
    fn deref(&self) -> &core::Vault {
        self.0.as_ref().expect("checked when it was locked")
    }
}

impl DerefMut for OpenVault<'_> {
    fn deref_mut(&mut self) -> &mut core::Vault {
        self.0.as_mut().expect("checked when it was locked")
    }
}

impl Vault {
    pub(crate) fn lock(&self) -> Result<OpenVault<'_>, VaultError> {
        let guard = self.lock_any();
        if guard.is_none() {
            return Err(VaultError::Closed);
        }
        Ok(OpenVault(guard))
    }

    pub(crate) fn lock_any(&self) -> MutexGuard<'_, Option<core::Vault>> {
        // A panic mid-call can't leave SQLite inconsistent, so keep going.
        self.inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    #[cfg(test)]
    pub(crate) fn is_locked(&self) -> bool {
        self.inner.try_lock().is_err()
    }
}

/// Reads a vault key from Swift and wipes the copy.
pub(crate) fn vault_key(mut key: Vec<u8>) -> Result<core::VaultKey, VaultError> {
    let parsed = core::VaultKey::from_slice(&key);
    key.zeroize();
    parsed.map_err(|_| VaultError::InvalidKey)
}

#[uniffi::export]
impl Vault {
    /// Opens the vault file at `path`, creating it if it doesn't exist. `key` is
    /// the 32-byte vault key; this function wipes its copy after use.
    ///
    /// Titles that an older version of the app stored with Markdown marks show as `titles` reads
    /// them from the text. What is stored stays as it is. Letters without a title get a preview.
    /// Only tests leave out `titles`: then titles show as they are stored, without previews.
    #[uniffi::constructor(default(titles = None))]
    pub fn open(
        path: String,
        key: Vec<u8>,
        titles: Option<Arc<dyn TitleReader>>,
    ) -> Result<Arc<Self>, VaultError> {
        let key = vault_key(key)?;
        let vault = match titles {
            Some(titles) => {
                core::Vault::open_reading_titles(path, key, Arc::new(ForeignReader(titles)))?
            }
            None => core::Vault::open(path, key)?,
        };
        Ok(Arc::new(Self {
            inner: Mutex::new(Some(vault)),
        }))
    }

    /// Encrypts everything again with `new_key`, in one step: afterwards only
    /// `new_key` opens the file, or after an error only the old key. Takes time with
    /// many notes.
    ///
    /// First save `new_key` where a crash can't lose it. Nothing else may have the file
    /// open. After an error, close this vault before using the file again.
    pub fn change_key(&self, new_key: Vec<u8>) -> Result<(), VaultError> {
        let new_key = vault_key(new_key)?;
        Ok(self.lock()?.change_key(new_key)?)
    }

    /// Closes the file, also if something still holds this object. After this, calls
    /// throw `Closed`, or return nothing if they can't throw.
    pub fn close(&self) {
        *self.lock_any() = None;
    }

    /// Creates a folder inside `parent_id`, or at the top level if nil.
    pub fn create_folder(
        &self,
        parent_id: Option<Uuid>,
        title: String,
    ) -> Result<Entry, VaultError> {
        Ok(self.lock()?.create_folder(parent_id, &title)?)
    }

    /// Creates a note inside `parent_id`, or at the top level if nil.
    pub fn create_note(
        &self,
        parent_id: Option<Uuid>,
        title: String,
        body: String,
    ) -> Result<Note, VaultError> {
        Ok(self.lock()?.create_note(parent_id, &title, &body)?)
    }

    /// Reads a note with its body.
    pub fn note(&self, id: Uuid) -> Result<Note, VaultError> {
        Ok(self.lock()?.get_note(id)?)
    }

    /// Saves what the user typed into a note, whose body was `loaded_body` when the
    /// editor last loaded or saved it. If a sync has changed the note since, the typed
    /// text keeps the note and the other becomes a conflict copy; if a sync has deleted
    /// it, it comes back.
    pub fn save_note(
        &self,
        id: Uuid,
        loaded_body: String,
        title: String,
        body: String,
    ) -> Result<SavedNote, VaultError> {
        Ok((self.lock()?).save_note(id, &loaded_body, &title, &body)?)
    }

    pub fn rename_folder(&self, id: Uuid, title: String) -> Result<Entry, VaultError> {
        Ok(self.lock()?.rename_folder(id, &title)?)
    }

    /// Moves a note or folder into `parent_id`, or to the top level if nil.
    /// Throws `Cycle` if a folder would end up inside itself.
    pub fn move_entry(&self, id: Uuid, parent_id: Option<Uuid>) -> Result<Entry, VaultError> {
        Ok(self.lock()?.move_entry(id, parent_id)?)
    }

    /// Deletes a note, or a folder with everything inside it.
    pub fn delete(&self, id: Uuid) -> Result<(), VaultError> {
        Ok(self.lock()?.delete(id)?)
    }

    /// Every note and folder, in no particular order. All in one call, so this can't mix the
    /// states before and after a sync's changes.
    pub fn entries(&self) -> Result<Vec<Entry>, VaultError> {
        Ok(self.lock()?.entries())
    }

    /// The `limit` most recently edited notes across all folders, newest first.
    /// Notes without an edited date come last, by title.
    pub fn recent_notes(&self, limit: u32) -> Vec<Entry> {
        self.lock()
            .map_or(Vec::new(), |vault| vault.recent_notes(limit as usize))
    }

    /// Full-text search over titles and bodies. Every query word must match the
    /// start of a word; best title matches first.
    pub fn search(&self, query: String) -> Vec<Entry> {
        self.lock().map_or(Vec::new(), |vault| vault.search(&query))
    }

    /// The words that the user taught the spelling checker, sorted. They stay on this Mac.
    pub fn learned_words(&self) -> Result<Vec<String>, VaultError> {
        Ok(self.lock()?.learned_words()?)
    }

    /// Adds a word to those, or takes it away.
    pub fn set_word_learned(&self, word: String, is_learned: bool) -> Result<(), VaultError> {
        Ok(self.lock()?.set_word_learned(&word, is_learned)?)
    }

    /// Records that failed authentication and are hidden. `delete` removes them.
    pub fn unreadable_records(&self) -> Vec<Uuid> {
        self.lock()
            .map_or(Vec::new(), |vault| vault.unreadable_records())
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use super::*;

    #[test]
    fn open_checks_key_length_and_key() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("v.sqlite").to_string_lossy().into_owned();
        assert!(matches!(
            Vault::open(path.clone(), vec![0; 16], None),
            Err(VaultError::InvalidKey)
        ));
        let vault = Vault::open(path.clone(), vec![7; 32], None).unwrap();
        let folder = vault.create_folder(None, "Folder".into()).unwrap();
        let note = vault
            .create_note(Some(folder.id), "Title".into(), "Body".into())
            .unwrap();
        let entries = vault.entries().unwrap().into_iter();
        let all: HashSet<_> = entries.map(|e| (e.id, e.kind, e.parent_id)).collect();
        assert_eq!(
            all,
            HashSet::from([
                (folder.id, EntryKind::Folder, None),
                (note.id, EntryKind::Note, Some(folder.id)),
            ])
        );
        assert!(matches!(
            vault.move_entry(folder.id, Some(folder.id)),
            Err(VaultError::Cycle { .. })
        ));
        drop(vault);

        assert!(matches!(
            Vault::open(path.clone(), vec![8; 32], None),
            Err(VaultError::WrongKey)
        ));
        let vault = Vault::open(path, vec![7; 32], None).unwrap();
        assert_eq!(vault.note(note.id).unwrap(), note);
        assert_eq!(vault.search("body".into())[0].id, note.id);
        assert!(note.created_at.is_some());
        assert_eq!(note.edited_at, note.created_at);
        let recent = vault.recent_notes(20);
        assert_eq!((recent.len(), recent[0].id), (1, note.id));
        assert_eq!(recent[0].edited_at, note.edited_at);
    }

    #[test]
    fn a_changed_key_and_a_closed_vault() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("v.sqlite").to_string_lossy().into_owned();
        let vault = Vault::open(path.clone(), vec![7; 32], None).unwrap();
        let note = vault.create_note(None, "T".into(), "B".into()).unwrap();
        assert!(matches!(
            vault.change_key(vec![8; 31]),
            Err(VaultError::InvalidKey)
        ));
        vault.change_key(vec![8; 32]).unwrap();
        assert_eq!(vault.note(note.id).unwrap(), note);

        vault.close();
        vault.close();
        assert!(matches!(vault.note(note.id), Err(VaultError::Closed)));
        assert!(matches!(
            vault.change_key(vec![9; 32]),
            Err(VaultError::Closed)
        ));
        assert!(vault.recent_notes(1).is_empty() && vault.search("B".into()).is_empty());
        // Closing left nothing behind, although `vault` still exists.
        assert!(!dir.path().join("v.sqlite-wal").exists());

        assert!(matches!(
            Vault::open(path.clone(), vec![7; 32], None),
            Err(VaultError::WrongKey)
        ));
        let vault = Vault::open(path, vec![8; 32], None).unwrap();
        assert_eq!(vault.note(note.id).unwrap(), note);
    }
}
