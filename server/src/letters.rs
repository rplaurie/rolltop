//! Letters: devices and prekeys, finding a recipient, and the way to the mailboxes.
//! `rolltop-wire` documents the protocol, `migrations/` the tables, and [`crate::mailbox`]
//! what happens to a letter.
//!
//! The server never checks a signature, and doesn't know what is in a prekey, a letter's body
//! or an envelope. It reads a device list only to keep its own books: contacts check it.
//!
//! # Devices and sessions
//!
//! A row in `devices` says which session acts as which device. The database clears it
//! when the session ends, however that happens, so nobody can fetch a device's letters
//! after signing out or after a password reset. The device stays listed, because only a
//! Mac can sign a new list. Its prekeys and its queue stay with it, and letters go on
//! waiting until the Mac signs in and registers again.
//!
//! Taking a device off the list ends all of that: its prekeys, its queue, its session
//! and its live connection. If a Mac takes itself off, its session goes on, so that it
//! can still sync and sign out.
//!
//! # Who can write to whom
//!
//! Anyone who is signed in and has an account's id. It is 128 random bits, so nobody can
//! guess it. The ways to get it are to know the person's name and address, which is what
//! writing to someone takes anyway, and to get a letter from them, which is what a reply
//! needs. Asking for more here would mean keeping a list of who knows whom.
//!
//! # Limits
//!
//! - **Looking for a name and address** is guessing, like a sign-in, and has the same
//!   limit. It is counted before anything else, and then one query does all the work, so
//!   the answer for a missing account takes as long as for a real one.
//! - **Prekey bundles** use up the recipient's one-time prekeys. A sender can ask for a few
//!   per recipient. How many one-time prekeys an account gives out in a day, to
//!   everyone, is limited too. Past that limit the bundle still comes, as if they had run
//!   out: with the last-resort prekey, and without a one-time one. So whoever tries to
//!   use up someone's prekeys can't keep others from writing to them.
//! - **Letters** are limited by their number, [`LETTERS_BY_ACCOUNT`]. One is taken before the
//!   letter is delivered, so simultaneous ones can't get past the limit, and given back if it
//!   wasn't newly queued. So a letter counts once, however large it is, however many Macs it
//!   goes to and however often the app repeats it. Attempts that deliver nothing are work for
//!   the server too, and have the much higher limit [`SEND_ATTEMPTS_BY_ACCOUNT`]. There is none
//!   for a sender and a recipient: the recipient's [mailbox](crate::mailbox) limits what waits
//!   there from one account.
//! - **Bytes**, of one-time prekeys and of a network's letters, are limited as [`crate::space`]
//!   says.

use rolltop_wire::ApiError;
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::*;
use serde::{Deserialize, Serialize};
use worker::D1PreparedStatement;
use worker::wasm_bindgen::JsValue;

use crate::api::{ApiResult, Failure, Server};
use crate::db::{CurrentSession, Db, blob, row, rows};
use crate::mailbox::{Delivery, Ended, Letter, ListedNumbers};
use crate::rate_limit::{DAY, HOUR, Limit};

const FIND_BY_ACCOUNT: Limit = Limit::new("find recipient by account", 20, HOUR);
/// Sign-up tells as much about who has an account, so this allows the same.
const FIND_BY_NETWORK: Limit = Limit::new("find recipient by network", 40, HOUR);
const DEVICES_BY_ACCOUNT: Limit = Limit::new("devices by account", 600, HOUR);
const BUNDLES_BY_ACCOUNT: Limit = Limit::new("bundles by account", 120, HOUR);
const BUNDLES_BY_PAIR: Limit = Limit::new("bundles by sender and recipient", 12, HOUR);
/// Half of what a device can have, so that nobody can use them all up at once.
const ONE_TIME_BY_RECIPIENT: Limit = Limit::new("one-time prekeys by recipient", 50, DAY);
/// Only letters that were queued. One comes back every 864 seconds.
pub const LETTERS_BY_ACCOUNT: Limit = Limit::new("letters sent by account", 100, DAY);
/// Every request to send, whatever becomes of it. That is enough for 100 letters, and for a
/// Mac that tries 100 more every quarter of an hour because a mailbox is full.
const SEND_ATTEMPTS_BY_ACCOUNT: Limit = Limit::new("send attempts by account", 600, HOUR);

// ---- This Mac's device ----

