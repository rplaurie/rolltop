//! Request and response bodies for letters: devices and their prekeys, finding a
//! recipient, sending and receiving. The crate documentation has the protocol, under
//! "Letters".
//!
//! `rolltop-protocol` makes and checks everything that is signed or encrypted here. Its
//! types have the same names and fields, so that this crate and the server don't need
//! libsignal.

use std::collections::HashSet;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::account::AccountId;
use crate::bytes::{bounded_bytes, fixed_bytes};
use crate::identity::Identity;

/// Paths of the letter routes. All of them are `POST` with a JSON body, and need a
/// session token.
pub mod path {
    pub const REGISTER_DEVICE: &str = "/letters/register-device";
    pub const PUBLISH_DEVICES: &str = "/letters/publish-devices";
    pub const UPLOAD_PREKEYS: &str = "/letters/upload-prekeys";
    pub const FIND_RECIPIENT: &str = "/letters/find-recipient";
    pub const DEVICES: &str = "/letters/devices";
    pub const BUNDLES: &str = "/letters/bundles";
    pub const SEND: &str = "/letters/send";
    pub const RECEIVE: &str = "/letters/receive";
    pub const ACKNOWLEDGE: &str = "/letters/acknowledge";
}

/// How long a letter waits for a device before the server deletes it. A Mac must keep its
/// old private prekeys for at least this long.
pub const LONGEST_WAIT: Duration = Duration::from_secs(90 * 24 * 60 * 60);

/// Most devices on an account's list. A letter is sent to all of them in one request.
pub const MAX_DEVICES: usize = 8;
/// Highest device number, which is libsignal's limit.
pub const MAX_DEVICE_NUMBER: u8 = 127;
/// Most one-time prekeys of each kind that the server keeps for a device.
pub const MAX_ONE_TIME_PREKEYS: usize = 100;
/// Most letters in one page of [`ReceiveResponse`].
pub const MAX_RECEIVED_LETTERS: usize = 100;
/// Most bytes of ciphertext in one page: the bodies and what opens them. Two letters of the
/// greatest length fit.
pub const MAX_RECEIVED_BYTES: usize = 3_000_000;
/// Most letters in one [`AcknowledgeRequest`].
pub const MAX_ACKNOWLEDGED: usize = 500;

/// Longest body of a request with prekeys, in bytes, without extra whitespace.
pub const MAX_PREKEYS_BODY: usize =
    MAX_ONE_TIME_PREKEYS * (2 * (PublicKey::MAX_LEN + 64) + Signature::MAX_LEN) * 4 / 3
        + 2 * DeviceList::MAX_LEN
        + 16 * 1024;
/// The same for [`SendRequest`].
pub const MAX_SEND_BODY: usize =
    LetterBody::MAX_LEN / 3 * 4 + MAX_DEVICES * (KeyCiphertext::MAX_LEN / 3 * 4 + 128) + 1024;
/// The same for [`AcknowledgeRequest`].
pub const MAX_ACKNOWLEDGE_BODY: usize = MAX_ACKNOWLEDGED * 20 + 1024;

fixed_bytes! {
    /// 16 random bytes that the sender picks for a letter, the same in every attempt to
    /// send it.
    LetterId, 16
}

bounded_bytes! {
    /// The private half of an account's letter identity, as `AccountIdentity::seal` in
    /// `rolltop-protocol` made it.
    SealedIdentity, 32, 256
}

bounded_bytes! {
    /// A `SignedDeviceList` of `rolltop-protocol`, which defines the format.
    ///
    /// [`read`](Self::read) doesn't check the signature. Only the server goes by what it
    /// says. A client must open the bytes with `SignedDeviceList::from_bytes` instead.
    DeviceList, 109, 4681
}

bounded_bytes! {
    /// A public prekey: 33 bytes for X25519, 1569 for Kyber-1024.
    PublicKey, 32, 2048
}

bounded_bytes! {
    /// A device's signature on a prekey.
    Signature, 64, 128
}

bounded_bytes! {
    /// A letter, encrypted once for all of the recipient's devices with a key that only this
    /// letter has.
    ///
    /// The upper limit has room for the largest note that syncs, see
    /// [`Ciphertext`](crate::vault::Ciphertext), with the padding. The server's database takes
    /// at most 2,000,000 bytes per row.
    LetterBody, 41, 1_490_000
}

