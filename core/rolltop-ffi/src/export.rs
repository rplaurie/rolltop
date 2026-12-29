//! What an export of the vault needs besides the notes and letters that [`Vault`] lists.

use std::sync::Arc;
use std::time::SystemTime;

use rolltop_letters as core;

use crate::letters::Quick;
use crate::vault::{Vault, VaultError};

/// A letter that hasn't been sent yet, with its Markdown.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UnsentLetter {
    pub recipient_name: String,
    pub title: String,
    pub body: String,
    pub written_at: SystemTime,
    /// The server may have it already, although its answer got lost.
    pub may_be_sent: bool,
}

/// Every letter on this Mac that hasn't been sent, oldest first. This needs no account: the
/// letters of one that the user has signed out of are here too.
#[uniffi::export]
pub fn unsent_letters(vault: Arc<Vault>) -> Result<Vec<UnsentLetter>, VaultError> {
    let letters = core::unsent_letters(&Quick(&vault)).map_err(|error| match error {
        core::Error::Vault(error) => error.into(),
        core::Error::Closed => VaultError::Closed,
        error => VaultError::Storage {
            message: error.to_string(),
        },
    })?;
    Ok(letters.into_iter().map(UnsentLetter::from).collect())
}

impl From<core::Unsent> for UnsentLetter {
    fn from(letter: core::Unsent) -> Self {
        Self {
            recipient_name: letter.name,
            title: letter.title,
            body: letter.body,
            written_at: letter.written_at,
            may_be_sent: letter.may_be_sent,
        }
    }
}
