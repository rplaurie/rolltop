//! Letters between two and three simulated devices.

mod common;

use common::*;
use rolltop_protocol::*;

#[test]
fn two_devices_write_back_and_forth() {
    let mut ada = Mac::new(ADA, 1, 1);
    let mut ben = Mac::new(BEN, 1, 1);

    let peer = ada.start_session(&mut ben).unwrap();
    assert_eq!(peer.identity_key, ben.identity.identity_key);
    assert!(peer.first_seen);

    let first = ada.encrypt(&ben, "Dear Ben").unwrap();
    assert_eq!(first.kind, EnvelopeKind::Handshake);
    ben.learn(&ada.account.list()).unwrap();
    let received = ben.decrypt_only(&first, NOW).unwrap();
    assert_eq!(**received.letter.letter, *b"Dear Ben");
    assert_eq!(received.sender.identity_key, ada.identity.identity_key);
    assert!(received.sender.first_seen);

    // Ben can answer without a bundle, and after that no handshake is sent.
    assert!(
        !SignalSessions
            .needs_bundle(&ben.storage, &ada.address, NOW)
            .unwrap()
    );
    for round in 0..20 {
        let answer = ben.encrypt(&ada, &format!("answer {round}")).unwrap();
        assert_eq!(answer.kind, EnvelopeKind::Message);
        assert_eq!(ada.decrypt(&answer).unwrap(), format!("answer {round}"));
        let letter = ada.encrypt(&ben, &format!("letter {round}")).unwrap();
        assert_eq!(letter.kind, EnvelopeKind::Message);
        let received = ben.decrypt_only(&letter, NOW).unwrap();
        assert_eq!(
            **received.letter.letter,
            *format!("letter {round}").as_bytes()
        );
        assert!(!received.sender.first_seen);
    }
}

#[test]
fn a_letter_is_encrypted_for_each_of_the_recipients_devices() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut laptop = Mac::new(BEN, 1, 1);
    let mut desktop = Mac::new(BEN, 2, 1);
    ada.start_session(&mut laptop).unwrap();
    ada.start_session(&mut desktop).unwrap();

    let to = [laptop.address.clone(), desktop.address.clone()];
    let envelopes = encrypt(&mut ada.storage, &to, b"Dear Ben", NOW).unwrap();

    assert_eq!(envelopes.len(), 2);
    assert_eq!(envelopes[0].to, laptop.address);
    assert_eq!(envelopes[1].to, desktop.address);
    assert_ne!(envelopes[0].ciphertext, envelopes[1].ciphertext);
    // One letter for both, of which each gets the key.
    assert_eq!(envelopes[0].letter_id, envelopes[1].letter_id);
    assert_eq!(laptop.decrypt(&envelopes[0]).unwrap(), "Dear Ben");
    assert_eq!(desktop.decrypt(&envelopes[1]).unwrap(), "Dear Ben");

    // Each device has its own session with Ada, so both can answer.
    for ben in [&mut laptop, &mut desktop] {
        let answer = ben.encrypt(&ada, "Dear Ada").unwrap();
        assert_eq!(ada.decrypt(&answer).unwrap(), "Dear Ada");
    }
}

#[test]
fn an_envelope_opens_only_on_the_device_it_is_for() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut laptop = Mac::new(BEN, 1, 1);
    let mut desktop = Mac::new(BEN, 2, 1);
    ada.start_session(&mut laptop).unwrap();
    let mut envelope = ada.encrypt(&laptop, "for the laptop").unwrap();

    let error = desktop.decrypt(&envelope).unwrap_err();
    assert!(matches!(error, ProtocolError::WrongRecipient(to) if to == laptop.address));

    // Nor if the server changes the address.
    envelope.to = desktop.address.clone();
    desktop.decrypt(&envelope).unwrap_err();
    assert!(desktop.inbox().is_empty());
}