bounded_bytes! {
    /// The key of a [`LetterBody`], encrypted for one device through its session. The length
    /// says whether there is a handshake, and nothing about the letter.
    KeyCiphertext, 1, 4096
}

bounded_bytes! {
    /// What a device decrypts with its session: a [`KeyCiphertext`], or a whole letter in a format
    /// from before there were bodies. The server keeps those for up to [`LONGEST_WAIT`].
    EnvelopeCiphertext, 1, 1_500_000
}

impl From<KeyCiphertext> for EnvelopeCiphertext {
    fn from(key: KeyCiphertext) -> Self {
        const { assert!(KeyCiphertext::MAX_LEN <= Self::MAX_LEN) };
        Self(key.0)
    }
}

/// What the server reads in a [`DeviceList`]. Nothing here has been verified.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListContents {
    pub account_key: [u8; 33],
    pub version: u64,
    pub account_id: AccountId,
    /// Each device's number and identity key, by ascending number.
    pub devices: Vec<(u8, [u8; 33])>,
}

impl DeviceList {
    /// Reads the list without checking its signature. `None` if it is malformed.
    pub fn read(&self) -> Option<ListContents> {
        const SIGNATURE_LEN: usize = 64;
        let mut rest = &self.0[..self.0.len() - SIGNATURE_LEN];
        let mut take = |len: usize| {
            let (taken, after) = rest.split_at_checked(len)?;
            rest = after;
            Some(taken)
        };
        if take(1)? != [1] {
            return None;
        }
        let account_key = take(33)?.try_into().ok()?;
        let version = u64::from_be_bytes(take(8)?.try_into().ok()?);
        let id_len = take(1)?[0];
        let account_id = AccountId::from_text(std::str::from_utf8(take(id_len.into())?).ok()?)?;
        let count = take(1)?[0];
        let devices = (0..count)
            .map(|_| Some((take(1)?[0], take(33)?.try_into().ok()?)))
            .collect::<Option<Vec<(u8, [u8; 33])>>>()?;
        let valid = rest.is_empty()
            && version > 0
            && devices.is_sorted_by(|a, b| a.0 < b.0)
            && (devices.iter()).all(|(number, _)| (1..=MAX_DEVICE_NUMBER).contains(number));
        valid.then_some(ListContents {
            account_key,
            version,
            account_id,
            devices,
        })
    }
}

impl ListContents {
    /// The identity key listed for a device number.
    pub fn identity_key(&self, device: u8) -> Option<&[u8; 33]> {
        let (_, key) = self.devices.iter().find(|(number, _)| *number == device)?;
        Some(key)
    }
}

// ---- This Mac's device ----

/// Ties the session to one of the account's devices. Every new session needs this once
/// before the Mac can publish, send or receive.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RegisterDeviceRequest {
    /// The device this Mac already is, or `None` if it has no device keys. Then it gets a
    /// number that the account has never used.
    pub known: Option<KnownDevice>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KnownDevice {
    pub device: u8,
    /// The device's public identity key. It has to be the listed one, so that a Mac can't
    /// take another's letters by mistake.
    pub identity_key: PublicKey,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "result", rename_all = "snake_case")]
pub enum RegisterDeviceResponse {
    /// The session now is this device's, and no other session is.
    Registered {
        device: u8,
        /// `None` if no Mac of this account has turned on letters.
        account: Option<LetterAccount>,
    },
    /// The known device isn't one of the account's any more. Delete its keys and register
    /// without it.
    Removed,
    /// The account has [`MAX_DEVICES`] devices, or has used up all device numbers.
    TooManyDevices,
    /// A result added after this version of the app. The server never sends it.
    #[serde(other)]
    Unknown,
}

/// What an account's own Macs need to change its device list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LetterAccount {
    pub sealed_identity: SealedIdentity,
    pub device_list: DeviceList,
}

/// Replaces the account's device list by its next version.
///
/// The server answers `InvalidRequest` unless the list keeps the account's key and each
/// staying device's key, and adds no device except the one this session is registered as.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PublishDevicesRequest {
    pub device_list: DeviceList,
    /// The account's new letter identity. Only with its first list, version 1.
    pub sealed_identity: Option<SealedIdentity>,
    /// This device's keys. Only with a list that adds it.
    pub keys: Option<DeviceKeys>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "result", rename_all = "snake_case")]
