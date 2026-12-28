//! libsignal's storage traits on top of [`SessionStorage`].
//!
//! libsignal saves state piece by piece while it works. [`Batch`] collects those writes
//! so that they reach the storage in one commit, or not at all.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;

use async_trait::async_trait;
use libsignal_protocol::{
    CiphertextMessageType, Direction, GenericSignedPreKey, IdentityChange, IdentityKey,
    IdentityKeyPair, IdentityKeyStore, KyberPreKeyId, KyberPreKeyRecord, KyberPreKeyStore,
    PreKeyId, PreKeyRecord, PreKeyStore, ProtocolAddress, PublicKey, SessionRecord, SessionStore,
    SignalProtocolError, SignedPreKeyId, SignedPreKeyRecord, SignedPreKeyStore,
};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use super::trust::Standing;
use crate::{
    Changes, DeviceAddress, ProtocolError, ReceivedLetter, RecordChange, RecordName, Result,
    Secret, SessionStorage, StorageError,
};

type SignalResult<T> = Result<T, SignalProtocolError>;

/// The `device` record. The private key is in a record of its own.
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Device {
    pub account: String,
    pub device: u8,
    pub registration_id: u32,
    pub next_prekey_id: u32,
}

/// The storage as one operation sees it: what is saved, with its own changes on top.
pub(super) struct Batch<'a> {
    storage: &'a dyn SessionStorage,
    changes: RefCell<BTreeMap<RecordName, Option<Secret>>>,
    /// The reason behind an error returned to libsignal, which can't carry it.
    cause: RefCell<Option<Cause>>,
    /// Set when a letter turns out to be from a removed device: when it was removed, in
    /// seconds since 1970.
    pub removed_since: Cell<Option<u64>>,
}

/// See [`Batch::error`].
pub(super) enum Cause {
    Storage(StorageError),
    /// The peer presented this identity key instead of the known one.
    IdentityRefused(IdentityKey),
    /// The peer's identity key isn't on its account's signed device list.
    Unverified,
    /// The handshake was already used with the same last-resort prekey.
    Replay,
}

impl<'a> Batch<'a> {
    pub fn new(storage: &'a dyn SessionStorage) -> Self {
        Self {
            storage,
            changes: RefCell::default(),
            cause: RefCell::default(),
            removed_since: Cell::default(),
        }
    }

    pub fn get(&self, name: &RecordName) -> Result<Option<Secret>, StorageError> {
        match self.changes.borrow().get(name) {
            Some(changed) => Ok(changed.clone()),
            None => self.storage.load(name),
        }
    }

    pub fn put(&self, name: RecordName, contents: Vec<u8>) {
        let contents = Zeroizing::new(contents);
        self.changes.borrow_mut().insert(name, Some(contents));
    }

    fn delete(&self, name: RecordName) {
        self.changes.borrow_mut().insert(name, None);
    }

    pub fn into_changes(self, letter: Option<ReceivedLetter>) -> Changes {
        let records = self.changes.into_inner().into_iter();
        Changes {
            records: records
                .map(|(name, contents)| RecordChange { name, contents })
                .collect(),
            letter,
        }
    }

    pub fn take_cause(&self) -> Option<Cause> {
        self.cause.take()
    }

    pub fn device(&self) -> Result<Device> {
        let record = self
            .get(&RecordName::device())
            .map_err(ProtocolError::Storage)?
            .ok_or(ProtocolError::NoDevice)?;
        serde_json::from_slice(&record).map_err(|e| ProtocolError::Damaged(e.to_string()))
    }

    pub fn put_device(&self, device: &Device) {
        let json = serde_json::to_vec(device).expect("a Device is always valid JSON");
        self.put(RecordName::device(), json);
    }

    /// [`get`](Self::get) for libsignal, keeping a failure for [`take_cause`](Self::take_cause).
    fn read(&self, name: &RecordName) -> SignalResult<Option<Secret>> {
        self.get(name)
            .map_err(|e| self.fail(Cause::Storage(e), "storage failed"))
    }

