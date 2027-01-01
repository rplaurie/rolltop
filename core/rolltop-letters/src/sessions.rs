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
use crate::claims;
use crate::contents::{fits_in_a_record, name_to_show, unpack};

/// One account's sessions, in a vault that is locked meanwhile.
pub(crate) struct Sessions<'a> {
    pub vault: &'a mut Vault,
    /// In front of every name, so that another account on this Mac has its own.
    prefix: String,
    account: &'a AccountId,
    /// When the letter that is being decrypted was sent, and what time it is now.
    sent_at: SystemTime,
    now: SystemTime,
    /// What became of the last letter that was decrypted. `None` if it was malformed.
    pub saved: Option<Committed>,
}

/// How the name of anything that belongs to an account starts.
pub(crate) fn prefix_of(account: &AccountId) -> String {
    format!("{}/", account.to_text())
}

impl<'a> Sessions<'a> {
    pub fn new(vault: &'a mut Vault, account: &'a AccountId) -> Self {
        Self {
            vault,
            prefix: prefix_of(account),
            account,
            sent_at: SystemTime::UNIX_EPOCH,
            now: SystemTime::UNIX_EPOCH,
            saved: None,
        }
    }

    pub fn receiving(
        vault: &'a mut Vault,
        account: &'a AccountId,
        sent_at: u64,
        now: SystemTime,
    ) -> Self {
        // Later dates than this make no sense, and could be too much for `SystemTime`.
        let sent_at = Duration::from_secs(sent_at.min(u32::MAX.into()));
        Self {
            sent_at: SystemTime::UNIX_EPOCH + sent_at,
            now,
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

    /// The records that save a letter, and what it says about its writer if that has to be
    /// checked. `None` if it is malformed, which nothing can change:
    /// `rolltop-protocol` has checked that this is what the sender's Mac encrypted.
    fn unpacked(
        &self,
        received: &ReceivedLetter,
    ) -> Result<Option<(NewLetter, NewContact, Option<Change>)>, StorageError> {
        let account = AccountId::from_text(received.from.account())
            .ok_or("the sender's account id is malformed")?;
        let Some((contents, json)) = unpack(&received.letter) else {
            return Ok(None);
        };
        // The id decides which letters are the same, so it has to be the one that was checked.
        if *contents.id.as_bytes() != received.id
            || !fits_in_a_record(&contents.title, &contents.body, json.len())
        {
            return Ok(None);
        }
        let claim = claims::note(self.vault, self.account, &account, &contents, self.now);
        let name = name_to_show(&contents.name);
        let contact = NewContact {
            account: account.clone(),
            name: name.clone(),
            is_name_confirmed: false,
            // What the letter says has to be checked first.
            address: None,
            is_address_from_letter: false,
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
        Ok(Some((letter, contact, claim)))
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
        let (letter, contact, claim) = match records {
            Some((letter, contact, claim)) => (Some(letter), Some(contact), claim),
            None => (None, None, None),
        };
        let items = changes.records.into_iter().map(|record| Change {
            area: Area::Sessions,
            name: format!("{}{}", self.prefix, record.name),
            contents: record.contents,
        });
        let committed = self.vault.commit(Commit {
            items: items.chain(claim).collect(),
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