pub enum PublishDevicesResponse {
    /// This is now the account's list, from this request or from an earlier one that was
    /// the same.
    Published,
    /// Nothing was stored: the list isn't the next version of the account's current one,
    /// which is in `account`. Start again from that.
    Changed { account: LetterAccount },
    /// A result added after this version of the app. The server never sends it.
    #[serde(other)]
    Unknown,
}

/// A new device's public keys. Its identity key is on the device list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceKeys {
    pub registration_id: u32,
    pub signed: SignedPrekeys,
    pub one_time: OneTimePrekeys,
}

/// The prekeys that can be handed out any number of times.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignedPrekeys {
    pub signed_prekey: SignedPrekey,
    pub last_resort_kem_prekey: SignedPrekey,
}

/// Prekeys that are handed out once each.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct OneTimePrekeys {
    pub prekeys: Vec<Prekey>,
    pub kem_prekeys: Vec<SignedPrekey>,
}

impl OneTimePrekeys {
    /// Whether there are at most [`MAX_ONE_TIME_PREKEYS`] of each kind.
    pub fn is_valid(&self) -> bool {
        self.prekeys.len() <= MAX_ONE_TIME_PREKEYS && self.kem_prekeys.len() <= MAX_ONE_TIME_PREKEYS
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Prekey {
    pub id: u32,
    pub public_key: PublicKey,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignedPrekey {
    pub id: u32,
    pub public_key: PublicKey,
    pub signature: Signature,
}

/// Adds one-time prekeys, and can replace the signed ones. With neither, it only asks how
/// many are left.
///
/// Every one-time prekey needs a higher id than all in earlier uploads of this device. The
/// server ignores the others, so an upload can be repeated without a used prekey coming
/// back. It also ignores those that go over [`MAX_ONE_TIME_PREKEYS`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UploadPrekeysRequest {
    pub signed: Option<SignedPrekeys>,
    pub one_time: OneTimePrekeys,
}

/// How many one-time prekeys the server has left for this device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct UploadPrekeysResponse {
    pub prekeys: u32,
    pub kem_prekeys: u32,
}

// ---- The recipient ----

/// Looks for someone by name and address.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FindRecipientRequest {
    pub identity: Identity,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FindRecipientResponse {
    /// `None` if there is no such account, or if it hasn't turned on letters. The server
    /// doesn't say which.
    pub recipient: Option<Recipient>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Recipient {
    pub account_id: AccountId,
    pub device_list: DeviceList,
}

/// Asks for an account's current device list: a contact's, a sender's or one's own.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DevicesRequest {
    pub account_id: AccountId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DevicesResponse {
    /// `None` if there is no such account, or if it hasn't turned on letters.
    pub device_list: Option<DeviceList>,
}

/// Asks for one prekey bundle for each of these devices.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BundlesRequest {
    pub account_id: AccountId,
    /// The version of the device list that the client goes by.
    pub list_version: u64,
    /// Numbers of devices on that list, each once.
    pub devices: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "result", rename_all = "snake_case")]
pub enum BundlesResponse {
    /// One bundle for each device asked for, in the same order.
    Bundles { bundles: Vec<PrekeyBundle> },
    /// The account's device list is another one now.
    DevicesChanged { device_list: DeviceList },
    /// There is no such account, or it hasn't turned on letters.
    NoRecipient,
    /// A result added after this version of the app. The server never sends it.
    #[serde(other)]
    Unknown,
}

/// What a sender needs to start a session with a device, besides the identity key, which
/// is on the device list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrekeyBundle {
    pub device: u8,
    pub registration_id: u32,
    pub signed_prekey: SignedPrekey,
    /// A one-time KEM prekey, or the last-resort one.
    pub kem_prekey: SignedPrekey,
    /// `None` if the server doesn't hand one out: the device has none left, or too many
    /// have been asked for lately.
    pub one_time_prekey: Option<Prekey>,
}

// ---- Letters ----

/// Sends a letter to every device of an account, or to none.
///
/// Versions from before there were bodies had `envelopes` instead of `body` and `keys`. An app
/// and a server that don't agree on this answer `InvalidRequest`, and the letter stays in the
/// outbox until both are updated.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SendRequest {
    pub letter_id: LetterId,
    pub to: AccountId,
    /// The version of the device list that the keys were encrypted for.
    pub list_version: u64,
    /// The same for all devices, so it is sent and stored once.
    pub body: LetterBody,
    /// One for each device on that list.
    pub keys: Vec<KeyEnvelope>,
}

