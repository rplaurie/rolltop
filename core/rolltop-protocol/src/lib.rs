//! Letter sessions: end-to-end encryption of letters between devices.
//!
//! [`LetterSessions`] is the interface the rest of Rolltop uses. [`SignalSessions`]
//! implements it with Signal's `libsignal`; nothing else names a libsignal type, so
//! another implementation can replace it. There is no network here, and a letter's text and
//! title are only bytes.
//!
//! # The protocol
//!
//! Each Mac is a device with its own identity key. What libsignal v0.110.0 does by
//! default, and Rolltop uses unchanged:
//!
//! - **Handshake: PQXDH.** X25519 agreements combined with a Kyber-1024 encapsulation,
//!   so reading a recorded letter later means breaking both. Kyber-1024 is the
//!   round 3 version of what NIST standardized as ML-KEM-1024. libsignal has the final
//!   ML-KEM-1024 behind a feature flag that it says may still change incompatibly, so
//!   that is off.
//! - **Messages: Triple Ratchet.** The Double Ratchet, with keys also mixed in from
//!   SPQR, a second ratchet that uses ML-KEM-768. New keys keep replacing old ones, and
//!   the replacements are post-quantum too.
//!
//! Neither can be turned off by the other side: libsignal rejects a handshake without
//! the Kyber part, and a session without SPQR.
//!
//! # A letter
//!
//! However many devices the recipient has, the letter is encrypted once. That is the *body*,
//! under a random key that only this letter has; see [`rolltop_crypto::letter`]. Each device gets
//! an [`Envelope`] through its session. It holds that key and says exactly which letter it is for:
//!
//! | Bytes | |
//! |---|---|
//! | 1 | Format: 3 |
//! | 16 | Letter id |
//! | 16 | Account id of the sender |
//! | 16 | Account id of the recipient |
//! | 1 | Sender's device |
//! | 1 | Recipient's device |
//! | 32 | Key of the body |
//! | 32 | SHA-256 of the whole encrypted body |
//!
//! Signal sends attachments in the same way. Nobody stores the key, not even the sender.
//! To send a letter again to other devices, encrypt it again: it gets another key.
//!
//! [`decrypt`](LetterSessions::decrypt) compares all of it with what the server says, in this
//! order. If one of these fails, nothing is saved, and the envelope can be tried again:
//!
//! 1. The session decrypts it, and its device is on the sender's signed list.
//! 2. The format is this one. Otherwise [`OldFormat`](ProtocolError::OldFormat) or
//!    [`NewFormat`](ProtocolError::NewFormat).
//! 3. The letter id, both accounts and both devices are the ones that the server named, and the
//!    recipient's are this device's. Otherwise [`Mislabelled`](ProtocolError::Mislabelled).
//! 4. The body is there and has this hash. Otherwise [`WrongBody`](ProtocolError::WrongBody).
//! 5. The key opens the body, for this letter id and these accounts.
//!
//! # Whose devices they are
//!
//! The server hands out everyone's keys, so on its own word it could add a device to an
//! account, receive a copy of its letters, and write in its name. Instead, each account has
//! one key pair, the [`AccountIdentity`], which only the user's own Macs can open. It signs
//! a [`SignedDeviceList`]: the account id, a version, and each device's number and identity
//! key. This is close to WhatsApp's signed device lists. Sharing the signing key between
//! the user's devices, encrypted, is what Matrix does for cross-signing.
//!
//! [`update_devices`](LetterSessions::update_devices) remembers each account's key and its
//! newest list, and every session is checked against them:
//!
//! - **Writing** is only possible to a device on the newest list. There is no way around
//!   the check.
//! - **Reading** a letter from a device that was never on a list fails, and saves nothing.
//!   A device that was on one and has been removed can still be read for a while, because
//!   letters it sent earlier may still be waiting. They are marked
//!   [`from_removed_device`](ReceivedLetter::from_removed_device).
//! - **A list with a lower version** is refused, so an old one can't bring back a removed
//!   device. There are no signatures of single devices that could be replayed.
//! - **Another account key** is refused until the user accepts it. So is another identity
//!   key for a device that is already known, even if it is on the list.
//!
//! ## Which accounts a letter is from and to
//!
//! A session proves the other device's key, not its account: another account can put the same
//! key on its list. So the server could pass a letter off as another account's, and get the
//! reply. The accounts in the envelope prevent that, for every letter.
//!
//! libsignal prevents it too, but only for a [`Handshake`](EnvelopeKind::Handshake). It adds the
//! account and device of both sides, and a relabelled envelope is
//! [`Undecryptable`](ProtocolError::Undecryptable). It does so only for account ids that are
//! UUIDs, so it gets them in that form. A [`Message`](EnvelopeKind::Message) has no such
//! protection from libsignal.
//!
//! ## What this doesn't protect
//!
//! - **The first contact trusts the server.** The first list seen of an account, before
//!   writing to it or reading from it, brings the account key with it. A server that lies
//!   at that moment can put its own key there, and read and forge that account's letters
//!   from then on. Nothing reports it unless the real key turns up later. Only comparing
//!   keys outside Rolltop would find it.
//! - **The server can withhold a newer list.** A contact that isn't shown it keeps writing to
//!   a removed device, and can't tell. Versions only make sure that whoever has seen the
//!   removal can't be taken back to before it.
//! - **A newly signed-in Mac takes the server's word for which list is the newest.** Shown an
//!   old one, it signs the next version with a removed device still on it. Contacts and
//!   the user's other Macs refuse that list as long as they have seen a newer version, but not once
//!   its version has passed theirs. The [`DeviceListUpdate`] then shows the device as added, so
//!   show the user their list of Macs after signing in, and tell them when one is added.
//! - **Removing a device doesn't take the account key from it.** A Mac that kept the key, or
//!   whoever stole it, can sign itself back in with the server's help.
//! - **These signatures aren't post-quantum.** They are XEdDSA on Curve25519, like the
//!   signatures on prekeys. Someone with a large quantum computer could sign lists, and so
//!   add devices from then on. Letters recorded before that stay unreadable, because
//!   that rests on the post-quantum handshake and ratchet.
//!
//! # Order of calls
//!
//! 1. At sign-up: [`AccountIdentity::generate`], and store what
//!    [`seal`](AccountIdentity::seal) returns on the server. Later Macs
//!    [`open`](AccountIdentity::open) it.
//! 2. Once per Mac: [`create_device`](LetterSessions::create_device), then
//!    [`create_prekeys`](LetterSessions::create_prekeys). If the account has a device list,
//!    pass it to [`update_devices`](LetterSessions::update_devices). Then
//!    [`add_this_device`](LetterSessions::add_this_device), and publish the results.
//! 3. To change the device list: the server must accept a new list only if its version is
//!    exactly one higher than the one it has. If it accepts, pass the new list to
//!    `update_devices`. If it refuses, because another Mac was faster, fetch the current list,
//!    pass that to `update_devices`, and make the change again.
//! 4. To send: fetch the recipient's device list and pass it to `update_devices`. For each
//!    device on it where [`needs_bundle`](LetterSessions::needs_bundle) is true, fetch a
//!    [`PrekeyBundle`] and call [`start_session`](LetterSessions::start_session). Then
//!    [`encrypt`](LetterSessions::encrypt) once for all the devices, and send the body and the
//!    envelopes together.
//! 5. To receive: [`decrypt`](LetterSessions::decrypt), then acknowledge the envelope
//!    to the server if that returned `Ok`, [`ProtocolError::AlreadyReceived`] or
//!    [`ProtocolError::RemovedDevice`]. On [`ProtocolError::UnverifiedDevice`], which is
//!    also what the first letter from someone new gives, fetch the sender's list, pass it to
//!    `update_devices` and try again. If the error stays, don't acknowledge the envelope,
//!    and don't show it or notify the user about it: its sender may be made up. The same goes for
//!    [`ProtocolError::Mislabelled`] and [`ProtocolError::WrongBody`].
//!
//! The user's other Macs know a contact's account key only if it reaches them in the
//! encrypted vault. Pass it to [`accept_account_key`](LetterSessions::accept_account_key)
//! there, before the first `update_devices`, so that they don't trust the server again.
//!
//! # Crashes
//!
//! Every method makes at most one [`SessionStorage::commit`], which is all or nothing.
//! [`decrypt`](LetterSessions::decrypt) puts the letter in the same commit as the key
//! that read it being used up. After a crash either both are saved, and the envelope
//! is [`AlreadyReceived`](ProtocolError::AlreadyReceived) next time, or neither is, and
//! it decrypts again.
//!
//! [`encrypt`](LetterSessions::encrypt) commits before it returns the envelopes, so
//! that no key is used twice. The caller has to keep the letter until the server has
//! accepted them.

