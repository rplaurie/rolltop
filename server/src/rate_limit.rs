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
use serde::Deserialize;
use worker::wasm_bindgen::JsValue;
use worker::{Request, console_error};

use crate::api::{ApiResult, Server};
use crate::db::{blob, row};

/// In seconds.
pub const HOUR: u32 = 60 * 60;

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
}

/// Where a request came from, as far as limits are concerned: an IPv4 address, or the
/// first 56 bits of an IPv6 address.
///
/// Home connections commonly get a whole IPv6 /56. If each /64 in it counted separately,
/// one person would have 256 times the attempts.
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
}

/// A limit, and the bytes that identify whom to count.
pub type Use<'a> = (&'a Limit, &'a [u8]);

impl Server {
    /// Counts one attempt towards every limit in `uses`. If any of them is used up, it
    /// counts nothing and the error says when to try again.
    pub async fn count(&self, uses: &[Use<'_>]) -> ApiResult<()> {
        let mut values = Vec::new();
        for (limit, who) in uses {
            values.push(self.key(limit, who));
            values.push(limit.interval.into());
            values.push(limit.period.into());
        }
        let rows: Vec<_> = (0..uses.len())
            .map(|i| format!("(?{}, ?{}, ?{})", 3 * i + 1, 3 * i + 2, 3 * i + 3))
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
                    &[self.key(limit, who)],
                )
            };
            let statements = uses.iter().map(delete).collect::<Result<_, _>>()?;
            self.db.batch(statements).await
        };
        if clear.await.is_err() {
            console_error!("a rate limit couldn't be cleared");
        }
    }

    fn key(&self, limit: &Limit, who: &[u8]) -> JsValue {
        blob(&self.secrets.rate_limit_key(limit.name, who))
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
