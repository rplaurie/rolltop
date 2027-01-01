//! Letters and the live connection, against the Worker in `cf dev`. Run these tests with
//! `scripts/test-server.sh`.
//!
//! The server doesn't look into keys, signatures, bodies or envelopes, so here they are random
//! bytes. Device lists have the real format, with a random signature.

use std::collections::BTreeSet;
use std::sync::Barrier;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use common::*;
use rand::RngCore;
use rolltop_crypto::AccountMasterKey;
use rolltop_wire::account::{
    AccountId, ResetPasswordFinishRequest, ResetPasswordFinishResponse, Session,
};
use rolltop_wire::letters::*;
use rolltop_wire::live::{self, Event};
use rolltop_wire::opaque::OsRng;
use rolltop_wire::usage::{self, UsageRequest, UsageResponse};
use rolltop_wire::{ApiError, Identity};
use serde_json::{Value, json};
use tungstenite::Message;

mod admin;
mod common;

// ---- The app's part ----

fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    OsRng.fill_bytes(&mut bytes);
    bytes
}

/// What a Mac knows about its own account's letters.
#[derive(Clone)]
struct Mac {
    session: Session,
    device: u8,
    identity_key: [u8; 33],
}

/// An account that has turned on letters, seen from its first Mac.
struct Writer {
    account: Account,
    sealed_identity: SealedIdentity,
    mac: Mac,
    list: DeviceList,
}

fn list_of(
    id: &AccountId,
    account_key: &[u8; 33],
    version: u64,
    devices: &[(u8, [u8; 33])],
) -> DeviceList {
    let id = id.to_text();
    let mut bytes = vec![1];
    bytes.extend(account_key);
    bytes.extend(version.to_be_bytes());
    bytes.push(id.len() as u8);
    bytes.extend(id.as_bytes());
    bytes.push(devices.len() as u8);
    for (number, key) in devices {
        bytes.push(*number);
        bytes.extend(key);
    }
    bytes.extend(random::<64>());
    DeviceList::new(bytes).unwrap()
}

/// The next version of a list, with other devices.
fn next(list: &DeviceList, devices: &[(u8, [u8; 33])]) -> DeviceList {
    let old = list.read().unwrap();
    list_of(&old.account_id, &old.account_key, old.version + 1, devices)
}

fn prekey(id: u32) -> Prekey {
    let public_key = PublicKey::new(random::<33>().to_vec()).unwrap();
    Prekey { id, public_key }
}

fn signed_prekey(id: u32) -> SignedPrekey {
    SignedPrekey {
        id,
        public_key: PublicKey::new(random::<1569>().to_vec()).unwrap(),
        signature: Signature::new(random::<64>().to_vec()).unwrap(),
    }
}

/// One-time prekeys of both kinds. The first has the id `first`, and they alternate.
fn one_time(first: u32, count: u32) -> OneTimePrekeys {
    OneTimePrekeys {
        prekeys: (0..count).map(|i| prekey(first + 2 * i)).collect(),
        kem_prekeys: (0..count)
            .map(|i| signed_prekey(first + 2 * i + 1))
            .collect(),
    }
}

/// The signed prekeys have the ids 1 and 2, and the one-time ones start at 3.
fn keys(one_time_count: u32) -> DeviceKeys {
    DeviceKeys {
        registration_id: OsRng.next_u32(),
        signed: SignedPrekeys {
            signed_prekey: signed_prekey(1),
            last_resort_kem_prekey: signed_prekey(2),
        },
        one_time: one_time(3, one_time_count),
    }
}

fn register(session: &Session, known: Option<(u8, [u8; 33])>) -> RegisterDeviceResponse {
    let known = known.map(|(device, key)| KnownDevice {
        device,
        identity_key: PublicKey::new(key.to_vec()).unwrap(),
    });
    post_as(
        session,
        path::REGISTER_DEVICE,
        &RegisterDeviceRequest { known },
    )
    .unwrap()
}

/// Registers a Mac without keys, which gives it a new number.
fn register_new(session: &Session) -> Mac {
    match register(session, None) {
        RegisterDeviceResponse::Registered { device, .. } => Mac {
            session: session.clone(),
            device,
            identity_key: random::<33>(),
        },
        other => panic!("{other:?}"),
    }
}

fn publish(
    session: &Session,
    device_list: &DeviceList,
    sealed_identity: Option<&SealedIdentity>,
    keys: Option<&DeviceKeys>,
) -> Result<PublishDevicesResponse, ApiError> {
    let request = PublishDevicesRequest {
        device_list: device_list.clone(),
        sealed_identity: sealed_identity.cloned(),
        keys: keys.cloned(),
    };
    post_as(session, path::PUBLISH_DEVICES, &request)
}

fn new_sealed_identity() -> SealedIdentity {
    SealedIdentity::new(random::<74>().to_vec()).unwrap()
}

/// Signs up and turns on letters.
fn writer() -> Writer {
    writer_with(&keys(3))
}

fn writer_with(keys: &DeviceKeys) -> Writer {
    let account = sign_up(new_identity());
    let mac = register_new(&account.session);
    let sealed_identity = new_sealed_identity();
    let list = list_of(&account.session.account_id, &random(), 1, &[mac.listed()]);
    let answer = publish(&mac.session, &list, Some(&sealed_identity), Some(keys));
    assert_eq!(answer, Ok(PublishDevicesResponse::Published));
    Writer {
        account,
        sealed_identity,
        mac,
        list,
    }
}

impl Mac {
    fn listed(&self) -> (u8, [u8; 33]) {
        (self.device, self.identity_key)
    }

    /// The device numbers the letters are from, and their ids, of all that is waiting.
    fn receive(&self) -> Vec<WaitingLetter> {
        let page = self.receive_after(0).unwrap();
        assert!(!page.more);
        page.letters
    }

    fn receive_after(&self, after: u64) -> Result<ReceiveResponse, ApiError> {
        post_as(&self.session, path::RECEIVE, &ReceiveRequest { after })
    }

    fn acknowledge(&self, ids: &[u64]) {
        let request = AcknowledgeRequest { ids: ids.to_vec() };
        let _: AcknowledgeResponse = post_as(&self.session, path::ACKNOWLEDGE, &request).unwrap();
    }

    fn send(&self, letter: &SendRequest) -> Result<SendResponse, ApiError> {
        post_as(&self.session, path::SEND, letter)
    }

    fn upload(&self, one_time: OneTimePrekeys) -> (u32, u32) {
        let request = UploadPrekeysRequest {
            signed: None,
            one_time,
        };
        let left: UploadPrekeysResponse =
            post_as(&self.session, path::UPLOAD_PREKEYS, &request).unwrap();
        (left.prekeys, left.kem_prekeys)
    }

    fn take_bundles(&self, from: &Writer) -> Result<BundlesResponse, ApiError> {
        let list = from.list.read().unwrap();
        let request = BundlesRequest {
            account_id: list.account_id,
            list_version: list.version,
            devices: list.devices.iter().map(|(number, _)| *number).collect(),
        };
        post_as(&self.session, path::BUNDLES, &request)
    }

    /// The bundle of an account's only device.
    fn take_bundle(&self, from: &Writer) -> PrekeyBundle {
        match self.take_bundles(from).unwrap() {
            BundlesResponse::Bundles { mut bundles } => {
                assert_eq!(bundles.len(), 1);
                bundles.remove(0)
            }
            other => panic!("{other:?}"),
        }
    }

    fn connect(&self) -> Socket {
        Socket::open(&self.session).unwrap()
    }
}

impl Writer {
    fn id(&self) -> &AccountId {
        &self.account.session.account_id
    }

    /// Signs in on another Mac.
    fn another_session(&self) -> Session {
        sign_in(&self.account.identity, PASSWORD).unwrap().0.session
    }

    /// Signs in on another Mac, and adds it to the list.
    fn add_mac(&mut self, keys: &DeviceKeys) -> Mac {
        let mac = register_new(&self.another_session());
        let mut devices = self.list.read().unwrap().devices;
        devices.push(mac.listed());
        self.publish_as(&mac.session, &devices, Some(keys));
        mac
    }