#[test]
fn encrypting_saves_nothing_if_one_device_has_no_session() {
    let (mut ada, ben) = connected();
    let stranger = Mac::new(BEN, 2, 0).address;
    ada.learn(&ben.account.list()).unwrap();
    let to = [ben.address.clone(), stranger.clone()];
    let before = ada.storage.records.clone();

    let error = encrypt(&mut ada.storage, &to, b"Dear Ben", NOW).unwrap_err();

    assert!(matches!(error, ProtocolError::NoSession(to) if to == stranger));
    assert!(ada.storage.records == before);
}

#[test]
fn letters_arrive_out_of_order() {
    // The first ones, which all carry the handshake.
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 1);
    ada.start_session(&mut ben).unwrap();
    let letters = ["one", "two", "three", "four"];
    let envelopes = letters.map(|letter| ada.encrypt(&ben, letter).unwrap());
    for i in [2, 0, 3, 1] {
        assert_eq!(ben.decrypt(&envelopes[i]).unwrap(), letters[i]);
    }

    // Later ones, across a change of ratchet keys.
    let old = ada.encrypt(&ben, "written before the answer").unwrap();
    let answer = ben.encrypt(&ada, "the answer").unwrap();
    ada.decrypt(&answer).unwrap();
    let new = ada.encrypt(&ben, "written after the answer").unwrap();
    assert_eq!(ben.decrypt(&new).unwrap(), "written after the answer");
    assert_eq!(ben.decrypt(&old).unwrap(), "written before the answer");
}

#[test]
fn a_letter_that_arrives_twice_is_saved_once() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 1);
    ada.start_session(&mut ben).unwrap();
    let first = ada.encrypt(&ben, "first").unwrap();
    ben.decrypt(&first).unwrap();
    let answer = ben.encrypt(&ada, "answer").unwrap();
    ada.decrypt(&answer).unwrap();
    let second = ada.encrypt(&ben, "second").unwrap();
    ben.decrypt(&second).unwrap();

    for envelope in [&first, &second] {
        let before = ben.storage.records.clone();
        let error = ben.decrypt(envelope).unwrap_err();
        assert!(matches!(error, ProtocolError::AlreadyReceived), "{error}");
        assert!(ben.storage.records == before);
    }
    assert_eq!(ben.inbox(), ["first", "second"]);
}

#[test]
fn both_devices_start_a_session_at_the_same_time() {
    let mut ada = Mac::new(ADA, 1, 1);
    let mut ben = Mac::new(BEN, 1, 1);
    ada.start_session(&mut ben).unwrap();
    ben.start_session(&mut ada).unwrap();
    let from_ada = ada.encrypt(&ben, "from Ada").unwrap();
    let from_ben = ben.encrypt(&ada, "from Ben").unwrap();
    assert_eq!(ada.decrypt(&from_ben).unwrap(), "from Ben");
    assert_eq!(ben.decrypt(&from_ada).unwrap(), "from Ada");

    for _ in 0..5 {
        let letter = ada.encrypt(&ben, "more").unwrap();
        assert_eq!(ben.decrypt(&letter).unwrap(), "more");
        let letter = ben.encrypt(&ada, "more").unwrap();
        assert_eq!(ada.decrypt(&letter).unwrap(), "more");
    }
}

#[test]
fn one_time_prekeys_are_deleted_when_used() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 2);
    assert_eq!(ben.records("one-time-prekey/").len(), 2);
    assert_eq!(ben.records("one-time-kem-prekey/").len(), 2);

    ada.start_session(&mut ben).unwrap();
    let letter = ada.encrypt(&ben, "hello").unwrap();
    ben.decrypt(&letter).unwrap();

    assert_eq!(ben.records("one-time-prekey/").len(), 1);
    assert_eq!(ben.records("one-time-kem-prekey/").len(), 1);
}

