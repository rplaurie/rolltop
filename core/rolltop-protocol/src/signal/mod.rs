//! [`LetterSessions`] with Signal's libsignal.

mod batch;
mod signing;
mod trust;

use std::pin::pin;
use std::task::{Context, Poll, Waker};
use std::time::{Duration, SystemTime};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use libsignal_protocol::{
    Aci, CiphertextMessage, CiphertextMessageType, DeviceId, GenericSignedPreKey, IdentityKeyPair,
    KeyPair, KyberPreKeyId, KyberPreKeyRecord, PreKeyBundle, PreKeyId, PreKeyRecord,
    PreKeySignalMessage, ProtocolAddress, PublicKey, SessionUsabilityRequirements, SignalMessage,
    SignalProtocolError, SignedPreKeyId, SignedPreKeyRecord, Timestamp, initiate_session, kem,
    message_decrypt, message_encrypt,
};
use rand::rngs::OsRng;
use rand::{CryptoRng, Rng, TryRngCore};
use zeroize::Zeroizing;

pub(crate) use self::signing::{SigningKey, verify};

use self::batch::{Batch, Cause, Device, Stores};
use self::trust::Standing;
use crate::key::Sealed;
use crate::{
    AccountIdentity, AccountKey, AccountKeyChange, Changes, DeviceAddress, DeviceIdentity,
    DeviceListUpdate, DevicePrekeys, EncryptedLetter, Envelope, EnvelopeKind, IdentityChange,
    IdentityKey, LetterSessions, ListedDevice, OneTimePrekeys, Peer, Prekey, PrekeyBundle,
    ProtocolError, Received, ReceivedLetter, RecordChange, RecordName, Result, SessionStorage,
    SignedDeviceList, SignedPrekey, account_bytes, key,
};

/// libsignal's default KEM for the handshake. See the crate documentation.
const HANDSHAKE_KEM: kem::KeyType = kem::KeyType::Kyber1024;

/// Letter sessions using `libsignal-protocol`.
#[derive(Debug, Clone, Copy, Default)]
pub struct SignalSessions;

