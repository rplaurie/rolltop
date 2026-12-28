//! The live connection: a WebSocket on which the server tells a Mac that something has
//! happened. The crate documentation has the protocol, under "Live connection".

use serde::{Deserialize, Serialize};

/// Path of the WebSocket: a `GET` with the usual upgrade headers and the session token in
/// `Authorization`, as for every other route.
pub const PATH: &str = "/live";

/// A text message with this is answered with [`PONG`]. It shows that the connection still
/// works, and doesn't wake up anything on the server.
pub const PING: &str = "ping";
/// The answer to [`PING`].
pub const PONG: &str = "pong";

/// Close code: the session has ended. Don't connect again without a new one.
pub const CLOSED_SESSION_ENDED: u16 = 4401;
/// Close code: the same session has connected again.
pub const CLOSED_REPLACED: u16 = 4409;
/// Close code: the connection has been open for a long time. Connect again, so that the
/// server checks the session again.
pub const CLOSED_OLD: u16 = 4408;

/// Something that has happened, as the JSON text of one message, such as
/// `{"event":"letter_waiting"}`. It never says more than where to look.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event {
    /// A letter has arrived for this account. See
    /// [`ReceiveRequest`](crate::letters::ReceiveRequest).
    LetterWaiting,
    /// Another Mac has pushed records of this account. See
    /// [`PullRequest`](crate::vault::PullRequest). The Mac that pushed them isn't told.
    RecordsChanged,
    /// An event added after this version of the app. Ignore it. The server never sends it.
    #[serde(other)]
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_form() {
        for (event, json) in [
            (Event::LetterWaiting, r#"{"event":"letter_waiting"}"#),
            (Event::RecordsChanged, r#"{"event":"records_changed"}"#),
        ] {
            assert_eq!(serde_json::to_string(&event).unwrap(), json);
            assert_eq!(serde_json::from_str::<Event>(json).unwrap(), event);
        }
        let new: Event = serde_json::from_str(r#"{"event":"new_one","seq":1}"#).unwrap();
        assert_eq!(new, Event::Unknown);
    }
}