#[test]
fn a_session_starts_after_the_one_time_prekeys_run_out() {
    let mut ben = Mac::new(BEN, 1, 1);
    let mut senders = [ADA, CAT, DAN].map(|account| Mac::new(account, 1, 0));

    for (i, sender) in senders.iter_mut().enumerate() {
        let bundle = ben.bundle();
        assert_eq!(bundle.one_time_prekey.is_some(), i == 0);
        sender.learn(&ben.account.list()).unwrap();
        SignalSessions
            .start_session(&mut sender.storage, &ben.address, &bundle, NOW)
            .unwrap();
        let letter = sender.encrypt(&ben, "hello").unwrap();
        assert_eq!(ben.decrypt(&letter).unwrap(), "hello");
        let answer = ben.encrypt(sender, "hello back").unwrap();
        assert_eq!(sender.decrypt(&answer).unwrap(), "hello back");
    }

    // More can be made, with ids that weren't used before.
    let last_id = ben.published.last_resort_kem_prekey.id;
    ben.published.one_time = SignalSessions
        .create_one_time_prekeys(&mut ben.storage, 1)
        .unwrap();
    let bundle = ben.bundle();
    assert!(bundle.one_time_prekey.as_ref().unwrap().id > last_id);
    let mut eve = Mac::new(EVE, 1, 0);
    eve.learn(&ben.account.list()).unwrap();
    SignalSessions
        .start_session(&mut eve.storage, &ben.address, &bundle, NOW)
        .unwrap();
    let letter = eve.encrypt(&ben, "hello").unwrap();
    assert_eq!(ben.decrypt(&letter).unwrap(), "hello");
}

#[test]
fn a_one_time_prekey_handed_out_twice_is_reported() {
    let mut ben = Mac::new(BEN, 1, 1);
    let bundle = ben.bundle();
    let mut ada = Mac::new(ADA, 1, 0);
    let mut cat = Mac::new(CAT, 1, 0);
    for sender in [&mut ada, &mut cat] {
        sender.learn(&ben.account.list()).unwrap();
        SignalSessions
            .start_session(&mut sender.storage, &ben.address, &bundle, NOW)
            .unwrap();
    }
    let letter = ada.encrypt(&ben, "first").unwrap();
    ben.decrypt(&letter).unwrap();

    let letter = cat.encrypt(&ben, "too late").unwrap();
    ben.learn(&cat.account.list()).unwrap();
    let before = ben.storage.records.clone();
    let error = ben.decrypt(&letter).unwrap_err();
    assert!(matches!(error, ProtocolError::PrekeyGone), "{error}");
    assert!(ben.storage.records == before);

    // A new session from a fresh bundle works.
    cat.start_session(&mut ben).unwrap();
    let letter = cat.encrypt(&ben, "again").unwrap();
    assert_eq!(ben.decrypt(&letter).unwrap(), "again");
}

/// Without one-time prekeys, nothing is deleted that would stop the replay of a
/// handshake once its session is gone.
#[test]
fn a_replayed_handshake_is_refused_after_its_session_is_gone() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 0);
    ada.start_session(&mut ben).unwrap();
    let letter = ada.encrypt(&ben, "hello").unwrap();
    ben.decrypt(&letter).unwrap();
    ben.storage
        .records
        .retain(|name, _| !name.as_str().starts_with("session/"));

    let error = ben.decrypt(&letter).unwrap_err();

    assert!(matches!(error, ProtocolError::AlreadyReceived), "{error}");
    assert_eq!(ben.inbox(), ["hello"]);
}

#[test]
fn old_prekeys_still_work_after_new_ones_are_made() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 1);
    ada.start_session(&mut ben).unwrap();
    let letter = ada.encrypt(&ben, "on its way").unwrap();

    let old = ben.published.clone();
    ben.published = SignalSessions.create_prekeys(&mut ben.storage, 1).unwrap();
    assert_ne!(old.signed_prekey, ben.published.signed_prekey);

    assert_eq!(ben.decrypt(&letter).unwrap(), "on its way");
}