impl LetterSessions for SignalSessions {
    fn create_device(
        &self,
        storage: &mut dyn SessionStorage,
        address: &DeviceAddress,
        account: &AccountIdentity,
    ) -> Result<DeviceIdentity> {
        let batch = Batch::new(storage);
        match batch.device() {
            Err(ProtocolError::NoDevice) => {}
            Ok(_) => return Err(ProtocolError::DeviceExists),
            Err(e) => return Err(e),
        }
        let mut rng = rng();
        let key_pair = IdentityKeyPair::generate(&mut rng);
        let device = Device {
            account: address.account().into(),
            device: address.device(),
            // Signal's range: 14 bits, not zero.
            registration_id: rng.random_range(1..0x4000),
            next_prekey_id: 1,
        };
        batch.put_device(&device);
        batch.put(
            RecordName::identity_key_pair(),
            key_pair.serialize().into_vec(),
        );
        batch.put_account_key(address.account(), &account.public_key());
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)?;
        Ok(DeviceIdentity {
            identity_key: key_pair.identity_key().into(),
            registration_id: device.registration_id,
        })
    }

    fn this_device(
        &self,
        storage: &dyn SessionStorage,
    ) -> Result<Option<(DeviceAddress, DeviceIdentity)>> {
        let batch = Batch::new(storage);
        let device = match batch.device() {
            Err(ProtocolError::NoDevice) => return Ok(None),
            device => device?,
        };
        let key_pair = batch
            .identity_key_pair()
            .map_err(|e| state_error(&batch, e))?;
        let identity = DeviceIdentity {
            identity_key: key_pair.identity_key().into(),
            registration_id: device.registration_id,
        };
        Ok(Some((own_address(&device)?, identity)))
    }

    fn forget_device(&self, storage: &mut dyn SessionStorage) -> Result<()> {
        delete_records(storage, RecordName::is_of_this_device)
    }

    fn device_list(
        &self,
        storage: &dyn SessionStorage,
        account: &str,
    ) -> Result<Option<SignedDeviceList>> {
        Batch::new(storage).device_list(account)
    }

    fn account_key(
        &self,
        storage: &dyn SessionStorage,
        account: &str,
    ) -> Result<Option<AccountKey>> {
        Batch::new(storage).account_key(account)
    }

    fn create_prekeys(
        &self,
        storage: &mut dyn SessionStorage,
        one_time: u16,
    ) -> Result<DevicePrekeys> {
        let batch = Batch::new(storage);
        let mut device = batch.device()?;
        let result = (|| {
            let signing_key = batch.identity_key_pair()?;

            let id = take_prekey_id(&mut device);
            let mut rng = rng();
            let key_pair = KeyPair::generate(&mut rng);
            let public_key = key_pair.public_key.serialize();
            let signature = signing_key
                .private_key()
                .calculate_signature(&public_key, &mut rng)?;
            let record = SignedPreKeyRecord::new(
                SignedPreKeyId::from(id),
                Timestamp::try_from(SystemTime::now()).unwrap_or(Timestamp::from_epoch_millis(0)),
                &key_pair,
                &signature,
            );
            batch.put(RecordName::signed_prekey(id), record.serialize()?);
            let signed_prekey = SignedPrekey {
                id,
                public_key: public_key.into(),
                signature: signature.into(),
            };

            let id = take_prekey_id(&mut device);
            let (record, last_resort_kem_prekey) = new_kem_prekey(id, &signing_key)?;
            batch.put(RecordName::last_resort_kem_prekey(id), record);

            Ok(DevicePrekeys {
                signed_prekey,
                last_resort_kem_prekey,
                one_time: new_one_time_prekeys(&batch, &mut device, &signing_key, one_time)?,
            })
        })();
        let prekeys = result.map_err(|e| state_error(&batch, e))?;
        batch.put_device(&device);
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)?;
        Ok(prekeys)
    }

    fn delete_prekeys_before(&self, storage: &mut dyn SessionStorage, id: u32) -> Result<()> {
        // Every kind takes its ids from the same counter, so lower means older.
        delete_records(storage, |name| {
            name.reusable_prekey_id().is_some_and(|old| old < id)
        })
    }

    fn create_one_time_prekeys(
        &self,
        storage: &mut dyn SessionStorage,
        count: u16,
    ) -> Result<OneTimePrekeys> {
        let batch = Batch::new(storage);
        let mut device = batch.device()?;
        let prekeys = batch
            .identity_key_pair()
            .and_then(|signing_key| new_one_time_prekeys(&batch, &mut device, &signing_key, count))
            .map_err(|e| state_error(&batch, e))?;
        batch.put_device(&device);
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)?;
        Ok(prekeys)
    }

    fn add_this_device(
        &self,
        storage: &dyn SessionStorage,
        account: &AccountIdentity,
    ) -> Result<SignedDeviceList> {
        let batch = Batch::new(storage);
        let device = batch.device()?;
        let list = own_device_list(&batch, &device, account)?;
        let key_pair = batch
            .identity_key_pair()
            .map_err(|e| state_error(&batch, e))?;
        let this = ListedDevice {
            device: device.device,
            identity_key: key_pair.identity_key().into(),
        };
        let mut devices = Vec::new();
        let mut version = 0;
        if let Some(list) = list {
            match list.identity_key(this.device) {
                Some(key) if *key == this.identity_key => return Ok(list),
                Some(_) => return Err(ProtocolError::DeviceNumberTaken),
                None => {}
            }
            devices = list.devices().to_vec();
            version = list.version();
        }
        devices.push(this);
        SignedDeviceList::sign(account, &device.account, version.saturating_add(1), devices)
    }

    fn remove_device(
        &self,
        storage: &dyn SessionStorage,
        account: &AccountIdentity,
        device: u8,
    ) -> Result<SignedDeviceList> {
        let batch = Batch::new(storage);
        let own = batch.device()?;
        let removed = DeviceAddress::new(own.account.as_str(), device)?;
        let list = own_device_list(&batch, &own, account)?
            .filter(|list| list.identity_key(device).is_some())
            .ok_or(ProtocolError::UnverifiedDevice(removed))?;
        let mut devices = list.devices().to_vec();
        devices.retain(|d| d.device != device);
        SignedDeviceList::sign(
            account,
            &own.account,
            list.version().saturating_add(1),
            devices,
        )
    }

    fn update_devices(
        &self,
        storage: &mut dyn SessionStorage,
        account: &str,
        list: &SignedDeviceList,
        now: SystemTime,
    ) -> Result<DeviceListUpdate> {
        let batch = Batch::new(storage);
        batch.device()?;
        let update = batch.update_devices(account, list, now)?;
        let changes = batch.into_changes(None);
        if !changes.records.is_empty() {
            storage.commit(changes).map_err(ProtocolError::Storage)?;
        }
        Ok(update)
    }

    fn accept_account_key(
        &self,
        storage: &mut dyn SessionStorage,
        account: &str,
        key: &AccountKey,
    ) -> Result<()> {
        let batch = Batch::new(storage);
        // Checks the id, and that it isn't this device's own account.
        let account = DeviceAddress::new(account, 1)?.account;
        if batch.device()?.account == account {
            return Err(ProtocolError::InvalidAddress);
        }
        batch.put_account_key(&account, key);
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)
    }

    fn needs_bundle(
        &self,
        storage: &dyn SessionStorage,
        to: &DeviceAddress,
        now: SystemTime,
    ) -> Result<bool> {
        let batch = Batch::new(storage);
        let usable = batch
            .session(to)
            .and_then(|session| match session {
                Some(session) => {
                    session.has_usable_sender_chain(now, SessionUsabilityRequirements::all())
                }
                None => Ok(false),
            })
            .map_err(|e| state_error(&batch, e))?;
        Ok(!usable)
    }

    fn start_session(
        &self,
        storage: &mut dyn SessionStorage,
        to: &DeviceAddress,
        bundle: &PrekeyBundle,
        now: SystemTime,
    ) -> Result<Peer> {
        let batch = Batch::new(storage);
        let own = own_address(&batch.device()?)?;
        if own == *to {
            return Err(ProtocolError::InvalidAddress);
        }
        require_listed(&batch, to)?;
        let first_seen = is_first_seen(&batch, to)?;
        let signal_bundle =
            signal_bundle(to, bundle).map_err(|e| ProtocolError::InvalidBundle(e.to_string()))?;
        ready(initiate_session(
            &signal_address(to)?,
            &signal_address(&own)?,
            &mut Stores(&batch),
            &mut Stores(&batch),
            &signal_bundle,
            now,
            &mut rng(),
        ))
        .map_err(|e| match e {
            SignalProtocolError::SignatureValidationFailed
            | SignalProtocolError::InvalidKeyAgreement
            | SignalProtocolError::BadKEMPublicKey(_) => {
                ProtocolError::InvalidBundle(e.to_string())
            }
            e => session_error(&batch, to, e, ProtocolError::Damaged),
        })?;
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)?;
        Ok(Peer {
            identity_key: bundle.identity_key.clone(),
            first_seen,
        })
    }

    fn encrypt(
        &self,
        storage: &mut dyn SessionStorage,
        to: &[DeviceAddress],
        id: &[u8; 16],
        letter: &[u8],
        now: SystemTime,
    ) -> Result<EncryptedLetter> {
        let batch = Batch::new(storage);
        let own = own_address(&batch.device()?)?;
        let first = to.first().ok_or(ProtocolError::InvalidAddress)?;
        if to.iter().any(|to| to.account() != first.account()) {
            return Err(ProtocolError::InvalidAddress);
        }
        let sealed = Sealed::new(id, &own, first, letter)?;
        let mut envelopes = Vec::with_capacity(to.len());
        for to in to {
            require_listed(&batch, to)?;
            let message = ready(message_encrypt(
                &sealed.key_for(&own, to)?,
                &signal_address(to)?,
                &signal_address(&own)?,
                &mut Stores(&batch),
                &mut Stores(&batch),
                now,
                &mut rng(),
            ))
            .map_err(|e| session_error(&batch, to, e, ProtocolError::Damaged))?;
            envelopes.push(Envelope {
                from: own.clone(),
                to: to.clone(),
                letter_id: *id,
                kind: match message.message_type() {
                    CiphertextMessageType::PreKey => EnvelopeKind::Handshake,
                    _ => EnvelopeKind::Message,
                },
                ciphertext: message.serialize().to_vec(),
            });
        }
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)?;
        Ok(EncryptedLetter {
            body: sealed.body,
            envelopes,
        })
    }

    fn decrypt(
        &self,
        storage: &mut dyn SessionStorage,
        envelope: &Envelope,
        body: Option<&[u8]>,
        now: SystemTime,
        longest_wait: Duration,
    ) -> Result<Received> {
        let batch = Batch::new(storage);
        let own = own_address(&batch.device()?)?;
        let from = &envelope.from;
        if envelope.to != own {
            return Err(ProtocolError::WrongRecipient(envelope.to.clone()));
        }
        let bytes = envelope.ciphertext.as_slice();
        let message = match envelope.kind {
            EnvelopeKind::Handshake => {
                PreKeySignalMessage::try_from(bytes).map(CiphertextMessage::PreKeySignalMessage)
            }
            EnvelopeKind::Message => {
                SignalMessage::try_from(bytes).map(CiphertextMessage::SignalMessage)
            }
        }
        .map_err(|e| ProtocolError::Undecryptable(e.to_string()))?;

        let first_seen = is_first_seen(&batch, from)?;
        let plaintext = ready(message_decrypt(
            &message,
            &signal_address(from)?,
            &signal_address(&own)?,
            &mut Stores(&batch),
            &mut Stores(&batch),
            &mut Stores(&batch),
            &Stores(&batch),
            &mut Stores(&batch),
            &mut rng(),
        ))
        .map_err(|e| session_error(&batch, from, e, ProtocolError::Undecryptable))?;
        let plaintext = Zeroizing::new(plaintext);

        let removed_since = batch.removed_since.get();
        if removed_since
            .is_some_and(|since| trust::seconds(now).saturating_sub(since) > longest_wait.as_secs())
        {
            return Err(ProtocolError::RemovedDevice(from.clone()));
        }
        let identity_key = batch
            .peer_identity(from)
            .map_err(|e| state_error(&batch, e))?
            .ok_or_else(|| ProtocolError::Damaged("the sender's identity is missing".into()))?;
        let letter = ReceivedLetter {
            from: from.clone(),
            id: envelope.letter_id,
            letter: key::open(&plaintext, envelope, body)?,
            from_removed_device: removed_since.is_some(),
        };
        let changes = batch.into_changes(Some(letter.clone()));
        storage.commit(changes).map_err(ProtocolError::Storage)?;
        Ok(Received {
            letter,
            sender: Peer {
                identity_key: (&identity_key).into(),
                first_seen,
            },
        })
    }

    fn accept_identity(
        &self,
        storage: &mut dyn SessionStorage,
        device: &DeviceAddress,
        identity_key: &IdentityKey,
    ) -> Result<()> {
        let batch = Batch::new(storage);
        let new = libsignal_protocol::IdentityKey::decode(&identity_key.0)
            .map_err(|e| ProtocolError::InvalidBundle(e.to_string()))?;
        let known = batch
            .peer_identity(device)
            .map_err(|e| state_error(&batch, e))?;
        if known == Some(new) {
            return Ok(());
        }
        if !matches!(batch.standing(device, identity_key)?, Standing::Listed) {
            return Err(ProtocolError::UnverifiedDevice(device.clone()));
        }
        batch.put(
            RecordName::peer_identity(device),
            new.serialize().into_vec(),
        );
        // Without this, the next letter would still go to the old identity.
        (|| {
            if let Some(mut session) = batch.session(device)? {
                session.archive_current_state()?;
                batch.put_session(device, &session)?;
            }
            Ok(())
        })()
        .map_err(|e| state_error(&batch, e))?;
        let changes = batch.into_changes(None);
        storage.commit(changes).map_err(ProtocolError::Storage)
    }
}

