//! One `Mailbox` Durable Object per account: the letters waiting for its devices, and
//! the live connections of its Macs.
//!
//! Only the Worker can reach it, and only after it has checked the session. It sends a
//! [`Command`]; see [`Mailboxes`].
//!
//! # The device list
//!
//! D1 has the account's device list. The mailbox keeps a copy of its version and device
//! numbers, because it has to compare them with a letter's and queue the letter in one
//! step. Every command that depends on them brings what D1 has, and the mailbox takes it
//! over if it is newer. So an update that got lost is made up for by the next letter. When a
//! device is gone from the list, so is its queue.
//!
//! # Letters
//!
//! A letter is queued for every listed device in one transaction, or for none. An
//! accepted letter leaves a hash of its sender and id, for good: whenever the same letter
//! comes again, nothing is delivered. The hash takes some 50 bytes and shows neither
//! who wrote nor when.
//!
//! An alarm is set for when the oldest letter will have waited for [`LONGEST_WAIT`]. It
//! deletes that letter, and is then set for the next.
//!
//! # Live connections
//!
//! The WebSockets hibernate: while nothing happens, the object isn't in memory and costs
//! nothing. Each is tagged with its session, and a session has at most one. It remembers
//! when it was opened, so that an old one can be closed; see [`LONGEST_CONNECTION`].
//!
//! To add an event, add it to [`Event`] and call [`Mailbox::broadcast`] from a command.
//! One that comes from a Mac of the account itself can use [`Command::TellOthers`].

use rolltop_wire::account::AccountId;
use rolltop_wire::letters::{
    Envelope, EnvelopeCiphertext, EnvelopeKind, LONGEST_WAIT, LetterId, MAX_RECEIVED_BYTES,
    MAX_RECEIVED_LETTERS, ReceiveResponse, WaitingLetter,
};
use rolltop_wire::live::{self, Event};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use worker::js_sys;
use worker::wasm_bindgen::JsValue;
use worker::*;

use crate::api::{ApiResult, Failure};

/// How much can wait for one device.
const MAX_WAITING: Load = Load {
    letters: 1000,
    bytes: 100_000_000,
};
/// How much of that can be from one account, so that nobody can fill up a mailbox alone.
const MAX_WAITING_FROM_ONE: Load = Load {
    letters: 100,
    bytes: 20_000_000,
};

/// In seconds. A connection older than this is closed after the next event, and the Mac
/// opens a new one if it still has a session. That ends the connections that
/// [`Mailboxes::disconnect`] couldn't.
const LONGEST_CONNECTION: i64 = 24 * 60 * 60;

#[derive(Clone, Copy, Debug, Deserialize)]
struct Load {
    letters: u64,
    bytes: u64,
}

impl Load {
    fn has_room_for(self, more: u64, limit: Self) -> bool {
        self.letters < limit.letters && self.bytes + more <= limit.bytes
    }
}

/// The version of a device list, and the numbers on it in ascending order.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ListedNumbers {
    pub version: u64,
    pub numbers: Vec<u8>,
}

/// A letter as its sender sent it, with who that was.
#[derive(Serialize, Deserialize)]
pub struct Letter {
    pub id: LetterId,
    pub from: AccountId,
    pub from_device: u8,
    pub list_version: u64,
    pub envelopes: Vec<Envelope>,
}

/// Sessions that have ended, by the hash of their token.
#[derive(Serialize, Deserialize)]
pub enum Ended {
    These(Vec<[u8; 32]>),
    /// Every session of the account.
    All,
}

/// What the Worker asks a mailbox to do.
#[derive(Serialize, Deserialize)]
enum Command {
    Deliver {
        listed: ListedNumbers,
        letter: Letter,
    },
    Receive {
        device: u8,
        after: u64,
    },
    Acknowledge {
        device: u8,
        ids: Vec<u64>,
    },
    UpdateDevices {
        listed: ListedNumbers,
    },
    Disconnect {
        ended: Ended,
    },
    TellOthers {
        event: Event,
        /// The session that the event comes from, by the hash of its token.
        from: [u8; 32],
    },
}

