//! A server for letters in memory that follows the protocol in `rolltop-wire`, and people
//! with Macs that have real vaults and keys.

// Each test file is a crate of its own, and none uses everything here.
#![allow(dead_code)]

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::ops::Deref;

use rolltop_client::{Error as ClientError, Result as ClientResult};
use rolltop_crypto::AccountMasterKey;
use rolltop_letters::{Error, Letters, Report, Server, To, Waiting};
use rolltop_vault::mail::{Letter, Mailbox};
use rolltop_vault::{SharedVault, Vault};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::*;
use rolltop_wire::{Address, ApiError, Identity, Name};
use serde::{Deserialize, Serialize};

#[path = "../../../rolltop-sync/tests/common/mod.rs"]
pub mod syncing;

pub use syncing::{Mac, Online, Time};

// ---- The server ----

#[derive(Clone)]
struct Prekeys {
    registration_id: u32,
    signed: SignedPrekeys,
    prekeys: VecDeque<Prekey>,
    kem_prekeys: VecDeque<SignedPrekey>,
    last_id: u32,
}

impl Prekeys {
    fn add(&mut self, new: OneTimePrekeys) {
        let last = self.last_id;
        for prekey in new.prekeys.into_iter().filter(|p| p.id > last) {
            self.last_id = self.last_id.max(prekey.id);
            if self.prekeys.len() < MAX_ONE_TIME_PREKEYS {
                self.prekeys.push_back(prekey);
            }
        }
        for prekey in new.kem_prekeys.into_iter().filter(|p| p.id > last) {
            self.last_id = self.last_id.max(prekey.id);
            if self.kem_prekeys.len() < MAX_ONE_TIME_PREKEYS {
                self.kem_prekeys.push_back(prekey);
            }
        }
    }
}

#[derive(Default)]
struct Account {
    identity: Option<Identity>,
    letters: Option<LetterAccount>,
    last_number: u8,
    /// Which session acts as which device.
    sessions: HashMap<u32, u8>,
    prekeys: BTreeMap<u8, Prekeys>,
    queues: BTreeMap<u8, Vec<WaitingLetter>>,
}

impl Account {
    fn list(&self) -> Option<ListContents> {
        self.letters.as_ref()?.device_list.read()
    }

    fn listed_device(&self, session: u32) -> ClientResult<u8> {
        let device = self.sessions.get(&session).copied();
        let list = self.list();
        device
            .filter(|device| list.is_some_and(|list| list.identity_key(*device).is_some()))
            .ok_or(ClientError::Api(ApiError::InvalidRequest))
    }
}

#[derive(Default)]
pub struct World {
    accounts: HashMap<AccountId, Account>,
    accepted: HashSet<(AccountId, LetterId)>,
    last_id: u64,
    /// Everybody's mailbox takes no more letters.
    pub is_full: bool,
    /// Every letter that a mailbox accepted.
    pub deliveries: usize,
    /// Makes requests with this name fail with `RateLimited`.
    pub is_limited: Option<&'static str>,
    /// Every request to send a letter, also those that were refused.
    pub sent: Vec<SendRequest>,
    /// Device lists to show instead of the real ones.
    pub lies: HashMap<AccountId, DeviceList>,
    pub requests: Vec<&'static str>,
    pub page_len: usize,
}

impl World {
    pub fn queue(&mut self, account: &AccountId, device: u8) -> &mut Vec<WaitingLetter> {
        let account = self.accounts.get_mut(account).unwrap();
        account.queues.entry(device).or_default()
    }

    pub fn waiting(&self) -> usize {
        let queues = self.accounts.values().flat_map(|a| a.queues.values());
        queues.map(Vec::len).sum()
    }

    pub fn sealed_identity(&self, account: &AccountId) -> SealedIdentity {
        let account = &self.accounts[account];
        account.letters.as_ref().unwrap().sealed_identity.clone()
    }