impl From<&libsignal_protocol::IdentityKey> for IdentityKey {
    fn from(key: &libsignal_protocol::IdentityKey) -> Self {
        Self(key.serialize().into_vec())
    }
}

fn delete_records(
    storage: &mut dyn SessionStorage,
    is_unwanted: impl Fn(&RecordName) -> bool,
) -> Result<()> {
    let mut names = storage.names().map_err(ProtocolError::Storage)?;
    names.retain(is_unwanted);
    if names.is_empty() {
        return Ok(());
    }
    let records = names.into_iter().map(|name| RecordChange {
        name,
        contents: None,
    });
    let changes = Changes {
        records: records.collect(),
        letter: None,
    };
    storage.commit(changes).map_err(ProtocolError::Storage)
}

/// The operating system's random number generator.
fn rng() -> impl Rng + CryptoRng {
    OsRng.unwrap_err()
}

/// The result of a libsignal call. They are async only for the sake of storage that
/// has to wait, and [`Stores`] never does.
fn ready<T>(call: impl Future<Output = T>) -> T {
    match pin!(call).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(result) => result,
        Poll::Pending => unreachable!("libsignal waited, but the storage never does"),
    }
}

/// This account's newest device list, for its next version to start from.
fn own_device_list(
    batch: &Batch,
    device: &Device,
    account: &AccountIdentity,
) -> Result<Option<SignedDeviceList>> {
    let known = batch
        .account_key(&device.account)?
        .ok_or_else(|| ProtocolError::Damaged("the account key is missing".into()))?;
    let presented = account.public_key();
    if known != presented {
        return Err(ProtocolError::AccountKeyChanged(Box::new(
            AccountKeyChange {
                account: device.account.clone(),
                known,
                presented,
            },
        )));
    }
    batch.device_list(&device.account)
}