/// Ben sets up his Mac again, at the same address.
fn reinstalled(ben: &Mac) -> Mac {
    Mac::new(ben.address.account(), ben.address.device(), 5)
}

fn assert_identity_changed(error: ProtocolError, device: &Mac, known: &Mac) {
    match error {
        ProtocolError::IdentityChanged(change) => {
            assert_eq!(change.device, device.address);
            assert_eq!(change.known, known.identity.identity_key);
            assert_eq!(change.presented, device.identity.identity_key);
            // The account signed it, unless it is the one the account has replaced.
            let listed = device.account.list();
            let listed = listed.identity_key(device.address.device());
            assert_eq!(change.listed, listed == Some(&change.presented));
        }
        error => panic!("expected IdentityChanged, got {error}"),
    }
}

#[test]
fn a_changed_identity_is_reported_when_sending() {
    let (mut ada, ben) = connected();
    let mut new_ben = reinstalled(&ben);
    ada.learn(&new_ben.account.list()).unwrap();
    let before = ada.storage.records.clone();

    let error = ada.encrypt(&ben, "to the old Mac").unwrap_err();
    assert_identity_changed(error, &new_ben, &ben);

    let error = ada.start_session(&mut new_ben).unwrap_err();
    assert_identity_changed(error, &new_ben, &ben);
    assert!(ada.storage.records == before);

    SignalSessions
        .accept_identity(
            &mut ada.storage,
            &new_ben.address,
            &new_ben.identity.identity_key,
        )
        .unwrap();
    // The session with the old identity is no longer used for sending.
    assert!(
        SignalSessions
            .needs_bundle(&ada.storage, &ben.address, NOW)
            .unwrap()
    );
    let error = ada.encrypt(&ben, "to the old Mac").unwrap_err();
    assert!(matches!(error, ProtocolError::NoSession(_)), "{error}");

    let peer = ada.start_session(&mut new_ben).unwrap();
    assert!(!peer.first_seen);
    let letter = ada.encrypt(&new_ben, "to the new Mac").unwrap();
    assert_eq!(new_ben.decrypt(&letter).unwrap(), "to the new Mac");
}

#[test]
fn a_changed_identity_is_reported_when_receiving() {
    let (mut ada, mut ben) = connected();
    let late = ben.encrypt(&ada, "sent before the change").unwrap();
    let mut new_ben = reinstalled(&ben);
    new_ben.start_session(&mut ada).unwrap();
    let letter = new_ben.encrypt(&ada, "it's really me").unwrap();
    ada.learn(&new_ben.account.list()).unwrap();
    let before = ada.storage.records.clone();

    let error = ada.decrypt(&letter).unwrap_err();
    assert_identity_changed(error, &new_ben, &ben);
    assert!(ada.storage.records == before);
    assert_eq!(ada.inbox(), ["hello back"]);

    // The refused letter wasn't lost.
    SignalSessions
        .accept_identity(
            &mut ada.storage,
            &new_ben.address,
            &new_ben.identity.identity_key,
        )
        .unwrap();
    assert_eq!(ada.decrypt(&letter).unwrap(), "it's really me");
    let answer = ada.encrypt(&new_ben, "welcome back").unwrap();
    assert_eq!(new_ben.decrypt(&answer).unwrap(), "welcome back");

    // The old identity is now the unexpected one.
    let error = ada.decrypt(&late).unwrap_err();
    assert_identity_changed(error, &ben, &new_ben);
}

#[test]
fn a_new_device_of_a_known_account_is_marked_as_first_seen() {
    let (mut ada, _) = connected();
    let mut second = Mac::new(BEN, 2, 1);
    assert!(ada.start_session(&mut second).unwrap().first_seen);
}

/// Fails its commits, before or after saving, as if the app had crashed there.
struct Crashing<'a> {
    storage: &'a mut MemoryStorage,
    after_saving: bool,
}