/// What one device needs to open a [`LetterBody`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyEnvelope {
    /// The recipient's device.
    pub device: u8,
    pub kind: EnvelopeKind,
    pub ciphertext: KeyCiphertext,
}

/// Whether the ciphertext also carries the handshake, as in `rolltop-protocol`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EnvelopeKind {
    Handshake,
    Message,
}

impl SendRequest {
    /// Whether there are keys for 1 to [`MAX_DEVICES`] devices, one for each. The server refuses
    /// the request with `InvalidRequest` if not.
    pub fn is_valid(&self) -> bool {
        let devices: Vec<_> = self.keys.iter().map(|e| e.device).collect();
        are_devices(&devices)
    }
}

impl BundlesRequest {
    /// Whether it names 1 to [`MAX_DEVICES`] different devices.
    pub fn is_valid(&self) -> bool {
        are_devices(&self.devices)
    }
}

fn are_devices(numbers: &[u8]) -> bool {
    let different: HashSet<_> = numbers.iter().collect();
    (1..=MAX_DEVICES).contains(&numbers.len()) && different.len() == numbers.len()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "result", rename_all = "snake_case")]
pub enum SendResponse {
    /// The letter is waiting for every device, or an earlier attempt with the same letter
    /// id was accepted. Then this one did nothing.
    Accepted,
    /// Refused: the account's device list is another one now. Encrypt the letter for the
    /// devices on this one, and send it again with the same letter id.
    DevicesChanged { device_list: DeviceList },
    /// Refused: too many letters are waiting for one of the devices. Try again later.
    MailboxFull,
    /// Refused: there is no such account, or it hasn't turned on letters.
    NoRecipient,
    /// A result added after this version of the app. The server never sends it.
    #[serde(other)]
    Unknown,
}

/// Asks for the letters waiting for this device, oldest first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReceiveRequest {
    /// 0, or the last [`WaitingLetter::id`] of the page before. Letters stay in the queue
    /// until they are acknowledged, so this is how to get past one that can't be.
    pub after: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReceiveResponse {
    pub letters: Vec<WaitingLetter>,
    /// Whether more were waiting when the server made this page.
    pub more: bool,
}

/// A letter for this device, with its own envelope and no other device's. All of it is the
/// server's word until `rolltop-protocol` has decrypted it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WaitingLetter {
    /// The server's number for it, for [`AcknowledgeRequest`]. Later ones are higher.
    pub id: u64,
    /// The same on all of the recipient's devices.
    pub letter_id: LetterId,
    pub from: AccountId,
    pub from_device: u8,
    /// When the server accepted it, in Unix seconds.
    pub sent_at: u64,
    pub kind: EnvelopeKind,
    pub ciphertext: EnvelopeCiphertext,
    /// `None` for a letter in an older format, which is all in `ciphertext`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub body: Option<LetterBody>,
}