    fn fail(&self, cause: Cause, message: &str) -> SignalProtocolError {
        *self.cause.borrow_mut() = Some(cause);
        SignalProtocolError::InvalidMessage(CiphertextMessageType::PreKey, message.into())
    }

    /// Passes an error of ours through libsignal.
    fn pass(&self, error: ProtocolError) -> SignalProtocolError {
        match error {
            ProtocolError::Storage(e) => self.fail(Cause::Storage(e), "storage failed"),
            e => damaged(e),
        }
    }

    pub fn identity_key_pair(&self) -> SignalResult<IdentityKeyPair> {
        let record = self
            .read(&RecordName::identity_key_pair())?
            .ok_or_else(|| damaged("no identity key"))?;
        IdentityKeyPair::try_from(record.as_slice()).map_err(damaged)
    }

    pub fn peer_identity(&self, address: &DeviceAddress) -> SignalResult<Option<IdentityKey>> {
        self.read(&RecordName::peer_identity(address))?
            .map(|record| IdentityKey::decode(&record).map_err(damaged))
            .transpose()
    }

    pub fn session(&self, address: &DeviceAddress) -> SignalResult<Option<SessionRecord>> {
        self.read(&RecordName::session(address))?
            .map(|record| SessionRecord::deserialize(&record).map_err(damaged))
            .transpose()
    }

    pub fn put_session(
        &self,
        address: &DeviceAddress,
        session: &SessionRecord,
    ) -> SignalResult<()> {
        self.put(RecordName::session(address), session.serialize()?);
        Ok(())
    }
}

/// Told apart from a bad message by `session_error`.
fn damaged(what: impl ToString) -> SignalProtocolError {
    SignalProtocolError::InvalidState("load", what.to_string())
}

fn device_address(address: &ProtocolAddress) -> SignalResult<DeviceAddress> {
    DeviceAddress::new(address.name(), address.device_id().into())
        .map_err(|e| SignalProtocolError::InvalidArgument(e.to_string()))
}

/// A handle on a [`Batch`]. libsignal wants a separate `&mut` for each of its stores,
/// so each gets its own copy.
#[derive(Clone, Copy)]
pub(super) struct Stores<'a>(pub &'a Batch<'a>);

#[async_trait(?Send)]
impl IdentityKeyStore for Stores<'_> {
    async fn get_identity_key_pair(&self) -> SignalResult<IdentityKeyPair> {
        self.0.identity_key_pair()
    }

    async fn get_local_registration_id(&self) -> SignalResult<u32> {
        let device = self.0.device().map_err(|e| self.0.pass(e))?;
        Ok(device.registration_id)
    }

    /// Only called with an identity that `is_trusted_identity` has allowed.
    async fn save_identity(
        &mut self,
        address: &ProtocolAddress,
        identity: &IdentityKey,
    ) -> SignalResult<IdentityChange> {
        let address = device_address(address)?;
        if self.0.peer_identity(&address)?.is_none() {
            self.0.put(
                RecordName::peer_identity(&address),
                identity.serialize().into_vec(),
            );
        }
        Ok(IdentityChange::NewOrUnchanged)
    }

    /// Every session goes through here before anything is encrypted or decrypted for the
    /// caller. The first key a device presents has to be on its account's signed list, and
    /// after that only the same key is accepted. To send, the key must still be listed.
    async fn is_trusted_identity(
        &self,
        address: &ProtocolAddress,
        identity: &IdentityKey,
        direction: Direction,
    ) -> SignalResult<bool> {
        let address = device_address(address)?;
        let known = self.0.peer_identity(&address)?;
        let refused = if known.is_some_and(|known| known != *identity) {
            Some(Cause::IdentityRefused(*identity))
        } else {
            let standing = self.0.standing(&address, &identity.into());
            match (standing.map_err(|e| self.0.pass(e))?, direction) {
                (Standing::Listed, _) => None,
                (Standing::Removed { since }, Direction::Receiving) => {
                    self.0.removed_since.set(Some(since));
                    None
                }
                (Standing::Removed { .. } | Standing::Unknown, _) => Some(Cause::Unverified),
            }
        };
        let trusted = refused.is_none();
        if !trusted {
            *self.0.cause.borrow_mut() = refused;
        }
        Ok(trusted)
    }

    async fn get_identity(&self, address: &ProtocolAddress) -> SignalResult<Option<IdentityKey>> {
        self.0.peer_identity(&device_address(address)?)
    }
}