mod devices;
mod key;
mod signal;
mod storage;

use std::fmt;
use std::time::{Duration, SystemTime};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;

pub use devices::{AccountIdentity, AccountKey, ListedDevice, SignedDeviceList};
pub use signal::SignalSessions;
pub use storage::{
    Changes, MemoryStorage, RecordChange, RecordName, Secret, SessionStorage, StorageError,
};

pub type Result<T, E = ProtocolError> = std::result::Result<T, E>;

/// Encrypts and decrypts letters between devices.
///
/// The methods keep no state of their own. Everything is in the `storage` passed in,
/// which belongs to one device.
pub trait LetterSessions {
    /// Makes this device's identity key. Fails if `storage` already has one, because
    /// replacing it would cut off every contact.
    ///
    /// `account` is the user's own account, opened from the account master key. Its public
    /// key is remembered, so the server can't pass off another one as this account's.
    fn create_device(
        &self,
        storage: &mut dyn SessionStorage,
        address: &DeviceAddress,
        account: &AccountIdentity,
    ) -> Result<DeviceIdentity>;

    /// This device, or `None` if [`create_device`](Self::create_device) hasn't been called.
    fn this_device(
        &self,
        storage: &dyn SessionStorage,
    ) -> Result<Option<(DeviceAddress, DeviceIdentity)>>;