impl SessionStorage for Crashing<'_> {
    fn names(&self) -> Result<Vec<RecordName>, StorageError> {
        self.storage.names()
    }

    fn load(&self, name: &RecordName) -> Result<Option<Secret>, StorageError> {
        self.storage.load(name)
    }

    fn commit(&mut self, changes: Changes) -> Result<(), StorageError> {
        if self.after_saving {
            self.storage.commit(changes)?;
        }
        Err("crashed".into())
    }
}

#[test]
fn a_crash_while_receiving_does_not_lose_the_letter() {
    let (mut ada, mut ben) = connected();
    let mut cat = Mac::new(CAT, 1, 0);
    cat.start_session(&mut ben).unwrap();
    let in_session = ada.encrypt(&ben, "in a session").unwrap();
    let handshake = cat.encrypt(&ben, "with a handshake").unwrap();
    ben.learn(&cat.account.list()).unwrap();

    for (envelope, letter) in [
        (in_session, "in a session"),
        (handshake, "with a handshake"),
    ] {
        let before = ben.storage.records.clone();
        let mut crash = Crashing {
            storage: &mut ben.storage,
            after_saving: false,
        };
        let error = decrypt(&mut crash, &envelope, NOW).unwrap_err();
        assert!(matches!(error, ProtocolError::Storage(_)), "{error}");
        assert!(ben.storage.records == before);
        assert_eq!(ben.decrypt(&envelope).unwrap(), letter);
    }
}

#[test]
fn a_crash_after_receiving_does_not_save_the_letter_twice() {
    let (mut ada, mut ben) = connected();
    let envelope = ada.encrypt(&ben, "again?").unwrap();
    let mut crash = Crashing {
        storage: &mut ben.storage,
        after_saving: true,
    };
    decrypt(&mut crash, &envelope, NOW).unwrap_err();

    // The server sends it again, since it wasn't acknowledged.
    let error = ben.decrypt(&envelope).unwrap_err();
    assert!(matches!(error, ProtocolError::AlreadyReceived), "{error}");
    assert_eq!(ben.inbox(), ["hello", "again?"]);
}

/// Counts the commits, and which of them had the letter and the session.
struct Counting(MemoryStorage, Vec<(bool, bool)>);

impl SessionStorage for Counting {
    fn names(&self) -> Result<Vec<RecordName>, StorageError> {
        self.0.names()
    }

    fn load(&self, name: &RecordName) -> Result<Option<Secret>, StorageError> {
        self.0.load(name)
    }

    fn commit(&mut self, changes: Changes) -> Result<(), StorageError> {
        let is_session = |r: &RecordChange| r.name.as_str().starts_with("session/");
        self.1.push((
            changes.letter.is_some(),
            changes.records.iter().any(is_session),
        ));
        self.0.commit(changes)
    }
}

#[test]
fn the_letter_and_the_session_are_in_one_commit() {
    let (mut ada, ben) = connected();
    let envelope = ada.encrypt(&ben, "together").unwrap();
    let mut storage = Counting(ben.storage, Vec::new());
    decrypt(&mut storage, &envelope, NOW).unwrap();
    assert_eq!(storage.1, [(true, true)]);
}

#[test]
fn a_damaged_envelope_changes_nothing() {
    let (mut ada, mut ben) = connected();
    let mut cat = Mac::new(CAT, 1, 0);
    cat.start_session(&mut ben).unwrap();
    let envelopes = [
        ada.encrypt(&ben, "in a session").unwrap(),
        cat.encrypt(&ben, "with a handshake").unwrap(),
    ];
    ben.learn(&cat.account.list()).unwrap();

    for envelope in envelopes {
        let before = ben.storage.records.clone();
        let mut damaged = envelope.clone();
        // Not the first byte: in a handshake, libsignal doesn't authenticate the unused
        // half of the version byte, nor the registration id. Neither affects the letter.
        let last = damaged.ciphertext.len() - 1;
        for at in [last / 2, last] {
            damaged.ciphertext.clone_from(&envelope.ciphertext);
            damaged.ciphertext[at] ^= 1;
            ben.decrypt(&damaged).unwrap_err();
        }
        damaged.ciphertext.clear();
        ben.decrypt(&damaged).unwrap_err();
        assert!(ben.storage.records == before);
        ben.decrypt(&envelope).unwrap();
    }
}

