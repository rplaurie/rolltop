//! Who may store how much, so that nobody can fill up what all accounts share.
//!
//! # An account's quota
//!
//! A new account can store [`FIRST_QUOTA`], and [`QUOTA_PER_DAY`] more for each full day
//! since it signed up, up to [`MAX_QUOTA`]. Its records count, deletion markers included.
//! Its [vault](crate::vault_object) checks this in the transaction that writes, so
//! simultaneous pushes can't get past it. An account that is over its quota can still read,
//! delete, and replace records by smaller ones.
//!
//! Letters that wait for a device don't count towards it. They are in the recipient's
//! [mailbox](crate::mailbox), which has limits of its own. A received letter counts once a
//! Mac has saved it as a record. The server can't tell such a record from a note, so it is
//! the app that keeps strangers' letters from taking up the room for notes; see `next_push`
//! in `rolltop-vault`.
//!
//! # Everything together
//!
//! Quotas alone don't help against many accounts. Two things are shared, and each has a
//! setting that says how large it may get:
//!
//! - **The database** has the accounts, their devices and prekeys. D1 says with every answer
//!   how large it is. See [`Limits::database`].
//! - **All vaults together.** Each has room of its own, but on the free plan all Durable
//!   Objects of a Cloudflare account can only have 5 GB. A hundred networks could fill that
//!   in a day, each within its limit, and then nobody could store anything. On the paid plan
//!   there is no such end, but every GB costs money. Nothing says how large they all are, so
//!   the database keeps the size of each and their sum. See [`Limits::vaults`].
//!
//! [`is_full_for`] compares both with their settings. The younger an account is, the earlier
//! it can't store more, so whoever fills up the server with new accounts first keeps out new
//! accounts. The last few percent stay free for deletion markers, sessions and the like.
//!
//! The sizes are read before the write and not in the same transaction, which isn't
//! possible. So pushes that run at that moment can go over a threshold together.
//!
//! # Networks
//!
//! What the young accounts of one [network](crate::rate_limit::Network::wide) add in a day
//! is limited too. An account with the full quota has been there for months, and isn't
//! held up by its neighbours.

use rolltop_wire::ApiError;
use rolltop_wire::usage::StorageGrowth;
use rolltop_wire::vault::Storage;
use worker::Env;

use crate::api::{ApiResult, Server};
use crate::db::{CurrentSession, Sizes};
use crate::rate_limit::{ByteLimit, DAY, HOUR};

const FIRST_QUOTA: u64 = 2_000_000;
const QUOTA_PER_DAY: u64 = 1_000_000;
const MAX_QUOTA: u64 = 100_000_000;

/// How large what all accounts share may get, in bytes. That depends on the Cloudflare plan,
/// so both are settings in `cloudflare.config.ts`, which explains them.
pub struct Limits {
    /// `DATABASE_MAX_BYTES`.
    pub database: u64,
    /// `VAULTS_MAX_BYTES`.
    pub vaults: u64,
}

impl Limits {
    /// Without a setting, it is what fits on the free plan.
    pub fn of(env: &Env) -> Self {
        let setting = |name, default| {
            let value = env.var(name).ok();
            value.map_or(default, |value| {
                value.to_string().parse().unwrap_or(default)
            })
        };
        Self {
            database: setting("DATABASE_MAX_BYTES", 500_000_000),
            vaults: setting("VAULTS_MAX_BYTES", 4_000_000_000),
        }
    }

    /// Whether there is no room for a new account, or for its notes.
    pub fn refuse_sign_ups(&self, sizes: &Sizes) -> bool {
        is_full_for(0, sizes.database, self.database) || is_full_for(0, sizes.vaults, self.vaults)
    }
}