    /// Deletes this device's keys and sessions, after its account has removed it. Letters to
    /// it can't be read from then on. Which account keys, device lists and identity keys the
    /// user trusts is kept.
    fn forget_device(&self, storage: &mut dyn SessionStorage) -> Result<()>;

    /// The newest device list accepted for `account`, or `None` if there is none.
    fn device_list(
        &self,
        storage: &dyn SessionStorage,
        account: &str,
    ) -> Result<Option<SignedDeviceList>>;

    /// The key that is trusted for `account`, or `None` if nothing is known about it.
    fn account_key(
        &self,
        storage: &dyn SessionStorage,
        account: &str,
    ) -> Result<Option<AccountKey>>;

    /// Signs the next version of this account's device list, with this device added. It is
    /// based on the newest list that [`update_devices`](Self::update_devices) was given,
    /// or is the account's first. Returns that newest list if this device is already on it.
    ///
    /// Saves nothing: publish the list, then pass it to `update_devices`.
    ///
    /// Fails with [`ProtocolError::DeviceNumberTaken`] if another device has this one's
    /// number. Numbers of removed devices can be used again, but contacts then see a
    /// changed identity key, so prefer a new one.
    fn add_this_device(
        &self,
        storage: &dyn SessionStorage,
        account: &AccountIdentity,
    ) -> Result<SignedDeviceList>;

    /// Signs the next version of this account's device list without `device`, in the same
    /// way as [`add_this_device`](Self::add_this_device). Fails with
    /// [`ProtocolError::UnverifiedDevice`] if it isn't on the list.
    fn remove_device(
        &self,
        storage: &dyn SessionStorage,
        account: &AccountIdentity,
        device: u8,
    ) -> Result<SignedDeviceList>;

    /// Accepts a device list the server gave for `account`, a contact's or this device's
    /// own. `account` is the id that was asked for, not one from the answer.
    ///
    /// The first list of an account also makes its key the trusted one. After that, fails
    /// with [`ProtocolError::AccountKeyChanged`] if the key is another one, and with
    /// [`ProtocolError::OldDeviceList`] if a newer list has been accepted before. On any
    /// error nothing is saved.
    ///
    /// `now` is when devices missing from this list count as removed.
    fn update_devices(
        &self,
        storage: &mut dyn SessionStorage,
        account: &str,
        list: &SignedDeviceList,
        now: SystemTime,
    ) -> Result<DeviceListUpdate>;

    /// Trusts `key` for `account` from now on, after the user has agreed to the change
    /// reported by [`ProtocolError::AccountKeyChanged`]. Also for a key that comes from this
    /// user's own vault. The devices listed under the earlier key are no longer verified:
    /// pass the new list to [`update_devices`](Self::update_devices) next.
    ///
    /// Fails for this device's own account, whose key never comes from the server.
    fn accept_account_key(
        &self,
        storage: &mut dyn SessionStorage,
        account: &str,
        key: &AccountKey,
    ) -> Result<()>;