#[test]
fn an_envelope_has_the_same_length_for_every_letter() {
    let (mut ada, ben) = connected();
    let lengths = [1, 5_000, 1_000_000].map(|len| {
        let envelope = ada.encrypt(&ben, &"x".repeat(len)).unwrap();
        assert!(body(&envelope).len() > len);
        envelope.ciphertext.len()
    });
    assert_eq!(lengths, [lengths[0]; 3]);
    assert!(lengths[0] < 300, "{lengths:?}");
}

#[test]
fn one_letter_goes_to_one_account() {
    let (mut ada, ben) = connected();
    let mut cat = Mac::new(CAT, 1, 1);
    ada.start_session(&mut cat).unwrap();
    let before = ada.storage.records.clone();
    for to in [vec![], vec![ben.address, cat.address]] {
        let error = encrypt(&mut ada.storage, &to, b"Dear both", NOW).unwrap_err();
        assert!(matches!(error, ProtocolError::InvalidAddress), "{error}");
    }
    assert!(ada.storage.records == before);
}

/// What a server can do with two letters of one sender: change the body, the envelope or the
/// name of one, or give those of the other.
#[test]
fn a_letter_whose_parts_do_not_belong_together_changes_nothing() {
    let (mut ada, mut ben) = connected();
    let mut cat = Mac::new(CAT, 1, 0);
    cat.start_session(&mut ben).unwrap();
    ben.learn(&cat.account.list()).unwrap();

    for sender in [&mut ada, &mut cat] {
        let one = sender.encrypt(&ben, "number one").unwrap();
        let two = sender.encrypt(&ben, "number two").unwrap();
        let (body_one, body_two) = (body(&one), body(&two));
        let before = ben.storage.records.clone();
        let inbox = ben.inbox().len();
        let mut refuse = |envelope: &Envelope, body: Option<&[u8]>| {
            let error = SignalSessions
                .decrypt(&mut ben.storage, envelope, body, NOW, LONGEST_WAIT)
                .unwrap_err();
            assert!(ben.storage.records == before);
            assert_eq!(ben.storage.letters.len(), inbox);
            error
        };

        let mut damaged = body_one.clone();
        *damaged.last_mut().unwrap() ^= 1;
        let cut = &body_one[..body_one.len() - 1];
        for body in [
            None,
            Some(&body_two[..]),
            Some(&damaged),
            Some(cut),
            Some(&[]),
        ] {
            let error = refuse(&one, body);
            assert!(matches!(error, ProtocolError::WrongBody), "{error}");
        }
        // The other letter, with or without its own body, under this one's name.
        let renamed = Envelope {
            letter_id: one.letter_id,
            ..two.clone()
        };
        for body in [&body_one, &body_two] {
            let error = refuse(&renamed, Some(body));
            assert!(matches!(error, ProtocolError::Mislabelled), "{error}");
        }

        // All of it can still be read, also in the other order.
        assert_eq!(ben.decrypt(&two).unwrap(), "number two");
        assert_eq!(ben.decrypt(&one).unwrap(), "number one");
    }
}

#[test]
fn encrypting_a_letter_again_uses_another_key() {
    let (mut ada, mut ben) = connected();
    let to = [ben.address.clone()];
    let mut again = || {
        SignalSessions
            .encrypt(&mut ada.storage, &to, &[7; 16], b"Dear Ben", NOW)
            .unwrap()
    };
    let (first, second) = (again(), again());
    assert_ne!(first.body, second.body);
    // So a key opens only the body that it was sent with.
    let mut open = |envelope: &Envelope, body: &[u8]| {
        SignalSessions.decrypt(&mut ben.storage, envelope, Some(body), NOW, LONGEST_WAIT)
    };
    let error = open(&second.envelopes[0], &first.body).unwrap_err();
    assert!(matches!(error, ProtocolError::WrongBody), "{error}");
    open(&second.envelopes[0], &second.body).unwrap();
}

