//! Where session state is kept.

use std::collections::BTreeMap;
use std::fmt;

use zeroize::Zeroizing;

use crate::{AccountKey, DeviceAddress, ReceivedLetter};

/// The contents of a record. Most hold private keys. Wiped from memory when dropped.
pub type Secret = Zeroizing<Vec<u8>>;

/// Any failure of the storage itself.
pub type StorageError = Box<dyn std::error::Error + Send + Sync>;

/// One device's session state: named records, and the letters received.
///
/// The records hold private keys, and their names hold contacts' account ids, so an
/// implementation that writes to disk must encrypt both.
///
/// Nothing else may change the records between a `load` and the `commit` that follows
/// it. A session that goes back to an older state would encrypt with the same key twice.
pub trait SessionStorage {
    /// The contents of a record, or `None` if there is no such record.
    fn load(&self, name: &RecordName) -> Result<Option<Secret>, StorageError>;

    /// The names of all records, in any order.
    fn names(&self) -> Result<Vec<RecordName>, StorageError>;

    /// Saves all the changes, letter included, or none of them. Must not return `Ok`
    /// before they would survive a crash.
    ///
    /// Has to fail for a letter that names other accounts than its sender's and this device's.
    /// See the crate documentation.
    fn commit(&mut self, changes: Changes) -> Result<(), StorageError>;
}

/// What one operation changes, for [`SessionStorage::commit`].
#[derive(Default)]
pub struct Changes {
    /// At most one change for each record.
    pub records: Vec<RecordChange>,
    /// A letter that was just decrypted. Its key is deleted by the changes in
    /// `records`, so this is the only chance to save it.
    pub letter: Option<ReceivedLetter>,
}

/// A record's new contents.
pub struct RecordChange {
    pub name: RecordName,
    /// `None` deletes the record.
    pub contents: Option<Secret>,
}

/// The name of a record: a unique string that storage doesn't need to understand.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct RecordName(String);

impl RecordName {
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// A name that storage kept as text, for [`SessionStorage::names`].
    pub fn from_stored(name: String) -> Self {
        Self(name)
    }

    /// Whether the record belongs to this device's own keys. The others say whom the user
    /// trusts, which stays true when the device is set up again.
    pub(crate) fn is_of_this_device(&self) -> bool {
        const PREFIXES: [&str; 6] = [
            "one-time-prekey/",
            "signed-prekey/",
            "one-time-kem-prekey/",
            "last-resort-kem-prekey/",
            "last-resort-use/",
            "session/",
        ];
        matches!(self.as_str(), "device" | "identity-key-pair")
            || PREFIXES.iter().any(|prefix| self.0.starts_with(prefix))
    }

    /// The id of the prekey, if this is the record of a signed or last-resort one or of a
    /// use of the latter.
    pub(crate) fn reusable_prekey_id(&self) -> Option<u32> {
        let (kind, rest) = self.0.split_once('/')?;
        matches!(
            kind,
            "signed-prekey" | "last-resort-kem-prekey" | "last-resort-use"
        )
        .then(|| rest.split('/').next()?.parse().ok())?
    }

    pub(crate) fn device() -> Self {
        Self("device".into())
    }

    pub(crate) fn identity_key_pair() -> Self {
        Self("identity-key-pair".into())
    }

    pub(crate) fn one_time_prekey(id: u32) -> Self {
        Self(format!("one-time-prekey/{id}"))
    }

    pub(crate) fn signed_prekey(id: u32) -> Self {
        Self(format!("signed-prekey/{id}"))
    }

    pub(crate) fn one_time_kem_prekey(id: u32) -> Self {
        Self(format!("one-time-kem-prekey/{id}"))
    }

    pub(crate) fn last_resort_kem_prekey(id: u32) -> Self {
        Self(format!("last-resort-kem-prekey/{id}"))
    }

    /// Marks a handshake that used a last-resort KEM prekey, to notice a replay.
    pub(crate) fn last_resort_use(kem_id: u32, signed_id: u32, base_key: &[u8]) -> Self {
        let base_key = hex(base_key);
        Self(format!("last-resort-use/{kem_id}/{signed_id}/{base_key}"))
    }

    // The account id comes last, so that no account id can imitate another name.

    pub(crate) fn account_key(of: &str) -> Self {
        Self(format!("account-key/{of}"))
    }

    /// One for each account key, so that a change of key and back forgets nothing.
    pub(crate) fn device_list(of: &str, key: &AccountKey) -> Self {
        Self(format!("device-list/{}/{of}", hex(key.as_bytes())))
    }

    pub(crate) fn session(with: &DeviceAddress) -> Self {
        Self(format!("session/{}/{}", with.device(), with.account()))
    }

    pub(crate) fn peer_identity(of: &DeviceAddress) -> Self {
        Self(format!("peer-identity/{}/{}", of.device(), of.account()))
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

impl fmt::Display for RecordName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Keeps everything in memory, unencrypted. For tests.
#[derive(Clone, Default)]
pub struct MemoryStorage {
    pub records: BTreeMap<RecordName, Secret>,
    /// In the order they were received.
    pub letters: Vec<ReceivedLetter>,
}

impl SessionStorage for MemoryStorage {
    fn load(&self, name: &RecordName) -> Result<Option<Secret>, StorageError> {
        Ok(self.records.get(name).cloned())
    }

    fn names(&self) -> Result<Vec<RecordName>, StorageError> {
        Ok(self.records.keys().cloned().collect())
    }

    fn commit(&mut self, changes: Changes) -> Result<(), StorageError> {
        for RecordChange { name, contents } in changes.records {
            match contents {
                Some(contents) => self.records.insert(name, contents),
                None => self.records.remove(&name),
            };
        }
        self.letters.extend(changes.letter);
        Ok(())
    }
}