    /// Makes a new signed prekey, a new last-resort KEM prekey and `one_time` one-time
    /// prekeys of each kind. The earlier ones keep working, for letters already on
    /// their way.
    fn create_prekeys(
        &self,
        storage: &mut dyn SessionStorage,
        one_time: u16,
    ) -> Result<DevicePrekeys>;

    /// Deletes the signed and last-resort prekeys that were made before the signed prekey
    /// `id`, so that whoever steals this device's keys can't read old handshakes. Letters
    /// that still use them can't be read either. So call this only when the server has
    /// handed out `id` or a later one for longer than a letter can wait there.
    fn delete_prekeys_before(&self, storage: &mut dyn SessionStorage, id: u32) -> Result<()>;

    /// Makes `count` more one-time prekeys of each kind, for when the server runs low.
    fn create_one_time_prekeys(
        &self,
        storage: &mut dyn SessionStorage,
        count: u16,
    ) -> Result<OneTimePrekeys>;

    /// Whether writing to `to` needs [`start_session`](Self::start_session) first:
    /// there is no session, or it has gone 30 days without an answer.
    fn needs_bundle(
        &self,
        storage: &dyn SessionStorage,
        to: &DeviceAddress,
        now: SystemTime,
    ) -> Result<bool>;

    /// Starts a session with `to` from its prekey bundle, checking the bundle's
    /// signatures. Fails with [`ProtocolError::UnverifiedDevice`] if the device isn't on
    /// its account's list with the bundle's identity key, and with
    /// [`ProtocolError::IdentityChanged`] if that key isn't the one seen before.
    fn start_session(
        &self,
        storage: &mut dyn SessionStorage,
        to: &DeviceAddress,
        bundle: &PrekeyBundle,
        now: SystemTime,
    ) -> Result<Peer>;

    /// Encrypts `letter` once, with a new key, and that key for each device in `to`, in that
    /// order. They have to be devices of one account. If one of them fails, nothing is saved or
    /// returned.
    ///
    /// `id` is the letter's, the same in every attempt to send it.
    ///
    /// Fails with [`ProtocolError::UnverifiedDevice`] if one isn't on its account's newest
    /// list, even if there is a session with it. If the list has a new identity key for it,
    /// fails with [`ProtocolError::IdentityChanged`].
    fn encrypt(
        &self,
        storage: &mut dyn SessionStorage,
        to: &[DeviceAddress],
        id: &[u8; 16],
        letter: &[u8],
        now: SystemTime,
    ) -> Result<EncryptedLetter>;

    /// Decrypts an envelope and the body that came with it, and saves the letter with the new
    /// session state, in one commit. On any error nothing is saved, so the envelope can be tried
    /// again. The crate documentation says what is checked. `body` is `None` if the server gave
    /// none, as for a letter in an older format.
    ///
    /// Fails with [`ProtocolError::UnverifiedDevice`] if the sender was never on its
    /// account's list. If it was, and has been removed, the letter is read and marked, but
    /// only until `longest_wait` has passed since [`update_devices`](Self::update_devices)
    /// accepted a list without it. After that, fails with [`ProtocolError::RemovedDevice`].
    /// Pass the longest time a letter may wait on the server: by then, those sent before
    /// the removal have arrived.
    fn decrypt(
        &self,
        storage: &mut dyn SessionStorage,
        envelope: &Envelope,
        body: Option<&[u8]>,
        now: SystemTime,
        longest_wait: Duration,
    ) -> Result<Received>;

    /// Trusts `identity_key` for `device` from now on, after the user has agreed to the
    /// change reported by [`ProtocolError::IdentityChanged`]. The next letter to the
    /// device needs a new bundle. Letters still encrypted under the old identity are
    /// reported as [`ProtocolError::IdentityChanged`] from then on.
    ///
    /// Fails with [`ProtocolError::UnverifiedDevice`] if the key isn't on the account's
    /// newest list.
    fn accept_identity(
        &self,
        storage: &mut dyn SessionStorage,
        device: &DeviceAddress,
        identity_key: &IdentityKey,
    ) -> Result<()>;
}

/// One device of one account.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct DeviceAddress {
    account: String,
    device: u8,
}

impl DeviceAddress {
    /// `account` is the account id: 16 bytes as base64url without padding. `device` is 1 to
    /// 127, the range libsignal allows.
    pub fn new(account: impl Into<String>, device: u8) -> Result<Self> {
        let account = account.into();
        if account_bytes(&account).is_none() || !(1..=127).contains(&device) {
            return Err(ProtocolError::InvalidAddress);
        }
        Ok(Self { account, device })
    }