pub async fn register_device(
    server: &Server,
    session: CurrentSession,
    request: RegisterDeviceRequest,
) -> ApiResult<RegisterDeviceResponse> {
    let (device, account) = match request.known {
        None => server.db.register_new_device(&session).await?,
        Some(known) => {
            let device = server.db.device(&session.account_id, known.device).await?;
            let account = server.db.letter_account(&session.account_id).await?;
            let is_it = match device {
                None => false,
                Some(device) => match device.state {
                    DeviceState::Removed => false,
                    // No keys to compare yet. Only the session that got the number knows
                    // it, or the same Mac's next one.
                    DeviceState::Registered => device
                        .session_hash
                        .is_none_or(|hash| hash == session.hash()),
                    DeviceState::Listed => {
                        let list = account.as_ref().map(|account| read(&account.device_list));
                        let list = list.transpose()?;
                        let key = list.as_ref().and_then(|l| l.identity_key(known.device));
                        key.is_some_and(|key| key[..] == *known.identity_key.as_bytes())
                    }
                },
            };
            let device = if is_it && server.db.register_as(&session, known.device).await? {
                Some(known.device)
            } else {
                return Ok(RegisterDeviceResponse::Removed);
            };
            (device, account)
        }
    };
    Ok(match device {
        Some(device) => RegisterDeviceResponse::Registered { device, account },
        None => RegisterDeviceResponse::TooManyDevices,
    })
}

pub async fn publish_devices(
    server: &Server,
    session: CurrentSession,
    request: PublishDevicesRequest,
) -> ApiResult<PublishDevicesResponse> {
    let new = request.device_list.read().ok_or(ApiError::InvalidRequest)?;
    if new.account_id != session.account() {
        return Err(ApiError::InvalidRequest.into());
    }
    let (account, own) = server.db.account_and_own_device(&session).await?;
    let own_new = own.filter(|own| own.state == DeviceState::Registered);

    let current = match account {
        Some(account) if account.device_list == request.device_list => {
            return Ok(PublishDevicesResponse::Published);
        }
        Some(account) => {
            let current = read(&account.device_list)?;
            if new.version != current.version + 1 {
                return Ok(PublishDevicesResponse::Changed { account });
            }
            Some(current)
        }
        None => None,
    };
    let added = check_change(current.as_ref(), &new, own_new.map(|own| own.number))
        .ok_or(ApiError::InvalidRequest)?;
    let one_time_is_valid = (request.keys.as_ref()).is_none_or(|keys| keys.one_time.is_valid());
    if added.is_some() != request.keys.is_some()
        || current.is_none() != request.sealed_identity.is_some()
        || !one_time_is_valid
    {
        return Err(ApiError::InvalidRequest.into());
    }

    let one_time = request.keys.as_ref().map(|keys| &keys.one_time);
    let growth = one_time.map_or(Ok(0), stored_size)?;
    server.count_growth(&session, growth).await?;
    let ended = server
        .db
        .store_device_list(&session, &request, &new, added)
        .await?;
    let Some(ended) = ended else {
        // Another Mac was faster. Or this session has ended, if there is still no list.
        let account = server.db.letter_account(&session.account_id).await?;
        let account = account.ok_or(ApiError::Unauthorized)?;
        // The same request, sent twice at the same time.
        if account.device_list == request.device_list {
            return Ok(PublishDevicesResponse::Published);
        }
        return Ok(PublishDevicesResponse::Changed { account });
    };
    let account_id = session.account();
    server
        .mailboxes
        .update_devices(&account_id, listed_numbers(&new))
        .await;
    if !ended.is_empty() {
        let ended = Ended::These(ended);
        server.mailboxes.disconnect(&account_id, ended).await;
    }
    Ok(PublishDevicesResponse::Published)
}

/// Checks that `new` can follow `current`, apart from the version of an existing list.
/// Returns the device it adds, which can only be `own_new`: the session's device, if it
/// isn't on a list yet.
fn check_change(
    current: Option<&ListContents>,
    new: &ListContents,
    own_new: Option<u8>,
) -> Option<Option<u8>> {
    if new.devices.len() > MAX_DEVICES {
        return None;
    }
    match current {
        Some(current) if current.account_key != new.account_key => return None,
        None if new.version != 1 || new.devices.is_empty() => return None,
        _ => {}
    }
    let mut added = None;
    for (number, key) in &new.devices {
        match current.and_then(|current| current.identity_key(*number)) {
            Some(listed) if listed == key => {}
            None if own_new == Some(*number) => added = own_new,
            _ => return None,
        }
    }
    Some(added)
}

