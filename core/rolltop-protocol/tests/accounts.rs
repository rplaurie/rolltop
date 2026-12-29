//! The server can't pass a letter off as another account's, or bring it to one that it wasn't
//! written to, by listing the same device key for a second account.

mod common;

use std::rc::Rc;

use common::*;
use libsignal_protocol::{PreKeySignalMessage, SignalMessage};
use rolltop_protocol::*;

/// Adds a device with somebody else's identity key to an account's list and publishes it, as a
/// server can for an account that it made.
///
/// The real signer takes only a device's own key, so this swaps the key in the device's storage.
fn list_key_of(victim: &Mac, account: &Rc<Account>, device: u8) {
    let mut forger = Mac::unlisted(account, device, 0);
    forger.learn(&account.list()).unwrap();
    let own = &forger.identity.identity_key.0;
    let mut records = forger.storage.records.iter_mut();
    let (_, pair) = records
        .find(|(name, _)| name.as_str() == "identity-key-pair")
        .unwrap();
    let at = pair.windows(own.len()).position(|w| w == own).unwrap();
    pair[at..at + own.len()].copy_from_slice(&victim.identity.identity_key.0);
    let list = SignalSessions
        .add_this_device(&forger.storage, &account.identity)
        .unwrap();
    assert_eq!(
        list.identity_key(device),
        Some(&victim.identity.identity_key)
    );
    account.publish(list);
}

fn assert_refused(reader: &mut Mac, envelope: &Envelope) {
    let before = reader.storage.records.clone();
    let error = reader.decrypt_only(envelope, NOW).unwrap_err();
    assert!(matches!(error, ProtocolError::Undecryptable(_)), "{error}");
    assert!(reader.storage.records == before && reader.inbox().is_empty());
}

#[test]
fn a_first_letter_cannot_be_passed_off_as_another_accounts() {
    let mut ada = Mac::new(ADA, 1, 5);
    let mut ben = Mac::new(BEN, 1, 5);
    ada.start_session(&mut ben).unwrap();
    // All letters before the first answer carry the handshake.
    let genuine = ["one", "two"].map(|letter| ada.encrypt(&ben, letter).unwrap());

    let _servers_own = Mac::new(MAL, 1, 5);
    list_key_of(&ada, &account(MAL), 2);
    ben.learn(&account(MAL).list()).unwrap();
    for envelope in &genuine {
        assert_eq!(envelope.kind, EnvelopeKind::Handshake);
        let relabelled = Envelope {
            from: address(MAL, 2),
            ..envelope.clone()
        };
        assert_refused(&mut ben, &relabelled);
    }

    // It did no harm: with the right sender, both can still be read.
    assert_eq!(ben.decrypt(&genuine[0]).unwrap(), "one");
    assert_eq!(ben.decrypt(&genuine[1]).unwrap(), "two");
}

#[test]
fn a_first_letter_cannot_be_brought_to_another_account() {
    let mut ada = Mac::new(ADA, 1, 5);
    let mut ben = Mac::new(BEN, 1, 5);
    let _servers_own = Mac::new(MAL, 1, 5);
    // Ada writes to an account that has Ben's Mac on its list, with Ben's prekeys.
    list_key_of(&ben, &account(MAL), 2);
    ada.learn(&account(MAL).list()).unwrap();
    let to = address(MAL, 2);
    SignalSessions
        .start_session(&mut ada.storage, &to, &ben.bundle(), NOW)
        .unwrap();
    let mut envelopes = encrypt(&mut ada.storage, &[to], b"not for Ben", NOW).unwrap();

    envelopes[0].to = ben.address.clone();
    ben.learn(&ada.account.list()).unwrap();
    assert_refused(&mut ben, &envelopes[0]);
}

/// In a session, libsignal binds no accounts, so only the ones in the envelope stand in the way
/// if a made-up device ever gets the session of the real one.
#[test]
fn a_later_letter_cannot_be_passed_off_as_another_accounts() {
    let (mut ada, mut ben) = connected();
    let _servers_own = Mac::new(MAL, 1, 5);
    list_key_of(&ada, &account(MAL), 2);
    ben.learn(&account(MAL).list()).unwrap();
    let session = |device, account| RecordName::from_stored(format!("session/{device}/{account}"));
    let real = ben.storage.records[&session(1, ADA)].clone();
    ben.storage.records.insert(session(2, MAL), real);

    let letter = ada.encrypt(&ben, "from Ada").unwrap();
    assert_eq!(letter.kind, EnvelopeKind::Message);
    let relabelled = Envelope {
        from: address(MAL, 2),
        ..letter.clone()
    };
    let before = ben.storage.records.clone();
    let error = ben.decrypt_only(&relabelled, NOW).unwrap_err();
    assert!(matches!(error, ProtocolError::Mislabelled), "{error}");
    assert!(ben.storage.records == before);
    assert_eq!(ben.decrypt(&letter).unwrap(), "from Ada");
}

/// Whether a message has libsignal's `addresses`, field 6 of `SignalMessage` in its `wire.proto`.
fn has_addresses(message: &SignalMessage) -> bool {
    fn number(rest: &mut &[u8]) -> usize {
        let mut value = 0;
        for shift in (0..).step_by(7) {
            let (byte, after) = rest.split_first().unwrap();
            *rest = after;
            value |= usize::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                break;
            }
        }
        value
    }
    // Without the version in front and the MAC at the end.
    let serialized = message.serialized();
    let mut rest = &serialized[1..serialized.len() - 8];
    while !rest.is_empty() {
        let key = number(&mut rest);
        if key >> 3 == 6 {
            return true;
        }
        let value = number(&mut rest);
        if key & 7 == 2 {
            rest = &rest[value..];
        }
    }
    false
}

/// What the crate documentation says of libsignal. If this fails after an update, look again at
/// what the caller has to check.
#[test]
fn only_handshakes_say_which_accounts_they_are_between() {
    let mut ada = Mac::new(ADA, 1, 5);
    let mut ben = Mac::new(BEN, 1, 5);
    ada.start_session(&mut ben).unwrap();
    for letter in ["one", "two"] {
        let envelope = ada.encrypt(&ben, letter).unwrap();
        let handshake = PreKeySignalMessage::try_from(&*envelope.ciphertext).unwrap();
        assert!(has_addresses(handshake.message()));
        ben.decrypt(&envelope).unwrap();
    }
    let answer = ben.encrypt(&ada, "answer").unwrap();
    ada.decrypt(&answer).unwrap();
    let later = ada.encrypt(&ben, "later").unwrap();
    for envelope in [answer, later] {
        assert_eq!(envelope.kind, EnvelopeKind::Message);
        let message = SignalMessage::try_from(&*envelope.ciphertext).unwrap();
        assert!(!has_addresses(&message));
    }
}
