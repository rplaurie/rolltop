//! Limits on how often something can be tried, counted in D1.
//!
//! Any route can use this. It names a [`Limit`] and whom to count, such as an account or
//! the client's [`Network`], and calls [`Server::count`] before it does anything else:
//!
//! ```ignore
//! const BY_NETWORK: Limit = Limit::new("lookup by network", 20, HOUR);
//! server.count(&[(&BY_NETWORK, server.network.as_bytes())]).await?;
//! ```
//!
//! # How it counts
//!
//! With 20 attempts an hour, someone can use all 20 at once, and gets one back every 3
//! minutes. So the wait is short, and the stored state is one number: when all attempts
//! will be back. A refused request doesn't count, so the time in its answer stays true
//! however often the client asks.
//!
//! Some limits are for bytes. There each byte takes a share of the period to come back.
//!
//! The stored time also says how much is used, so [`Server::used`] can tell an account that
//! without counting anything.
//!
//! D1 has one primary database that runs one transaction at a time, so simultaneous
//! requests can't slip past a limit. Cloudflare's rate limiting binding can't do this:
//! its longest window is 60 seconds, and each location counts for itself.
//!
//! # Privacy
//!
//! The database holds no IP address or lookup id, only an HMAC that needs the server's
//! secret, and only until all attempts are back. Never log a [`Network`].

use std::net::IpAddr;

use rolltop_wire::ApiError;
use rolltop_wire::usage::Allowance;
use serde::Deserialize;
use worker::wasm_bindgen::JsValue;
use worker::{Request, console_error};

use crate::api::{ApiResult, Server};
use crate::db::{blob, row};

/// In seconds.
pub const HOUR: u32 = 60 * 60;
pub const DAY: u32 = 24 * HOUR;

/// How many attempts someone has, and how long it takes to get all of them back.
pub struct Limit {
    name: &'static str,
    period: u32,
    /// Seconds until one attempt is back.
    interval: u32,
}

impl Limit {
    /// The `name` keeps the counters of different limits apart. `period` is in seconds
    /// and must be a multiple of `attempts`.
    pub const fn new(name: &'static str, attempts: u32, period: u32) -> Self {
        assert!(attempts > 0 && period >= attempts && period % attempts == 0);
        Self {
            name,
            period,
            interval: period / attempts,
        }
    }

    fn attempts(&self) -> u32 {
        self.period / self.interval
    }
}

/// How much of `limit` is used if all of it is back in `seconds`: exactly what can't be used
/// now.
fn allowance(limit: u64, period: u32, seconds: u32) -> Allowance {
    let used = (u128::from(limit) * u128::from(seconds)).div_ceil(period.into());
    Allowance {
        used: used.min(limit.into()) as u64,
        limit,
    }
}

/// How many bytes someone has, and how long it takes to get all of them back.
pub struct ByteLimit {
    name: &'static str,
    bytes: u64,
    period: u32,
}

impl ByteLimit {
    /// The `name` keeps the counters of different limits apart. `period` is in seconds.
    pub const fn new(name: &'static str, bytes: u64, period: u32) -> Self {
        assert!(bytes > 0);
        Self {
            name,
            bytes,
            period,
        }
    }

    /// Seconds until this many bytes are back, rounded up.
    fn interval(&self, bytes: u64) -> u32 {
        let seconds = (u128::from(bytes) * u128::from(self.period)).div_ceil(self.bytes.into());
        // Later than the period means never, whatever the number.
        seconds.min(2 * u128::from(self.period)) as u32
    }

    /// Whether this many bytes at once can ever be within the limit.
    #[cfg(test)]
    pub fn allows(&self, bytes: u64) -> bool {
        self.interval(bytes) <= self.period
    }
}

/// Where a request came from, as far as limits are concerned: an IPv4 address, or the
/// first 56 bits of an IPv6 address.
///
/// Home connections commonly get a whole IPv6 /56. If each /64 in it counted separately,
/// one person would have 256 times the attempts.
///
/// A /48 is easy to get too, for example with a rented server, and has 256 of those. So what
/// takes up room for good is counted by [`Network::wide`].
pub struct Network(Vec<u8>);

impl Network {
    /// Cloudflare sets the header on every request and replaces what a client sends.
    pub fn of(request: &Request) -> ApiResult<Self> {
        let address = request.headers().get("CF-Connecting-IP")?;
        Ok(Self::from_text(address.as_deref()))
    }

    /// Requests without a valid address share one network, so they are limited too.
    fn from_text(address: Option<&str>) -> Self {
        let address = address.and_then(|text| text.trim().parse::<IpAddr>().ok());
        Self(match address.map(|address| address.to_canonical()) {
            Some(IpAddr::V4(address)) => address.octets().to_vec(),
            Some(IpAddr::V6(address)) => address.octets()[..7].to_vec(),
            None => Vec::new(),
        })
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }

    /// The IPv4 address, or the first 48 bits of the IPv6 address.
    pub fn wide(&self) -> &[u8] {
        &self.0[..self.0.len().min(6)]
    }
}

