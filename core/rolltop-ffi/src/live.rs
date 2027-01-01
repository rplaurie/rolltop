//! The live connection, for Swift: the server says when there is something to sync.

use std::future::poll_fn;
use std::sync::Arc;

use rolltop_client::{Live, LiveUpdate as CoreUpdate};

use crate::account::{AccountClient, AccountError, AccountSession, token_of};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LiveUpdate {
    /// There may be something new: `records` to sync, `letters` to receive, or both. Each
    /// time it has connected this is both, because events may have been missed.
    LookForNews { records: bool, letters: bool },
    /// The session has ended: another Mac changed the password, for example. The user has to
    /// sign in again. This is the last update.
    SignedOut,
}

/// Hears from the server when another Mac has changed something or a letter has arrived. It
/// connects by itself, again and again, until it is closed.
///
/// Open one after signing in and when the app starts, and ask for updates in a loop:
///
/// ```swift
/// while let update = await live.next() { … }
/// ```
///
/// What arrives while the loop is busy becomes one update.
///
/// Close it before signing out and before changing the password: the server ends the
/// session for both, which would be reported as `SignedOut`. After changing the password,
/// open another with the new session, or with the old one if that failed.
#[derive(uniffi::Object)]
pub struct LiveConnection {
    live: Live,
}

#[uniffi::export]
impl LiveConnection {
    /// Returns at once and connects in the background.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<AccountClient>,
        session: AccountSession,
    ) -> Result<Arc<Self>, AccountError> {
        let live = client.client.live(token_of(&session)?)?;
        Ok(Arc::new(Self { live }))
    }

    /// Waits for the next update. `nil` once it is closed or has reported `SignedOut`.
    /// Cancelling the task doesn't end the wait, but `close` does.
    pub async fn next(&self) -> Option<LiveUpdate> {
        let update = poll_fn(|context| self.live.poll_next(context)).await?;
        Some(match update {
            CoreUpdate::News(news) => LiveUpdate::LookForNews {
                records: news.records,
                letters: news.letters,
            },
            CoreUpdate::SignedOut => LiveUpdate::SignedOut,
        })
    }

    /// Call this when the Mac has woken up and when the network is back. Without a
    /// connection it tries again at once, and otherwise checks that it still works.
    pub fn check_now(&self) {
        self.live.check_now();
    }

    /// Closes the connection at once.
    pub fn close(&self) {
        self.live.close();
    }
}

#[cfg(test)]
mod tests {
    use futures_executor::block_on;

    use super::*;

    /// Nothing listens there, so nothing leaves this Mac.
    #[test]
    fn closing_ends_the_loop() {
        let client = AccountClient::with_server("http://127.0.0.1:1".into()).unwrap();
        let mut session = AccountSession {
            name: "Ada Lovelace".into(),
            account_id: "id".into(),
            identity: "identity".into(),
            token: "A".repeat(43),
            address: "address".into(),
        };
        let live = LiveConnection::new(client.clone(), session.clone()).unwrap();
        let waiting = live.clone();
        let updates = std::thread::spawn(move || block_on(waiting.next()));
        live.check_now();
        live.close();
        assert_eq!(updates.join().unwrap(), None);

        session.token = "A".into();
        let result = LiveConnection::new(client, session);
        assert_eq!(result.err(), Some(AccountError::Malformed));
    }
}