    pub fn device_list(&self, account: &AccountId) -> DeviceList {
        let account = &self.accounts[account];
        account.letters.as_ref().unwrap().device_list.clone()
    }

    /// How many one-time prekeys a device has left.
    pub fn prekeys(&self, account: &AccountId, device: u8) -> usize {
        self.accounts[account].prekeys[&device].prekeys.len()
    }

    pub fn signed_prekey(&self, account: &AccountId, device: u8) -> u32 {
        let prekeys = &self.accounts[account].prekeys[&device];
        prekeys.signed.signed_prekey.id
    }

    /// As if the account had been deleted, or never turned on letters.
    pub fn forget_letters(&mut self, account: &AccountId) {
        self.accounts.get_mut(account).unwrap().letters = None;
    }

    /// Puts another list on the server, which can do that for any account that it made.
    pub fn publish(&mut self, account: &AccountId, list: DeviceList) {
        let account = self.accounts.get_mut(account).unwrap();
        account.letters.as_mut().unwrap().device_list = list;
    }

    /// Hands out the prekeys of one device for another.
    pub fn lend_prekeys(&mut self, of: (&AccountId, u8), to: (&AccountId, u8)) {
        let prekeys = self.accounts[of.0].prekeys[&of.1].clone();
        let to_account = self.accounts.get_mut(to.0).unwrap();
        to_account.prekeys.insert(to.1, prekeys);
    }

    /// Goes on with what an earlier test saved of an account. One-time prekeys aren't in it.
    pub fn restore(&mut self, id: &AccountId, saved: SavedAccount) {
        let account = self.accounts.get_mut(id).unwrap();
        account.letters = Some(saved.letters);
        for device in saved.devices {
            let last = device.waiting.iter().map(|letter| letter.id).max();
            self.last_id = self.last_id.max(last.unwrap_or(0));
            account.last_number = account.last_number.max(device.number);
            account.queues.insert(device.number, device.waiting);
            let prekeys = Prekeys {
                registration_id: device.registration_id,
                signed: device.signed,
                prekeys: VecDeque::new(),
                kem_prekeys: VecDeque::new(),
                last_id: device.last_id,
            };
            account.prekeys.insert(device.number, prekeys);
        }
    }

    /// Whom a client is told about.
    fn shown(&self, account: &AccountId) -> Option<DeviceList> {
        let real = &self.accounts.get(account)?.letters.as_ref()?.device_list;
        Some(self.lies.get(account).unwrap_or(real).clone())
    }
}

#[derive(Serialize, Deserialize)]
pub struct SavedAccount {
    letters: LetterAccount,
    devices: Vec<SavedDevice>,
}

#[derive(Serialize, Deserialize)]
struct SavedDevice {
    number: u8,
    registration_id: u32,
    signed: SignedPrekeys,
    last_id: u32,
    waiting: Vec<WaitingLetter>,
}

/// What goes wrong with one request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    /// It never arrives.
    Lost,
    /// It arrives, and the answer gets lost.
    AnswerLost,
}

#[derive(Default)]
pub struct FakeMail {
    world: RefCell<World>,
    /// Counts down with each request, of any Mac.
    fault: Cell<Option<(u32, Fault)>>,
    /// The next answer to this request gets lost.
    lost_answer: Cell<Option<&'static str>>,
    /// Whether a [`Watched`] vault is in use.
    is_vault_held: Cell<bool>,
}

impl Deref for FakeMail {
    type Target = RefCell<World>;
    fn deref(&self) -> &RefCell<World> {
        &self.world
    }
}

impl FakeMail {
    pub fn new() -> Self {
        let mail = Self::default();
        mail.borrow_mut().page_len = 100;
        mail
    }

    /// Lets `requests` more through, and then something goes wrong with one.
    pub fn fail_after(&self, requests: u32, fault: Fault) {
        self.fault.set(Some((requests, fault)));
    }

    pub fn lose_answer_to(&self, request: &'static str) {
        self.lost_answer.set(Some(request));
    }

