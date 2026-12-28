//! A server that lies about which devices an account has.

mod common;

use common::*;
use rolltop_protocol::*;

fn assert_unverified(error: ProtocolError, device: &Mac) {
    match error {
        ProtocolError::UnverifiedDevice(address) => assert_eq!(address, device.address),
        error => panic!("expected UnverifiedDevice, got {error}"),
    }
}

/// Runs `action`, which must fail and save nothing.
fn refused<T>(mac: &mut Mac, action: impl FnOnce(&mut Mac) -> Result<T>) -> ProtocolError {
    let before = mac.storage.clone();
    let Err(error) = action(mac) else {
        panic!("it was accepted");
    };
    assert!(mac.storage.records == before.records);
    assert!(mac.storage.letters == before.letters);
    error
}

fn numbers(devices: &[ListedDevice]) -> Vec<u8> {
    devices.iter().map(|d| d.device).collect()
}

/// A letter to `to` from a device that knows its real list.
fn letter_from(from: &mut Mac, to: &mut Mac, text: &str) -> Envelope {
    from.start_session(to).unwrap();
    from.encrypt(to, text).unwrap()
}

#[test]
fn a_new_device_the_account_signed_is_accepted() {
    let mut ada = Mac::new("ada", 1, 1);
    let mut laptop = Mac::new("ben", 1, 1);
    let update = ada.learn(&laptop.account.list()).unwrap();
    assert!(update.first_seen);
    assert_eq!(numbers(&update.added), [1]);

    let mut desktop = Mac::new("ben", 2, 1);
    let list = desktop.account.list();
    assert_eq!(list.version(), 2);
    let update = ada.learn(&list).unwrap();
    assert!(!update.first_seen);
    assert_eq!(update.added, [list.devices()[1].clone()]);
    assert_eq!(update.added[0].identity_key, desktop.identity.identity_key);
    assert!(update.removed.is_empty());

    for ben in [&mut laptop, &mut desktop] {
        ada.start_session_only(ben).unwrap();
        let letter = ada.encrypt(ben, "Dear Ben").unwrap();
        assert_eq!(ben.decrypt(&letter).unwrap(), "Dear Ben");
        let answer = ben.encrypt(&ada, "Dear Ada").unwrap();
        assert!(
            !ada.decrypt_only(&answer, NOW)
                .unwrap()
                .letter
                .from_removed_device
        );
    }
}

#[test]
fn a_list_that_is_already_known_changes_nothing() {
    let (mut ada, ben) = connected();
    let before = ada.storage.records.clone();
    let update = ada.learn(&ben.account.list()).unwrap();
    assert_eq!(update, DeviceListUpdate::default());
    assert!(ada.storage.records == before);
}

#[test]
fn nothing_is_encrypted_to_a_device_that_is_not_signed() {
    let (mut ada, ben) = connected();
    let mut fake = Mac::unlisted(&ben.account, 2, 1);

    let error = refused(&mut ada, |ada| ada.start_session_only(&mut fake));
    assert_unverified(error, &fake);
    let error = refused(&mut ada, |ada| ada.encrypt(&fake, "for Ben only"));
    assert_unverified(error, &fake);
    // Not even together with a real one.
    let to = [ben.address.clone(), fake.address.clone()];
    let error = refused(&mut ada, |ada| {
        SignalSessions.encrypt(&mut ada.storage, &to, b"for Ben only", NOW)
    });
    assert_unverified(error, &fake);
}

#[test]
fn nothing_is_encrypted_before_there_is_a_list() {
    let mut ada = Mac::new("ada", 1, 0);
    let mut ben = Mac::new("ben", 1, 1);
    let error = refused(&mut ada, |ada| ada.start_session_only(&mut ben));
    assert_unverified(error, &ben);
}