#[test]
fn a_letter_for_a_lost_session_is_reported() {
    let (mut ada, ben) = connected();
    let envelope = ada.encrypt(&ben, "who?").unwrap();
    let mut new_ben = reinstalled(&ben);
    let error = new_ben.decrypt(&envelope).unwrap_err();
    assert!(matches!(error, ProtocolError::NoSession(from) if from == ada.address));
}

#[test]
fn a_session_without_an_answer_expires() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 0);
    let needs_bundle = |ada: &Mac, now| {
        SignalSessions
            .needs_bundle(&ada.storage, &address(BEN, 1), now)
            .unwrap()
    };
    let bundle = ben.bundle();
    ada.learn(&ben.account.list()).unwrap();
    assert!(needs_bundle(&ada, days(1)));
    SignalSessions
        .start_session(&mut ada.storage, &ben.address, &bundle, days(1))
        .unwrap();
    assert!(!needs_bundle(&ada, days(30)));
    assert!(needs_bundle(&ada, days(32)));
    let to = [ben.address.clone()];
    let error = encrypt(&mut ada.storage, &to, b"hello?", days(32)).unwrap_err();
    assert!(matches!(error, ProtocolError::NoSession(_)), "{error}");
}

#[test]
fn a_bundle_with_a_bad_signature_is_refused() {
    let mut ada = Mac::new(ADA, 1, 0);
    let mut ben = Mac::new(BEN, 1, 1);
    let mallory = Mac::new(MAL, 1, 0);
    ada.learn(&ben.account.list()).unwrap();
    let good = ben.bundle();
    let bad = [
        PrekeyBundle {
            signed_prekey: mallory.published.signed_prekey.clone(),
            ..good.clone()
        },
        PrekeyBundle {
            kem_prekey: mallory.published.last_resort_kem_prekey.clone(),
            ..good.clone()
        },
        PrekeyBundle {
            identity_key: IdentityKey(vec![1, 2, 3]),
            ..good
        },
    ];
    for bundle in bad {
        let error = SignalSessions
            .start_session(&mut ada.storage, &ben.address, &bundle, NOW)
            .unwrap_err();
        assert!(matches!(error, ProtocolError::InvalidBundle(_)), "{error}");
        assert!(ada.records("session/").is_empty());
        assert!(ada.records("peer-identity/").is_empty());
    }
}

#[test]
fn a_device_is_created_once() {
    let mut storage = MemoryStorage::default();
    let ada = address(ADA, 1);
    let error = SignalSessions.create_prekeys(&mut storage, 1).unwrap_err();
    assert!(matches!(error, ProtocolError::NoDevice), "{error}");
    let account = account(ADA);
    SignalSessions
        .create_device(&mut storage, &ada, &account.identity)
        .unwrap();
    let before = storage.records.clone();
    let error = SignalSessions
        .create_device(&mut storage, &ada, &account.identity)
        .unwrap_err();
    assert!(matches!(error, ProtocolError::DeviceExists), "{error}");
    assert!(storage.records == before);
}

#[test]
fn damaged_state_is_not_blamed_on_the_letter() {
    let (mut ada, mut ben) = connected();
    let envelope = ada.encrypt(&ben, "hello").unwrap();
    for (name, contents) in &mut ben.storage.records {
        if name.as_str().starts_with("session/") {
            *contents = Secret::new(vec![0xff; 8]);
        }
    }
    let error = ben.decrypt(&envelope).unwrap_err();
    assert!(matches!(error, ProtocolError::Damaged(_)), "{error}");
}