/// Refuses to write to a device that isn't on its account's list. If the list has a new
/// identity key for a device already written to, the user has to accept that first.
///
/// [`Stores`] then holds the session to the key found here.
fn require_listed(batch: &Batch, to: &DeviceAddress) -> Result<()> {
    let listed = batch
        .listed_key(to)?
        .ok_or_else(|| ProtocolError::UnverifiedDevice(to.clone()))?;
    let known = batch.peer_identity(to).map_err(|e| state_error(batch, e))?;
    match known.map(|known| IdentityKey::from(&known)) {
        Some(known) if known != listed => {
            Err(ProtocolError::IdentityChanged(Box::new(IdentityChange {
                device: to.clone(),
                known,
                presented: listed,
                listed: true,
            })))
        }
        _ => Ok(()),
    }
}

fn own_address(device: &Device) -> Result<DeviceAddress> {
    DeviceAddress::new(device.account.as_str(), device.device)
}

/// The address for libsignal, with the account id as a UUID. With any other name, libsignal
/// leaves the addresses out of its messages without a word.
fn signal_address(address: &DeviceAddress) -> Result<ProtocolAddress> {
    let device = DeviceId::new(address.device()).map_err(|_| ProtocolError::InvalidAddress)?;
    let account = account_bytes(address.account()).ok_or(ProtocolError::InvalidAddress)?;
    let name = Aci::from_uuid_bytes(account).service_id_string();
    Ok(ProtocolAddress::new(name, device))
}