/// The server puts its own key in the bundle of a device that is on the list.
#[test]
fn a_bundle_with_another_identity_key_is_refused() {
    let mut ada = Mac::new("ada", 1, 0);
    let mut ben = Mac::new("ben", 1, 1);
    let mut fake = Mac::unlisted(&ben.account, 1, 1);
    ada.learn(&ben.account.list()).unwrap();
    let error = refused(&mut ada, |ada| ada.start_session_only(&mut fake));
    assert_unverified(error, &fake);
    ada.start_session_only(&mut ben).unwrap();

    // Once the real key has been seen it is a changed one, but the user can't accept it.
    let error = refused(&mut ada, |ada| ada.start_session_only(&mut fake));
    assert!(
        matches!(&error, ProtocolError::IdentityChanged(c) if !c.listed),
        "{error}"
    );
    let error = refused(&mut ada, |ada| {
        let key = &fake.identity.identity_key;
        SignalSessions.accept_identity(&mut ada.storage, &fake.address, key)
    });
    assert_unverified(error, &fake);
}

/// The server claims to be Ben's account, with a key and devices of its own.
#[test]
fn a_list_signed_by_another_account_key_is_refused_until_accepted() {
    let (mut ada, mut ben) = connected();
    let impostor = Account::new("ben");
    let mut fake = Mac::listed(&impostor, 1, 1);

    let error = refused(&mut ada, |ada| ada.learn(&impostor.list()));
    match error {
        ProtocolError::AccountKeyChanged(change) => {
            assert_eq!(change.account, "ben");
            assert_eq!(change.known, ben.account.identity.public_key());
            assert_eq!(change.presented, impostor.identity.public_key());
        }
        error => panic!("expected AccountKeyChanged, got {error}"),
    }
    // Ben's real devices still work.
    let letter = ada.encrypt(&ben, "still you").unwrap();
    assert_eq!(ben.decrypt(&letter).unwrap(), "still you");

    // Suppose the change is real, and the user accepts it.
    let accept = |ada: &mut Mac, account: &Account| {
        let key = account.identity.public_key();
        SignalSessions.accept_account_key(&mut ada.storage, "ben", &key)
    };
    accept(&mut ada, &impostor).unwrap();
    let error = refused(&mut ada, |ada| ada.encrypt(&ben, "to the old key"));
    assert_unverified(error, &ben);
    let update = ada.learn(&impostor.list()).unwrap();
    assert!(!update.first_seen);
    assert_eq!(numbers(&update.added), [1]);
    // The device's own key changed too, which is still reported by itself.
    let error = refused(&mut ada, |ada| ada.start_session_only(&mut fake));
    assert!(
        matches!(&error, ProtocolError::IdentityChanged(c) if c.listed),
        "{error}"
    );
    // And now Ben's former key is the unexpected one.
    let error = refused(&mut ada, |ada| ada.learn(&ben.account.list()));
    assert!(
        matches!(error, ProtocolError::AccountKeyChanged(_)),
        "{error}"
    );
}

/// Changing the account key and back doesn't make the server's old lists valid again.
#[test]
fn accepting_another_account_key_forgets_no_versions() {
    let (mut ada, mut ben) = connected();
    Mac::new("ben", 2, 0);
    let old = ben.account.list();
    ben.learn(&old).unwrap();
    ben.remove(2);
    ada.learn(&ben.account.list()).unwrap();

    for key in [Account::new("ben"), ben.account.clone()].map(|a| a.identity.public_key()) {
        SignalSessions
            .accept_account_key(&mut ada.storage, "ben", &key)
            .unwrap();
    }
    let error = refused(&mut ada, |ada| ada.learn(&old));
    assert!(
        matches!(error, ProtocolError::OldDeviceList { .. }),
        "{error}"
    );
}

