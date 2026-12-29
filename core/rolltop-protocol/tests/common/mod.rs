//! Simulated accounts and devices, and the parts of the server that hand out prekeys and
//! device lists.

// Each test file compiles its own copy of this module and uses only some of it.
#![allow(dead_code)]

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::rc::Rc;
use std::time::{Duration, SystemTime};

use rolltop_protocol::*;

/// Account ids as Rolltop makes them: 16 bytes as base64url.
pub const ADA: &str = "AQEBAQEBAQEBAQEBAQEBAQ";
pub const BEN: &str = "AgICAgICAgICAgICAgICAg";
pub const CAT: &str = "AwMDAwMDAwMDAwMDAwMDAw";
pub const DAN: &str = "BAQEBAQEBAQEBAQEBAQEBA";
pub const EVE: &str = "BQUFBQUFBQUFBQUFBQUFBQ";
pub const MAL: &str = "BgYGBgYGBgYGBgYGBgYGBg";

pub const NOW: SystemTime = SystemTime::UNIX_EPOCH;
/// The longest time a letter waits on this server.
pub const LONGEST_WAIT: Duration = Duration::from_secs(90 * 24 * 60 * 60);

pub fn days(n: u64) -> SystemTime {
    NOW + Duration::from_secs(n * 24 * 60 * 60)
}

pub fn address(account: &str, device: u8) -> DeviceAddress {
    DeviceAddress::new(account, device).unwrap()
}

/// An account: the key its Macs share, and the device list on the server.
pub struct Account {
    pub id: String,
    pub identity: AccountIdentity,
    published: RefCell<Option<SignedDeviceList>>,
}

impl Account {
    pub fn new(id: &str) -> Rc<Self> {
        Rc::new(Self {
            id: id.into(),
            identity: AccountIdentity::generate(),
            published: RefCell::default(),
        })
    }

    pub fn list(&self) -> SignedDeviceList {
        self.published.borrow().clone().expect("no list yet")
    }

    /// Puts a list on the server.
    pub fn publish(&self, list: SignedDeviceList) {
        *self.published.borrow_mut() = Some(list);
    }
}

/// The bodies of all letters in this test, which the server keeps under their ids.
fn bodies() -> &'static std::thread::LocalKey<RefCell<BTreeMap<[u8; 16], Vec<u8>>>> {
    thread_local! {
        static BODIES: RefCell<BTreeMap<[u8; 16], Vec<u8>>> = RefCell::default();
    }
    &BODIES
}

/// The body that the server has for an envelope.
pub fn body(envelope: &Envelope) -> Vec<u8> {
    bodies().with_borrow(|bodies| bodies[&envelope.letter_id].clone())
}

/// Encrypts a letter with an id of its own, and brings its body to the server.
pub fn encrypt(
    storage: &mut dyn SessionStorage,
    to: &[DeviceAddress],
    letter: &[u8],
    now: SystemTime,
) -> Result<Vec<Envelope>> {
    let id = bodies().with_borrow(|bodies| (bodies.len() as u128 + 1).to_be_bytes());
    let encrypted = SignalSessions.encrypt(storage, to, &id, letter, now)?;
    assert_eq!(encrypted.envelopes.len(), to.len());
    bodies().with_borrow_mut(|bodies| bodies.insert(id, encrypted.body));
    Ok(encrypted.envelopes)
}

/// Decrypts a letter with the body that the server has for it.
pub fn decrypt(
    storage: &mut dyn SessionStorage,
    envelope: &Envelope,
    now: SystemTime,
) -> Result<Received> {
    let body = body(envelope);
    SignalSessions.decrypt(storage, envelope, Some(&body), now, LONGEST_WAIT)
}

/// The real account with this id. Each test has its own.
pub fn account(id: &str) -> Rc<Account> {
    thread_local! {
        static ACCOUNTS: RefCell<BTreeMap<String, Rc<Account>>> = RefCell::default();
    }
    ACCOUNTS.with_borrow_mut(|accounts| {
        let account = accounts.entry(id.into());
        account.or_insert_with(|| Account::new(id)).clone()
    })
}

/// A Mac, with what it has published to the server.
pub struct Mac {
    pub account: Rc<Account>,
    pub address: DeviceAddress,
    pub storage: MemoryStorage,
    pub identity: DeviceIdentity,
    pub published: DevicePrekeys,
}

impl Mac {
    /// A Mac on its account's device list, in place of any other with the same number.
    pub fn new(id: &str, device: u8, one_time: u16) -> Self {
        Self::listed(&account(id), device, one_time)
    }