/// The opposite of [`signal_address`].
fn device_address(address: &ProtocolAddress) -> Result<DeviceAddress> {
    let account = Aci::parse_from_service_id_string(address.name());
    let account = account.ok_or(ProtocolError::InvalidAddress)?;
    // For this kind of id, the 16 bytes of the UUID.
    let account = URL_SAFE_NO_PAD.encode(account.service_id_binary());
    DeviceAddress::new(account, address.device_id().into())
}

fn is_first_seen(batch: &Batch, address: &DeviceAddress) -> Result<bool> {
    let known = batch.peer_identity(address);
    Ok(known.map_err(|e| state_error(batch, e))?.is_none())
}

fn take_prekey_id(device: &mut Device) -> u32 {
    let id = device.next_prekey_id;
    device.next_prekey_id += 1;
    id
}

fn new_one_time_prekeys(
    batch: &Batch,
    device: &mut Device,
    signing_key: &IdentityKeyPair,
    count: u16,
) -> Result<OneTimePrekeys, SignalProtocolError> {
    let mut one_time = OneTimePrekeys {
        prekeys: Vec::with_capacity(count.into()),
        kem_prekeys: Vec::with_capacity(count.into()),
    };
    for _ in 0..count {
        let id = take_prekey_id(device);
        let key_pair = KeyPair::generate(&mut rng());
        let record = PreKeyRecord::new(PreKeyId::from(id), &key_pair);
        batch.put(RecordName::one_time_prekey(id), record.serialize()?);
        one_time.prekeys.push(Prekey {
            id,
            public_key: key_pair.public_key.serialize().into(),
        });

        let id = take_prekey_id(device);
        let (record, prekey) = new_kem_prekey(id, signing_key)?;
        batch.put(RecordName::one_time_kem_prekey(id), record);
        one_time.kem_prekeys.push(prekey);
    }
    Ok(one_time)
}