    pub fn account(&self) -> &str {
        &self.account
    }

    pub fn device(&self) -> u8 {
        self.device
    }
}

impl fmt::Display for DeviceAddress {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}", self.account, self.device)
    }
}

/// The bytes of an account id. There is only one text for them.
fn account_bytes(account: &str) -> Option<[u8; 16]> {
    URL_SAFE_NO_PAD.decode(account).ok()?.try_into().ok()
}

/// A device's public identity key, serialized.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IdentityKey(pub Vec<u8>);

/// The public part of a new device, to publish.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceIdentity {
    pub identity_key: IdentityKey,
    /// A random number that tells apart two devices that had the same address.
    pub registration_id: u32,
}

/// A public one-time prekey.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Prekey {
    pub id: u32,
    pub public_key: Vec<u8>,
}

/// A public prekey signed with the device's identity key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignedPrekey {
    pub id: u32,
    pub public_key: Vec<u8>,
    pub signature: Vec<u8>,
}

/// Public one-time prekeys to publish. The server hands out each one once.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OneTimePrekeys {
    pub prekeys: Vec<Prekey>,
    pub kem_prekeys: Vec<SignedPrekey>,
}

/// All the public prekeys to publish for a device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DevicePrekeys {
    pub signed_prekey: SignedPrekey,
    /// Handed out, any number of times, when the one-time KEM prekeys run out.
    pub last_resort_kem_prekey: SignedPrekey,
    pub one_time: OneTimePrekeys,
}

/// What a sender needs to start a session with a device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrekeyBundle {
    pub identity_key: IdentityKey,
    pub registration_id: u32,
    pub signed_prekey: SignedPrekey,
    /// A one-time KEM prekey, or the last-resort one. Always present, so every session
    /// starts with the post-quantum handshake.
    pub kem_prekey: SignedPrekey,
    /// `None` if the device's one-time prekeys have run out.
    pub one_time_prekey: Option<Prekey>,
}

/// A letter encrypted for some of an account's devices.
#[derive(Clone, PartialEq, Eq)]
pub struct EncryptedLetter {
    /// The letter itself, the same for all of them.
    pub body: Vec<u8>,
    /// What opens it, for each device.
    pub envelopes: Vec<Envelope>,
}

/// The key of one letter, encrypted for one device. Only the ciphertext is certain.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Envelope {
    pub from: DeviceAddress,
    pub to: DeviceAddress,
    pub letter_id: [u8; 16],
    pub kind: EnvelopeKind,
    pub ciphertext: Vec<u8>,
}

/// How to read an [`Envelope`]'s ciphertext.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnvelopeKind {
    /// Also carries the handshake. Used until the other device has answered.
    Handshake,
    /// A message in a session both devices have.
    Message,
}

/// The device at the other end of a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Peer {
    pub identity_key: IdentityKey,
    /// There was no letter to or from this device before. Its identity key is signed by its
    /// account, like every other.
    pub first_seen: bool,
}

/// A decrypted letter.
#[derive(Clone, PartialEq, Eq)]
pub struct ReceivedLetter {
    pub from: DeviceAddress,
    pub id: [u8; 16],
    pub letter: Secret,
    /// The sender's account had removed this device when the letter was read. It may have
    /// been sent before that, or by whoever has the device now. Tell the reader, and save
    /// this with the letter.
    pub from_removed_device: bool,
}

/// Leaves the text out, so it can't end up in a log.
impl fmt::Debug for ReceivedLetter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ReceivedLetter")
            .field("from", &self.from)
            .field("letter", &format_args!("{} bytes", self.letter.len()))
            .field("from_removed_device", &self.from_removed_device)
            .finish()
    }
}

/// The result of [`LetterSessions::decrypt`]. The letter is already saved.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Received {
    pub letter: ReceivedLetter,
    pub sender: Peer,
}

/// A device presented a different identity key from the one seen before: it was set up
/// again, or someone is posing as it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IdentityChange {
    pub device: DeviceAddress,
    pub known: IdentityKey,
    pub presented: IdentityKey,
    /// Whether the presented key is on the account's newest device list. If not, fetch the
    /// list before asking the user: the key can't be accepted without it.
    pub listed: bool,
}

/// What a device list changed, from [`LetterSessions::update_devices`]. Empty if the list
/// was already known. A device whose identity key changed is in both `added` and `removed`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DeviceListUpdate {
    /// Nothing was known about this account before, so its key was accepted on the
    /// server's word.
    pub first_seen: bool,
    pub added: Vec<ListedDevice>,
    pub removed: Vec<ListedDevice>,
}