    fn publish_as(
        &mut self,
        session: &Session,
        devices: &[(u8, [u8; 33])],
        keys: Option<&DeviceKeys>,
    ) {
        let list = next(&self.list, devices);
        let answer = publish(session, &list, None, keys);
        assert_eq!(answer, Ok(PublishDevicesResponse::Published));
        self.list = list;
    }

    fn current_list(&self) -> DeviceList {
        let request = DevicesRequest {
            account_id: self.id().clone(),
        };
        let answer: DevicesResponse =
            post_as(&self.account.session, path::DEVICES, &request).unwrap();
        answer.device_list.unwrap()
    }

    /// Runs SQL in the account's mailbox.
    fn mailbox_sql(&self, query: &str) -> Vec<Vec<Value>> {
        object_sql("Mailbox", self.id(), query)
    }

    fn mailbox_count(&self, what: &str) -> u64 {
        self.mailbox_sql(&format!("SELECT count(*) FROM {what}"))[0][0]
            .as_u64()
            .unwrap()
    }
}

fn random_bytes(len: usize) -> Vec<u8> {
    let mut bytes = vec![0; len];
    OsRng.fill_bytes(&mut bytes);
    bytes
}

fn key(device: u8, len: usize) -> KeyEnvelope {
    KeyEnvelope {
        device,
        kind: EnvelopeKind::Handshake,
        ciphertext: KeyCiphertext::new(random_bytes(len)).unwrap(),
    }
}

fn body(len: usize) -> LetterBody {
    LetterBody::new(random_bytes(len)).unwrap()
}

/// The lengths of an ordinary letter.
const BODY: usize = 4137;
const KEY: usize = 200;

/// A new letter for every device on the list that `to` has.
fn letter_to(to: &Writer) -> SendRequest {
    letter_for(&to.list)
}

fn letter_for(list: &DeviceList) -> SendRequest {
    let list = list.read().unwrap();
    SendRequest {
        letter_id: LetterId::from_bytes(random()),
        to: list.account_id,
        list_version: list.version,
        body: body(BODY),
        keys: (list.devices.iter())
            .map(|(number, _)| key(*number, KEY))
            .collect(),
    }
}

fn ids(letters: &[WaitingLetter]) -> Vec<LetterId> {
    letters.iter().map(|l| l.letter_id.clone()).collect()
}

fn find(session: &Session, identity: &Identity) -> Result<Option<Recipient>, ApiError> {
    let request = FindRecipientRequest {
        identity: identity.clone(),
    };
    post_as(session, path::FIND_RECIPIENT, &request)
        .map(|answer: FindRecipientResponse| answer.recipient)
}

/// Runs `action` on 8 threads at the same moment, with the numbers 0 to 7.
fn at_once<T: Send>(action: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let barrier = Barrier::new(8);
    thread::scope(|scope| {
        let threads: Vec<_> = (0..8)
            .map(|number| {
                let (barrier, action) = (&barrier, &action);
                scope.spawn(move || {
                    barrier.wait();
                    action(number)
                })
            })
            .collect();
        threads.into_iter().map(|t| t.join().unwrap()).collect()
    })
}

// ---- Devices ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_first_and_a_second_mac_turn_on_letters() {
    let account = sign_up(new_identity());
    let session = &account.session;
    let answer = register(session, None);
    let registered = RegisterDeviceResponse::Registered {
        device: 1,
        account: None,
    };
    assert_eq!(answer, registered);
    // Asking again gives the same number.
    assert_eq!(register(session, None), registered);
    let mac = register_new(session);
    // It isn't on a list yet.
    assert_eq!(mac.receive_after(0), Err(ApiError::InvalidRequest));

    let (sealed_identity, keys_1) = (new_sealed_identity(), keys(2));
    let list = list_of(&session.account_id, &random(), 1, &[mac.listed()]);
    // A lost answer doesn't matter: the same request works again.
    for _ in 0..2 {
        let answer = publish(session, &list, Some(&sealed_identity), Some(&keys_1));
        assert_eq!(answer, Ok(PublishDevicesResponse::Published));
    }
    assert_eq!(mac.receive(), []);
    assert_eq!(mac.upload(OneTimePrekeys::default()), (2, 2));

    // The second Mac gets everything it needs to add itself.
    let second = sign_in(&account.identity, PASSWORD).unwrap().0.session;
    let expected = LetterAccount {
        sealed_identity: sealed_identity.clone(),
        device_list: list.clone(),
    };
    assert_eq!(
        register(&second, None),
        RegisterDeviceResponse::Registered {
            device: 2,
            account: Some(expected),
        }
    );
    let second = register_new(&second);
    let list_2 = next(&list, &[mac.listed(), second.listed()]);
    let answer = publish(&second.session, &list_2, None, Some(&keys(1)));
    assert_eq!(answer, Ok(PublishDevicesResponse::Published));
    assert_eq!(second.upload(OneTimePrekeys::default()), (1, 1));

    // Anyone who knows the account's id gets the newest list.
    let request = DevicesRequest {
        account_id: session.account_id.clone(),
    };
    let stranger = sign_up(new_identity()).session;
    let answer: DevicesResponse = post_as(&stranger, path::DEVICES, &request).unwrap();
    assert_eq!(answer.device_list, Some(list_2));
    let request = DevicesRequest {
        account_id: stranger.account_id.clone(),
    };
    let answer: DevicesResponse = post_as(&stranger, path::DEVICES, &request).unwrap();
    assert_eq!(answer.device_list, None);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn two_macs_that_turn_on_letters_at_once_agree_on_one_identity() {
    let account = sign_up(new_identity());
    let other = sign_in(&account.identity, PASSWORD).unwrap().0.session;
    let macs = [&account.session, &other].map(register_new);
    assert_eq!([macs[0].device, macs[1].device], [1, 2]);

    let first_lists = [0, 1].map(|i| {
        let list = list_of(&other.account_id, &random(), 1, &[macs[i].listed()]);
        (list, new_sealed_identity())
    });
    let answers = at_once(|i| {
        let (list, sealed) = &first_lists[i % 2];
        publish(&macs[i % 2].session, list, Some(sealed), Some(&keys(1))).unwrap()
    });
    let winner = answers
        .iter()
        .position(|answer| *answer == PublishDevicesResponse::Published)
        .unwrap()
        % 2;
    let (list, sealed_identity) = first_lists[winner].clone();
    for (i, answer) in answers.into_iter().enumerate() {
        let expected = if i % 2 == winner {
            PublishDevicesResponse::Published
        } else {
            let (sealed_identity, device_list) = (sealed_identity.clone(), list.clone());
            PublishDevicesResponse::Changed {
                account: LetterAccount {
                    sealed_identity,
                    device_list,
                },
            }
        };
        assert_eq!(answer, expected);
    }
    // The loser starts again from the winner's list.
    let both = next(&list, &[macs[0].listed(), macs[1].listed()]);
    let answer = publish(&macs[1 - winner].session, &both, None, Some(&keys(1)));
    assert_eq!(answer, Ok(PublishDevicesResponse::Published));
}