    /// Whether the fault hasn't happened yet. Then it won't.
    pub fn take_fault(&self) -> bool {
        self.fault.take().is_some()
    }
}

/// One session's connection.
pub struct Session<'a> {
    pub mail: &'a FakeMail,
    pub account: AccountId,
    pub number: u32,
}

impl Session<'_> {
    fn request<T>(
        &self,
        name: &'static str,
        work: impl FnOnce(&mut World) -> ClientResult<T>,
    ) -> ClientResult<T> {
        assert!(
            !self.mail.is_vault_held.get(),
            "{name} was sent while the vault was held"
        );
        let lost = || ClientError::Connection("the test cut the connection".into());
        let fault = match self.mail.fault.take() {
            Some((0, fault)) => Some(fault),
            Some((left, fault)) => {
                self.mail.fault.set(Some((left - 1, fault)));
                None
            }
            None => None,
        };
        if fault == Some(Fault::Lost) {
            return Err(lost());
        }
        let mut world = self.mail.borrow_mut();
        world.requests.push(name);
        if world.is_limited == Some(name) {
            return Err(ClientError::Api(ApiError::RateLimited {
                retry_after_seconds: 60,
            }));
        }
        let answer = work(&mut world);
        let is_lost = self.mail.lost_answer.get() == Some(name);
        if is_lost {
            self.mail.lost_answer.set(None);
        }
        if is_lost || fault == Some(Fault::AnswerLost) {
            return Err(lost());
        }
        answer
    }
}

fn invalid<T>() -> ClientResult<T> {
    Err(ClientError::Api(ApiError::InvalidRequest))
}