/// A limit, and the bytes that identify whom to count.
pub type Use<'a> = (&'a Limit, &'a [u8]);
/// The same for a number of bytes.
pub type ByteUse<'a> = (&'a ByteLimit, &'a [u8], u64);

/// A counter, and what to add to it. Times are in seconds.
struct Count {
    key: JsValue,
    interval: u32,
    period: u32,
}

impl Server {
    /// Counts one attempt towards every limit in `uses`. If any of them is used up, it
    /// counts nothing and the error says when to try again.
    pub async fn count(&self, uses: &[Use<'_>]) -> ApiResult<()> {
        let counts = uses.iter().map(|(limit, who)| Count {
            key: self.key(limit.name, who),
            interval: limit.interval,
            period: limit.period,
        });
        self.add(counts.collect()).await
    }

    /// The same for bytes.
    pub async fn count_bytes(&self, uses: &[ByteUse<'_>]) -> ApiResult<()> {
        self.add(self.byte_counts(uses)).await
    }

    fn byte_counts(&self, uses: &[ByteUse<'_>]) -> Vec<Count> {
        (uses.iter())
            .filter(|(.., bytes)| *bytes > 0)
            .map(|(limit, who, bytes)| Count {
                key: self.key(limit.name, who),
                interval: limit.interval(*bytes),
                period: limit.period,
            })
            .collect()
    }

    async fn add(&self, counts: Vec<Count>) -> ApiResult<()> {
        if counts.is_empty() {
            return Ok(());
        }
        let rows: Vec<_> = (0..counts.len())
            .map(|i| format!("(?{}, ?{}, ?{})", 3 * i + 1, 3 * i + 2, 3 * i + 3))
            .collect();
        let values: Vec<JsValue> = (counts.into_iter())
            .flat_map(|count| [count.key, count.interval.into(), count.period.into()])
            .collect();
        let uses = format!(
            "WITH uses (key, interval, period) AS (VALUES {})",
            rows.join(", ")
        );
        let results = self
            .db
            .batch(vec![
                self.db
                    .statement("DELETE FROM rate_limits WHERE full_at <= unixepoch()", &[])?,
                // One statement checks and counts, so its clock can't move in between.
                self.db.statement(
                    &format!(
                        "{uses}
                         INSERT INTO rate_limits (key, full_at)
                         SELECT key, unixepoch() + interval FROM uses
                         WHERE NOT EXISTS (
                           SELECT 1 FROM uses JOIN rate_limits USING (key)
                           WHERE full_at + interval > unixepoch() + period)
                         ON CONFLICT (key) DO UPDATE
                           SET full_at = max(full_at, unixepoch())
                             + excluded.full_at - unixepoch()
                         RETURNING 1 AS counted"
                    ),
                    &values,
                )?,
                // Means something only if the statement before it counted nothing.
                self.db.statement(
                    &format!(
                        "{uses}
                         SELECT coalesce(max(full_at + interval - unixepoch() - period), 1)
                           AS seconds
                         FROM uses JOIN rate_limits USING (key)"
                    ),
                    &values,
                )?,
            ])
            .await?;

        #[derive(Deserialize)]
        struct Counted {}
        if row::<Counted>(&results, 1)?.is_some() {
            return Ok(());
        }
        #[derive(Deserialize)]
        struct Wait {
            seconds: i32,
        }
        let seconds = row::<Wait>(&results, 2)?.map_or(1, |wait| wait.seconds);
        Err(ApiError::RateLimited {
            // The clock can reach the time between the two statements.
            retry_after_seconds: seconds.max(1) as u32,
        }
        .into())
    }

    /// Gives all attempts back. Only logs a failure, because what the client asked for
    /// has already happened.
    pub async fn clear(&self, uses: &[Use<'_>]) {
        let clear = async {
            let delete = |(limit, who): &Use<'_>| {
                self.db.statement(
                    "DELETE FROM rate_limits WHERE key = ?1",
                    &[self.key(limit.name, who)],
                )
            };
            let statements = uses.iter().map(delete).collect::<Result<_, _>>()?;
            self.db.batch(statements).await
        };
        if clear.await.is_err() {
            console_error!("a rate limit couldn't be cleared");
        }
    }

    /// Undoes [`Server::count_bytes`], for something that wasn't stored after all. Only logs
    /// a failure: the bytes come back by themselves.
    pub async fn give_back(&self, uses: &[ByteUse<'_>]) {
        let give_back = async {
            let statements = (self.byte_counts(uses).into_iter())
                .map(|count| {
                    self.db.statement(
                        "UPDATE rate_limits SET full_at = full_at - ?2 WHERE key = ?1",
                        &[count.key, count.interval.into()],
                    )
                })
                .collect::<Result<_, _>>()?;
            self.db.batch(statements).await
        };
        if give_back.await.is_err() {
            console_error!("a rate limit couldn't be given back");
        }
    }

    /// How many attempts of a limit are used. Changes nothing.
    pub async fn used(&self, limit: &Limit, who: &[u8]) -> ApiResult<Allowance> {
        let seconds = self.seconds_until_full(limit.name, who).await?;
        Ok(allowance(limit.attempts().into(), limit.period, seconds))
    }

    /// The same for bytes.
    pub async fn bytes_used(&self, limit: &ByteLimit, who: &[u8]) -> ApiResult<Allowance> {
        let seconds = self.seconds_until_full(limit.name, who).await?;
        Ok(allowance(limit.bytes, limit.period, seconds))
    }

    async fn seconds_until_full(&self, name: &str, who: &[u8]) -> ApiResult<u32> {
        #[derive(Deserialize)]
        struct Wait {
            seconds: u32,
        }
        let wait: Option<Wait> = self
            .db
            .first(
                "SELECT full_at - unixepoch() AS seconds FROM rate_limits
                 WHERE key = ?1 AND full_at > unixepoch()",
                &[self.key(name, who)],
            )
            .await?;
        Ok(wait.map_or(0, |wait| wait.seconds))
    }

    /// Remembers for `seconds` that something has happened, like a counter and with as
    /// little.
    pub async fn remember(&self, what: &str, who: &[u8], seconds: u32) -> ApiResult<()> {
        let statement = self.db.statement(
            "INSERT INTO rate_limits (key, full_at) VALUES (?1, unixepoch() + ?2)
             ON CONFLICT (key) DO UPDATE SET full_at = excluded.full_at",
            &[self.key(what, who), seconds.into()],
        )?;
        self.db.batch(vec![statement]).await?;
        Ok(())
    }

    /// Whether [`Server::remember`] was called with the same, and the time isn't over.
    pub async fn remembers(&self, what: &str, who: &[u8]) -> ApiResult<bool> {
        #[derive(Deserialize)]
        struct Found {}
        let found: Option<Found> = self
            .db
            .first(
                "SELECT 1 AS found FROM rate_limits WHERE key = ?1 AND full_at > unixepoch()",
                &[self.key(what, who)],
            )
            .await?;
        Ok(found.is_some())
    }

    fn key(&self, name: &str, who: &[u8]) -> JsValue {
        blob(&self.secrets.rate_limit_key(name, who))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_ipv6_network_is_a_56_bit_prefix() {
        let network = |text| Network::from_text(Some(text)).0;
        assert_eq!(network("192.0.2.1"), [192, 0, 2, 1]);
        assert_ne!(network("192.0.2.1"), network("192.0.2.2"));
        // The same IPv4 address, written as IPv6.
        assert_eq!(network("::ffff:192.0.2.1"), network("192.0.2.1"));

        let home = network("2001:db8:1:200::1");
        assert_eq!(home, [0x20, 0x01, 0x0d, 0xb8, 0, 1, 2]);
        assert_eq!(home, network("2001:db8:1:2ff:ffff::1"));
        assert_ne!(home, network("2001:db8:1:300::1"));
    }

    #[test]
    fn a_wide_ipv6_network_is_a_48_bit_prefix() {
        let wide = |text| Network::from_text(Some(text)).wide().to_vec();
        assert_eq!(wide("192.0.2.1"), [192, 0, 2, 1]);
        assert_eq!(wide("2001:db8:1:200::1"), wide("2001:db8:1:ff00::1"));
        assert_ne!(wide("2001:db8:1:200::1"), wide("2001:db8:2:200::1"));
        assert!(wide("").is_empty());
    }

    #[test]
    fn bytes_come_back_during_the_period() {
        let limit = ByteLimit::new("", 1000, 100);
        for (bytes, seconds) in [(0, 0), (1, 1), (10, 1), (11, 2), (1000, 100)] {
            assert_eq!(limit.interval(bytes), seconds, "{bytes}");
        }
        assert!(limit.allows(1000) && !limit.allows(1001) && !limit.allows(u64::MAX));
    }

    #[test]
    fn what_is_used_is_what_cannot_be_used_now() {
        let attempts = Limit::new("", 120, HOUR);
        let used = |seconds| allowance(attempts.attempts().into(), attempts.period, seconds).used;
        for (seconds, expected) in [
            (0, 0),
            (1, 1),
            (30, 1),
            (31, 2),
            (HOUR - 1, 120),
            (HOUR, 120),
        ] {
            assert_eq!(used(seconds), expected, "{seconds}");
        }

        let limit = ByteLimit::new("", 12_000_000, DAY);
        for seconds in [0, 1, 1000, DAY / 2, DAY - 1, DAY] {
            let Allowance { used, limit: all } = allowance(limit.bytes, DAY, seconds);
            assert_eq!(all, 12_000_000);
            // As `Server::add` checks it.
            let fits = |bytes| seconds + limit.interval(bytes) <= DAY;
            assert!(fits(all - used) && !fits(all - used + 1), "{seconds}");
        }
        // A limit that has become smaller.
        assert_eq!(allowance(10, 100, 200).used, 10);
    }

    #[test]
    fn requests_without_an_address_share_a_network() {
        for text in [
            None,
            Some(""),
            Some("nonsense"),
            Some("192.0.2.1, 192.0.2.2"),
        ] {
            assert!(Network::from_text(text).0.is_empty());
        }
    }
}