/// What became of a letter.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
pub enum Delivery {
    Queued,
    /// This letter has been accepted before.
    Repeated,
    /// The letter was made for another version of the device list.
    DevicesChanged,
    /// The letter names the current version, but not exactly its devices.
    WrongDevices,
    Full,
}

// ---- The Worker's side ----

/// How the Worker reaches the accounts' mailboxes.
#[derive(Clone)]
pub struct Mailboxes(ObjectNamespace);

impl Mailboxes {
    pub fn new(namespace: ObjectNamespace) -> Self {
        Self(namespace)
    }

    pub async fn deliver(
        &self,
        to: &AccountId,
        listed: ListedNumbers,
        letter: Letter,
    ) -> ApiResult<Delivery> {
        self.call(to, &Command::Deliver { listed, letter }).await
    }

    pub async fn receive(
        &self,
        account: &AccountId,
        device: u8,
        after: u64,
    ) -> ApiResult<ReceiveResponse> {
        self.call(account, &Command::Receive { device, after })
            .await
    }

    pub async fn acknowledge(
        &self,
        account: &AccountId,
        device: u8,
        ids: Vec<u64>,
    ) -> ApiResult<()> {
        self.call(account, &Command::Acknowledge { device, ids })
            .await
    }

    /// Tells the mailbox about a new device list. If that fails, the next letter does.
    pub async fn update_devices(&self, account: &AccountId, listed: ListedNumbers) {
        self.tell(account, Command::UpdateDevices { listed }).await;
    }

    /// Closes the live connections of ended sessions. If that fails, one can stay open
    /// until the first event after [`LONGEST_CONNECTION`]. It then still says that
    /// something has happened, but nothing can be fetched without a session.
    pub async fn disconnect(&self, account: &AccountId, ended: Ended) {
        self.tell(account, Command::Disconnect { ended }).await;
    }

    /// Sends an event to the account's connected Macs, except the one it comes from. If
    /// that fails, they hear of it with the next event, or when they connect again.
    pub async fn tell_others(&self, account: &AccountId, event: Event, from: [u8; 32]) {
        self.tell(account, Command::TellOthers { event, from })
            .await;
    }

    /// Opens a live connection for a session. The answer is for the client.
    pub async fn connect(&self, account: &AccountId, session: &[u8; 32]) -> ApiResult<Response> {
        let headers = Headers::new();
        headers.set("Upgrade", "websocket")?;
        headers.set(SESSION_HEADER, &tag(session))?;
        let mut init = RequestInit::new();
        init.with_headers(headers);
        let request = Request::new_with_init(URL, &init)?;
        let response = self.stub(account)?.fetch_with_request(request).await?;
        if response.status_code() != 101 {
            return Err(unexpected(&response));
        }
        Ok(response)
    }

    /// For something that has already happened, and that the mailbox only has to hear
    /// about. Tries twice, and then only logs the failure.
    async fn tell(&self, account: &AccountId, command: Command) {
        for _ in 0..2 {
            if self.call::<()>(account, &command).await.is_ok() {
                return;
            }
        }
        console_error!("a mailbox couldn't be told about a change");
    }

    async fn call<A: DeserializeOwned>(
        &self,
        account: &AccountId,
        command: &Command,
    ) -> ApiResult<A> {
        let body = serde_json::to_string(command).map_err(Error::from)?;
        let mut init = RequestInit::new();
        init.with_method(Method::Post)
            .with_body(Some(JsValue::from_str(&body)));
        drop(body);
        let request = Request::new_with_init(URL, &init)?;
        let mut response = self.stub(account)?.fetch_with_request(request).await?;
        if response.status_code() != 200 {
            return Err(unexpected(&response));
        }
        Ok(from_json(&response.text().await?)?)
    }

    fn stub(&self, account: &AccountId) -> Result<Stub> {
        self.0.get_by_name(&account.to_text())
    }
}

fn unexpected(response: &Response) -> Failure {
    Failure::Internal(format!("the mailbox answered {}", response.status_code()))
}

