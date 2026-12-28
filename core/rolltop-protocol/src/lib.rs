//! Letter sessions: end-to-end encryption of letters between devices.
//!
//! [`LetterSessions`] is the interface the rest of Rolltop uses. [`SignalSessions`]
//! implements it with Signal's `libsignal`; nothing else names a libsignal type, so
//! another implementation can replace it. There is no network here, and no format for
//! a letter: a letter is bytes.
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
//! # Order of calls
//!
//! 1. Once per Mac: [`create_device`](LetterSessions::create_device), then
//!    [`create_prekeys`](LetterSessions::create_prekeys), and publish the results.
//! 2. To send: for each of the recipient's devices where
//!    [`needs_bundle`](LetterSessions::needs_bundle) is true, fetch a [`PrekeyBundle`]
//!    and call [`start_session`](LetterSessions::start_session). Then
//!    [`encrypt`](LetterSessions::encrypt) once for all the devices.
//! 3. To receive: [`decrypt`](LetterSessions::decrypt), then acknowledge the envelope
//!    to the server if that returned `Ok` or [`ProtocolError::AlreadyReceived`].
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

mod signal;
mod storage;

use std::fmt;
use std::time::SystemTime;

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
    fn create_device(
        &self,
        storage: &mut dyn SessionStorage,
        address: &DeviceAddress,
    ) -> Result<DeviceIdentity>;

    /// Makes a new signed prekey, a new last-resort KEM prekey and `one_time` one-time
    /// prekeys of each kind. The earlier ones keep working, for letters already on
    /// their way.
    fn create_prekeys(
        &self,
        storage: &mut dyn SessionStorage,
        one_time: u16,
    ) -> Result<DevicePrekeys>;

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
    /// signatures. Fails with [`ProtocolError::IdentityChanged`] if the device's
    /// identity key isn't the one seen before.
    fn start_session(
        &self,
        storage: &mut dyn SessionStorage,
        to: &DeviceAddress,
        bundle: &PrekeyBundle,
        now: SystemTime,
    ) -> Result<Peer>;

    /// Encrypts `letter` once for each device in `to`, in that order. If one of them
    /// fails, nothing is saved or returned.
    fn encrypt(
        &self,
        storage: &mut dyn SessionStorage,
        to: &[DeviceAddress],
        letter: &[u8],
        now: SystemTime,
    ) -> Result<Vec<Envelope>>;

    /// Decrypts an envelope and saves the letter with the new session state, in one
    /// commit. On any error nothing is saved, so the envelope can be tried again.
    fn decrypt(&self, storage: &mut dyn SessionStorage, envelope: &Envelope) -> Result<Received>;

    /// Trusts `identity_key` for `device` from now on, after the user has agreed to the
    /// change reported by [`ProtocolError::IdentityChanged`]. The next letter to the
    /// device needs a new bundle. Letters still encrypted under the old identity are
    /// reported as [`ProtocolError::IdentityChanged`] from then on.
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
    /// `account` is the account id and must not be empty. `device` is 1 to 127, the
    /// range libsignal allows.
    pub fn new(account: impl Into<String>, device: u8) -> Result<Self> {
        let account = account.into();
        if account.is_empty() || !(1..=127).contains(&device) {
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

/// One letter encrypted for one device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Envelope {
    pub from: DeviceAddress,
    pub to: DeviceAddress,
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
    /// Nothing was known about this device before, so its identity key was accepted
    /// without a check. That includes a new device of an account already written to.
    pub first_seen: bool,
}

/// A decrypted letter.
#[derive(Clone, PartialEq, Eq)]
pub struct ReceivedLetter {
    pub from: DeviceAddress,
    pub letter: Vec<u8>,
}

/// Leaves the text out, so it can't end up in a log.
impl fmt::Debug for ReceivedLetter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ReceivedLetter")
            .field("from", &self.from)
            .field("letter", &format_args!("{} bytes", self.letter.len()))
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
}

/// Errors from letter sessions.
#[derive(Debug, thiserror::Error)]
pub enum ProtocolError {
    /// See [`DeviceAddress::new`]. Also returned for a session with this device itself.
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
    /// The ciphertext is damaged, forged, or for a session this device doesn't have.
    #[error("the letter can't be decrypted: {0}")]
    Undecryptable(String),
    /// The state in storage is damaged.
    #[error("the session state is damaged: {0}")]
    Damaged(String),
    #[error("session storage failed: {0}")]
    Storage(#[source] StorageError),
}