/// All that an account pushes, also what replaces something. Someone who types in a long
/// note sends all of it every few seconds.
const PUSHED_BY_ACCOUNT: ByteLimit = ByteLimit::new("pushed by account", 200_000_000, HOUR);
/// What the vaults and the database grow by. Counting all pushes here would stop an office.
const GROWTH_BY_NETWORK: ByteLimit = ByteLimit::new("growth by network", 50_000_000, DAY);
/// The mailboxes' storage is shared as well: on the free plan, all of them together have
/// 5 GB. A letter can stay there for 90 days.
const LETTERS_BY_NETWORK: ByteLimit = ByteLimit::new("letters by network", 50_000_000, DAY);
/// What an account can send in letters a day, on top of its quota. With this, a few of the
/// longest letters go out on the first day, to any number of Macs.
const EXTRA_FOR_LETTERS: u64 = 10_000_000;

fn days(age: u64) -> u64 {
    age / u64::from(DAY)
}

/// How much an account can store, `age` seconds after it signed up.
pub fn quota(age: u64) -> u64 {
    (days(age).saturating_mul(QUOTA_PER_DAY))
        .saturating_add(FIRST_QUOTA)
        .min(MAX_QUOTA)
}

/// Seconds until the quota grows. `None` if it doesn't any more.
fn quota_grows_in(age: u64) -> Option<u32> {
    let day = u64::from(DAY);
    (quota(age) < MAX_QUOTA).then(|| (day - age % day) as u32)
}

/// How the quota of an account of this age grows. `None` if it doesn't any more.
pub fn storage_growth(age: u64) -> Option<StorageGrowth> {
    (quota(age) < MAX_QUOTA).then_some(StorageGrowth {
        per_day: QUOTA_PER_DAY,
        up_to: MAX_QUOTA,
    })
}

/// How many bytes an account of this age can send in letters.
pub fn letters_by_account(age: u64) -> ByteLimit {
    ByteLimit::new("letters by account", quota(age) + EXTRA_FOR_LETTERS, DAY)
}

/// Whether an account of this age can't add anything to something that has `size` bytes: a
/// new one from 75% of `max`, and one that is 100 days old from 95%.
fn is_full_for(age: u64, size: u64, max: u64) -> bool {
    let percent = 75 + days(age).min(100) / 5;
    size >= max / 100 * percent
}

impl Server {
    /// Whether all vaults together are too large for more from this account.
    pub fn are_vaults_full_for(&self, session: &CurrentSession) -> bool {
        is_full_for(session.age, session.vaults_size, self.limits.vaults)
    }

    pub fn storage(&self, session: &CurrentSession, used: u64) -> Storage {
        Storage {
            used,
            limit: quota(session.age),
            limit_grows_in_seconds: quota_grows_in(session.age),
            server_is_full: self.are_vaults_full_for(session),
        }
    }

    /// Fails if there is no room for a new account, or for its notes.
    pub async fn check_room_for_sign_up(&self) -> ApiResult<()> {
        if self.limits.refuse_sign_ups(&self.db.sizes().await?) {
            return Err(ApiError::ServerFull.into());
        }
        Ok(())
    }

    /// Counts a push of `pushed` bytes, by which the vault grows by `growth`.
    pub async fn count_push(
        &self,
        session: &CurrentSession,
        pushed: u64,
        growth: u64,
    ) -> ApiResult<()> {
        let mut uses = vec![(&PUSHED_BY_ACCOUNT, &session.account_id[..], pushed)];
        if session.is_young() {
            uses.push((&GROWTH_BY_NETWORK, self.network.wide(), growth));
        }
        self.count_bytes(&uses).await
    }

    /// For what an account stores in the database. Fails if there is no room for `growth`
    /// bytes.
    pub async fn count_growth(&self, session: &CurrentSession, growth: u64) -> ApiResult<()> {
        if growth == 0 {
            return Ok(());
        }
        if is_full_for(session.age, self.db.size().await?, self.limits.database) {
            return Err(ApiError::ServerFull.into());
        }
        if session.is_young() {
            self.count_bytes(&[(&GROWTH_BY_NETWORK, self.network.wide(), growth)])
                .await?;
        }
        Ok(())
    }