/// Deletes letters from this device's queue. Ids that aren't in it are ignored.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcknowledgeRequest {
    /// At most [`MAX_ACKNOWLEDGED`].
    pub ids: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcknowledgeResponse {}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(s: &str) -> Vec<u8> {
        let digits = s.as_bytes().chunks(2);
        digits
            .map(|d| u8::from_str_radix(std::str::from_utf8(d).unwrap(), 16).unwrap())
            .collect()
    }

    /// Version 3, with devices 1 and 5, and version 4, with none. The same fixed values as
    /// in `rolltop-protocol`, which defines the format: they keep the two crates together.
    const LIST: &str = "01053bb78502511363650e3733010ca6f369c6404bf1491c6abf7df4c0840fc6473500000000000000031641514542415145424151454241514542415145424151020105392d174a38b3b1beafaf1fe824870841c5fa531bc6eafdb6402c124664488c1c05051349ac6a06c18c9fb1cc6f15b1907ca645b45fe524716d690bb29f354dffa76e0d6a70b043abfe3aa634a6c96cb12e115b57533f3b4127087b0229a2b036527ea3eeb812e9a0f6ae0a4107b35232d3b9d0d6f9c367a30e96f5c700b8da5ec50e";
    const EMPTY_LIST: &str = "01053bb78502511363650e3733010ca6f369c6404bf1491c6abf7df4c0840fc647350000000000000004164151454241514542415145424151454241514542415100d0bb7a875363a5a5b4c99f6aa701a07545fcf2afe492178ccf9999ede34f9474d4a7d40972b9d0e931d720977aa8745f310bc4938ac51fcf942e9bab9e1c590b";

    fn list(hex_text: &str) -> DeviceList {
        DeviceList::new(hex(hex_text)).unwrap()
    }

    #[test]
    fn reads_the_lists_of_rolltop_protocol() {
        let contents = list(LIST).read().unwrap();
        assert_eq!(
            contents.account_key.to_vec(),
            hex("053bb78502511363650e3733010ca6f369c6404bf1491c6abf7df4c0840fc64735")
        );
        assert_eq!(contents.version, 3);
        assert_eq!(contents.account_id, AccountId::from_bytes([1; 16]));
        let numbers: Vec<_> = contents.devices.iter().map(|(number, _)| *number).collect();
        assert_eq!(numbers, [1, 5]);
        assert_eq!(
            contents.identity_key(5).unwrap().to_vec(),
            hex("051349ac6a06c18c9fb1cc6f15b1907ca645b45fe524716d690bb29f354dffa76e")
        );
        assert_eq!(contents.identity_key(2), None);

        let empty = list(EMPTY_LIST).read().unwrap();
        assert_eq!((empty.version, empty.devices.len()), (4, 0));
    }

    #[test]
    fn a_malformed_list_is_refused() {
        let good = hex(LIST);
        // Where the version, the length of the id, the number of devices and the first
        // device's number are.
        for (what, at, value) in [
            ("another format", 0, 2),
            ("version 0", 41, 0),
            ("a longer id", 42, 23),
            ("no id", 42, 0),
            ("too few devices", 65, 1),
            ("too many devices", 65, 3),
            ("number 0", 66, 0),
            ("number 128", 100, 128),
            ("not in order", 66, 6),
            ("the same number twice", 66, 5),
        ] {
            let mut bad = good.clone();
            bad[at] = value;
            assert_eq!(DeviceList::new(bad).unwrap().read(), None, "{what}");
        }
        for len in DeviceList::MIN_LEN..good.len() {
            assert_eq!(DeviceList::new(good[..len].to_vec()).unwrap().read(), None);
        }
    }

    fn key(device: u8, len: usize) -> KeyEnvelope {
        KeyEnvelope {
            device,
            kind: EnvelopeKind::Handshake,
            ciphertext: KeyCiphertext::new(vec![0xFF; len]).unwrap(),
        }
    }

    fn send(body_len: usize, keys: Vec<KeyEnvelope>) -> SendRequest {
        SendRequest {
            letter_id: LetterId::from_bytes([2; 16]),
            to: AccountId::from_bytes([1; 16]),
            list_version: u64::MAX,
            body: LetterBody::new(vec![0; body_len]).unwrap(),
            keys,
        }
    }

    #[test]
    fn json_form() {
        let request = SendRequest {
            list_version: 3,
            ..send(LetterBody::MIN_LEN, vec![key(5, 3)])
        };
        let json = serde_json::json!({
            "letter_id": "AgICAgICAgICAgICAgICAg",
            "to": "AQEBAQEBAQEBAQEBAQEBAQ",
            "list_version": 3,
            "body": "A".repeat(55),
            "keys": [{ "device": 5, "kind": "handshake", "ciphertext": "____" }],
        });
        assert_eq!(serde_json::to_value(&request).unwrap(), json);
        assert_eq!(
            serde_json::from_value::<SendRequest>(json).unwrap(),
            request
        );

        for (response, json) in [
            (SendResponse::Accepted, r#"{"result":"accepted"}"#),
            (SendResponse::MailboxFull, r#"{"result":"mailbox_full"}"#),
            (SendResponse::NoRecipient, r#"{"result":"no_recipient"}"#),
        ] {
            assert_eq!(serde_json::to_string(&response).unwrap(), json);
        }
        let changed = SendResponse::DevicesChanged {
            device_list: list(LIST),
        };
        let json = serde_json::to_string(&changed).unwrap();
        assert!(json.starts_with(r#"{"result":"devices_changed","device_list":"AQU7t4"#));
        assert_eq!(
            serde_json::from_str::<SendResponse>(&json).unwrap(),
            changed
        );
    }

    #[test]
    fn a_letter_from_before_there_were_bodies() {
        // Such a request is refused, and never taken for one without a body.
        let json = r#"{"letter_id":"AgICAgICAgICAgICAgICAg","to":"AQEBAQEBAQEBAQEBAQEBAQ",
            "list_version":3,"envelopes":[{"device":5,"kind":"handshake","ciphertext":"____"}]}"#;
        assert!(serde_json::from_str::<SendRequest>(json).is_err());
        // One that still waits can be received, and an old app can receive a new one.
        let mut json = serde_json::json!({
            "id": 1,
            "letter_id": "AgICAgICAgICAgICAgICAg",
            "from": "AQEBAQEBAQEBAQEBAQEBAQ",
            "from_device": 5,
            "sent_at": 6,
            "kind": "message",
            "ciphertext": "_".repeat(8000),
        });
        let letter: WaitingLetter = serde_json::from_value(json.clone()).unwrap();
        assert_eq!(letter.body, None);
        assert_eq!(serde_json::to_value(&letter).unwrap(), json);
        json["body"] = "A".repeat(55).into();
        let letter: WaitingLetter = serde_json::from_value(json).unwrap();
        assert_eq!(letter.body, LetterBody::new(vec![0; 41]));
    }

    #[test]
    fn a_result_from_a_newer_server_still_parses() {
        let json = r#"{"result":"new_one","why":1}"#;
        assert_eq!(
            serde_json::from_str::<SendResponse>(json).unwrap(),
            SendResponse::Unknown
        );
        assert_eq!(
            serde_json::from_str::<BundlesResponse>(json).unwrap(),
            BundlesResponse::Unknown
        );
        assert_eq!(
            serde_json::from_str::<PublishDevicesResponse>(json).unwrap(),
            PublishDevicesResponse::Unknown
        );
        assert_eq!(
            serde_json::from_str::<RegisterDeviceResponse>(json).unwrap(),
            RegisterDeviceResponse::Unknown
        );
    }

    #[test]
    fn a_letter_goes_to_each_device_once() {
        let to = |numbers: &[u8]| {
            let keys = numbers.iter().map(|&n| key(n, 1)).collect();
            send(100, keys).is_valid()
        };
        assert!(to(&[1]));
        assert!(to(&[1, 2, 3, 4, 5, 6, 7, 8]));
        assert!(!to(&[]));
        assert!(!to(&[1, 1]));
        assert!(!to(&[1, 2, 3, 4, 5, 6, 7, 8, 9]));
    }

    #[test]
    fn the_longest_requests_fit_in_their_bodies() {
        let keys = (0..MAX_DEVICES as u8)
            .map(|i| key(100 + i, KeyCiphertext::MAX_LEN))
            .collect();
        let json = serde_json::to_string(&send(LetterBody::MAX_LEN, keys)).unwrap();
        assert!(json.len() <= MAX_SEND_BODY);
        assert!(2 * (LetterBody::MAX_LEN + KeyCiphertext::MAX_LEN) <= MAX_RECEIVED_BYTES);

        let public_key = PublicKey::new(vec![0xFF; PublicKey::MAX_LEN]).unwrap();
        let signed_prekey = SignedPrekey {
            id: u32::MAX,
            public_key: public_key.clone(),
            signature: Signature::new(vec![0xFF; Signature::MAX_LEN]).unwrap(),
        };
        let prekey = Prekey {
            id: u32::MAX,
            public_key,
        };
        let one_time = OneTimePrekeys {
            prekeys: vec![prekey; MAX_ONE_TIME_PREKEYS],
            kem_prekeys: vec![signed_prekey.clone(); MAX_ONE_TIME_PREKEYS],
        };
        assert!(one_time.is_valid());
        let request = PublishDevicesRequest {
            device_list: DeviceList::new(vec![0xFF; DeviceList::MAX_LEN]).unwrap(),
            sealed_identity: SealedIdentity::new(vec![0xFF; SealedIdentity::MAX_LEN]),
            keys: Some(DeviceKeys {
                registration_id: u32::MAX,
                signed: SignedPrekeys {
                    signed_prekey: signed_prekey.clone(),
                    last_resort_kem_prekey: signed_prekey,
                },
                one_time,
            }),
        };
        assert!(serde_json::to_string(&request).unwrap().len() <= MAX_PREKEYS_BODY);

        let ids = vec![(1 << 53) - 1; MAX_ACKNOWLEDGED];
        let json = serde_json::to_string(&AcknowledgeRequest { ids }).unwrap();
        assert!(json.len() <= MAX_ACKNOWLEDGE_BODY);
    }
}