/// Reads what the other side sent. `Request::json` would read numbers as JavaScript does,
/// and fail for a large `u64`. serde's message could quote the text, so it is dropped.
fn from_json<T: DeserializeOwned>(text: &str) -> Result<T> {
    serde_json::from_str(text).map_err(|_| "a message to or from a mailbox is malformed".into())
}

/// Durable Objects need a URL, but nothing looks at it.
const URL: &str = "https://mailbox/";
const SESSION_HEADER: &str = "Rolltop-Session";

/// How a session's connection is found.
fn tag(session: &[u8; 32]) -> String {
    session.iter().map(|byte| format!("{byte:02x}")).collect()
}

// ---- The mailbox ----

const TABLES: &str = "
    -- The copy of the device list. One row; none before the first list.
    CREATE TABLE IF NOT EXISTS listed (
      only_row INTEGER PRIMARY KEY CHECK (only_row = 1),
      version INTEGER NOT NULL,
      -- A JSON array.
      numbers TEXT NOT NULL
    ) STRICT;
    CREATE TABLE IF NOT EXISTS envelopes (
      -- AUTOINCREMENT, so that a number is never used again.
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      device INTEGER NOT NULL,
      letter_id BLOB NOT NULL,
      from_account BLOB NOT NULL,
      from_device INTEGER NOT NULL,
      -- In Unix seconds.
      sent_at INTEGER NOT NULL,
      handshake INTEGER NOT NULL,
      -- The length of the ciphertext.
      size INTEGER NOT NULL,
      ciphertext BLOB NOT NULL
    ) STRICT;
    CREATE INDEX IF NOT EXISTS envelopes_by_device ON envelopes (device, id);
    CREATE INDEX IF NOT EXISTS envelopes_by_age ON envelopes (sent_at);
    -- See `letter_hash`.
    CREATE TABLE IF NOT EXISTS accepted_letters (
      hash BLOB PRIMARY KEY
    ) STRICT, WITHOUT ROWID;
";

#[durable_object]
pub struct Mailbox {
    state: State,
}

impl DurableObject for Mailbox {
    fn new(state: State, _env: Env) -> Self {
        state
            .storage()
            .sql()
            .exec(TABLES, None)
            .expect("the tables can be created");
        let ping = WebSocketRequestResponsePair::new(live::PING, live::PONG)
            .expect("both texts are short enough");
        state.set_websocket_auto_response(&ping);
        Self { state }
    }

    async fn fetch(&self, mut request: Request) -> Result<Response> {
        if let Some(session) = request.headers().get(SESSION_HEADER)? {
            return self.accept(&session);
        }
        match from_json(&request.text().await?)? {
            Command::Deliver { listed, letter } => {
                Response::from_json(&self.deliver(&listed, &letter).await?)
            }
            Command::Receive { device, after } => {
                Response::from_json(&self.receive(device, after)?)
            }
            Command::Acknowledge { device, ids } => {
                Response::from_json(&self.acknowledge(device, &ids)?)
            }
            Command::UpdateDevices { listed } => {
                let storage = self.state.storage();
                Response::from_json(&storage.transaction_sync(|| self.adopt(&listed))?)
            }
            Command::Disconnect { ended } => Response::from_json(&self.disconnect(&ended)),
            Command::TellOthers { event, from } => {
                Response::from_json(&self.broadcast(&event, Some(&tag(&from))))
            }
        }
    }

    /// Deletes the letters that have waited too long.
    async fn alarm(&self) -> Result<Response> {
        let oldest_allowed = now() - LONGEST_WAIT.as_secs() as i64;
        self.sql(
            "DELETE FROM envelopes WHERE sent_at <= ?",
            vec![oldest_allowed.into()],
        )?;
        self.schedule_alarm().await?;
        Response::empty()
    }

    /// Clients have nothing to say, except for pings, which don't get here.
    async fn websocket_message(&self, _: WebSocket, _: WebSocketIncomingMessage) -> Result<()> {
        Ok(())
    }

    /// Answers, so that a Mac that closes its connection doesn't have to wait for a timeout.
    async fn websocket_close(&self, socket: WebSocket, _: usize, _: String, _: bool) -> Result<()> {
        let _ = socket.close(None, None::<&str>);
        Ok(())
    }