    /// Counts a letter that takes `bytes` in the recipient's mailbox: its body once, and each
    /// device's envelope. The answer gives them
    /// back, if the letter isn't queued.
    pub async fn count_letter(
        &self,
        session: &CurrentSession,
        bytes: u64,
    ) -> ApiResult<CountedLetter> {
        let counted = CountedLetter {
            by_account: letters_by_account(session.age),
            by_network: session.is_young(),
            bytes,
        };
        self.count_bytes(&counted.uses(self, session)).await?;
        Ok(counted)
    }

    pub async fn give_back_letter(&self, session: &CurrentSession, counted: CountedLetter) {
        self.give_back(&counted.uses(self, session)).await;
    }
}

/// What [`Server::count_letter`] has counted.
pub struct CountedLetter {
    by_account: ByteLimit,
    by_network: bool,
    bytes: u64,
}

impl CountedLetter {
    fn uses<'a>(
        &'a self,
        server: &'a Server,
        session: &'a CurrentSession,
    ) -> Vec<(&'a ByteLimit, &'a [u8], u64)> {
        let mut uses = vec![(&self.by_account, &session.account_id[..], self.bytes)];
        if self.by_network {
            uses.push((&LETTERS_BY_NETWORK, server.network.wide(), self.bytes));
        }
        uses
    }
}

impl CurrentSession {
    /// Whether what the account adds counts towards its network's limits.
    pub fn is_young(&self) -> bool {
        quota(self.age) < MAX_QUOTA
    }
}

#[cfg(test)]
mod tests {
    use rolltop_wire::letters::{KeyCiphertext, LetterBody, MAX_DEVICES};
    use rolltop_wire::vault::{MAX_BATCH_BYTES, MAX_PUSH_RECORDS, STORED_OVERHEAD};

    use super::*;

    const A_DAY: u64 = 24 * 60 * 60;

    #[test]
    fn the_quota_grows_every_day() {
        for (age, bytes, grows_in) in [
            (0, 2_000_000, Some(86_400)),
            (A_DAY - 1, 2_000_000, Some(1)),
            (A_DAY, 3_000_000, Some(86_400)),
            // A vault of 20 MB fits after 18 days.
            (18 * A_DAY, 20_000_000, Some(86_400)),
            (98 * A_DAY - 1, 99_000_000, Some(1)),
            (98 * A_DAY, 100_000_000, None),
            (u64::MAX, 100_000_000, None),
        ] {
            assert_eq!(quota(age), bytes, "{age}");
            assert_eq!(quota_grows_in(age), grows_in, "{age}");
            assert_eq!(storage_growth(age).is_some(), grows_in.is_some(), "{age}");
        }
    }

    #[test]
    fn the_youngest_accounts_find_the_server_full_first() {
        let max = 500_000_000;
        for (age, first_refused) in [
            (0, 375_000_000),
            (50 * A_DAY, 425_000_000),
            (100 * A_DAY, 475_000_000),
            (u64::MAX, 475_000_000),
        ] {
            assert!(!is_full_for(age, first_refused - 1, max), "{age}");
            assert!(is_full_for(age, first_refused, max), "{age}");
        }
    }

    /// Otherwise it could never be sent.
    #[test]
    fn the_largest_push_and_letter_are_within_every_limit() {
        let push = (MAX_BATCH_BYTES + MAX_PUSH_RECORDS * STORED_OVERHEAD) as u64;
        assert!(PUSHED_BY_ACCOUNT.allows(push) && GROWTH_BY_NETWORK.allows(push));
        let letter = (LetterBody::MAX_LEN + MAX_DEVICES * KeyCiphertext::MAX_LEN) as u64;
        assert!(letters_by_account(0).allows(letter) && LETTERS_BY_NETWORK.allows(letter));
    }
}