impl Server for Session<'_> {
    fn register_device(
        &self,
        request: &RegisterDeviceRequest,
    ) -> ClientResult<RegisterDeviceResponse> {
        self.request("register_device", |world| {
            let account = world.accounts.get_mut(&self.account).unwrap();
            let list = account.list();
            let device = match &request.known {
                Some(known) => {
                    let listed = list.as_ref().and_then(|l| l.identity_key(known.device));
                    let is_it = match listed {
                        Some(key) => key[..] == *known.identity_key.as_bytes(),
                        None => account.sessions.get(&self.number) == Some(&known.device),
                    };
                    if !is_it {
                        return Ok(RegisterDeviceResponse::Removed);
                    }
                    known.device
                }
                None => {
                    if list.is_some_and(|list| list.devices.len() >= MAX_DEVICES) {
                        return Ok(RegisterDeviceResponse::TooManyDevices);
                    }
                    let own = account.sessions.get(&self.number).copied();
                    let listed = account.listed_device(self.number).ok();
                    own.filter(|own| Some(*own) != listed).unwrap_or_else(|| {
                        account.last_number += 1;
                        account.last_number
                    })
                }
            };
            account.sessions.retain(|_, other| *other != device);
            account.sessions.insert(self.number, device);
            Ok(RegisterDeviceResponse::Registered {
                device,
                account: account.letters.clone(),
            })
        })
    }

    fn publish_devices(
        &self,
        request: &PublishDevicesRequest,
    ) -> ClientResult<PublishDevicesResponse> {
        self.request("publish_devices", |world| {
            let account = world.accounts.get_mut(&self.account).unwrap();
            let new = request.device_list.read().unwrap();
            assert!(new.account_id == self.account);
            let current = account.list();
            let is_known = |letters: &LetterAccount| letters.device_list == request.device_list;
            if account.letters.as_ref().is_some_and(is_known) {
                return Ok(PublishDevicesResponse::Published);
            }
            let version = current.as_ref().map_or(0, |list| list.version);
            if new.version != version + 1 {
                let account = account.letters.clone().unwrap();
                return Ok(PublishDevicesResponse::Changed { account });
            }
            let old: Vec<_> = current.map(|list| list.devices).unwrap_or_default();
            let added: Vec<_> = new.devices.iter().filter(|d| !old.contains(d)).collect();
            assert!(added.len() <= 1 && new.devices.len() <= MAX_DEVICES);
            if let Some((number, _)) = added.first() {
                assert_eq!(account.sessions.get(&self.number), Some(number));
                let keys = request.keys.clone().expect("a new device has keys");
                let mut prekeys = Prekeys {
                    registration_id: keys.registration_id,
                    signed: keys.signed,
                    prekeys: VecDeque::new(),
                    kem_prekeys: VecDeque::new(),
                    last_id: 0,
                };
                prekeys.add(keys.one_time);
                account.prekeys.insert(*number, prekeys);
                account.queues.insert(*number, Vec::new());
            } else {
                assert!(request.keys.is_none());
            }
            let sealed_identity = match &account.letters {
                Some(letters) => {
                    assert!(request.sealed_identity.is_none());
                    letters.sealed_identity.clone()
                }
                None => request.sealed_identity.clone().unwrap(),
            };
            let listed: Vec<_> = new.devices.iter().map(|(number, _)| *number).collect();
            let old = |number: &u8| old.iter().any(|(old, _)| old == number);
            (account.sessions).retain(|_, number| listed.contains(number) || !old(number));
            account.prekeys.retain(|number, _| listed.contains(number));
            account.queues.retain(|number, _| listed.contains(number));
            account.letters = Some(LetterAccount {
                sealed_identity,
                device_list: request.device_list.clone(),
            });
            Ok(PublishDevicesResponse::Published)
        })
    }

    fn upload_prekeys(
        &self,
        request: &UploadPrekeysRequest,
    ) -> ClientResult<UploadPrekeysResponse> {
        self.request("upload_prekeys", |world| {
            let account = world.accounts.get_mut(&self.account).unwrap();
            let device = account.listed_device(self.number)?;
            let prekeys = account.prekeys.get_mut(&device).unwrap();
            if let Some(signed) = &request.signed {
                prekeys.signed = signed.clone();
            }
            assert!(request.one_time.is_valid());
            prekeys.add(request.one_time.clone());
            Ok(UploadPrekeysResponse {
                prekeys: prekeys.prekeys.len() as u32,
                kem_prekeys: prekeys.kem_prekeys.len() as u32,
            })
        })
    }

    fn find_recipient(
        &self,
        request: &FindRecipientRequest,
    ) -> ClientResult<FindRecipientResponse> {
        self.request("find_recipient", |world| {
            let mut accounts = world.accounts.iter();
            let found = accounts.find(|(_, a)| a.identity.as_ref() == Some(&request.identity));
            let recipient = found.and_then(|(id, _)| {
                Some(Recipient {
                    account_id: id.clone(),
                    device_list: world.shown(id)?,
                })
            });
            Ok(FindRecipientResponse { recipient })
        })
    }

    fn devices(&self, request: &DevicesRequest) -> ClientResult<DevicesResponse> {
        self.request("devices", |world| {
            Ok(DevicesResponse {
                device_list: world.shown(&request.account_id),
            })
        })
    }

    fn bundles(&self, request: &BundlesRequest) -> ClientResult<BundlesResponse> {
        self.request("bundles", |world| {
            assert!(request.is_valid());
            let Some(device_list) = world.shown(&request.account_id) else {
                return Ok(BundlesResponse::NoRecipient);
            };
            if device_list.read().unwrap().version != request.list_version {
                return Ok(BundlesResponse::DevicesChanged { device_list });
            }
            let account = world.accounts.get_mut(&request.account_id).unwrap();
            let bundles = request.devices.iter().map(|device| {
                let prekeys = account.prekeys.get_mut(device).unwrap();
                let last_resort = prekeys.signed.last_resort_kem_prekey.clone();
                PrekeyBundle {
                    device: *device,
                    registration_id: prekeys.registration_id,
                    signed_prekey: prekeys.signed.signed_prekey.clone(),
                    kem_prekey: prekeys.kem_prekeys.pop_front().unwrap_or(last_resort),
                    one_time_prekey: prekeys.prekeys.pop_front(),
                }
            });
            Ok(BundlesResponse::Bundles {
                bundles: bundles.collect(),
            })
        })
    }

    fn send(&self, request: &SendRequest) -> ClientResult<SendResponse> {
        self.request("send", |world| {
            assert!(request.is_valid());
            world.sent.push(request.clone());
            let from_device = world.accounts[&self.account].listed_device(self.number)?;
            let Some(to) = world.accounts.get(&request.to) else {
                return Ok(SendResponse::NoRecipient);
            };
            let Some(letters) = &to.letters else {
                return Ok(SendResponse::NoRecipient);
            };
            let device_list = letters.device_list.clone();
            let id = (self.account.clone(), request.letter_id.clone());
            if world.accepted.contains(&id) {
                return Ok(SendResponse::Accepted);
            }
            let list = device_list.read().unwrap();
            if list.version != request.list_version {
                return Ok(SendResponse::DevicesChanged { device_list });
            }
            let listed: HashSet<_> = list.devices.iter().map(|(number, _)| *number).collect();
            let devices: HashSet<_> = request.keys.iter().map(|key| key.device).collect();
            if listed != devices {
                return invalid();
            }
            if world.is_full {
                return Ok(SendResponse::MailboxFull);
            }
            world.accepted.insert(id);
            world.deliveries += 1;
            for key in &request.keys {
                world.last_id += 1;
                let letter = WaitingLetter {
                    id: world.last_id,
                    letter_id: request.letter_id.clone(),
                    from: self.account.clone(),
                    from_device,
                    sent_at: 1_800_000_000,
                    kind: key.kind,
                    ciphertext: key.ciphertext.clone().into(),
                    body: Some(request.body.clone()),
                };
                world.queue(&request.to, key.device).push(letter);
            }
            Ok(SendResponse::Accepted)
        })
    }

    fn receive(&self, request: &ReceiveRequest) -> ClientResult<ReceiveResponse> {
        self.request("receive", |world| {
            let device = world.accounts[&self.account].listed_device(self.number)?;
            let page_len = world.page_len;
            let queue = world.queue(&self.account, device);
            let mut letters: Vec<_> = queue.iter().filter(|l| l.id > request.after).collect();
            let more = letters.len() > page_len;
            letters.truncate(page_len);
            Ok(ReceiveResponse {
                letters: letters.into_iter().cloned().collect(),
                more,
            })
        })
    }

    fn acknowledge(&self, request: &AcknowledgeRequest) -> ClientResult<AcknowledgeResponse> {
        self.request("acknowledge", |world| {
            let device = world.accounts[&self.account].listed_device(self.number)?;
            let queue = world.queue(&self.account, device);
            queue.retain(|letter| !request.ids.contains(&letter.id));
            Ok(AcknowledgeResponse {})
        })
    }
}