    async fn websocket_error(&self, _: WebSocket, _: Error) -> Result<()> {
        Ok(())
    }
}

impl Mailbox {
    async fn deliver(&self, listed: &ListedNumbers, letter: &Letter) -> Result<Delivery> {
        let storage = self.state.storage();
        let delivery = storage.transaction_sync(|| {
            self.adopt(listed)?;
            self.queue(letter)
        })?;
        // Also for a repeated letter, in case this failed the first time.
        self.schedule_alarm().await?;
        if delivery == Delivery::Queued {
            self.broadcast(&Event::LetterWaiting, None);
        }
        Ok(delivery)
    }

    /// Takes over a device list if it is newer than the copy, and deletes the queues of
    /// devices that aren't on it. Call it in a transaction.
    fn adopt(&self, listed: &ListedNumbers) -> Result<()> {
        if (self.listed()?).is_some_and(|copy| copy.version >= listed.version) {
            return Ok(());
        }
        let numbers = serde_json::to_string(&listed.numbers)?;
        self.sql(
            "INSERT OR REPLACE INTO listed (only_row, version, numbers) VALUES (1, ?, ?)",
            vec![number(listed.version), numbers.as_str().into()],
        )?;
        self.sql(
            "DELETE FROM envelopes WHERE device NOT IN (SELECT value FROM json_each(?))",
            vec![numbers.into()],
        )?;
        Ok(())
    }

    fn listed(&self) -> Result<Option<ListedNumbers>> {
        #[derive(Deserialize)]
        struct Row {
            version: u64,
            numbers: String,
        }
        let rows: Vec<Row> = self
            .sql("SELECT version, numbers FROM listed", vec![])?
            .to_array()?;
        rows.into_iter()
            .next()
            .map(|row| {
                Ok(ListedNumbers {
                    version: row.version,
                    numbers: serde_json::from_str(&row.numbers)?,
                })
            })
            .transpose()
    }

    /// Queues a letter for every device, if nothing speaks against it. Call it in a
    /// transaction.
    fn queue(&self, letter: &Letter) -> Result<Delivery> {
        let hash = letter_hash(&letter.from, &letter.id);
        let accepted = self.sql(
            "SELECT 1 FROM accepted_letters WHERE hash = ?",
            vec![hash.clone().into()],
        )?;
        if accepted.raw().next().is_some() {
            return Ok(Delivery::Repeated);
        }

        let Some(listed) = self.listed()?.filter(|l| l.version == letter.list_version) else {
            return Ok(Delivery::DevicesChanged);
        };
        let mut numbers: Vec<_> = letter.envelopes.iter().map(|e| e.device).collect();
        numbers.sort_unstable();
        if numbers != listed.numbers {
            return Ok(Delivery::WrongDevices);
        }

        for envelope in &letter.envelopes {
            let more = envelope.ciphertext.len() as u64;
            let (all, from_one) = self.load(envelope.device, &letter.from)?;
            if !all.has_room_for(more, MAX_WAITING)
                || !from_one.has_room_for(more, MAX_WAITING_FROM_ONE)
            {
                return Ok(Delivery::Full);
            }
        }

        let sent_at = now();
        for envelope in &letter.envelopes {
            self.sql(
                "INSERT INTO envelopes
                   (device, letter_id, from_account, from_device, sent_at, handshake, size,
                    ciphertext)
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                vec![
                    i32::from(envelope.device).into(),
                    letter.id.as_bytes().to_vec().into(),
                    letter.from.as_bytes().to_vec().into(),
                    i32::from(letter.from_device).into(),
                    sent_at.into(),
                    i32::from(envelope.kind == EnvelopeKind::Handshake).into(),
                    number(envelope.ciphertext.len() as u64),
                    envelope.ciphertext.as_bytes().to_vec().into(),
                ],
            )?;
        }
        self.sql(
            "INSERT INTO accepted_letters (hash) VALUES (?)",
            vec![hash.into()],
        )?;
        Ok(Delivery::Queued)
    }

