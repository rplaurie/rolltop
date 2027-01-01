//! Counts the letters that are sent, and keeps as little of that as possible.
//!
//! While a day lasts, each account that sends something has a counter. Its key is an HMAC of
//! the account and the day, as for a [rate limit](crate::rate_limit), so the database alone
//! doesn't say whose it is, nor which two counters of different days belong together. The
//! hourly job makes a finished day into a total and [`PerUser`], which are about no one in
//! particular, and deletes the counters in the same transaction. After [`DAYS`] that goes too.
//!
//! Nothing else is noted: not whom a letter was for, nor when in the day it was sent.
//!
//! Counting comes after the answer to the sender, and a failure is only logged. So letters go
//! out just the same if the tables aren't there yet.
//!
//! # Days that weren't counted
//!
//! The job adds a row for each day soon after it begins. A finished day without a row is one
//! on which there were no tables, or the job didn't run, and the page says so. The first day
//! was counted only in part.

use serde::Deserialize;

use super::groups::PerUser;
use crate::api::{ApiResult, Server};
use crate::db::{CurrentSession, Db, blob, row, rows};
use crate::secrets::Secrets;
use worker::console_error;
use worker::wasm_bindgen::JsValue;

/// How many finished days are kept, and shown.
pub const DAYS: u32 = 30;
/// Where the ranges of letters begin.
const RANGES: &[u64] = &[0, 1, 2, 5, 10, 25];
/// How many days one run of the job finishes. Each takes two requests to the database, and on
/// the free plan a run can only make 50, most of which `delete_vaults` may need.
const FINISHED_AT_ONCE: u32 = 2;

/// A finished day.
#[derive(Clone, Debug, PartialEq)]
pub struct Day {
    pub day: u32,
    pub letters: u64,
    /// `None` if there were too few users.
    pub per_user: Option<PerUser>,
    /// Whether counting may have begun only during the day.
    pub is_partial: bool,
}

/// Days since 1 January 1970, in UTC.
pub fn today() -> u32 {
    (worker::Date::now().as_millis() / 86_400_000) as u32
}

/// What an account's counter is stored under on that day.
fn counter_key(secrets: &Secrets, day: u32, account_id: &[u8; 16]) -> [u8; 32] {
    secrets.rate_limit_key(&format!("letters sent on day {day}"), account_id)
}

impl Server {
    /// Counts a letter that has just been queued. The answer to the request doesn't wait for
    /// this, and doesn't depend on it.
    pub fn count_sent_letter(&self, session: &CurrentSession) {
        let day = today();
        let key = counter_key(&self.secrets, day, &session.account_id);
        let db = self.db.clone();
        self.context.wait_until(async move {
            if db.count_letter(day, &key).await.is_err() {
                console_error!("a letter couldn't be counted");
            }
        });
    }
}

/// What the hourly job does: begins today, and finishes the days before.
pub async fn finish_days(db: &Db) -> ApiResult<()> {
    for day in db.begin_day(today()).await? {
        db.finish_day(day).await?;
    }
    Ok(())
}

impl Db {
    async fn count_letter(&self, day: u32, key: &[u8; 32]) -> ApiResult<()> {
        self.batch(vec![self.statement(
            "INSERT INTO letter_counters (day, key, letters) VALUES (?1, ?2, 1)
             ON CONFLICT (day, key) DO UPDATE SET letters = letters + 1",
            &[day.into(), blob(key)],
        )?])
        .await?;
        Ok(())
    }

    /// Notes that `today` is being counted, and forgets the days that aren't shown any more.
    /// Returns the days that are over but not finished.
    async fn begin_day(&self, today: u32) -> ApiResult<Vec<u32>> {
        let results = self
            .batch(vec![
                // If yesterday was counted, so is today from its beginning, also if the job is
                // late.
                self.statement(
                    "INSERT INTO letters_by_day (day, is_partial)
                     SELECT ?1, NOT EXISTS (SELECT 1 FROM letters_by_day WHERE day = ?1 - 1)
                     WHERE true ON CONFLICT DO NOTHING",
                    &[today.into()],
                )?,
                self.statement(
                    "DELETE FROM letters_by_day WHERE day < ?1 - ?2",
                    &[today.into(), DAYS.into()],
                )?,
                self.statement(
                    "SELECT day FROM letters_by_day WHERE day < ?1 AND letters IS NULL
                     UNION SELECT day FROM letter_counters WHERE day < ?1
                     ORDER BY day LIMIT ?2",
                    &[today.into(), FINISHED_AT_ONCE.into()],
                )?,
            ])
            .await?;
        #[derive(Deserialize)]
        struct Unfinished {
            day: u32,
        }
        let days: Vec<Unfinished> = rows(&results, 2)?;
        Ok(days.into_iter().map(|unfinished| unfinished.day).collect())
    }

