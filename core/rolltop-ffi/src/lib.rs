//! UniFFI surface of the Rolltop core. Swift sees only what this crate exports.

mod account;
mod export;
mod letters;
mod live;
mod lock;
mod sync;
mod vault;

pub use account::{
    AccountClient, AccountError, AccountField, AccountSession, PendingSignUp, SignedIn,
};
pub use export::{UnsentLetter, unsent_letters};
pub use letters::{
    Contact, KeyChange, Letter, LetterEntry, LetterMailbox, LetterRecipient, LetterStatus, Letters,
    LettersError, LettersReport, MacWithLetters, WaitingLetter,
};
pub use live::{LiveConnection, LiveUpdate};
pub use lock::{LockError, lock_vault_key, open_session, seal_session, unlock_vault_key};
pub use sync::{AccountStorage, SyncError, SyncObserver, SyncReport, SyncStatus, VaultChanges};
pub use vault::{Entry, EntryKind, Note, SavedNote, Vault, VaultError};

uniffi::setup_scaffolding!();

/// Version of the Rust core, shown in the app.
#[uniffi::export]
pub fn core_version() -> String {
    format!("rolltop-core {}", env!("CARGO_PKG_VERSION"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn core_version_includes_package_version() {
        assert_eq!(
            core_version(),
            concat!("rolltop-core ", env!("CARGO_PKG_VERSION"))
        );
    }
}