#[test]
fn device_addresses_are_checked() {
    assert!(DeviceAddress::new("", 1).is_err());
    // Not 16 bytes, not base64url, and another text for the bytes of a valid id.
    for id in [
        "ada",
        "AQEBAQEBAQEBAQEBAQEBAQE",
        "AQEBAQEBAQEBAQEBAQEB+Q",
        "AQEBAQEBAQEBAQEBAQEBAR",
        "01010101-0101-0101-0101-010101010101",
    ] {
        assert!(DeviceAddress::new(id, 1).is_err(), "{id}");
    }
    assert!(DeviceAddress::new(ADA, 0).is_err());
    assert!(DeviceAddress::new(ADA, 128).is_err());
    assert_eq!(address(ADA, 127).to_string(), format!("{ADA}.127"));

    let mut ada = Mac::new(ADA, 1, 1);
    let bundle = ada.bundle();
    let own = ada.address.clone();
    let error = SignalSessions
        .start_session(&mut ada.storage, &own, &bundle, NOW)
        .unwrap_err();
    assert!(matches!(error, ProtocolError::InvalidAddress), "{error}");
}

#[test]
fn a_letter_does_not_show_in_debug_output() {
    let letter = ReceivedLetter {
        from: address(ADA, 1),
        id: [7; 16],
        letter: b"secret".to_vec().into(),
        from_removed_device: false,
    };
    let debug = format!("{letter:?}");
    assert!(debug.contains("6 bytes"), "{debug}");
    assert!(!debug.contains("115"), "{debug}");
}

#[test]
fn a_forgotten_device_leaves_only_who_is_trusted() {
    let (mut ada, ben) = connected();
    let (address, identity) = SignalSessions.this_device(&ada.storage).unwrap().unwrap();
    assert_eq!((&address, &identity), (&ada.address, &ada.identity));
    let key = SignalSessions.account_key(&ada.storage, BEN).unwrap();
    assert_eq!(key, Some(ben.account.identity.public_key()));

    SignalSessions.forget_device(&mut ada.storage).unwrap();

    assert_eq!(SignalSessions.this_device(&ada.storage).unwrap(), None);
    let list = SignalSessions.device_list(&ada.storage, BEN).unwrap();
    assert_eq!(list, Some(ben.account.list()));
    let kept = ["account-key/", "device-list/", "peer-identity/"];
    let names = ada.records("");
    assert!(names.iter().all(|n| kept.iter().any(|k| n.starts_with(k))));
    // The device can be set up again.
    SignalSessions
        .create_device(&mut ada.storage, &ada.address, &ada.account.identity)
        .unwrap();
}

#[test]
fn old_prekeys_work_until_they_are_deleted() {
    let mut ben = Mac::new(BEN, 1, 0);
    let mut writers = [ADA, CAT].map(|account| Mac::new(account, 1, 0));
    let old = writers.each_mut().map(|writer| {
        writer.start_session(&mut ben).unwrap();
        writer.encrypt(&ben, "to an old prekey").unwrap()
    });
    let new = SignalSessions.create_prekeys(&mut ben.storage, 0).unwrap();
    ben.decrypt(&old[0]).unwrap();
    assert_eq!(ben.records("last-resort-use/").len(), 1);

    let id = new.signed_prekey.id;
    SignalSessions
        .delete_prekeys_before(&mut ben.storage, id)
        .unwrap();

    let error = ben.decrypt(&old[1]).unwrap_err();
    assert!(matches!(error, ProtocolError::PrekeyGone), "{error}");
    assert_eq!(ben.records("signed-prekey/").len(), 1);
    assert_eq!(ben.records("last-resort-kem-prekey/").len(), 1);
    assert!(ben.records("last-resort-use/").is_empty());
    ben.published = new;
    let mut dan = Mac::new(DAN, 1, 0);
    dan.start_session(&mut ben).unwrap();
    let letter = dan.encrypt(&ben, "to the new one").unwrap();
    assert_eq!(ben.decrypt(&letter).unwrap(), "to the new one");
}
