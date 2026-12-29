//! Keeps `rolltop-protocol`'s session state in the vault.

use std::error::Error as StdError;
use std::time::{Duration, SystemTime};

use rolltop_protocol::{
    AccountKey, Changes, LetterSessions, ProtocolError, ReceivedLetter, RecordName, Secret,
    SessionStorage, SignalSessions, StorageError,
};
use rolltop_vault::local::{Area, Change, Commit, Committed};
use rolltop_vault::mail::{Mailbox, NewContact, NewLetter};
use rolltop_vault::{Vault, VaultError};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::PublicKey;

use crate::Error;
use crate::contents::{ContentsError, fits_in_a_record, name_to_show, unpack};

/// One account's sessions, in a vault that is locked meanwhile.
pub(crate) struct Sessions<'a> {
    pub vault: &'a mut Vault,
    me: AccountId,
    /// In front of every name, so that another account on this Mac has its own.
    prefix: String,
    /// When the letter that is being decrypted was sent.
    sent_at: SystemTime,
    /// What became of the last letter that was decrypted. `None` if it was malformed.
    pub saved: Option<Committed>,
}

/// How the name of anything that belongs to an account starts.
pub(crate) fn prefix_of(account: &AccountId) -> String {
    format!("{}/", account.to_text())
}

impl<'a> Sessions<'a> {
    pub fn new(vault: &'a mut Vault, account: &AccountId) -> Self {
        Self {
            vault,
            me: account.clone(),
            prefix: prefix_of(account),
            sent_at: SystemTime::UNIX_EPOCH,
            saved: None,
        }
    }

    pub fn receiving(vault: &'a mut Vault, account: &AccountId, sent_at: u64) -> Self {
        // Later dates than this make no sense, and could be too much for `SystemTime`.
        let sent_at = Duration::from_secs(sent_at.min(u32::MAX.into()));
        Self {
            sent_at: SystemTime::UNIX_EPOCH + sent_at,
            ..Self::new(vault, account)
        }
    }

    /// The key that the user trusts for an account, as the vault stores it.
    pub fn trusted_key(&self, account: &AccountId) -> Result<PublicKey, ProtocolError> {
        SignalSessions
            .account_key(self, &account.to_text())?
            .map(|key| public_key(&key))
            .ok_or_else(|| ProtocolError::Damaged("the account key is missing".into()))
    }

    /// The records that save a letter. `None` if it is malformed, which nothing can change.
    ///
    /// Fails if this account isn't the one that it was written to, or the sender's not the one
    /// that wrote it. The error stops the commit, so nothing at all is saved.
    fn unpacked(
        &self,
        received: &ReceivedLetter,
    ) -> Result<Option<(NewLetter, NewContact)>, StorageError> {
        let account = AccountId::from_text(received.from.account())
            .ok_or("the sender's account id is malformed")?;
        let (contents, json) = match unpack(&received.letter, &account, &self.me) {
            Ok(unpacked) => unpacked,
            Err(ContentsError::Malformed) => return Ok(None),
            // The letter stays as it was: an updated app can read one that is too new, and the
            // server may still say whom it is really from.
            Err(error) => return Err(error.into()),
        };
        if !fits_in_a_record(&contents.title, &contents.body, json.len()) {
            return Ok(None);
        }
        let name = name_to_show(&contents.name);
        let contact = NewContact {
            account: account.clone(),
            name: name.clone(),
            is_name_confirmed: false,
            key: self.trusted_key(&account)?,
        };
        let letter = NewLetter {
            mailbox: Mailbox::Inbox,
            account,
            name,
            date: self.sent_at,
            from_removed_device: received.from_removed_device,
            source: json.to_vec(),
            title: contents.title,
            body: contents.body,
        };
        Ok(Some((letter, contact)))
    }
}

impl SessionStorage for Sessions<'_> {
    fn load(&self, name: &RecordName) -> Result<Option<Secret>, StorageError> {
        let name = format!("{}{name}", self.prefix);
        Ok(self.vault.local_item(Area::Sessions, &name)?)
    }

    fn names(&self) -> Result<Vec<RecordName>, StorageError> {
        let items = self.vault.local_items(Area::Sessions, &self.prefix)?;
        let names = items.into_iter().map(|(name, _)| {
            let name = name[self.prefix.len()..].to_owned();
            RecordName::from_stored(name)
        });
        Ok(names.collect())
    }

    fn commit(&mut self, changes: Changes) -> Result<(), StorageError> {
        let records = match &changes.letter {
            Some(letter) => self.unpacked(letter)?,
            None => None,
        };
        let is_saved = records.is_some();
        let (letter, contact) = records.unzip();
        let items = changes.records.into_iter().map(|record| Change {
            area: Area::Sessions,
            name: format!("{}{}", self.prefix, record.name),
            contents: record.contents,
        });
        let committed = self.vault.commit(Commit {
            items: items.collect(),
            letter,
            contact,
        })?;
        self.saved = is_saved.then_some(committed);
        Ok(())
    }
}

pub(crate) fn public_key(key: &AccountKey) -> PublicKey {
    PublicKey::new(key.as_bytes().to_vec()).expect("an account key has 33 bytes")
}

/// Why a letter that was decrypted wasn't saved, if that is because of what is in it.
pub(crate) fn contents_error(error: &ProtocolError) -> Option<ContentsError> {
    match error {
        ProtocolError::Storage(e) => e.downcast_ref().copied(),
        _ => None,
    }
}

impl From<ProtocolError> for Error {
    fn from(error: ProtocolError) -> Self {
        match error {
            ProtocolError::Storage(e) => Self::from_storage(e),
            // The server's fault, and never this Mac's.
            ProtocolError::InvalidDeviceList(_)
            | ProtocolError::InvalidBundle(_)
            | ProtocolError::OldDeviceList { .. }
            | ProtocolError::AccountKeyChanged(_) => Self::UnexpectedAnswer,
            other => Self::Sessions(other.to_string()),
        }
    }
}

impl Error {
    fn from_storage(error: Box<dyn StdError + Send + Sync>) -> Self {
        match error.downcast::<VaultError>() {
            Ok(error) => Self::Vault(*error),
            Err(other) => match other.downcast::<ProtocolError>() {
                Ok(error) => (*error).into(),
                Err(other) => Self::Sessions(other.to_string()),
            },
        }
    }
}
