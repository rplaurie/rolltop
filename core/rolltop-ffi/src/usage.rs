//! How much of its storage and of its letters an account has used, for Swift.

use rolltop_wire::usage::{
    Allowance as AccountAllowance, StorageGrowth as AccountStorageGrowth,
    UsageResponse as AccountUsage,
};
use rolltop_wire::vault::Storage as AccountStorage;

use crate::account::{AccountClient, AccountError, AccountSession, in_background, token_of};

#[uniffi::remote(Record)]
pub struct AccountUsage {
    pub storage: AccountStorage,
    /// Nil once the storage limit doesn't grow any more.
    pub storage_growth: Option<AccountStorageGrowth>,
    /// The bytes of the letters sent, within a day.
    pub letter_bytes: AccountAllowance,
    /// How many letters were sent, within an hour.
    pub letters: AccountAllowance,
}

/// In bytes.
#[uniffi::remote(Record)]
pub struct AccountStorageGrowth {
    pub per_day: u64,
    pub up_to: u64,
}

/// What is used comes back bit by bit.
#[uniffi::remote(Record)]
pub struct AccountAllowance {
    pub used: u64,
    pub limit: u64,
}

#[uniffi::export]
impl AccountClient {
    /// Asks the server how much of what the account may store and send is used. Fails with
    /// `UnexpectedAnswer` if the server is too old to say.
    pub async fn usage(&self, session: AccountSession) -> Result<AccountUsage, AccountError> {
        let client = self.client.clone();
        in_background(move || Ok(client.usage(&token_of(&session)?)?)).await
    }
}