#[async_trait(?Send)]
impl SessionStore for Stores<'_> {
    async fn load_session(&self, address: &ProtocolAddress) -> SignalResult<Option<SessionRecord>> {
        self.0.session(&device_address(address)?)
    }

    async fn store_session(
        &mut self,
        address: &ProtocolAddress,
        record: &SessionRecord,
    ) -> SignalResult<()> {
        self.0.put_session(&device_address(address)?, record)
    }
}

#[async_trait(?Send)]
impl PreKeyStore for Stores<'_> {
    async fn get_pre_key(&self, id: PreKeyId) -> SignalResult<PreKeyRecord> {
        let record = self.0.read(&RecordName::one_time_prekey(id.into()))?;
        PreKeyRecord::deserialize(&record.ok_or(SignalProtocolError::InvalidPreKeyId)?)
            .map_err(damaged)
    }

    async fn save_pre_key(&mut self, id: PreKeyId, record: &PreKeyRecord) -> SignalResult<()> {
        self.0
            .put(RecordName::one_time_prekey(id.into()), record.serialize()?);
        Ok(())
    }

    async fn remove_pre_key(&mut self, id: PreKeyId) -> SignalResult<()> {
        self.0.delete(RecordName::one_time_prekey(id.into()));
        Ok(())
    }
}

#[async_trait(?Send)]
impl SignedPreKeyStore for Stores<'_> {
    async fn get_signed_pre_key(&self, id: SignedPreKeyId) -> SignalResult<SignedPreKeyRecord> {
        let record = self.0.read(&RecordName::signed_prekey(id.into()))?;
        SignedPreKeyRecord::deserialize(&record.ok_or(SignalProtocolError::InvalidSignedPreKeyId)?)
            .map_err(damaged)
    }

    async fn save_signed_pre_key(
        &mut self,
        id: SignedPreKeyId,
        record: &SignedPreKeyRecord,
    ) -> SignalResult<()> {
        self.0
            .put(RecordName::signed_prekey(id.into()), record.serialize()?);
        Ok(())
    }
}

#[async_trait(?Send)]
impl KyberPreKeyStore for Stores<'_> {
    async fn get_kyber_pre_key(&self, id: KyberPreKeyId) -> SignalResult<KyberPreKeyRecord> {
        let id = id.into();
        let record = match self.0.read(&RecordName::one_time_kem_prekey(id))? {
            Some(record) => Some(record),
            None => self.0.read(&RecordName::last_resort_kem_prekey(id))?,
        };
        KyberPreKeyRecord::deserialize(&record.ok_or(SignalProtocolError::InvalidKyberPreKeyId)?)
            .map_err(damaged)
    }

    /// For a one-time prekey. libsignal itself never calls this.
    async fn save_kyber_pre_key(
        &mut self,
        id: KyberPreKeyId,
        record: &KyberPreKeyRecord,
    ) -> SignalResult<()> {
        self.0.put(
            RecordName::one_time_kem_prekey(id.into()),
            record.serialize()?,
        );
        Ok(())
    }

    async fn mark_kyber_pre_key_used(
        &mut self,
        id: KyberPreKeyId,
        signed_id: SignedPreKeyId,
        base_key: &PublicKey,
    ) -> SignalResult<()> {
        let one_time = RecordName::one_time_kem_prekey(id.into());
        if self.0.read(&one_time)?.is_some() {
            self.0.delete(one_time);
            return Ok(());
        }
        let used = RecordName::last_resort_use(id.into(), signed_id.into(), &base_key.serialize());
        if self.0.read(&used)?.is_some() {
            return Err(self.0.fail(Cause::Replay, "reused base key"));
        }
        self.0.put(used, Vec::new());
        Ok(())
    }
}