    /// What waits for a device: all of it, and the part from one account.
    fn load(&self, device: u8, from: &AccountId) -> Result<(Load, Load)> {
        let count = |sql: &str, values| -> Result<Load> {
            let load = format!("SELECT count(*) AS letters, coalesce(sum(size), 0) AS bytes {sql}");
            self.sql(&load, values)?.one()
        };
        Ok((
            count(
                "FROM envelopes WHERE device = ?",
                vec![i32::from(device).into()],
            )?,
            count(
                "FROM envelopes WHERE device = ? AND from_account = ?",
                vec![i32::from(device).into(), from.as_bytes().to_vec().into()],
            )?,
        ))
    }

    fn receive(&self, device: u8, after: u64) -> Result<ReceiveResponse> {
        // Works out where the page ends before it reads any ciphertext.
        let rows = self.sql(
            "WITH
               next AS (
                 SELECT id, size FROM envelopes WHERE device = ?1 AND id > ?2
                 ORDER BY id LIMIT ?3
               ),
               page AS (SELECT id, size, sum(size) OVER (ORDER BY id) AS total FROM next)
             SELECT id, letter_id, from_account, from_device, sent_at, handshake, ciphertext
             FROM envelopes
             WHERE id IN (SELECT id FROM page WHERE total <= ?4 OR total = size)
             ORDER BY id",
            vec![
                i32::from(device).into(),
                number(after),
                number(MAX_RECEIVED_LETTERS as u64),
                number(MAX_RECEIVED_BYTES as u64),
            ],
        )?;
        let letters = rows
            .raw()
            .map(|row| waiting_letter(row?).ok_or_else(|| "a queued letter is malformed".into()))
            .collect::<Result<Vec<_>>>()?;
        let last = letters.last().map_or(after, |letter| letter.id);
        let rest = self.sql(
            "SELECT 1 FROM envelopes WHERE device = ? AND id > ? LIMIT 1",
            vec![i32::from(device).into(), number(last)],
        )?;
        Ok(ReceiveResponse {
            letters,
            more: rest.raw().next().is_some(),
        })
    }

    fn acknowledge(&self, device: u8, ids: &[u64]) -> Result<()> {
        self.sql(
            "DELETE FROM envelopes
             WHERE device = ? AND id IN (SELECT value FROM json_each(?))",
            vec![i32::from(device).into(), serde_json::to_string(ids)?.into()],
        )?;
        Ok(())
    }

    /// Sets the alarm for when the oldest letter has waited too long.
    async fn schedule_alarm(&self) -> Result<()> {
        #[derive(Deserialize)]
        struct Oldest {
            sent_at: Option<i64>,
        }
        let oldest: Oldest = self
            .sql("SELECT min(sent_at) AS sent_at FROM envelopes", vec![])?
            .one()?;
        let Some(sent_at) = oldest.sent_at else {
            return Ok(());
        };
        let due = (sent_at + LONGEST_WAIT.as_secs() as i64) * 1000;
        let storage = self.state.storage();
        if storage.get_alarm().await? != Some(due) {
            let due = js_sys::Date::new(&JsValue::from_f64(due as f64));
            storage.set_alarm(ScheduledTime::new(due)).await?;
        }
        Ok(())
    }

    /// Accepts a WebSocket for a session, in place of the one it may already have.
    fn accept(&self, session: &str) -> Result<Response> {
        for old in self.state.get_websockets_with_tag(session) {
            close(&old, live::CLOSED_REPLACED, "connected again");
        }
        let pair = WebSocketPair::new()?;
        self.state
            .accept_websocket_with_tags(&pair.server, &[session]);
        pair.server.serialize_attachment(now())?;
        Response::from_websocket(pair.client)
    }

    fn disconnect(&self, ended: &Ended) {
        let sockets = match ended {
            Ended::All => self.state.get_websockets(),
            Ended::These(sessions) => (sessions.iter())
                .flat_map(|session| self.state.get_websockets_with_tag(&tag(session)))
                .collect(),
        };
        for socket in sockets {
            close(&socket, live::CLOSED_SESSION_ENDED, "the session has ended");
        }
    }