pub async fn upload_prekeys(
    server: &Server,
    session: CurrentSession,
    request: UploadPrekeysRequest,
) -> ApiResult<UploadPrekeysResponse> {
    if !request.one_time.is_valid() {
        return Err(ApiError::InvalidRequest.into());
    }
    let device = server.listed_device(&session).await?;
    let growth = stored_size(&request.one_time)?;
    server.count_growth(&session, growth).await?;
    server
        .db
        .store_prekeys(&session.account_id, device, &request)
        .await
}

// ---- The recipient ----

pub async fn find_recipient(
    server: &Server,
    session: CurrentSession,
    request: FindRecipientRequest,
) -> ApiResult<FindRecipientResponse> {
    server
        .count(&[
            (&FIND_BY_ACCOUNT, &session.account_id),
            (&FIND_BY_NETWORK, server.network.as_bytes()),
        ])
        .await?;
    #[derive(Deserialize)]
    struct Found {
        id: [u8; 16],
        device_list: String,
    }
    let found: Option<Found> = server
        .db
        .first(
            "SELECT id, device_list FROM accounts
             JOIN letter_accounts ON letter_accounts.account_id = accounts.id
             WHERE lookup_id = ?1",
            &[blob(&server.secrets.lookup_id(&request.identity))],
        )
        .await?;
    let recipient = found
        .map(|found| {
            Ok::<_, Failure>(Recipient {
                account_id: AccountId::from_bytes(found.id),
                device_list: stored(DeviceList::from_text(&found.device_list))?,
            })
        })
        .transpose()?;
    Ok(FindRecipientResponse { recipient })
}

pub async fn devices(
    server: &Server,
    session: CurrentSession,
    request: DevicesRequest,
) -> ApiResult<DevicesResponse> {
    server
        .count(&[(&DEVICES_BY_ACCOUNT, &session.account_id)])
        .await?;
    let account = server
        .db
        .letter_account(request.account_id.as_bytes())
        .await?;
    Ok(DevicesResponse {
        device_list: account.map(|account| account.device_list),
    })
}

pub async fn bundles(
    server: &Server,
    session: CurrentSession,
    request: BundlesRequest,
) -> ApiResult<BundlesResponse> {
    if !request.is_valid() {
        return Err(ApiError::InvalidRequest.into());
    }
    let recipient = request.account_id.as_bytes();
    server
        .count(&[
            (&BUNDLES_BY_ACCOUNT, &session.account_id),
            (&BUNDLES_BY_PAIR, &pair(&session, &request.account_id)),
        ])
        .await?;
    let Some(account) = server.db.letter_account(recipient).await? else {
        return Ok(BundlesResponse::NoRecipient);
    };
    if read(&account.device_list)?.version != request.list_version {
        let device_list = account.device_list;
        return Ok(BundlesResponse::DevicesChanged { device_list });
    }
    let one_time = match server.count(&[(&ONE_TIME_BY_RECIPIENT, recipient)]).await {
        Ok(()) => true,
        Err(Failure::Answer(ApiError::RateLimited { .. })) => false,
        Err(failure) => return Err(failure),
    };
    server.db.take_bundles(&request, one_time).await
}

// ---- Letters ----

pub async fn send(
    server: &Server,
    session: CurrentSession,
    request: SendRequest,
) -> ApiResult<SendResponse> {
    if !request.is_valid() {
        return Err(ApiError::InvalidRequest.into());
    }
    server
        .count(&[(&SEND_ATTEMPTS_BY_ACCOUNT, &session.account_id)])
        .await?;
    let from_device = server.listed_device(&session).await?;
    let to = request.to;
    let Some(account) = server.db.letter_account(to.as_bytes()).await? else {
        return Ok(SendResponse::NoRecipient);
    };
    let (id, from) = (request.letter_id, session.account());
    let letter = Letter {
        id: id.clone(),
        from: from.clone(),
        from_device,
        list_version: request.list_version,
        body: request.body,
        keys: request.keys,
    };
    let listed = listed_numbers(&read(&account.device_list)?);
    let bytes = letter.stored_size();
    match server.count_letter(&session, bytes).await {
        Ok(()) => {}
        // The Mac may have lost the answer to a letter that was accepted. Without this, it
        // would say that the letter waits.
        Err(Failure::Answer(ApiError::RateLimited { .. }))
            if server.mailboxes.has_accepted(&to, &from, &id).await? =>
        {
            return Ok(SendResponse::Accepted);
        }
        Err(failure) => return Err(failure),
    }
    let delivery = match server.mailboxes.deliver(&to, listed, letter).await {
        Ok(delivery) => delivery,
        Err(failure) => {
            // It can be queued all the same, if only the answer got lost. Then it counts.
            if !matches!(
                server.mailboxes.has_accepted(&to, &from, &id).await,
                Ok(true)
            ) {
                server.give_back_letter(&session, bytes).await;
            }
            return Err(failure);
        }
    };
    if delivery == Delivery::Queued {
        // Not for a repeated letter, so it counts once.
        server.count_sent_letter(&session);
    } else {
        server.give_back_letter(&session, bytes).await;
    }
    match delivery {
        Delivery::Queued | Delivery::Repeated => Ok(SendResponse::Accepted),
        Delivery::Full => Ok(SendResponse::MailboxFull),
        Delivery::WrongDevices => Err(ApiError::InvalidRequest.into()),
        Delivery::DevicesChanged => {
            // The mailbox may have heard of a newer list than the one read above.
            let account = server.db.letter_account(to.as_bytes()).await?;
            Ok(match account {
                Some(LetterAccount { device_list, .. }) => {
                    SendResponse::DevicesChanged { device_list }
                }
                None => SendResponse::NoRecipient,
            })
        }
    }
}