    pub fn listed(account: &Rc<Account>, device: u8, one_time: u16) -> Self {
        let mut mac = Self::unlisted(account, device, one_time);
        let list = account.published.borrow().clone();
        if let Some(list) = list {
            mac.learn(&list).unwrap();
            if list.identity_key(device).is_some() {
                mac.remove(device);
            }
        }
        let list = SignalSessions
            .add_this_device(&mac.storage, &account.identity)
            .unwrap();
        mac.learn(&list).unwrap();
        account.publish(list);
        mac
    }

    /// A Mac at one of the account's addresses that isn't on its device list, such as one
    /// the server made up.
    pub fn unlisted(account: &Rc<Account>, device: u8, one_time: u16) -> Self {
        let address = address(&account.id, device);
        let mut storage = MemoryStorage::default();
        let identity = SignalSessions
            .create_device(&mut storage, &address, &account.identity)
            .unwrap();
        let published = SignalSessions
            .create_prekeys(&mut storage, one_time)
            .unwrap();
        Self {
            account: account.clone(),
            address,
            storage,
            identity,
            published,
        }
    }

    /// Takes a device list from the server.
    pub fn learn(&mut self, list: &SignedDeviceList) -> Result<DeviceListUpdate> {
        self.learn_at(list, NOW)
    }

    pub fn learn_at(
        &mut self,
        list: &SignedDeviceList,
        now: SystemTime,
    ) -> Result<DeviceListUpdate> {
        SignalSessions.update_devices(&mut self.storage, list.account(), list, now)
    }

    /// Takes a device off this Mac's account.
    pub fn remove(&mut self, device: u8) {
        let list = SignalSessions
            .remove_device(&self.storage, &self.account.identity, device)
            .unwrap();
        self.learn(&list).unwrap();
        self.account.publish(list);
    }

    /// What the server gives a sender: one-time prekeys while there are any, then the
    /// last-resort one.
    pub fn bundle(&mut self) -> PrekeyBundle {
        let one_time = &mut self.published.one_time;
        PrekeyBundle {
            identity_key: self.identity.identity_key.clone(),
            registration_id: self.identity.registration_id,
            signed_prekey: self.published.signed_prekey.clone(),
            kem_prekey: one_time
                .kem_prekeys
                .pop()
                .unwrap_or_else(|| self.published.last_resort_kem_prekey.clone()),
            one_time_prekey: one_time.prekeys.pop(),
        }
    }

    /// Fetches the device list, then starts a session.
    pub fn start_session(&mut self, to: &mut Mac) -> Result<Peer> {
        self.learn(&to.account.list())?;
        self.start_session_only(to)
    }

    pub fn start_session_only(&mut self, to: &mut Mac) -> Result<Peer> {
        let bundle = to.bundle();
        SignalSessions.start_session(&mut self.storage, &to.address, &bundle, NOW)
    }

    pub fn encrypt(&mut self, to: &Mac, letter: &str) -> Result<Envelope> {
        let to = [to.address.clone()];
        Ok(encrypt(&mut self.storage, &to, letter.as_bytes(), NOW)?.remove(0))
    }

    /// Fetches the sender's device list, then decrypts.
    pub fn decrypt(&mut self, envelope: &Envelope) -> Result<String> {
        self.learn(&account(envelope.from.account()).list())?;
        let received = self.decrypt_only(envelope, NOW)?;
        Ok(String::from_utf8(received.letter.letter.to_vec()).unwrap())
    }

    pub fn decrypt_only(&mut self, envelope: &Envelope, now: SystemTime) -> Result<Received> {
        let received = decrypt(&mut self.storage, envelope, now)?;
        assert_eq!(received.letter.from, envelope.from);
        assert_eq!(received.letter.id, envelope.letter_id);
        assert_eq!(self.storage.letters.last(), Some(&received.letter));
        Ok(received)
    }

    /// The letters saved so far.
    pub fn inbox(&self) -> Vec<&str> {
        let letters = self.storage.letters.iter();
        letters
            .map(|l| std::str::from_utf8(&l.letter).unwrap())
            .collect()
    }

    /// The names of the saved records that start with `prefix`.
    pub fn records(&self, prefix: &str) -> Vec<&str> {
        let names = self.storage.records.keys().map(RecordName::as_str);
        names.filter(|name| name.starts_with(prefix)).collect()
    }
}

/// Two devices that have written to each other, so neither sends handshakes any more.
pub fn connected() -> (Mac, Mac) {
    let mut ada = Mac::new(ADA, 1, 5);
    let mut ben = Mac::new(BEN, 1, 5);
    ada.start_session(&mut ben).unwrap();
    let hello = ada.encrypt(&ben, "hello").unwrap();
    ben.decrypt(&hello).unwrap();
    let answer = ben.encrypt(&ada, "hello back").unwrap();
    ada.decrypt(&answer).unwrap();
    (ada, ben)
}