    /// Sends an event to all of the account's connected Macs, except the one with the tag
    /// `from`. One that has just gone away finds out when it connects again.
    fn broadcast(&self, event: &Event, from: Option<&str>) {
        for socket in self.state.get_websockets() {
            if from.is_some_and(|from| self.state.get_tags(&socket).iter().any(|t| t == from)) {
                continue;
            }
            let _ = socket.send(event);
            let opened_at = socket.deserialize_attachment().ok().flatten();
            if is_old(opened_at, now()) {
                close(&socket, live::CLOSED_OLD, "connect again");
            }
        }
    }

    fn sql(&self, query: &str, values: Vec<SqlStorageValue>) -> Result<SqlCursor> {
        self.state.storage().sql().exec(query, values)
    }
}

/// Whether a connection has been open for too long. Times are in Unix seconds.
fn is_old(opened_at: Option<i64>, now: i64) -> bool {
    opened_at.is_none_or(|opened_at| now - opened_at > LONGEST_CONNECTION)
}

/// Fails only for a socket that is already closed.
fn close(socket: &WebSocket, code: u16, reason: &str) {
    let _ = socket.close(Some(code), Some(reason));
}

/// What stays of an accepted letter. The id is random, so without knowing it nobody can
/// find out from this who the sender was.
fn letter_hash(from: &AccountId, id: &LetterId) -> Vec<u8> {
    Sha256::new()
        .chain_update(from.as_bytes())
        .chain_update(id.as_bytes())
        .finalize()
        .to_vec()
}

fn waiting_letter(row: Vec<SqlStorageValue>) -> Option<WaitingLetter> {
    use SqlStorageValue::{Blob, Integer};
    let row: [SqlStorageValue; 7] = row.try_into().ok()?;
    let [
        Integer(id),
        Blob(letter_id),
        Blob(from),
        Integer(from_device),
        Integer(sent_at),
        Integer(handshake),
        Blob(ciphertext),
    ] = row
    else {
        return None;
    };
    Some(WaitingLetter {
        id: id.try_into().ok()?,
        letter_id: LetterId::from_bytes(letter_id.try_into().ok()?),
        from: AccountId::from_bytes(from.try_into().ok()?),
        from_device: from_device.try_into().ok()?,
        sent_at: sent_at.try_into().ok()?,
        kind: if handshake == 1 {
            EnvelopeKind::Handshake
        } else {
            EnvelopeKind::Message
        },
        ciphertext: EnvelopeCiphertext::new(ciphertext)?,
    })
}

/// Clients can send any number. One that is too large for SQLite is larger than any id or
/// version there is, and so is this.
fn number(value: u64) -> SqlStorageValue {
    SqlStorageValue::Integer(value.min((1 << 53) - 1) as i64)
}

/// In Unix seconds.
fn now() -> i64 {
    (Date::now().as_millis() / 1000) as i64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn room_in_a_mailbox() {
        let load = |letters, bytes| Load { letters, bytes };
        let limit = load(10, 100);
        assert!(load(0, 0).has_room_for(100, limit));
        assert!(!load(0, 0).has_room_for(101, limit));
        assert!(load(9, 90).has_room_for(10, limit));
        assert!(!load(9, 90).has_room_for(11, limit));
        assert!(!load(10, 0).has_room_for(1, limit));
        // Even the largest letter fits in an empty mailbox.
        let largest = EnvelopeCiphertext::MAX_LEN as u64;
        assert!(load(0, 0).has_room_for(largest, MAX_WAITING_FROM_ONE));
    }

    #[test]
    fn connections_get_old_after_a_day() {
        let day = 24 * 60 * 60;
        assert!(!is_old(Some(1000), 1000 + day));
        assert!(is_old(Some(1000), 1001 + day));
        assert!(is_old(None, 1000));
    }

    #[test]
    fn a_letter_is_known_by_its_sender_and_id() {
        let hash = |from, id| {
            letter_hash(
                &AccountId::from_bytes([from; 16]),
                &LetterId::from_bytes([id; 16]),
            )
        };
        assert_eq!(hash(1, 2), hash(1, 2));
        assert_ne!(hash(1, 2), hash(2, 2));
        assert_ne!(hash(1, 2), hash(1, 3));
    }
}
