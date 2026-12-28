//! Proof that the post-quantum parts are in use: these tests look inside the envelopes
//! with libsignal's own types, and take the post-quantum keys away.

mod common;

use common::*;
use libsignal_protocol::{
    GenericSignedPreKey, KyberPreKeyId, KyberPreKeyRecord, PreKeySignalMessage, SessionRecord,
    SignalMessage, kem,
};
use rolltop_protocol::*;

/// A Kyber-1024 public key or ciphertext, with libsignal's byte for the type.
const KYBER_1024_LEN: usize = 1568 + 1;

/// The version libsignal gives to sessions that start with PQXDH. Version 3 was X3DH,
/// which isn't post-quantum.
const PQXDH_VERSION: u8 = 4;

#[test]
fn the_handshake_carries_a_kyber_ciphertext() {
    let mut ada = Mac::new("ada", 1, 0);
    // The first bundle has one-time prekeys, the second the last-resort one.
    let mut ben = Mac::new("ben", 1, 1);
    for _ in 0..2 {
        let bundle = ben.bundle();
        ada.learn(&ben.account.list()).unwrap();
        assert_eq!(bundle.kem_prekey.public_key.len(), KYBER_1024_LEN);
        SignalSessions
            .start_session(&mut ada.storage, &ben.address, &bundle, NOW)
            .unwrap();
        let envelope = ada.encrypt(&ben, "hello").unwrap();
        assert_eq!(envelope.kind, EnvelopeKind::Handshake);
        let message = PreKeySignalMessage::try_from(envelope.ciphertext.as_slice()).unwrap();
        assert_eq!(message.message_version(), PQXDH_VERSION);
        assert_eq!(
            message.kyber_pre_key_id(),
            Some(KyberPreKeyId::from(bundle.kem_prekey.id))
        );
        assert_eq!(message.kyber_ciphertext().unwrap().len(), KYBER_1024_LEN);
        ben.decrypt(&envelope).unwrap();
    }
}

/// The session key depends on the Kyber secret: with every X25519 key intact and only
/// the Kyber key replaced, the letter can't be read.
#[test]
fn a_letter_cannot_be_read_without_the_kyber_key() {
    let mut ada = Mac::new("ada", 1, 0);
    let mut ben = Mac::new("ben", 1, 1);
    let bundle = ben.bundle();
    ada.learn(&ben.account.list()).unwrap();
    SignalSessions
        .start_session(&mut ada.storage, &ben.address, &bundle, NOW)
        .unwrap();
    let envelope = ada.encrypt(&ben, "hello").unwrap();

    let id = bundle.kem_prekey.id;
    let name = format!("one-time-kem-prekey/{id}");
    let (_, record) = ben
        .storage
        .records
        .iter_mut()
        .find(|(record, _)| record.as_str() == name)
        .unwrap();
    let real_key = record.clone();
    let any_ec_key = libsignal_protocol::KeyPair::generate(&mut rand::rng());
    let other_key =
        KyberPreKeyRecord::generate(kem::KeyType::Kyber1024, id.into(), &any_ec_key.private_key)
            .unwrap();
    *record = Secret::new(other_key.serialize().unwrap());

    let error = ben.decrypt(&envelope).unwrap_err();
    assert!(matches!(error, ProtocolError::Undecryptable(_)), "{error}");

    // With the real key back, the same envelope opens.
    for (record, contents) in &mut ben.storage.records {
        if record.as_str() == name {
            *contents = real_key.clone();
        }
    }
    assert_eq!(ben.decrypt(&envelope).unwrap(), "hello");
}

/// A server that strips the Kyber part can't get a session without it.
#[test]
fn a_handshake_without_kyber_is_refused() {
    let mut ada = Mac::new("ada", 1, 0);
    let mut ben = Mac::new("ben", 1, 1);
    ada.start_session(&mut ben).unwrap();
    let mut envelope = ada.encrypt(&ben, "hello").unwrap();
    let message = PreKeySignalMessage::try_from(envelope.ciphertext.as_slice()).unwrap();
    let old_version = 3;
    let without_kyber = PreKeySignalMessage::new(
        old_version,
        message.registration_id(),
        message.pre_key_id(),
        message.signed_pre_key_id(),
        None,
        *message.base_key(),
        *message.identity_key(),
        message.message().clone(),
    )
    .unwrap();
    envelope.ciphertext = without_kyber.serialized().to_vec();

    ben.decrypt(&envelope).unwrap_err();
    assert!(ben.inbox().is_empty());
}

/// Every message after the handshake carries a part of the SPQR ratchet's exchange,
/// and both sides keep its state.
#[test]
fn messages_carry_the_post_quantum_ratchet() {
    let (mut ada, mut ben) = connected();
    for _ in 0..3 {
        let envelope = ada.encrypt(&ben, "hello").unwrap();
        assert_eq!(envelope.kind, EnvelopeKind::Message);
        let message = SignalMessage::try_from(envelope.ciphertext.as_slice()).unwrap();
        assert_eq!(message.message_version(), PQXDH_VERSION);
        assert!(!message.pq_ratchet().is_empty());
        ben.decrypt(&envelope).unwrap();
        let answer = ben.encrypt(&ada, "hello back").unwrap();
        ada.decrypt(&answer).unwrap();
    }
    for mac in [&ada, &ben] {
        let mut records = mac.storage.records.iter();
        let (_, session) = records
            .find(|(name, _)| name.as_str().starts_with("session/"))
            .unwrap();
        let session = SessionRecord::deserialize(session).unwrap();
        assert!(!session.current_pq_state().unwrap().is_empty());
    }
}