/// A new KEM prekey: the private record to save, and the public part.
fn new_kem_prekey(
    id: u32,
    signing_key: &IdentityKeyPair,
) -> Result<(Vec<u8>, SignedPrekey), SignalProtocolError> {
    let record = KyberPreKeyRecord::generate(
        HANDSHAKE_KEM,
        KyberPreKeyId::from(id),
        signing_key.private_key(),
    )?;
    let prekey = SignedPrekey {
        id,
        public_key: record.public_key()?.serialize().into(),
        signature: record.signature()?,
    };
    Ok((record.serialize()?, prekey))
}

fn signal_bundle(
    to: &DeviceAddress,
    bundle: &PrekeyBundle,
) -> Result<PreKeyBundle, SignalProtocolError> {
    let device = DeviceId::new(to.device())
        .map_err(|e| SignalProtocolError::InvalidArgument(e.to_string()))?;
    let one_time_prekey = match &bundle.one_time_prekey {
        Some(prekey) => Some((
            PreKeyId::from(prekey.id),
            PublicKey::deserialize(&prekey.public_key)?,
        )),
        None => None,
    };
    PreKeyBundle::new(
        bundle.registration_id,
        device,
        one_time_prekey,
        SignedPreKeyId::from(bundle.signed_prekey.id),
        PublicKey::deserialize(&bundle.signed_prekey.public_key)?,
        bundle.signed_prekey.signature.clone(),
        KyberPreKeyId::from(bundle.kem_prekey.id),
        kem::PublicKey::deserialize(&bundle.kem_prekey.public_key)?,
        bundle.kem_prekey.signature.clone(),
        libsignal_protocol::IdentityKey::decode(&bundle.identity_key.0)?,
    )
}

/// The error for a failure that involves only this device's own state.
fn state_error(batch: &Batch, error: SignalProtocolError) -> ProtocolError {
    match batch.take_cause() {
        Some(Cause::Storage(e)) => ProtocolError::Storage(e),
        _ => ProtocolError::Damaged(error.to_string()),
    }
}

/// The error for a failure in a session with `peer`. `other` makes the error for
/// causes that don't have one of their own.
fn session_error(
    batch: &Batch,
    peer: &DeviceAddress,
    error: SignalProtocolError,
    other: fn(String) -> ProtocolError,
) -> ProtocolError {
    match batch.take_cause() {
        Some(Cause::Storage(e)) => return ProtocolError::Storage(e),
        Some(Cause::Replay) => return ProtocolError::AlreadyReceived,
        Some(Cause::Unverified) => return ProtocolError::UnverifiedDevice(peer.clone()),
        Some(Cause::IdentityRefused(presented)) => {
            let presented = IdentityKey::from(&presented);
            let standing = match batch.standing(peer, &presented) {
                Ok(standing) => standing,
                Err(e) => return e,
            };
            return match batch.peer_identity(peer) {
                Ok(Some(known)) => ProtocolError::IdentityChanged(Box::new(IdentityChange {
                    device: peer.clone(),
                    known: (&known).into(),
                    presented,
                    listed: matches!(standing, Standing::Listed),
                })),
                Ok(None) => ProtocolError::Damaged("the known identity is missing".into()),
                Err(e) => state_error(batch, e),
            };
        }
        None => {}
    }
    match error {
        SignalProtocolError::DuplicatedMessage(..) => ProtocolError::AlreadyReceived,
        SignalProtocolError::SessionNotFound(_) => ProtocolError::NoSession(peer.clone()),
        SignalProtocolError::InvalidPreKeyId
        | SignalProtocolError::InvalidSignedPreKeyId
        | SignalProtocolError::InvalidKyberPreKeyId => ProtocolError::PrekeyGone,
        SignalProtocolError::InvalidState(..) | SignalProtocolError::InvalidSessionStructure(_) => {
            ProtocolError::Damaged(error.to_string())
        }
        e => other(e.to_string()),
    }
}
