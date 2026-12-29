//! Who may store how much, so that nobody can fill up the database that all accounts share.
//!
//! # An account's quota
//!
//! A new account can store [`FIRST_QUOTA`], and [`QUOTA_PER_DAY`] more for each full day
//! since it signed up, up to [`MAX_QUOTA`]. Its records count, deletion markers included.
//! `Db::store_records` checks this in the statement that writes, so simultaneous pushes
//! can't get past it. An account that is over its quota can still read, delete, and
//! replace records by smaller ones.
//!
//! Letters that wait for a device don't count towards it. They are in the recipient's
//! [mailbox](crate::mailbox), which has limits of its own. A received letter counts once a
//! Mac has saved it as a record. The server can't tell such a record from a note, so it is
//! the app that keeps strangers' letters from taking up the room for notes; see `next_push`
//! in `rolltop-vault`.
//!
//! # The whole database
//!
//! Quotas alone don't help against many accounts. D1 says with every answer how large the
//! database is, and [`is_full_for`] compares that with the setting [`DATABASE_MAX_BYTES`].
//! The younger an account is, the earlier it can't store more, so whoever fills up the
//! database with new accounts first keeps out new accounts. The last few percent stay free
//! for deletion markers, sessions and the like.
//!
//! The size is read just before the write and not in the same transaction, which D1 can't
//! do. So pushes that run at that moment can go over a threshold together.
//!
//! # Networks
//!
//! What the young accounts of one [network](crate::rate_limit::Network::wide) add in a day
//! is limited too. An account with the full quota has been there for months, and isn't
//! held up by its neighbours.

use rolltop_wire::ApiError;
use rolltop_wire::vault::Storage;

use crate::api::{ApiResult, Server};
use crate::db::CurrentSession;
use crate::rate_limit::{ByteLimit, DAY, HOUR};

const FIRST_QUOTA: u64 = 2_000_000;
const QUOTA_PER_DAY: u64 = 1_000_000;
const MAX_QUOTA: u64 = 100_000_000;

/// Name of the setting in `cloudflare.config.ts` with the largest size of the database, in
/// bytes. That depends on the Cloudflare plan.
pub const DATABASE_MAX_BYTES: &str = "DATABASE_MAX_BYTES";
/// Used without the setting: what the free plan allows. The paid plan allows 10 GB.
pub const DEFAULT_DATABASE_MAX: u64 = 500_000_000;

/// All that an account pushes, also what replaces something. Someone who types in a long
/// note sends all of it every few seconds.
const PUSHED_BY_ACCOUNT: ByteLimit = ByteLimit::new("pushed by account", 200_000_000, HOUR);
/// What the database grows by. Counting all pushes here would stop an office.
const GROWTH_BY_NETWORK: ByteLimit = ByteLimit::new("growth by network", 50_000_000, DAY);
/// The mailboxes' storage is shared as well: on the free plan, all of them together have
/// 5 GB. A letter can stay there for 90 days.
const LETTERS_BY_NETWORK: ByteLimit = ByteLimit::new("letters by network", 50_000_000, DAY);
/// What an account can send in letters a day, on top of its quota. With this, the longest
/// letter to someone with 8 Macs goes out on the first day.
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

/// Whether an account of this age can't add anything to a database of `size` bytes: a new
/// one from 75% of `max`, and one that is 100 days old from 95%.
fn is_full_for(age: u64, size: u64, max: u64) -> bool {
    let percent = 75 + days(age).min(100) / 5;
    size >= max / 100 * percent
}

impl Server {
    /// Whether the database has no room for more from this account.
    pub fn is_full_for(&self, session: &CurrentSession, size: u64) -> bool {
        is_full_for(session.age, size, self.database_max)
    }

    pub fn storage(&self, session: &CurrentSession, used: u64, size: u64) -> Storage {
        Storage {
            used,
            limit: quota(session.age),
            limit_grows_in_seconds: quota_grows_in(session.age),
            server_is_full: self.is_full_for(session, size),
        }
    }

    /// Fails if the database has no room for new accounts.
    pub async fn check_room_for_sign_up(&self) -> ApiResult<()> {
        if is_full_for(0, self.db.size().await?, self.database_max) {
            return Err(ApiError::ServerFull.into());
        }
        Ok(())
    }

    /// Counts a push of `pushed` bytes, by which the database grows by `growth`.
    pub async fn count_push(
        &self,
        session: &CurrentSession,
        pushed: u64,
        growth: u64,
    ) -> ApiResult<()> {
        let mut uses = vec![(&PUSHED_BY_ACCOUNT, &session.account_id[..], pushed)];
        if is_young(session) {
            uses.push((&GROWTH_BY_NETWORK, self.network.wide(), growth));
        }
        self.count_bytes(&uses).await
    }

    /// For what an account stores besides its records. Fails if there is no room for
    /// `growth` bytes.
    pub async fn count_growth(&self, session: &CurrentSession, growth: u64) -> ApiResult<()> {
        if growth == 0 {
            return Ok(());
        }
        if self.is_full_for(session, self.db.size().await?) {
            return Err(ApiError::ServerFull.into());
        }
        if is_young(session) {
            self.count_bytes(&[(&GROWTH_BY_NETWORK, self.network.wide(), growth)])
                .await?;
        }
        Ok(())
    }

    /// Counts a letter that takes `bytes` in the recipient's mailbox. The answer gives them
    /// back, if the letter isn't queued.
    pub async fn count_letter(
        &self,
        session: &CurrentSession,
        bytes: u64,
    ) -> ApiResult<CountedLetter> {
        let by_account = quota(session.age) + EXTRA_FOR_LETTERS;
        let counted = CountedLetter {
            by_account: ByteLimit::new("letters by account", by_account, DAY),
            by_network: is_young(session),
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

fn is_young(session: &CurrentSession) -> bool {
    quota(session.age) < MAX_QUOTA
}

#[cfg(test)]
mod tests {
    use rolltop_wire::letters::{EnvelopeCiphertext, MAX_DEVICES};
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
        }
    }

    #[test]
    fn the_youngest_accounts_find_the_database_full_first() {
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
        let letter = (MAX_DEVICES * EnvelopeCiphertext::MAX_LEN) as u64;
        let by_account = ByteLimit::new("", quota(0) + EXTRA_FOR_LETTERS, DAY);
        assert!(by_account.allows(letter) && LETTERS_BY_NETWORK.allows(letter));
    }
}