pub async fn receive(
    server: &Server,
    session: CurrentSession,
    request: ReceiveRequest,
) -> ApiResult<ReceiveResponse> {
    let device = server.listed_device(&session).await?;
    server
        .mailboxes
        .receive(&session.account(), device, request.after)
        .await
}

pub async fn acknowledge(
    server: &Server,
    session: CurrentSession,
    request: AcknowledgeRequest,
) -> ApiResult<AcknowledgeResponse> {
    if request.ids.len() > MAX_ACKNOWLEDGED {
        return Err(ApiError::InvalidRequest.into());
    }
    let device = server.listed_device(&session).await?;
    server
        .mailboxes
        .acknowledge(&session.account(), device, request.ids)
        .await?;
    Ok(AcknowledgeResponse {})
}

impl Server {
    /// The device this session acts as. Fails if it hasn't registered, or if the device
    /// isn't on the account's list.
    async fn listed_device(&self, session: &CurrentSession) -> ApiResult<u8> {
        let device = self.db.own_device(session).await?;
        let device = device.filter(|device| device.state == DeviceState::Listed);
        Ok(device.ok_or(ApiError::InvalidRequest)?.number)
    }
}

/// About how much the database grows by these, in bytes.
fn stored_size(one_time: &OneTimePrekeys) -> ApiResult<u64> {
    if one_time.prekeys.is_empty() && one_time.kem_prekeys.is_empty() {
        return Ok(0);
    }
    let text = serde_json::to_string(one_time).map_err(worker::Error::from)?;
    Ok(text.len() as u64)
}

/// Whom a limit for one sender and one recipient counts.
fn pair(session: &CurrentSession, recipient: &AccountId) -> [u8; 32] {
    let mut pair = [0; 32];
    pair[..16].copy_from_slice(&session.account_id);
    pair[16..].copy_from_slice(recipient.as_bytes());
    pair
}

fn listed_numbers(list: &ListContents) -> ListedNumbers {
    ListedNumbers {
        version: list.version,
        numbers: list.devices.iter().map(|(number, _)| *number).collect(),
    }
}

fn read(list: &DeviceList) -> ApiResult<ListContents> {
    stored(list.read())
}

/// For something that was checked before it was stored.
fn stored<T>(value: Option<T>) -> ApiResult<T> {
    value.ok_or_else(|| Failure::Internal("a stored value for letters is malformed".into()))
}

fn from_json<T: serde::de::DeserializeOwned>(text: &str) -> ApiResult<T> {
    stored(serde_json::from_str(text).ok())
}

fn to_json(value: &impl Serialize) -> ApiResult<JsValue> {
    let text = serde_json::to_string(value);
    Ok(text.map_err(worker::Error::from)?.into())
}

// ---- Queries ----

#[derive(Clone, Copy, PartialEq, Eq, Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum DeviceState {
    Registered,
    Listed,
    Removed,
}

#[derive(Deserialize)]
struct Device {
    number: u8,
    state: DeviceState,
    session_hash: Option<[u8; 32]>,
}

#[derive(Deserialize)]
struct LetterAccountRow {
    sealed_identity: String,
    device_list: String,
}

impl LetterAccountRow {
    fn read(self) -> ApiResult<LetterAccount> {
        Ok(LetterAccount {
            sealed_identity: stored(SealedIdentity::from_text(&self.sealed_identity))?,
            device_list: stored(DeviceList::from_text(&self.device_list))?,
        })
    }
}