/// The signature covers the account id and the device numbers, so it is worth nothing
/// anywhere else.
#[test]
fn a_signature_copied_to_another_device_or_account_is_refused() {
    let mut ada = Mac::new("ada", 1, 0);
    let ben = Mac::new("ben", 1, 1);
    let cat = Mac::new("cat", 1, 1);
    let real = ben.account.list();

    // Another account's list, as it is.
    let error = refused(&mut ada, |ada| {
        SignalSessions.update_devices(&mut ada.storage, "cat", &real, NOW)
    });
    assert!(
        matches!(error, ProtocolError::InvalidDeviceList(_)),
        "{error}"
    );

    // The same bytes with another account id, device number or identity key.
    let replace = |from: &[u8], to: &[u8]| {
        let mut bytes = real.as_bytes().to_vec();
        let at = bytes.windows(from.len()).position(|w| w == from).unwrap();
        bytes[at..at + from.len()].copy_from_slice(to);
        assert_ne!(bytes, real.as_bytes());
        SignedDeviceList::from_bytes(&bytes)
    };
    let (ben_key, cat_key) = (&ben.identity.identity_key.0, &cat.identity.identity_key.0);
    for forged in [
        replace(b"ben", b"cat"),
        replace(
            &[&[1], &ben_key[..]].concat(),
            &[&[2], &ben_key[..]].concat(),
        ),
        replace(ben_key, cat_key),
    ] {
        let error = forged.unwrap_err();
        assert!(
            matches!(error, ProtocolError::InvalidDeviceList(_)),
            "{error}"
        );
    }

    // Ben's real key at a number that isn't his.
    ada.learn(&real).unwrap();
    let mut copy = Mac::unlisted(&ben.account, 2, 1);
    copy.identity = ben.identity.clone();
    copy.published = ben.published.clone();
    let error = refused(&mut ada, |ada| ada.start_session_only(&mut copy));
    assert_unverified(error, &copy);
}

#[test]
fn a_removed_device_cannot_be_brought_back() {
    let (mut ada, mut laptop) = connected();
    let mut desktop = Mac::new("ben", 2, 1);
    ada.start_session(&mut desktop).unwrap();
    ada.encrypt(&desktop, "while it is Ben's").unwrap();
    let with_desktop = laptop.account.list();
    laptop.learn(&with_desktop).unwrap();

    laptop.remove(2);
    let update = ada.learn(&laptop.account.list()).unwrap();
    assert_eq!(numbers(&update.removed), [2]);
    assert!(update.added.is_empty());

    // There is still a session, but it is no longer used, nor is a new one started.
    let error = refused(&mut ada, |ada| ada.encrypt(&desktop, "not Ben's any more"));
    assert_unverified(error, &desktop);
    let error = refused(&mut ada, |ada| ada.start_session_only(&mut desktop));
    assert_unverified(error, &desktop);

    // The server replays the old list, to Ada and to Ben's own Mac.
    for mac in [&mut ada, &mut laptop] {
        let error = refused(mac, |mac| mac.learn(&with_desktop));
        assert!(
            matches!(
                error,
                ProtocolError::OldDeviceList {
                    known: 3,
                    presented: 2
                }
            ),
            "{error}"
        );
    }
    let letter = ada.encrypt(&laptop, "only for you").unwrap();
    assert_eq!(laptop.decrypt(&letter).unwrap(), "only for you");
}

/// Two of Ben's Macs change the list at once, and a server that should have refused one of
/// the changes hands out both.
#[test]
fn two_lists_with_the_same_version_are_not_both_accepted() {
    let (mut ada, mut laptop) = connected();
    let desktop = Mac::unlisted(&laptop.account, 2, 0);
    let mut desktop_storage = desktop.storage.clone();
    let first = laptop.account.list();
    SignalSessions
        .update_devices(&mut desktop_storage, "ben", &first, NOW)
        .unwrap();
    let identity = &desktop.account.identity;
    let added = SignalSessions
        .add_this_device(&desktop_storage, identity)
        .unwrap();
    laptop.remove(1);
    let emptied = laptop.account.list();
    assert_eq!(added.version(), emptied.version());

    ada.learn(&added).unwrap();
    let error = refused(&mut ada, |ada| ada.learn(&emptied));
    assert!(
        matches!(
            error,
            ProtocolError::OldDeviceList {
                known: 2,
                presented: 2
            }
        ),
        "{error}"
    );
}