// ---- People ----

pub const ADDRESS: &str = "12 St James's Square";

pub struct Person {
    pub account: AccountId,
    pub identity: Identity,
    pub name: &'static str,
    pub master_key: AccountMasterKey,
}

impl Person {
    /// Signs up. `n` makes the account id.
    pub fn new(mail: &FakeMail, n: u8, name: &'static str) -> Self {
        let identity = Identity::of(&Name::new(name).unwrap(), &Address::new(ADDRESS).unwrap());
        let account = AccountId::from_bytes([n; 16]);
        let new = Account {
            identity: Some(identity.clone()),
            ..Account::default()
        };
        mail.borrow_mut().accounts.insert(account.clone(), new);
        Self {
            account,
            identity,
            name,
            master_key: AccountMasterKey::generate(),
        }
    }

    pub fn by_address(&self) -> To {
        To::Person {
            name: self.name.into(),
            address: ADDRESS.into(),
        }
    }
}

/// A Mac's vault. A request while it is in use fails the test: the user couldn't write then.
pub struct Watched<'a> {
    mac: &'a Mac,
    mail: &'a FakeMail,
}

impl SharedVault for Watched<'_> {
    fn with<T>(&self, work: impl FnOnce(&mut Vault) -> T) -> Option<T> {
        self.mac.with(|vault| {
            self.mail.is_vault_held.set(true);
            let result = work(vault);
            self.mail.is_vault_held.set(false);
            result
        })
    }
}

