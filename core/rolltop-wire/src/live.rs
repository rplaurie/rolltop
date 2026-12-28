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

/// Something that has happened, as the JSON text of one message, such as
/// `{"event":"letter_waiting"}`. It never says more than where to look.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event {
    /// A letter has arrived for this account. See
    /// [`ReceiveRequest`](crate::letters::ReceiveRequest).
    LetterWaiting,
    /// An event added after this version of the app. Ignore it. The server never sends it.
    #[serde(other)]
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_form() {
        let json = r#"{"event":"letter_waiting"}"#;
        assert_eq!(serde_json::to_string(&Event::LetterWaiting).unwrap(), json);
        assert_eq!(
            serde_json::from_str::<Event>(json).unwrap(),
            Event::LetterWaiting
        );
        let new: Event = serde_json::from_str(r#"{"event":"new_one","seq":1}"#).unwrap();
        assert_eq!(new, Event::Unknown);
    }
}