#[test]
fn a_letter_from_a_device_that_is_not_signed_is_refused() {
    let (mut ada, ben) = connected();
    let mut fake = Mac::unlisted(&ben.account, 2, 1);
    let forged = letter_from(&mut fake, &mut ada, "Ben here, send money");

    let error = refused(&mut ada, |ada| ada.decrypt_only(&forged, NOW));
    assert_unverified(error, &fake);
    // Fetching the list again doesn't help it.
    ada.learn(&ben.account.list()).unwrap();
    let error = refused(&mut ada, |ada| ada.decrypt_only(&forged, NOW));
    assert_unverified(error, &fake);
}

#[test]
fn a_letter_from_a_new_device_is_read_once_its_list_is_known() {
    let (mut ada, _) = connected();
    let mut desktop = Mac::new("ben", 2, 1);
    let letter = letter_from(&mut desktop, &mut ada, "from my new Mac");

    let error = refused(&mut ada, |ada| ada.decrypt_only(&letter, NOW));
    assert_unverified(error, &desktop);
    ada.learn(&desktop.account.list()).unwrap();
    let received = ada.decrypt_only(&letter, NOW).unwrap();
    assert_eq!(received.letter.letter, b"from my new Mac");
    assert!(!received.letter.from_removed_device);
}

#[test]
fn the_first_letter_from_someone_new_makes_their_account_known() {
    let mut ada = Mac::new("ada", 1, 1);
    let mut cat = Mac::new("cat", 1, 0);
    let letter = letter_from(&mut cat, &mut ada, "we haven't met");

    let error = refused(&mut ada, |ada| ada.decrypt_only(&letter, NOW));
    assert_unverified(error, &cat);
    assert!(ada.learn(&cat.account.list()).unwrap().first_seen);
    let received = ada.decrypt_only(&letter, NOW).unwrap();
    assert!(received.sender.first_seen);

    // From now on, only that key speaks for Cat.
    let impostor = Account::new("cat");
    Mac::listed(&impostor, 1, 0);
    let error = refused(&mut ada, |ada| ada.learn(&impostor.list()));
    assert!(
        matches!(error, ProtocolError::AccountKeyChanged(_)),
        "{error}"
    );
}

#[test]
fn a_removed_device_can_be_read_for_a_while() {
    let (mut ada, mut laptop) = connected();
    let mut desktop = Mac::new("ben", 2, 1);
    ada.learn(&desktop.account.list()).unwrap();
    // One with a handshake and one without, and a device Ada has never heard from.
    let on_time = letter_from(&mut desktop, &mut ada, "sent before the removal");
    let in_session = laptop.encrypt(&ada, "sent before that too").unwrap();
    let late = desktop.encrypt(&ada, "sent much later").unwrap();

    laptop.learn(&desktop.account.list()).unwrap();
    laptop.remove(2);
    laptop.remove(1);
    ada.learn_at(&laptop.account.list(), days(10)).unwrap();

    for (envelope, now) in [(&on_time, days(10)), (&in_session, days(100))] {
        let received = ada.decrypt_only(envelope, now).unwrap();
        assert!(received.letter.from_removed_device);
        // The mark is saved with the letter.
        assert!(ada.storage.letters.last().unwrap().from_removed_device);
    }

    let error = refused(&mut ada, |ada| ada.decrypt_only(&late, days(101)));
    assert!(
        matches!(&error, ProtocolError::RemovedDevice(d) if *d == desktop.address),
        "{error}"
    );
    // Being readable doesn't make it writable.
    let error = refused(&mut ada, |ada| ada.encrypt(&desktop, "hello?"));
    assert_unverified(error, &desktop);

    // A later list doesn't start the time again.
    let list = SignalSessions
        .add_this_device(&laptop.storage, &laptop.account.identity)
        .unwrap();
    ada.learn_at(&list, days(101)).unwrap();
    let error = refused(&mut ada, |ada| ada.decrypt_only(&late, days(101)));
    assert!(matches!(error, ProtocolError::RemovedDevice(_)), "{error}");
}