/// A Mac that somebody is signed in on.
pub struct Desk<'a> {
    pub mac: Mac,
    pub letters: Letters,
    pub session: Session<'a>,
    pub owner: &'a Person,
    time: Time,
}

impl<'a> Desk<'a> {
    pub fn new(mail: &'a FakeMail, owner: &'a Person, time: &Time, number: u32) -> Self {
        Self::on(Mac::new(time, number.into()), mail, owner, time, number)
    }

    pub fn on(mac: Mac, mail: &'a FakeMail, owner: &'a Person, time: &Time, number: u32) -> Self {
        Self {
            mac,
            letters: letters(owner, time),
            session: Session {
                mail,
                account: owner.account.clone(),
                number,
            },
            owner,
            time: time.clone(),
        }
    }

    /// Quits the app without warning and opens it again.
    pub fn restart(&mut self) {
        self.mac.restart();
        self.letters = letters(self.owner, &self.time);
    }

    pub fn vault(&self) -> Watched<'_> {
        Watched {
            mac: &self.mac,
            mail: self.session.mail,
        }
    }

    /// With the password at hand.
    pub fn try_exchange(&self) -> (Report, Result<(), Error>) {
        let key = Some(&self.owner.master_key);
        self.letters.exchange(&self.vault(), &self.session, key)
    }

    #[track_caller]
    pub fn exchange(&self) -> Report {
        let (report, result) = self.try_exchange();
        result.unwrap();
        report
    }

    pub fn write(&self, to: &To, title: &str) -> LetterId {
        let body = syncing::body(title);
        self.letters.write(&self.mac, to, title, &body).unwrap()
    }

    pub fn outbox(&self) -> Vec<Waiting> {
        self.letters.outbox(&self.mac).unwrap().letters
    }

    pub fn all(&self, mailbox: Mailbox) -> Vec<Letter> {
        self.mac.app(|vault: &mut Vault| {
            let entries = vault.letters(mailbox).into_iter();
            entries.map(|entry| vault.letter(entry.id)).collect()
        })
    }

    /// The titles in a mailbox, sorted. Checks the texts.
    pub fn titles(&self, mailbox: Mailbox) -> Vec<String> {
        let letters = self.all(mailbox).into_iter().map(|letter| {
            assert_eq!(letter.body, syncing::body(&letter.entry.title));
            letter.entry.title
        });
        let mut titles: Vec<_> = letters.collect();
        titles.sort();
        titles
    }

    pub fn inbox(&self) -> Vec<String> {
        self.titles(Mailbox::Inbox)
    }

    pub fn sent(&self) -> Vec<String> {
        self.titles(Mailbox::Sent)
    }

    pub fn sync(&self, server: &Online) {
        rolltop_sync::sync(&self.mac, server, &self.owner.account, |_| {}).unwrap();
    }

    /// The contact for somebody.
    pub fn contact(&self, person: &Person) -> To {
        let contact = self.mac.app(|v| Ok(v.contact_of(&person.account)));
        To::Contact(contact.expect("a contact").id)
    }
}

fn letters(owner: &Person, time: &Time) -> Letters {
    let time = time.clone();
    // `Time` is shared with the vaults.
    Letters::with_clock(
        owner.account.clone(),
        owner.identity.clone(),
        owner.name.into(),
        Some(ADDRESS.into()),
        move || time.now(),
    )
}