/// An account presented a different key from the one known: either it really has a new one,
/// or someone is posing as it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountKeyChange {
    pub account: String,
    pub known: AccountKey,
    pub presented: AccountKey,
}

/// Errors from letter sessions.
#[derive(Debug, thiserror::Error)]
pub enum ProtocolError {
    /// See [`DeviceAddress::new`]. Also returned for a session with this device itself,
    /// for accepting a key for this device's own account, and for signing with an account
    /// id longer than 255 bytes.
    #[error("the device address isn't valid")]
    InvalidAddress,
    #[error("this device already has an identity")]
    DeviceExists,
    #[error("this device has no identity yet")]
    NoDevice,
    /// Writing needs [`LetterSessions::start_session`] first. When reading, this device
    /// has lost the session the letter belongs to.
    #[error("there is no session with {0}")]
    NoSession(DeviceAddress),
    /// Nothing was sent, read or saved. Ask the user, then call
    /// [`LetterSessions::accept_identity`] and try again.
    #[error("the identity key of {} has changed", .0.device)]
    IdentityChanged(Box<IdentityChange>),
    /// The device isn't on its account's newest device list, or not with this identity
    /// key. Nothing was sent, read or saved. Fetch the list, call
    /// [`LetterSessions::update_devices`] and try again. If the error stays, the account
    /// hasn't signed the device, and it may be the server's.
    #[error("{0} isn't on its account's signed device list")]
    UnverifiedDevice(DeviceAddress),
    /// The letter is from a device that its account removed too long ago. It can never be
    /// read, unless the account adds the device again.
    #[error("{0} was removed from its account")]
    RemovedDevice(DeviceAddress),
    /// Nothing was saved. Ask the user, then call [`LetterSessions::accept_account_key`]
    /// and try again. For this device's own account it can't be accepted: the server gave
    /// a list that the user's own Macs didn't sign.
    #[error("the account key of {} has changed", .0.account)]
    AccountKeyChanged(Box<AccountKeyChange>),
    /// The list is older than one already accepted, or a different one with the same
    /// version. The server is out of date, or is trying to undo a change.
    #[error("the device list has version {presented}, but version {known} is known")]
    OldDeviceList { known: u64, presented: u64 },
    /// The list is malformed, wrongly signed, or for another account.
    #[error("the device list isn't valid: {0}")]
    InvalidDeviceList(&'static str),
    /// Another device of this account is listed with this one's number. Use another
    /// number, or remove that device first.
    #[error("another device of this account has the same number")]
    DeviceNumberTaken,
    /// The letter was decrypted and saved earlier. libsignal says the same of a letter
    /// that more than 2,000 later ones of its session have overtaken, because it keeps
    /// no more keys than that for letters still to come.
    #[error("the letter was already received")]
    AlreadyReceived,
    /// The letter was encrypted to a prekey this device doesn't have, usually a
    /// one-time prekey that an earlier letter used up. It can never be read: the sender
    /// has to start a new session and send it again.
    #[error("the letter uses a prekey that is used up or unknown")]
    PrekeyGone,
    #[error("the envelope is addressed to {0}, not to this device")]
    WrongRecipient(DeviceAddress),
    /// A key in the bundle is malformed, or its signature is wrong.
    #[error("the prekey bundle isn't valid: {0}")]
    InvalidBundle(String),
    /// The ciphertext is damaged, forged, for a session this device doesn't have, or from or
    /// to another account than the envelope says.
    #[error("the letter can't be decrypted: {0}")]
    Undecryptable(String),
    /// The sender's app is older than this one, and wrote a letter that can't be checked.
    #[error("the letter has an older format")]
    OldFormat,
    /// The sender's app is newer than this one.
    #[error("the letter has a newer format")]
    NewFormat,
    /// The sender's device encrypted this for another letter, or between other accounts or
    /// devices than the envelope says.
    #[error("the letter is another one than its envelope says")]
    Mislabelled,
    /// The letter's body is missing, or isn't the one that the sender encrypted.
    #[error("the letter's body isn't the one that was sent")]
    WrongBody,
    /// The state in storage is damaged.
    #[error("the session state is damaged: {0}")]
    Damaged(String),
    #[error("session storage failed: {0}")]
    Storage(#[source] StorageError),
}