    /// Makes the counters of a day into its row, and deletes them.
    async fn finish_day(&self, day: u32) -> ApiResult<()> {
        #[derive(Deserialize)]
        struct Users {
            users: u64,
        }
        #[derive(Deserialize)]
        struct Senders {
            letters: u64,
            senders: u64,
        }
        let results = self
            .batch(vec![
                self.statement("SELECT count(*) AS users FROM accounts", &[])?,
                self.statement(
                    "SELECT letters, count(*) AS senders FROM letter_counters
                     WHERE day = ?1 GROUP BY letters",
                    &[day.into()],
                )?,
            ])
            .await?;
        let users = row::<Users>(&results, 0)?.map_or(0, |all| all.users);
        let senders: Vec<Senders> = rows(&results, 1)?;
        let mut values: Vec<_> = (senders.iter())
            .map(|same| (same.letters, same.senders))
            .collect();
        // Everyone else sent nothing. A sender may have deleted their account since.
        let wrote: u64 = senders.iter().map(|same| same.senders).sum();
        values.push((0, users.saturating_sub(wrote)));
        let per_user = PerUser::of(values, RANGES);
        let per_user = per_user
            .map(|per_user| serde_json::to_string(&per_user))
            .transpose()
            .map_err(worker::Error::from)?;

        self.batch(vec![
            // If a letter was counted after this ran, it is added to the total. The same if two
            // jobs run at once: the second finds no counters, and adds nothing.
            self.statement(
                "INSERT INTO letters_by_day (day, letters, per_user, is_partial)
                 SELECT ?1, coalesce(sum(letters), 0), ?2, 1 FROM letter_counters WHERE day = ?1
                 ON CONFLICT (day) DO UPDATE SET
                   letters = coalesce(letters, 0) + excluded.letters,
                   per_user = CASE WHEN letters IS NULL THEN excluded.per_user ELSE per_user END",
                &[day.into(), per_user.map_or(JsValue::NULL, JsValue::from)],
            )?,
            self.statement("DELETE FROM letter_counters WHERE day = ?1", &[day.into()])?,
        ])
        .await?;
        Ok(())
    }

    /// The finished days before `today`, the oldest first.
    pub async fn letter_days(&self, today: u32) -> ApiResult<Vec<Day>> {
        #[derive(Deserialize)]
        struct Row {
            day: u32,
            letters: u64,
            per_user: Option<String>,
            is_partial: u8,
        }
        let query = self.statement(
            "SELECT day, letters, per_user, is_partial FROM letters_by_day
             WHERE day < ?1 AND day >= ?1 - ?2 AND letters IS NOT NULL ORDER BY day",
            &[today.into(), DAYS.into()],
        )?;
        let days: Vec<Row> = rows(&self.batch(vec![query]).await?, 0)?;
        Ok((days.into_iter())
            .map(|row| Day {
                day: row.day,
                letters: row.letters,
                per_user: row
                    .per_user
                    .and_then(|json| serde_json::from_str(&json).ok()),
                is_partial: row.is_partial != 0,
            })
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_counter_has_another_key_every_day() {
        let secrets = Secrets::generate();
        let key = counter_key(&secrets, 20_817, &[1; 16]);
        assert_eq!(key, counter_key(&secrets, 20_817, &[1; 16]));
        assert_ne!(key, counter_key(&secrets, 20_818, &[1; 16]));
        assert_ne!(key, counter_key(&secrets, 20_817, &[2; 16]));
        // Nor is it that of a limit, which would link the two.
        assert_ne!(
            key,
            secrets.rate_limit_key("letters sent by account", &[1; 16])
        );
    }
}