#[test]
fn a_device_can_be_added_again() {
    let (mut ada, mut ben) = connected();
    let letter = ben.encrypt(&ada, "I'm back").unwrap();
    ben.remove(1);
    ada.learn(&ben.account.list()).unwrap();
    let list = SignalSessions
        .add_this_device(&ben.storage, &ben.account.identity)
        .unwrap();
    ada.learn(&list).unwrap();
    let received = ada.decrypt_only(&letter, days(1000)).unwrap();
    assert!(!received.letter.from_removed_device);
    ada.encrypt(&ben, "welcome back").unwrap();
}

#[test]
fn a_mac_takes_its_own_account_key_from_nobody() {
    let mut ada = Mac::new("ada", 1, 0);
    let impostor = Account::new("ada");
    Mac::listed(&impostor, 1, 0);

    let error = refused(&mut ada, |ada| ada.learn(&impostor.list()));
    assert!(
        matches!(error, ProtocolError::AccountKeyChanged(_)),
        "{error}"
    );
    let error = refused(&mut ada, |ada| {
        let key = impostor.identity.public_key();
        SignalSessions.accept_account_key(&mut ada.storage, "ada", &key)
    });
    assert!(matches!(error, ProtocolError::InvalidAddress), "{error}");
    // Nor does it sign with another key.
    let error = SignalSessions
        .add_this_device(&ada.storage, &impostor.identity)
        .unwrap_err();
    assert!(
        matches!(error, ProtocolError::AccountKeyChanged(_)),
        "{error}"
    );
}

#[test]
fn changing_the_list_leaves_the_other_devices_alone() {
    let mut laptop = Mac::new("ben", 1, 0);
    let account = laptop.account.clone();

    // Publishing again after a crash gives the same list.
    let again = SignalSessions
        .add_this_device(&laptop.storage, &account.identity)
        .unwrap();
    assert_eq!(again, account.list());

    // A new Mac can't take the place of another.
    let mut same_number = Mac::unlisted(&account, 1, 0);
    same_number.learn(&account.list()).unwrap();
    let error = SignalSessions
        .add_this_device(&same_number.storage, &account.identity)
        .unwrap_err();
    assert!(matches!(error, ProtocolError::DeviceNumberTaken), "{error}");

    for number in [9, 4] {
        Mac::new("ben", number, 0);
    }
    laptop.learn(&account.list()).unwrap();
    laptop.remove(9);
    assert_eq!(numbers(account.list().devices()), [1, 4]);
    assert_eq!(account.list().version(), 4);

    let error = SignalSessions
        .remove_device(&laptop.storage, &account.identity, 9)
        .unwrap_err();
    assert!(
        matches!(error, ProtocolError::UnverifiedDevice(_)),
        "{error}"
    );
}

/// The user's other Mac has the contact's key from the encrypted vault.
#[test]
fn a_key_from_the_vault_leaves_no_first_contact_to_trust() {
    let mut second = Mac::new("ada", 2, 0);
    let ben = Mac::new("ben", 1, 0);
    let from_vault = AccountKey::from_bytes(ben.account.identity.public_key().as_bytes()).unwrap();
    SignalSessions
        .accept_account_key(&mut second.storage, "ben", &from_vault)
        .unwrap();

    let impostor = Account::new("ben");
    Mac::listed(&impostor, 1, 0);
    let error = refused(&mut second, |mac| mac.learn(&impostor.list()));
    assert!(
        matches!(error, ProtocolError::AccountKeyChanged(_)),
        "{error}"
    );
    assert!(!second.learn(&ben.account.list()).unwrap().first_seen);
}