/// As when an answer takes so long that the app asks again. None of the requests may be told that
/// it breaks a rule, although one is stored while the others are being checked.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_list_that_is_published_many_times_at_once_is_published() {
    let mut ada = writer();
    let first = ada.mac.clone();
    let session = ada.another_session();
    let is_over = AtomicBool::new(false);
    let start = Instant::now();
    thread::scope(|scope| {
        // Other requests come in between the queries of these. Without them it never went wrong.
        for _ in 0..8 {
            scope.spawn(|| {
                // Not for ever, in case something else here fails.
                while !is_over.load(Ordering::Relaxed) && start.elapsed().as_secs() < 60 {
                    first.receive();
                }
            });
        }
        let mut refused = Vec::new();
        for round in 0..40 {
            let second = register_new(&session);
            let list = next(&ada.list, &[first.listed(), second.listed()]);
            let one_key = keys(1);
            let answers = at_once(|i| {
                let wait = (i as u64 * 7919 + round * 104_729) % 15_000;
                thread::sleep(Duration::from_micros(wait));
                publish(&session, &list, None, Some(&one_key))
            });
            let published = Ok(PublishDevicesResponse::Published);
            refused.extend(answers.into_iter().filter(|answer| *answer != published));
            ada.list = next(&list, &[first.listed()]);
            publish(&session, &ada.list, None, None).unwrap();
        }
        is_over.store(true, Ordering::Relaxed);
        assert_eq!(refused, []);
    });
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn only_the_next_valid_list_is_accepted() {
    let mut ada = writer();
    let first = ada.list.clone();
    let mac = ada.mac.clone();
    let newcomer = register_new(&ada.another_session());
    let (id, account_key) = (ada.id().clone(), first.read().unwrap().account_key);
    let both = [mac.listed(), newcomer.listed()];

    let invalid = |session: &Session, list: &DeviceList, keys: Option<&DeviceKeys>| {
        let answer = publish(session, list, None, keys);
        assert_eq!(answer, Err(ApiError::InvalidRequest));
    };
    let one_key = keys(1);
    // The new device's keys are missing, or there are keys although none is new.
    invalid(&newcomer.session, &next(&first, &both), None);
    invalid(&mac.session, &next(&first, &[mac.listed()]), Some(&one_key));
    // Another Mac's device, and one that nobody registered.
    invalid(&mac.session, &next(&first, &both), Some(&one_key));
    let nobody = (9, random());
    invalid(
        &newcomer.session,
        &next(&first, &[mac.listed(), nobody]),
        Some(&one_key),
    );
    // Another identity key for a listed device, and another account key.
    invalid(&mac.session, &next(&first, &[(1, random())]), None);
    invalid(
        &mac.session,
        &list_of(&id, &random(), 2, &[mac.listed()]),
        None,
    );
    // Another account's list.
    let other = writer();
    invalid(
        &mac.session,
        &next(&other.list, &[other.mac.listed()]),
        None,
    );
    // Not a list at all.
    let nonsense = DeviceList::new(vec![7; 200]).unwrap();
    invalid(&mac.session, &nonsense, None);
    assert_eq!(ada.current_list(), first);

    // A version that doesn't follow the current one, higher or lower.
    ada.publish_as(&newcomer.session, &both, Some(&one_key));
    for version in [1, 2, 4] {
        let list = list_of(&id, &account_key, version, &[mac.listed()]);
        let expected = PublishDevicesResponse::Changed {
            account: LetterAccount {
                sealed_identity: ada.sealed_identity.clone(),
                device_list: ada.list.clone(),
            },
        };
        assert_eq!(publish(&mac.session, &list, None, None), Ok(expected));
    }
    assert_eq!(ada.current_list(), ada.list);
    assert_eq!(mac.receive(), []);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_removed_mac_loses_everything() {
    let (mut ada, bob) = (writer(), writer());
    let first = ada.mac.clone();
    let second = ada.add_mac(&keys(2));
    assert_eq!(second.device, 2);
    bob.mac.send(&letter_to(&ada)).unwrap();
    let (mut first_socket, mut second_socket) = (first.connect(), second.connect());
    assert_eq!((first.receive().len(), second.receive().len()), (1, 1));

    ada.publish_as(&first.session, &[first.listed()], None);
    // Its connection and its session.
    assert_eq!(second_socket.close_code(), live::CLOSED_SESSION_ENDED);
    assert_eq!(second.receive_after(0), Err(ApiError::Unauthorized));
    assert!(Socket::open(&second.session).is_err_and(|status| status == 401));
    // Its queue and its prekeys.
    assert_eq!(ada.mailbox_count("envelopes WHERE device = 2"), 0);
    let prekeys = format!(
        "SELECT count(*) FROM one_time_prekeys WHERE device = 2 AND hex(account_id) = '{}'",
        hex(ada.id().as_bytes())
    );
    assert_eq!(sql(&prekeys)[0][0], 0);
    // The other Mac notices nothing.
    first_socket.assert_quiet();
    assert_eq!(first.receive().len(), 1);
    assert!(first.receive()[0].body.is_some());
    assert_eq!(first.upload(OneTimePrekeys::default()), (3, 3));

    // Signing in again doesn't bring the device back, and its number isn't used again.
    let session = ada.another_session();
    assert_eq!(
        register(&session, Some(second.listed())),
        RegisterDeviceResponse::Removed
    );
    assert_eq!(register_new(&session).device, 3);

    // A Mac can take itself off, and stays signed in. The list can be empty.
    ada.publish_as(&first.session, &[], None);
    assert!(is_valid(&first.session));
    first_socket.assert_quiet();
    assert_eq!(first.receive_after(0), Err(ApiError::InvalidRequest));
    assert_eq!(ada.mailbox_count("envelopes"), 0);
    assert_eq!(ada.mailbox_count("bodies"), 0);
    assert_eq!(register_new(&first.session).device, 4);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_has_at_most_8_devices() {
    let mut ada = writer();
    let session = ada.another_session();
    // Stands in for 6 more Macs.
    let others: Vec<_> = (2..=7).map(|number| (number, random::<33>())).collect();
    let id = hex(ada.id().as_bytes());
    for (number, _) in &others {
        sql(&format!(
            "INSERT INTO devices (account_id, number, state, registration_id, signed_prekeys)
             VALUES (x'{id}', {number}, 'listed', 1, '{{}}')"
        ));
    }
    let mut devices = vec![ada.mac.listed()];
    devices.extend(&others);
    let list = next(&ada.list, &devices);
    let list_text = list.to_text();
    sql(&format!(
        "UPDATE letter_accounts SET device_list = '{list_text}', list_version = 2
         WHERE hex(account_id) = '{id}'"
    ));
    ada.list = list;

    // Two Macs register while there is room for one.
    let (eighth, ninth) = (register_new(&session), register_new(&ada.another_session()));
    devices.push(eighth.listed());
    ada.publish_as(&eighth.session, &devices, Some(&keys(1)));
    devices.push(ninth.listed());
    let list = next(&ada.list, &devices);
    let answer = publish(&ninth.session, &list, None, Some(&keys(1)));
    assert_eq!(answer, Err(ApiError::InvalidRequest));
    let tenth = ada.another_session();
    assert_eq!(
        register(&tenth, None),
        RegisterDeviceResponse::TooManyDevices
    );

    // Removing one makes room, but once all numbers are used that doesn't help.
    ada.publish_as(&eighth.session.clone(), &devices[..7], None);
    assert_eq!(register_new(&tenth).device, 10);
    sql(&format!(
        "INSERT INTO devices (account_id, number, state) VALUES (x'{id}', 127, 'removed')"
    ));
    let session = ada.another_session();
    assert_eq!(
        register(&session, None),
        RegisterDeviceResponse::TooManyDevices
    );
}

// ---- Devices and sessions ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn letters_wait_while_a_mac_is_signed_out() {
    let (ada, bob) = (writer(), writer());
    let mut socket = ada.mac.connect();
    let first = letter_to(&ada);
    bob.mac.send(&first).unwrap();
    assert_eq!(socket.event(), Event::LetterWaiting);

    sign_out(&ada.mac.session).unwrap();
    assert_eq!(socket.close_code(), live::CLOSED_SESSION_ENDED);
    assert_eq!(ada.mac.receive_after(0), Err(ApiError::Unauthorized));
    // The device is still listed, so letters and prekeys are still there for it.
    let second = letter_to(&ada);
    assert_eq!(bob.mac.send(&second), Ok(SendResponse::Accepted));
    assert!(bob.mac.take_bundle(&ada).one_time_prekey.is_some());

    // A new session isn't anyone's device yet.
    let mac = Mac {
        session: ada.another_session(),
        ..ada.mac.clone()
    };
    assert_eq!(mac.receive_after(0), Err(ApiError::InvalidRequest));
    // It has to show that it is the same Mac, so it can't take another's by mistake.
    let mistaken = register(&mac.session, Some((1, random())));
    assert_eq!(mistaken, RegisterDeviceResponse::Removed);
    assert_eq!(mac.receive_after(0), Err(ApiError::InvalidRequest));
    let back = register(&mac.session, Some(mac.listed()));
    assert!(matches!(
        back,
        RegisterDeviceResponse::Registered { device: 1, .. }
    ));
    assert_eq!(ids(&mac.receive()), [first.letter_id, second.letter_id]);

    // Only one session at a time is a device's.
    let newer = Mac {
        session: ada.another_session(),
        ..mac.clone()
    };
    register(&newer.session, Some(newer.listed()));
    assert_eq!(mac.receive_after(0), Err(ApiError::InvalidRequest));
    assert_eq!(newer.receive().len(), 2);
    // A Mac that has lost its keys can't go on as the same device.
    assert_eq!(register_new(&newer.session).device, 2);
    assert_eq!(newer.receive_after(0), Err(ApiError::InvalidRequest));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_password_reset_cuts_off_every_mac() {
    let (mut ada, bob) = (writer(), writer());
    let second = ada.add_mac(&keys(1));
    let mut sockets = [ada.mac.connect(), second.connect()];
    bob.mac.send(&letter_to(&ada)).unwrap();
    for socket in &mut sockets {
        assert_eq!(socket.event(), Event::LetterWaiting);
    }

    let (state, answer) = start_reset(&ada.account.identity, ada.account.proof(), "a new password");
    let answer = answer.unwrap();
    let amk = AccountMasterKey::unwrap_with_recovery_key(
        &ada.account.recovery_key,
        answer.amk_wrapped_by_recovery_key.as_bytes(),
    )
    .unwrap();
    let (registration_upload, amk_wrapped_by_password) =
        register_again(state, "a new password", answer.registration_response, &amk);
    let request = ResetPasswordFinishRequest {
        attempt: answer.attempt,
        registration_upload,
        amk_wrapped_by_password,
    };
    let answer: ResetPasswordFinishResponse =
        post(rolltop_wire::account::path::RESET_PASSWORD_FINISH, &request).unwrap();

    for socket in &mut sockets {
        assert_eq!(socket.close_code(), live::CLOSED_SESSION_ENDED);
    }
    for mac in [&ada.mac, &second] {
        assert_eq!(mac.receive_after(0), Err(ApiError::Unauthorized));
        assert!(Socket::open(&mac.session).is_err_and(|status| status == 401));
    }
    // The Mac that did it goes on as before once it has registered.
    let mac = Mac {
        session: answer.session,
        ..ada.mac.clone()
    };
    register(&mac.session, Some(mac.listed()));
    assert_eq!(mac.receive().len(), 1);
    // It can remove the other, which has no session any more.
    ada.publish_as(&mac.session, &[mac.listed()], None);
    assert_eq!(ada.mailbox_count("envelopes WHERE device = 2"), 0);
}

// ---- Prekeys ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn each_one_time_prekey_is_handed_out_once() {
    let (ada_keys, bob) = (keys(5), writer());
    let ada = writer_with(&ada_keys);
    let bundles = at_once(|_| bob.mac.take_bundle(&ada));

    let last_resort = &ada_keys.signed.last_resort_kem_prekey;
    for bundle in &bundles {
        assert_eq!(bundle.device, 1);
        assert_eq!(bundle.registration_id, ada_keys.registration_id);
        assert_eq!(bundle.signed_prekey, ada_keys.signed.signed_prekey);
    }
    // 5 of the 8 got prekeys of their own, exactly as they were uploaded.
    let mut one_time = OneTimePrekeys::default();
    for bundle in bundles {
        match bundle.one_time_prekey {
            Some(prekey) => {
                one_time.prekeys.push(prekey);
                one_time.kem_prekeys.push(bundle.kem_prekey);
            }
            None => assert_eq!(bundle.kem_prekey, *last_resort),
        }
    }
    one_time.prekeys.sort_by_key(|prekey| prekey.id);
    one_time.kem_prekeys.sort_by_key(|prekey| prekey.id);
    assert_eq!(one_time, ada_keys.one_time);
    assert_eq!(ada.mac.upload(OneTimePrekeys::default()), (0, 0));

    // More prekeys, and new signed ones.
    let (more, new_signed) = (one_time_after(&ada_keys, 2), keys(0).signed);
    let request = UploadPrekeysRequest {
        signed: Some(new_signed.clone()),
        one_time: more.clone(),
    };
    let left: UploadPrekeysResponse =
        post_as(&ada.mac.session, path::UPLOAD_PREKEYS, &request).unwrap();
    assert_eq!((left.prekeys, left.kem_prekeys), (2, 2));
    let bundle = bob.mac.take_bundle(&ada);
    assert_eq!(bundle.signed_prekey, new_signed.signed_prekey);
    assert_eq!(bundle.one_time_prekey.as_ref(), Some(&more.prekeys[0]));
    assert_eq!(bundle.kem_prekey, more.kem_prekeys[0]);
    // A repeated upload doesn't bring back what has been handed out.
    assert_eq!(ada.mac.upload(more), (1, 1));
    assert_eq!(ada.mac.upload(ada_keys.one_time), (1, 1));
}

/// More one-time prekeys, with higher ids than in `keys`.
fn one_time_after(keys: &DeviceKeys, count: u32) -> OneTimePrekeys {
    let last = keys.one_time.kem_prekeys.last().unwrap().id;
    one_time(last + 1, count)
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_server_keeps_100_one_time_prekeys_of_each_kind() {
    let ada = writer();
    assert_eq!(ada.mac.upload(one_time(100, 100)), (100, 100));
    let too_many = UploadPrekeysRequest {
        signed: None,
        one_time: one_time(1000, 101),
    };
    let answer =
        post_as::<UploadPrekeysResponse>(&ada.mac.session, path::UPLOAD_PREKEYS, &too_many);
    assert_eq!(answer, Err(ApiError::InvalidRequest));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn bundles_come_for_the_devices_on_the_current_list() {
    let (mut ada, bob) = (writer(), writer());
    let old_list = ada.list.clone();
    ada.add_mac(&keys(1));
    let request = |list_version, devices: &[u8]| {
        let request = BundlesRequest {
            account_id: ada.id().clone(),
            list_version,
            devices: devices.to_vec(),
        };
        post_as::<BundlesResponse>(&bob.mac.session, path::BUNDLES, &request)
    };
    match request(2, &[2, 1]).unwrap() {
        BundlesResponse::Bundles { bundles } => {
            let devices: Vec<_> = bundles.iter().map(|bundle| bundle.device).collect();
            assert_eq!(devices, [2, 1]);
            assert!(bundles.iter().all(|b| b.one_time_prekey.is_some()));
        }
        other => panic!("{other:?}"),
    }
    // Someone who goes by the old list gets the new one, and uses up nothing.
    let changed = BundlesResponse::DevicesChanged {
        device_list: ada.list.clone(),
    };
    assert_eq!(
        request(old_list.read().unwrap().version, &[1]),
        Ok(changed.clone())
    );
    assert_eq!(request(u64::MAX, &[1]), Ok(changed));
    assert_eq!(ada.mac.upload(OneTimePrekeys::default()), (2, 2));
    for devices in [&[][..], &[1, 1], &[3]] {
        assert_eq!(request(2, devices), Err(ApiError::InvalidRequest));
    }

    let without_letters = BundlesRequest {
        account_id: sign_up(new_identity()).session.account_id,
        list_version: 1,
        devices: vec![1],
    };
    let answer = post_as(&bob.mac.session, path::BUNDLES, &without_letters);
    assert_eq!(answer, Ok(BundlesResponse::NoRecipient));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn nobody_can_use_up_someones_prekeys() {
    let clock = Clock::hold();
    let (ada, eve, bob) = (writer_with(&keys(100)), writer(), writer());
    // One sender gets 12 bundles an hour from the same account.
    for _ in 0..12 {
        assert!(eve.mac.take_bundle(&ada).one_time_prekey.is_some());
    }
    assert_about(wait(eve.mac.take_bundles(&ada)), 300);
    // That is no limit for others, or for other recipients.
    assert!(bob.mac.take_bundle(&ada).one_time_prekey.is_some());
    assert!(eve.mac.take_bundle(&bob).one_time_prekey.is_some());

    // Someone who keeps at it, here for 6 hours, gets one-time prekeys only up to the
    // recipient's limit.
    let mut got = 13;
    for _ in 0..6 {
        clock.advance(3600);
        for _ in 0..12 {
            let bundle = eve.mac.take_bundle(&ada);
            got += u32::from(bundle.one_time_prekey.is_some());
        }
    }
    // 50 at once, and 2 more for each hour.
    assert!((60..=64).contains(&got), "{got}");
    let left = ada.mac.upload(OneTimePrekeys::default());
    assert_eq!(left, (100 - got, 100 - got));
    // Others can still write to the account, with the last-resort prekey.
    let bundle = bob.mac.take_bundle(&ada);
    assert_eq!(bundle.one_time_prekey, None);
    assert_eq!(bundle.kem_prekey.id, 2);
}

// ---- Finding someone ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_recipient_is_found_by_name_and_address() {
    let (ada, bob) = (writer(), writer());
    let found = find(&bob.mac.session, &ada.account.identity).unwrap();
    let expected = Recipient {
        account_id: ada.id().clone(),
        device_list: ada.list.clone(),
    };
    assert_eq!(found, Some(expected));

    // Nobody, and an account without letters, get exactly the same answer.
    let without_letters = sign_up(new_identity());
    let answers = [&new_identity(), &without_letters.identity].map(|identity| {
        let body = json!({ "identity": identity }).to_string();
        let token = bob.mac.session.token.to_text();
        let url = server() + path::FIND_RECIPIENT;
        let answer = send("POST", &url, Some(&token), &body);
        (answer.status, answer.headers, answer.body)
    });
    assert_eq!(answers[0].2, r#"{"recipient":null}"#);
    assert_eq!(answers[0], answers[1]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn guessing_names_and_addresses_is_limited() {
    let _clock = Clock::hold();
    let (ada, bob, eve) = (writer(), writer(), writer());
    // The same limit whether or not someone is found.
    for _ in 0..10 {
        assert_eq!(find(&eve.mac.session, &new_identity()), Ok(None));
        assert!(
            find(&eve.mac.session, &ada.account.identity)
                .unwrap()
                .is_some()
        );
    }
    let seconds = wait(find(&eve.mac.session, &ada.account.identity));
    assert_about(seconds, 180);
    assert!(wait(find(&eve.mac.session, &new_identity())) <= seconds);
    // Moving elsewhere doesn't help, but someone else in the same place can still look.
    let home = ADDRESS.with_borrow(String::clone);
    move_to(new_address());
    wait(find(&eve.mac.session, &new_identity()));
    move_to(home);
    for _ in 0..20 {
        assert_eq!(find(&bob.mac.session, &new_identity()), Ok(None));
    }
    // Two accounts are all that one network gets.
    wait(find(&ada.mac.session, &new_identity()));
    move_to(new_address());
    assert_eq!(find(&ada.mac.session, &new_identity()), Ok(None));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn every_route_needs_a_session() {
    let routes = [
        path::REGISTER_DEVICE,
        path::PUBLISH_DEVICES,
        path::UPLOAD_PREKEYS,
        path::FIND_RECIPIENT,
        path::DEVICES,
        path::BUNDLES,
        path::SEND,
        path::RECEIVE,
        path::ACKNOWLEDGE,
        usage::PATH,
    ];
    for route in routes {
        let answer = send("POST", &(server() + route), None, "{}");
        assert_eq!(parse::<Value>(&answer).unwrap_err(), ApiError::Unauthorized);
    }
    let live = server() + live::PATH;
    let answer = send("GET", &live, None, "");
    assert_eq!(parse::<Value>(&answer).unwrap_err(), ApiError::Unauthorized);
    // With one, it still has to be a WebSocket.
    let token = sign_up(new_identity()).session.token.to_text();
    let answer = send("GET", &live, Some(&token), "");
    assert_eq!(
        parse::<Value>(&answer).unwrap_err(),
        ApiError::InvalidRequest
    );
}

// ---- Delivery ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_waits_for_each_device_until_it_acknowledges() {
    let (mut ada, bob) = (writer(), writer());
    let second = ada.add_mac(&keys(1));
    let mut letter = letter_to(&ada);
    letter.keys[1].kind = EnvelopeKind::Message;
    let now = || std::time::UNIX_EPOCH.elapsed().unwrap().as_secs();
    let before = now();
    assert_eq!(bob.mac.send(&letter), Ok(SendResponse::Accepted));
    // However long the test takes from here. The server may round its clock differently.
    let sent = before - 1..=now() + 1;

    // One body for both.
    let bodies = || ada.mailbox_sql("SELECT hex(from_account), length(ciphertext) FROM bodies");
    let stored = [vec![json!(hex(bob.id().as_bytes())), json!(BODY)]];
    assert_eq!(bodies(), stored);
    let sizes = ada.mailbox_sql("SELECT length(ciphertext), size FROM envelopes");
    assert_eq!(sizes, vec![vec![json!(KEY), json!(BODY + KEY)]; 2]);

    let mut received = Vec::new();
    for (mac, key) in [&ada.mac, &second].into_iter().zip(&letter.keys) {
        let letters = mac.receive();
        assert_eq!(letters.len(), 1);
        let waiting = &letters[0];
        assert_eq!(waiting.letter_id, letter.letter_id);
        assert_eq!((&waiting.from, waiting.from_device), (bob.id(), 1));
        assert_eq!(waiting.kind, key.kind);
        // Its own key and not the other's.
        assert_eq!(waiting.ciphertext, key.ciphertext.clone().into());
        assert_eq!(waiting.body.as_ref(), Some(&letter.body));
        assert!(sent.contains(&waiting.sent_at), "{sent:?}");
        received.push(waiting.id);
    }

    // It stays until the device itself acknowledges it, and only for that device.
    assert_eq!(ada.mac.receive().len(), 1);
    second.acknowledge(&received[..1]);
    assert_eq!(ada.mac.receive().len(), 1);
    ada.mac
        .acknowledge(&[received[0], received[1], 12345, u64::MAX]);
    ada.mac.acknowledge(&received[..1]);
    assert_eq!(ada.mac.receive(), []);
    assert_eq!(second.receive()[0].body.as_ref(), Some(&letter.body));
    // Someone else can't reach either queue.
    assert_eq!(bob.mac.receive(), []);
    // The body goes with the last envelope.
    assert_eq!(bodies(), stored);
    second.acknowledge(&received);
    assert_eq!(second.receive(), []);
    assert_eq!(bodies(), Vec::<Vec<Value>>::new());
    assert_eq!(bob.mac.send(&letter), Ok(SendResponse::Accepted));
    assert_eq!(ada.mailbox_count("envelopes"), 0);
    assert_eq!(ada.mailbox_count("bodies"), 0);

    let too_many = AcknowledgeRequest {
        ids: vec![1; MAX_ACKNOWLEDGED + 1],
    };
    let answer = post_as::<AcknowledgeResponse>(&second.session, path::ACKNOWLEDGE, &too_many);
    assert_eq!(answer, Err(ApiError::InvalidRequest));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_sent_twice_arrives_once() {
    let (ada, bob, eve) = (writer(), writer(), writer());
    let letter = letter_to(&ada);
    // Also when both attempts run at the same time.
    for answer in at_once(|_| bob.mac.send(&letter)) {
        assert_eq!(answer, Ok(SendResponse::Accepted));
    }
    let letters = ada.mac.receive();
    assert_eq!(letters.len(), 1);

    ada.mac.acknowledge(&[letters[0].id]);
    assert_eq!(bob.mac.send(&letter), Ok(SendResponse::Accepted));
    // Encrypted again, as after a lost answer and a changed list.
    let again = SendRequest {
        letter_id: letter.letter_id.clone(),
        ..letter_to(&ada)
    };
    assert_eq!(bob.mac.send(&again), Ok(SendResponse::Accepted));
    assert_eq!(ada.mac.receive(), []);

    // Someone else who uses the same id can't stop a letter with it, or be stopped.
    assert_eq!(eve.mac.send(&letter), Ok(SendResponse::Accepted));
    assert_eq!(ids(&ada.mac.receive()), [letter.letter_id.clone()]);
    // Nor do they get each other's body.
    let same_id = SendRequest {
        letter_id: letter.letter_id.clone(),
        ..letter_to(&ada)
    };
    let zoe = writer();
    assert_eq!(zoe.mac.send(&same_id), Ok(SendResponse::Accepted));
    let letters = ada.mac.receive();
    let bodies: Vec<_> = letters.iter().map(|letter| letter.body.clone()).collect();
    assert_eq!(bodies, [Some(letter.body), Some(same_id.body.clone())]);
    ada.mac.acknowledge(&[letters[0].id]);
    assert_eq!(ada.mac.receive()[0].body, Some(same_id.body));
}

/// Letters that waited while the server was updated, and apps that haven't been.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn letters_from_before_there_were_bodies() {
    let (ada, bob) = (writer(), writer());
    assert_eq!(bob.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    let from = hex(bob.id().as_bytes());
    ada.mailbox_sql(&format!(
        "INSERT INTO envelopes (device, letter_id, from_account, from_device, sent_at,
           handshake, size, ciphertext)
         VALUES (1, zeroblob(16), x'{from}', 1, unixepoch(), 0, 5000, zeroblob(5000))"
    ));
    assert_eq!(bob.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    let letters = ada.mac.receive();
    let has_body: Vec<_> = letters.iter().map(|letter| letter.body.is_some()).collect();
    assert_eq!(has_body, [true, false, true]);
    assert_eq!(letters[1].ciphertext.as_bytes(), [0; 5000]);
    ada.mac.acknowledge(&[letters[1].id]);
    assert_eq!(ada.mac.receive().len(), 2);
    assert_eq!(ada.mailbox_count("bodies"), 2);

    // An old app hears that this makes no sense, and keeps its letter.
    let mut json = serde_json::to_value(letter_to(&ada)).unwrap();
    let request = json.as_object_mut().unwrap();
    request.remove("body");
    let keys = request.remove("keys").unwrap();
    request.insert("envelopes".into(), keys);
    let answer = post_as::<SendResponse>(&bob.mac.session, path::SEND, &json);
    assert_eq!(answer, Err(ApiError::InvalidRequest));
    assert_eq!(ada.mac.receive().len(), 2);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn simultaneous_letters_all_arrive() {
    let (mut ada, bob, eve) = (writer(), writer(), writer());
    let second = ada.add_mac(&keys(1));
    let sent = at_once(|i| {
        let letter = letter_to(&ada);
        let sender = [&bob, &eve][i % 2];
        assert_eq!(sender.mac.send(&letter), Ok(SendResponse::Accepted));
        *letter.letter_id.as_bytes()
    });
    let sent: BTreeSet<_> = sent.into_iter().collect();
    for mac in [&ada.mac, &second] {
        let letters = mac.receive();
        assert!(letters.is_sorted_by(|a, b| a.id < b.id));
        let arrived: BTreeSet<_> = letters.iter().map(|l| *l.letter_id.as_bytes()).collect();
        assert_eq!((letters.len(), &arrived), (8, &sent));
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_for_an_old_device_list_is_refused() {
    let (mut ada, bob) = (writer(), writer());
    let old = letter_to(&ada);
    let second = ada.add_mac(&keys(1));
    let changed = SendResponse::DevicesChanged {
        device_list: ada.list.clone(),
    };
    assert_eq!(bob.mac.send(&old), Ok(changed.clone()));
    assert_eq!(ada.mac.receive(), []);
    // The same letter, made for the new list.
    let new = SendRequest {
        letter_id: old.letter_id.clone(),
        ..letter_to(&ada)
    };
    assert_eq!(bob.mac.send(&new), Ok(SendResponse::Accepted));
    assert_eq!(ids(&second.receive()), [old.letter_id]);

    // The right version, but not exactly its devices.
    for devices in [&[1][..], &[1, 3], &[1, 2, 3], &[], &[1, 1]] {
        let letter = SendRequest {
            keys: devices.iter().map(|&d| key(d, 10)).collect(),
            ..letter_to(&ada)
        };
        assert_eq!(bob.mac.send(&letter), Err(ApiError::InvalidRequest));
    }
    assert_eq!((ada.mac.receive().len(), second.receive().len()), (1, 1));
    // Nothing is left of those that were refused.
    assert_eq!(ada.mailbox_count("bodies"), 1);

    // The mailbox makes up for an update it missed.
    ada.mailbox_sql("UPDATE listed SET version = 1, numbers = '[1]'");
    let first_list = letter_for(&next(&ada.list, &[ada.mac.listed()]));
    let first_list = SendRequest {
        list_version: 1,
        ..first_list
    };
    assert_eq!(bob.mac.send(&first_list), Ok(changed));
    assert_eq!(bob.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    assert_eq!(second.receive().len(), 2);

    // Without letters turned on there is no list to go by.
    let nobody = SendRequest {
        to: sign_up(new_identity()).session.account_id,
        ..letter_to(&ada)
    };
    assert_eq!(bob.mac.send(&nobody), Ok(SendResponse::NoRecipient));
    // The sender needs a listed device too.
    let stranger = sign_up(new_identity()).session;
    let answer = post_as::<SendResponse>(&stranger, path::SEND, &letter_to(&ada));
    assert_eq!(answer, Err(ApiError::InvalidRequest));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn no_letter_slips_past_a_device_that_is_being_added() {
    let (mut ada, bob) = (writer(), writer());
    let first = ada.mac.clone();
    let newcomer = register_new(&ada.another_session());
    let (old_list, new_list) = (
        ada.list.clone(),
        next(&ada.list, &[first.listed(), newcomer.listed()]),
    );
    let new_keys = keys(1);
    let answers = at_once(|i| {
        if i == 0 {
            let answer = publish(&newcomer.session, &new_list, None, Some(&new_keys));
            assert_eq!(answer, Ok(PublishDevicesResponse::Published));
            return vec![];
        }
        // Each sends until it hears about the new list, and then once for that.
        let mut accepted = Vec::new();
        let mut list = old_list.clone();
        loop {
            let letter = letter_for(&list);
            match bob.mac.send(&letter).unwrap() {
                SendResponse::Accepted => accepted.push((letter.list_version, letter.letter_id)),
                SendResponse::DevicesChanged { device_list } => list = device_list,
                other => panic!("{other:?}"),
            }
            if accepted.len() == 6 || accepted.last().is_some_and(|(version, _)| *version == 2) {
                return accepted;
            }
        }
    });
    ada.list = new_list;
    let accepted: Vec<_> = answers.into_iter().flatten().collect();
    let for_list = |versions: &[u64]| -> BTreeSet<_> {
        (accepted
            .iter()
            .filter(|(version, _)| versions.contains(version)))
        .map(|(_, id)| *id.as_bytes())
        .collect()
    };
    let arrived = |mac: &Mac| -> BTreeSet<_> {
        (mac.receive().iter())
            .map(|l| *l.letter_id.as_bytes())
            .collect()
    };
    assert_eq!(arrived(&first), for_list(&[1, 2]));
    assert_eq!(arrived(&newcomer), for_list(&[2]));
    // Once the list has been published, no letter for the old one gets through.
    let late = bob.mac.send(&letter_for(&old_list)).unwrap();
    assert!(matches!(late, SendResponse::DevicesChanged { .. }));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_largest_letters_arrive_page_by_page() {
    let (mut ada, bob) = (writer(), writer());
    let second = ada.add_mac(&keys(1));
    let large = || {
        let mut letter = letter_to(&ada);
        letter.body = body(LetterBody::MAX_LEN);
        for key in &mut letter.keys {
            *key = self::key(key.device, KeyCiphertext::MAX_LEN);
        }
        letter
    };
    // The third is just large enough to need another page.
    let mut third = letter_to(&ada);
    third.body = body(MAX_RECEIVED_BYTES - 2 * (LetterBody::MAX_LEN + KeyCiphertext::MAX_LEN));
    let letters = [large(), large(), third];
    for letter in &letters {
        assert_eq!(bob.mac.send(letter), Ok(SendResponse::Accepted));
    }
    let page = second.receive_after(0).unwrap();
    assert_eq!((page.letters.len(), page.more), (2, true));
    for (waiting, sent) in page.letters.iter().zip(&letters) {
        assert!(waiting.ciphertext == sent.keys[1].ciphertext.clone().into());
        assert!(waiting.body.as_ref() == Some(&sent.body));
    }
    // The next page starts after the last letter, whether or not that was acknowledged.
    let last = page.letters[1].id;
    let page = second.receive_after(last).unwrap();
    assert_eq!((page.letters.len(), page.more), (1, false));
    assert_eq!(page.letters[0].letter_id, letters[2].letter_id);
    assert_eq!(second.receive_after(u64::MAX).unwrap().letters, []);

    // One byte more is too much.
    let text = |max: usize| "A".repeat((max + 1).div_ceil(3) * 4);
    let mut long_body = serde_json::to_value(letter_to(&ada)).unwrap();
    long_body["body"] = text(LetterBody::MAX_LEN).into();
    let mut long_key = serde_json::to_value(letter_to(&ada)).unwrap();
    long_key["keys"][0]["ciphertext"] = text(KeyCiphertext::MAX_LEN).into();
    for json in [long_body, long_key] {
        let answer = post_as::<SendResponse>(&bob.mac.session, path::SEND, &json);
        assert_eq!(answer, Err(ApiError::InvalidRequest));
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_queue_has_a_limit() {
    let (mut ada, bob, eve) = (writer(), writer(), writer());
    let second = ada.add_mac(&keys(1));
    // Puts letters into the second device's queue.
    let fill = |count: u32, from: &str, size: u32| {
        ada.mailbox_sql(&format!(
            "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {count})
             INSERT INTO envelopes (device, letter_id, from_account, from_device, sent_at,
               handshake, size, ciphertext)
             SELECT 2, zeroblob(16), x'{from}', 1, unixepoch(), 0, {size}, x'00' FROM n"
        ));
    };
    let (bob_id, someone) = (hex(bob.id().as_bytes()), "00".repeat(16));
    let clear = || ada.mailbox_sql("DELETE FROM envelopes");
    let letter = letter_to(&ada);

    // 100 letters from one account.
    fill(99, &bob_id, 1);
    assert_eq!(bob.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    assert_eq!(bob.mac.send(&letter), Ok(SendResponse::MailboxFull));
    assert_eq!(eve.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    // The first device had room, but gets nothing that the second doesn't get.
    assert_eq!(ada.mac.receive().len(), 2);
    // A page has at most 100, and the refused letter can be sent once there is room.
    let page = second.receive_after(0).unwrap();
    assert_eq!((page.letters.len(), page.more), (100, true));
    second.acknowledge(&[page.letters[0].id]);
    assert_eq!(bob.mac.send(&letter), Ok(SendResponse::Accepted));

    // 20 MB from one account. The body counts for each device, which has to download it.
    let size = (BODY + KEY) as u32;
    clear();
    fill(1, &bob_id, 20_000_000 - size + 1);
    assert_eq!(
        bob.mac.send(&letter_to(&ada)),
        Ok(SendResponse::MailboxFull)
    );
    assert_eq!(eve.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));

    // 1000 letters and 100 MB from everyone.
    clear();
    fill(1000, &someone, 1);
    assert_eq!(
        eve.mac.send(&letter_to(&ada)),
        Ok(SendResponse::MailboxFull)
    );
    clear();
    fill(1, &someone, 100_000_000 - size + 1);
    assert_eq!(
        eve.mac.send(&letter_to(&ada)),
        Ok(SendResponse::MailboxFull)
    );
    clear();
    fill(1, &someone, 100_000_000 - size);
    assert_eq!(eve.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
}

fn usage_of(who: &Writer) -> Result<UsageResponse, ApiError> {
    post_as(&who.mac.session, usage::PATH, &UsageRequest {})
}

/// How many letters the server says that someone has sent.
fn sent_by(who: &Writer) -> u64 {
    let letters = usage_of(who).unwrap().letters;
    assert_eq!(letters.limit, 100);
    letters.used
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_sends_100_letters_a_day() {
    let clock = Clock::hold();
    let (ada, bob, eve) = (writer(), writer(), writer());
    // All to one person, and many at the same time. None gets past the limit.
    let answers = at_once(|_| {
        let send = |_| {
            let letter = letter_to(&ada);
            let answer = eve.mac.send(&letter);
            (letter, answer)
        };
        (0..13).map(send).collect::<Vec<_>>()
    });
    let (accepted, refused): (Vec<_>, Vec<_>) = (answers.into_iter().flatten())
        .partition(|(_, answer)| *answer == Ok(SendResponse::Accepted));
    assert_eq!((accepted.len(), refused.len()), (100, 4));
    for (_, answer) in refused {
        assert_about(wait(answer), 864);
    }
    assert_eq!(sent_by(&eve), 100);

    // It doesn't matter to whom, or how old the account is. Others can still write.
    wait(eve.mac.send(&letter_to(&bob)));
    make_older(&eve.mac.session, 98);
    wait(eve.mac.send(&letter_to(&bob)));
    assert_eq!(bob.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));

    // A Mac that lost the answer hears that its letter was accepted.
    for (letter, _) in [&accepted[0], &accepted[99]] {
        assert_eq!(eve.mac.send(letter), Ok(SendResponse::Accepted));
    }
    // But not for someone else's letter with the same id, or for another recipient.
    let same_id = |to: &Writer| SendRequest {
        letter_id: accepted[0].0.letter_id.clone(),
        ..letter_to(to)
    };
    wait(eve.mac.send(&same_id(&bob)));
    assert_eq!(bob.mac.send(&same_id(&ada)), Ok(SendResponse::Accepted));
    assert_eq!(sent_by(&eve), 100);

    // Ada's Mac takes the letters, and eve's come back one after the other.
    let received = ada.mac.receive_after(0).unwrap().letters;
    ada.mac
        .acknowledge(&received.iter().map(|l| l.id).collect::<Vec<_>>());
    clock.advance(864);
    assert_eq!(eve.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    wait(eve.mac.send(&letter_to(&ada)));
    clock.advance(12 * 3600);
    assert_eq!(sent_by(&eve), 50);
    clock.advance(12 * 3600);
    assert_eq!(sent_by(&eve), 0);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_counts_once_and_only_if_it_was_accepted() {
    let _clock = Clock::hold();
    let (mut ada, bob, eve) = (writer(), writer(), writer());
    ada.add_mac(&keys(1));
    // However large it is, however many Macs it goes to and however often it is repeated.
    let mut large = letter_to(&ada);
    large.body = body(LetterBody::MAX_LEN);
    for (count, letter) in [(1, letter_to(&ada)), (2, large)] {
        for _ in 0..3 {
            assert_eq!(eve.mac.send(&letter), Ok(SendResponse::Accepted));
            assert_eq!(sent_by(&eve), count);
        }
    }

    // Not if it couldn't be delivered.
    let mut old = letter_to(&ada);
    old.list_version = 9;
    let answer = eve.mac.send(&old).unwrap();
    assert!(matches!(answer, SendResponse::DevicesChanged { .. }));
    let mut wrong = letter_to(&ada);
    wrong.keys.pop();
    assert_eq!(eve.mac.send(&wrong), Err(ApiError::InvalidRequest));
    let nobody = SendRequest {
        to: sign_up(new_identity()).session.account_id,
        ..letter_to(&ada)
    };
    assert_eq!(eve.mac.send(&nobody), Ok(SendResponse::NoRecipient));
    ada.mailbox_sql("UPDATE envelopes SET size = 20000000");
    assert_eq!(
        eve.mac.send(&letter_to(&ada)),
        Ok(SendResponse::MailboxFull)
    );
    // Nor if the mailbox failed.
    bob.mailbox_sql("DROP TABLE bodies");
    assert_eq!(eve.mac.send(&letter_to(&bob)), Err(ApiError::Internal));
    assert_eq!(sent_by(&eve), 2);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn attempts_to_send_are_limited() {
    let _clock = Clock::hold();
    let (ada, eve) = (writer(), writer());
    let mut old = letter_to(&ada);
    old.list_version = 9;
    // 600 an hour. One is back every 6 seconds, also while this runs.
    let start = Instant::now();
    let delivered_nothing = at_once(|_| {
        let attempt = || match eve.mac.send(&old) {
            Ok(SendResponse::DevicesChanged { .. }) => true,
            refused => {
                assert!(wait(refused) <= 6);
                false
            }
        };
        (0..).take_while(|_| attempt()).count()
    });
    let count = delivered_nothing.into_iter().sum::<usize>();
    let back = start.elapsed().as_secs() as usize / 6 + 1;
    assert!((600..=600 + back).contains(&count), "{count}");
    // None of them was a letter.
    assert_eq!(sent_by(&eve), 0);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn asking_what_was_sent_uses_nothing_up() {
    let _clock = Clock::hold();
    let (ada, eve) = (writer(), writer());
    assert_eq!(sent_by(&eve), 0);
    assert_eq!(eve.mac.send(&letter_to(&ada)), Ok(SendResponse::Accepted));
    for _ in 0..20 {
        assert_eq!(sent_by(&eve), 1);
    }
    // Nobody else is told.
    assert_eq!(sent_by(&ada), 0);

    // Asking has a limit of its own.
    let refused = (0..130).find_map(|_| usage_of(&ada).err());
    assert_about(wait(Err::<(), _>(refused.unwrap())), 30);
    assert_eq!(ada.mac.send(&letter_to(&eve)), Ok(SendResponse::Accepted));
}

/// Mailboxes share their storage as well.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn new_accounts_send_a_limited_number_of_bytes() {
    let _clock = Clock::hold();
    move_to("2001:db8:90:100::1");
    let mut ada = writer();
    // A second Mac hardly costs the sender anything, because the body is stored once.
    ada.add_mac(&keys(1));
    let mut writers = Vec::new();
    for i in 0..5 {
        move_to(format!("2001:db8:90:{}00::1", i + 2));
        writers.push(writer());
    }
    let large = || {
        let mut letter = letter_to(&ada);
        letter.body = body(LetterBody::MAX_LEN);
        letter
    };
    // 50 MB for all new accounts of a network. A letter that isn't queued gives its bytes back.
    let mut sent = 0;
    let refused = loop {
        let mac = &writers[sent / 8].mac;
        let mut old = large();
        old.list_version = 9;
        if let Err(refused) = mac.send(&old) {
            break Err::<(), _>(refused);
        }
        let letter = large();
        assert_eq!(mac.send(&letter), Ok(SendResponse::Accepted));
        assert_eq!(mac.send(&letter), Ok(SendResponse::Accepted));
        sent += 1;
    };
    assert_eq!(sent, 50_000_000 / (LetterBody::MAX_LEN + 2 * KEY));
    wait(refused);
    // An account that is older than 98 days isn't held up.
    let last = &writers[4];
    make_older(&last.mac.session, 98);
    assert_eq!(last.mac.send(&large()), Ok(SendResponse::Accepted));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_that_waited_90_days_is_deleted() {
    let (ada, bob) = (writer(), writer());
    let (old, not_quite) = (letter_to(&ada), letter_to(&ada));
    bob.mac.send(&old).unwrap();
    bob.mac.send(&not_quite).unwrap();
    assert_eq!(LONGEST_WAIT.as_secs(), 90 * 86400);
    assert_eq!(ada.mailbox_count("bodies"), 2);
    // Moves the letters into the past. The next letter sets the alarm by the oldest one.
    ada.mailbox_sql("UPDATE envelopes SET sent_at = sent_at - 90 * 86400 WHERE id = 1");
    ada.mailbox_sql("UPDATE envelopes SET sent_at = sent_at - 90 * 86400 + 600 WHERE id = 2");
    let new = letter_to(&ada);
    bob.mac.send(&new).unwrap();

    // Looks into the mailbox, because the alarm has to do it without anyone asking.
    let start = Instant::now();
    while ada.mailbox_count("envelopes") == 3 {
        assert!(
            start.elapsed() < Duration::from_secs(20),
            "the alarm didn't run"
        );
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(
        ids(&ada.mac.receive()),
        [not_quite.letter_id, new.letter_id.clone()]
    );
    assert_eq!(ada.mailbox_count("bodies"), 2);

    // The alarm is set again, for the next oldest.
    ada.mailbox_sql("UPDATE envelopes SET sent_at = sent_at - 600 WHERE id = 2");
    bob.mac.send(&old).unwrap();
    let start = Instant::now();
    while ada.mailbox_count("envelopes") == 2 {
        assert!(
            start.elapsed() < Duration::from_secs(20),
            "the alarm didn't run"
        );
        thread::sleep(Duration::from_millis(50));
    }
    // Sending the expired letter again, as just now, doesn't deliver it.
    assert_eq!(ids(&ada.mac.receive()), [new.letter_id]);
    assert_eq!(ada.mailbox_count("bodies"), 1);
}

// ---- The live connection ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn connected_macs_hear_about_letters() {
    let (mut ada, bob) = (writer(), writer());
    let second = ada.add_mac(&keys(1));
    let mut sockets = [ada.mac.connect(), second.connect()];
    let mut bobs = bob.mac.connect();
    for socket in &mut sockets {
        socket.assert_quiet();
    }

    let letter = letter_to(&ada);
    bob.mac.send(&letter).unwrap();
    for socket in &mut sockets {
        // Nothing about the letter, not even whose it is.
        assert_eq!(socket.text(), r#"{"event":"letter_waiting"}"#);
    }
    // Not for a letter that has already arrived, or one that was refused.
    bob.mac.send(&letter).unwrap();
    let mut refused = letter_to(&ada);
    refused.list_version = 1;
    bob.mac.send(&refused).unwrap();
    for socket in &mut sockets {
        socket.assert_quiet();
    }
    bobs.assert_quiet();

    // What a client says is ignored.
    sockets[0].0.send(Message::text("hello")).unwrap();
    sockets[0].assert_quiet();
    // A Mac that goes away doesn't stop the others from hearing.
    let [mut first, second_socket] = sockets;
    drop(second_socket);
    bob.mac.send(&letter_to(&ada)).unwrap();
    assert_eq!(first.event(), Event::LetterWaiting);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_live_connection_belongs_to_a_session() {
    let mut ada = writer();
    let second = ada.add_mac(&keys(1));
    let (mut first_socket, mut other) = (ada.mac.connect(), second.connect());

    // Connecting again, as after sleep, replaces the old connection.
    let mut newer = ada.mac.connect();
    assert_eq!(first_socket.close_code(), live::CLOSED_REPLACED);
    newer.assert_quiet();

    sign_out(&ada.mac.session).unwrap();
    assert_eq!(newer.close_code(), live::CLOSED_SESSION_ENDED);
    assert!(Socket::open(&ada.mac.session).is_err_and(|status| status == 401));
    other.assert_quiet();

    // It works without letters too, for a Mac that only syncs notes.
    let account = sign_up(new_identity());
    Socket::open(&account.session).unwrap().assert_quiet();

    // The Mac can close it itself.
    other.0.close(None).unwrap();
    let answer = other.0.read();
    assert!(matches!(answer, Ok(Message::Close(_))), "{answer:?}");
}