const LETTER_ACCOUNT: &str =
    "SELECT sealed_identity, device_list FROM letter_accounts WHERE account_id = ?1";
const OWN_DEVICE: &str = "SELECT number, state, session_hash FROM devices WHERE session_hash = ?1";

impl Db {
    async fn letter_account(&self, account_id: &[u8; 16]) -> ApiResult<Option<LetterAccount>> {
        let found: Option<LetterAccountRow> =
            self.first(LETTER_ACCOUNT, &[blob(account_id)]).await?;
        found.map(LetterAccountRow::read).transpose()
    }

    async fn device(&self, account_id: &[u8; 16], number: u8) -> ApiResult<Option<Device>> {
        self.first(
            "SELECT number, state, session_hash FROM devices
             WHERE account_id = ?1 AND number = ?2",
            &[blob(account_id), number.into()],
        )
        .await
    }

    /// The device this session has registered as, on the list or not.
    async fn own_device(&self, session: &CurrentSession) -> ApiResult<Option<Device>> {
        self.first(OWN_DEVICE, &[blob(&session.hash())]).await
    }

    /// Both of the above for this session, as they are at one moment. Between two queries, the
    /// same request sent twice could put the device on the list.
    async fn account_and_own_device(
        &self,
        session: &CurrentSession,
    ) -> ApiResult<(Option<LetterAccount>, Option<Device>)> {
        let results = self
            .batch(vec![
                self.statement(LETTER_ACCOUNT, &[blob(&session.account_id)])?,
                self.statement(OWN_DEVICE, &[blob(&session.hash())])?,
            ])
            .await?;
        let account: Option<LetterAccountRow> = row(&results, 0)?;
        let account = account.map(LetterAccountRow::read).transpose()?;
        Ok((account, row(&results, 1)?))
    }

    /// Gives the session a number that the account has never used. If it already has one
    /// that isn't on a list yet, it keeps that. Returns `None` for the number if there are
    /// too many devices.
    async fn register_new_device(
        &self,
        session: &CurrentSession,
    ) -> ApiResult<(Option<u8>, Option<LetterAccount>)> {
        let (account_id, hash) = (blob(&session.account_id), blob(&session.hash()));
        let results = self
            .batch(vec![
                self.statement(
                    "UPDATE devices SET session_hash = NULL
                     WHERE session_hash = ?1 AND state <> 'registered'",
                    std::slice::from_ref(&hash),
                )?,
                self.statement(
                    "INSERT INTO devices (account_id, number, session_hash)
                     SELECT ?1, coalesce(max(number), 0) + 1, ?2 FROM devices
                     WHERE account_id = ?1
                     HAVING coalesce(max(number), 0) < ?3
                       AND count(CASE WHEN state = 'listed' THEN 1 END) < ?4
                       AND NOT EXISTS (SELECT 1 FROM devices WHERE session_hash = ?2)",
                    &[
                        account_id.clone(),
                        hash.clone(),
                        MAX_DEVICE_NUMBER.into(),
                        (MAX_DEVICES as u32).into(),
                    ],
                )?,
                self.statement(OWN_DEVICE, &[hash])?,
                self.statement(LETTER_ACCOUNT, &[account_id])?,
            ])
            .await?;
        let device: Option<Device> = row(&results, 2)?;
        let account: Option<LetterAccountRow> = row(&results, 3)?;
        Ok((
            device.map(|device| device.number),
            account.map(LetterAccountRow::read).transpose()?,
        ))
    }

    /// Makes the session act as a device that isn't removed, in place of any other.
    /// Returns whether it does.
    async fn register_as(&self, session: &CurrentSession, number: u8) -> ApiResult<bool> {
        let (account_id, hash) = (blob(&session.account_id), blob(&session.hash()));
        let results = self
            .batch(vec![
                self.statement(
                    "UPDATE devices SET session_hash = NULL
                     WHERE session_hash = ?1 AND number <> ?2",
                    &[hash.clone(), number.into()],
                )?,
                self.statement(
                    "UPDATE devices SET session_hash = ?1, last_seen_at = unixepoch()
                     WHERE account_id = ?2 AND number = ?3 AND state <> 'removed'
                     RETURNING number",
                    &[hash, account_id, number.into()],
                )?,
            ])
            .await?;
        #[derive(Deserialize)]
        struct Updated {}
        Ok(row::<Updated>(&results, 1)?.is_some())
    }

