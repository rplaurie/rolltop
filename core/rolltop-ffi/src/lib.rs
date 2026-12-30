//! UniFFI surface of the Rolltop core. Swift sees only what this crate exports.

mod account;
mod export;
mod letters;
mod live;
mod lock;
mod sync;
mod usage;
mod vault;

pub use account::{AccountClient, AccountError, AccountSession, PendingSignUp, SignedIn};
pub use export::{UnsentLetter, unsent_letters};
pub use letters::{
    Contact, KeyChange, Letter, LetterEntry, LetterRecipient, LetterStatus, Letters, LettersError,
    LettersReport, MacWithLetters, WaitingLetter,
};
pub use live::{LiveConnection, LiveUpdate};
pub use lock::{LockError, lock_vault_key, open_session, seal_session, unlock_vault_key};
pub use rolltop_vault::mail::Mailbox as LetterMailbox;
pub use sync::{SyncError, SyncObserver, SyncReport, VaultChanges};
pub use vault::{Vault, VaultError};

uniffi::setup_scaffolding!();