    /// Stores a list that passed [`check_change`], with everything that follows from it.
    /// Returns the sessions this ended, or `None`, with nothing changed, if the current
    /// list isn't the one before it any more or the session has lost its device.
    async fn store_device_list(
        &self,
        session: &CurrentSession,
        request: &PublishDevicesRequest,
        new: &ListContents,
        added: Option<u8>,
    ) -> ApiResult<Option<Vec<[u8; 32]>>> {
        let (account_id, hash) = (blob(&session.account_id), blob(&session.hash()));
        let list: JsValue = request.device_list.to_text().into();
        let version = JsValue::from_f64(new.version as f64);
        let numbers = to_json(&listed_numbers(new).numbers)?;
        // An added device must still be this session's.
        let has_device = "(?4 IS NULL OR EXISTS (SELECT 1 FROM devices
             WHERE account_id = ?1 AND number = ?4 AND state = 'registered'
               AND session_hash = ?5))";
        let own = [added.map_or(JsValue::NULL, JsValue::from), hash.clone()];
        let store = match &request.sealed_identity {
            Some(sealed_identity) => self.statement(
                &format!(
                    "INSERT INTO letter_accounts
                       (account_id, device_list, list_version, sealed_identity)
                     SELECT ?1, ?2, ?3, ?6 WHERE {has_device}
                     ON CONFLICT DO NOTHING RETURNING 1 AS stored"
                ),
                &[
                    &[account_id.clone(), list.clone(), version][..],
                    &own,
                    &[sealed_identity.to_text().into()],
                ]
                .concat(),
            )?,
            None => self.statement(
                &format!(
                    "UPDATE letter_accounts SET device_list = ?2, list_version = ?3
                     WHERE account_id = ?1 AND list_version = ?3 - 1 AND {has_device}
                     RETURNING 1 AS stored"
                ),
                &[&[account_id.clone(), list.clone(), version][..], &own].concat(),
            )?,
        };
        // Whether the statement above stored this list. No two Macs make the same one, because
        // every signature is different. If the same request comes twice, the statements below
        // find nothing left to do.
        let is_stored = "EXISTS (SELECT 1 FROM letter_accounts
             WHERE account_id = ?1 AND device_list = ?2)";
        let gone = format!(
            "account_id = ?1 AND state = 'listed'
             AND number NOT IN (SELECT value FROM json_each(?3)) AND {is_stored}"
        );
        let mut statements = vec![
            store,
            // Clears the devices' `session_hash` as well.
            self.statement(
                &format!(
                    "DELETE FROM sessions WHERE token_hash <> ?4
                       AND token_hash IN (SELECT session_hash FROM devices WHERE {gone})
                     RETURNING token_hash"
                ),
                &[account_id.clone(), list.clone(), numbers.clone(), hash],
            )?,
            self.statement(
                &format!(
                    "DELETE FROM one_time_prekeys WHERE account_id = ?1
                       AND device IN (SELECT number FROM devices WHERE {gone})"
                ),
                &[account_id.clone(), list.clone(), numbers.clone()],
            )?,
            self.statement(
                &format!(
                    "UPDATE devices SET state = 'removed', session_hash = NULL,
                       registration_id = NULL, signed_prekeys = NULL, apns_token = NULL
                     WHERE {gone}"
                ),
                &[account_id.clone(), list.clone(), numbers],
            )?,
        ];
        if let (Some(number), Some(keys)) = (added, &request.keys) {
            statements.push(self.statement(
                &format!(
                    "UPDATE devices SET state = 'listed', registration_id = ?4,
                       signed_prekeys = ?5
                     WHERE account_id = ?1 AND number = ?3 AND state = 'registered'
                       AND {is_stored}"
                ),
                &[
                    account_id,
                    list,
                    number.into(),
                    keys.registration_id.into(),
                    to_json(&keys.signed)?,
                ],
            )?);
            // These do nothing if the device isn't listed now.
            statements.extend(self.add_one_time_prekeys(
                &session.account_id,
                number,
                &keys.one_time,
            )?);
        }
        let results = self.batch(statements).await?;
        #[derive(Deserialize)]
        struct Stored {}
        #[derive(Deserialize)]
        struct EndedSession {
            token_hash: [u8; 32],
        }
        if row::<Stored>(&results, 0)?.is_none() {
            return Ok(None);
        }
        let ended = rows::<EndedSession>(&results, 1)?;
        Ok(Some(ended.into_iter().map(|s| s.token_hash).collect()))
    }

    /// Adds the prekeys whose id is above every earlier one, as far as there is room.
    /// Does nothing if the device isn't listed.
    fn add_one_time_prekeys(
        &self,
        account_id: &[u8; 16],
        device: u8,
        one_time: &OneTimePrekeys,
    ) -> ApiResult<[D1PreparedStatement; 3]> {
        let ids = (one_time.prekeys.iter().map(|key| key.id))
            .chain(one_time.kem_prekeys.iter().map(|key| key.id));
        let last_id = ids.max().unwrap_or(0);
        let add = |kind: &str, prekeys| {
            self.statement(
                "INSERT INTO one_time_prekeys (account_id, device, kind, id, prekey)
                 SELECT account_id, number, ?3, json_extract(new.value, '$.id'), new.value
                 FROM devices, json_each(?4) AS new
                 WHERE account_id = ?1 AND number = ?2 AND state = 'listed'
                   AND json_extract(new.value, '$.id') > last_prekey_id
                 ORDER BY json_extract(new.value, '$.id')
                 LIMIT max(0, ?5 - (SELECT count(*) FROM one_time_prekeys
                   WHERE account_id = ?1 AND device = ?2 AND kind = ?3))
                 ON CONFLICT DO NOTHING",
                &[
                    blob(account_id),
                    device.into(),
                    kind.into(),
                    prekeys,
                    (MAX_ONE_TIME_PREKEYS as u32).into(),
                ],
            )
        };
        Ok([
            add("prekey", to_json(&one_time.prekeys)?)?,
            add("kem_prekey", to_json(&one_time.kem_prekeys)?)?,
            self.statement(
                "UPDATE devices SET last_prekey_id = max(last_prekey_id, ?3)
                 WHERE account_id = ?1 AND number = ?2 AND state = 'listed'",
                &[blob(account_id), device.into(), last_id.into()],
            )?,
        ])
    }

    async fn store_prekeys(
        &self,
        account_id: &[u8; 16],
        device: u8,
        request: &UploadPrekeysRequest,
    ) -> ApiResult<UploadPrekeysResponse> {
        let signed = request.signed.as_ref().map(to_json).transpose()?;
        let mut statements = vec![self.statement(
            "UPDATE devices SET signed_prekeys = coalesce(?3, signed_prekeys)
             WHERE account_id = ?1 AND number = ?2 AND state = 'listed'",
            &[
                blob(account_id),
                device.into(),
                signed.unwrap_or(JsValue::NULL),
            ],
        )?];
        statements.extend(self.add_one_time_prekeys(account_id, device, &request.one_time)?);
        statements.push(self.statement(
            "SELECT count(CASE kind WHEN 'prekey' THEN 1 END) AS prekeys,
               count(CASE kind WHEN 'kem_prekey' THEN 1 END) AS kem_prekeys
             FROM one_time_prekeys WHERE account_id = ?1 AND device = ?2",
            &[blob(account_id), device.into()],
        )?);
        let last = statements.len() - 1;
        let results = self.batch(statements).await?;
        stored(row(&results, last)?)
    }

    /// Takes one bundle for each device. The one-time prekeys in them are deleted in the
    /// same transaction, so nobody else gets them.
    async fn take_bundles(
        &self,
        request: &BundlesRequest,
        one_time: bool,
    ) -> ApiResult<BundlesResponse> {
        let values = [
            blob(request.account_id.as_bytes()),
            to_json(&request.devices)?,
            // One that is too large to be exact is no list's version either.
            JsValue::from_f64(request.list_version as f64),
        ];
        // Nothing is used up for a request that will be refused.
        let is_current = "EXISTS (SELECT 1 FROM letter_accounts
             WHERE account_id = ?1 AND list_version = ?3)";
        let mut statements = vec![
            self.statement(LETTER_ACCOUNT, &values[..1])?,
            self.statement(
                &format!(
                    "SELECT number, registration_id, signed_prekeys FROM devices
                     WHERE account_id = ?1 AND state = 'listed'
                       AND number IN (SELECT value FROM json_each(?2)) AND {is_current}"
                ),
                &values,
            )?,
        ];
        if one_time {
            statements.push(self.statement(
                &format!(
                    "DELETE FROM one_time_prekeys
                     WHERE account_id = ?1 AND (device, kind, id) IN (
                       SELECT device, kind, min(id) FROM one_time_prekeys
                       WHERE account_id = ?1
                         AND device IN (SELECT value FROM json_each(?2))
                       GROUP BY device, kind)
                     AND {is_current}
                     RETURNING device, kind, prekey"
                ),
                &values,
            )?);
        }
        let results = self.batch(statements).await?;

        #[derive(Deserialize)]
        struct Keys {
            number: u8,
            registration_id: u32,
            signed_prekeys: String,
        }
        #[derive(Deserialize)]
        struct OneTime {
            device: u8,
            kind: String,
            prekey: String,
        }
        let Some(account) = row::<LetterAccountRow>(&results, 0)? else {
            return Ok(BundlesResponse::NoRecipient);
        };
        let account = account.read()?;
        let list = read(&account.device_list)?;
        if list.version != request.list_version {
            let device_list = account.device_list;
            return Ok(BundlesResponse::DevicesChanged { device_list });
        }
        let keys: Vec<Keys> = rows(&results, 1)?;
        let taken: Vec<OneTime> = if one_time { rows(&results, 2)? } else { vec![] };
        let taken = |device, kind| {
            let mut taken = taken.iter();
            let found = taken.find(|key| key.device == device && key.kind == kind);
            found.map(|key| key.prekey.as_str())
        };
        let bundles = (request.devices.iter())
            .map(|&device| {
                let keys = keys.iter().find(|keys| keys.number == device);
                let keys = keys.ok_or(ApiError::InvalidRequest)?;
                let signed: SignedPrekeys = from_json(&keys.signed_prekeys)?;
                let kem_prekey = taken(device, "kem_prekey").map(from_json).transpose()?;
                Ok(PrekeyBundle {
                    device,
                    registration_id: keys.registration_id,
                    signed_prekey: signed.signed_prekey,
                    kem_prekey: kem_prekey.unwrap_or(signed.last_resort_kem_prekey),
                    one_time_prekey: taken(device, "prekey").map(from_json).transpose()?,
                })
            })
            .collect::<ApiResult<_>>()?;
        Ok(BundlesResponse::Bundles { bundles })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn list(version: u64, devices: &[(u8, u8)]) -> ListContents {
        ListContents {
            account_key: [1; 33],
            version,
            account_id: AccountId::from_bytes([2; 16]),
            devices: devices.iter().map(|&(n, key)| (n, [key; 33])).collect(),
        }
    }

    #[test]
    fn what_can_follow_a_device_list() {
        let current = list(4, &[(1, 10), (2, 20)]);
        for (what, new, own_new, result) in [
            ("no change", &[(1, 10), (2, 20)][..], None, Some(None)),
            ("a removal", &[(2, 20)], None, Some(None)),
            ("the last removal", &[], None, Some(None)),
            (
                "this device",
                &[(1, 10), (2, 20), (3, 30)],
                Some(3),
                Some(Some(3)),
            ),
            (
                "this device for another",
                &[(1, 10), (3, 30)],
                Some(3),
                Some(Some(3)),
            ),
            (
                "another device",
                &[(1, 10), (2, 20), (4, 40)],
                Some(3),
                None,
            ),
            (
                "a device from nowhere",
                &[(1, 10), (2, 20), (3, 30)],
                None,
                None,
            ),
            ("another key", &[(1, 10), (2, 21)], None, None),
        ] {
            let change = check_change(Some(&current), &list(5, new), own_new);
            assert_eq!(change, result, "{what}");
        }
        let mut other_account_key = list(5, &[(1, 10)]);
        other_account_key.account_key = [9; 33];
        assert_eq!(check_change(Some(&current), &other_account_key, None), None);
    }

    #[test]
    fn the_first_list_has_only_this_device() {
        assert_eq!(
            check_change(None, &list(1, &[(1, 10)]), Some(1)),
            Some(Some(1))
        );
        assert_eq!(check_change(None, &list(2, &[(1, 10)]), Some(1)), None);
        assert_eq!(check_change(None, &list(1, &[]), Some(1)), None);
        assert_eq!(
            check_change(None, &list(1, &[(1, 10), (2, 20)]), Some(1)),
            None
        );
    }

    #[test]
    fn a_list_has_a_limited_number_of_devices() {
        let devices: Vec<_> = (1..=MAX_DEVICES as u8 + 1).map(|n| (n, n)).collect();
        let (last, others) = devices.split_last().unwrap();
        let full = list(1, others);
        assert_eq!(
            check_change(Some(&full), &list(2, &devices), Some(last.0)),
            None
        );
        assert_eq!(
            check_change(Some(&full), &list(2, others), None),
            Some(None)
        );
    }
}
