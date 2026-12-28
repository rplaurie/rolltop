//! This Mac as one of the account's devices.

use rolltop_client as client;
use rolltop_protocol::{
    AccountIdentity, LetterSessions, ListedDevice, ProtocolError, SignalSessions, SignedDeviceList,
};
use rolltop_sync::SharedVault;
use rolltop_vault::Vault;
use rolltop_vault::local::{Area, Change};
use rolltop_wire::ApiError;
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::*;
use serde::{Deserialize, Serialize};
use std::time::Duration;

use super::{CHECK_EVERY, MAX_ROUNDS, Run, is_over};
use crate::outbox::{json, save};
use crate::server;
use crate::sessions::{Sessions, prefix_of, public_key};
use crate::trust;
use crate::{Error, Result, Server, seconds};

const ONE_TIME_PREKEYS: u16 = MAX_ONE_TIME_PREKEYS as u16;
/// Fill up the one-time prekeys once fewer are left.
const FEW_PREKEYS: u32 = 50;
const DAY: u64 = 24 * 60 * 60;
/// How long to hand out the same signed prekey.
const PREKEY_LIFE: Duration = Duration::from_secs(7 * DAY);
/// How long to keep a signed prekey that isn't handed out any more. A sender may write in a
/// session for 30 days before the first answer, keep a finished letter for
/// [`ENVELOPE_LIFE`](super::send::ENVELOPE_LIFE), and then it may wait on the server.
const KEEP_PREKEYS: Duration = Duration::from_secs(LONGEST_WAIT.as_secs() + 40 * DAY);

/// What this Mac remembers about its signed prekeys.
#[derive(Default, Serialize, Deserialize)]
struct PrekeyLog {
    /// When the newest was made.
    made_at: u64,
    /// The ids that the server confirmed later than the device itself, and when.
    published: Vec<(u32, u64)>,
}

fn prekey_log(me: &AccountId, log: Option<&PrekeyLog>) -> Change {
    Change {
        area: Area::Notes,
        name: format!("{}prekeys", prefix_of(me)),
        contents: log.and_then(json),
    }
}

/// The account's own key, once a list with it has been published. From then on the server
/// can't pretend that the account has none, and make this Mac sign a new one.
fn own_key(me: &AccountId, key: Option<&PublicKey>) -> Change {
    Change {
        area: Area::Notes,
        name: format!("{}own-key", prefix_of(me)),
        contents: key.map(|key| key.as_bytes().to_vec().into()),
    }
}

fn read(vault: &Vault, item: &Change) -> Result<Option<rolltop_vault::local::Secret>> {
    Ok(vault.local_item(item.area, &item.name)?)
}

fn parse(list: &DeviceList) -> Result<SignedDeviceList> {
    Ok(SignedDeviceList::from_bytes(list.as_bytes())?)
}

impl<V: SharedVault, S: Server> Run<'_, V, S> {
    /// Makes this session act as this Mac's device. Sets the device up if there is none.
    pub(super) fn register(&mut self) -> Result<()> {
        match self.state.device {
            Some(_) => Ok(()),
            None => self.register_again().map(drop),
        }
    }

    /// Registers even if that was done before, and returns what the server has of the account.
    fn register_again(&mut self) -> Result<LetterAccount> {
        for _ in 0..MAX_ROUNDS {
            let known = self.this_device()?;
            if known.is_none() && self.master_key.is_none() {
                return Err(Error::NeedsPassword);
            }
            let request = RegisterDeviceRequest {
                known: known.as_ref().map(|(device, key)| KnownDevice {
                    device: *device,
                    identity_key: server::wire_key(key),
                }),
            };
            let answer = self.ask(|server| server.register_device(&request))?;
            let (device, account) = match answer {
                RegisterDeviceResponse::Registered { device, account } => (device, account),
                RegisterDeviceResponse::Removed if known.is_some() => {
                    self.forget_device()?;
                    continue;
                }
                RegisterDeviceResponse::TooManyDevices => return Err(Error::TooManyMacs),
                RegisterDeviceResponse::Removed | RegisterDeviceResponse::Unknown => {
                    return Err(Error::UnexpectedAnswer);
                }
            };
            match (known, account) {
                (Some((_, key)), Some(account)) => {
                    let list = parse(&account.device_list)?;
                    if list.identity_key(device) == Some(&key) {
                        self.is_listed(device, &list)?;
                        return Ok(account);
                    }
                    self.forget_device()?;
                }
                // Its keys never reached the server.
                (Some(_), None) => self.forget_device()?,
                (None, account) => {
                    if let Some(account) = self.set_up(device, account)? {
                        return Ok(account);
                    }
                }
            }
        }
        Err(Error::UnexpectedAnswer)
    }

    /// Makes the keys of a new device and signs it on to the account. Returns `None` if
    /// another Mac changed the list meanwhile.
    fn set_up(
        &mut self,
        device: u8,
        account: Option<LetterAccount>,
    ) -> Result<Option<LetterAccount>> {
        let master_key = self.master_key.ok_or(Error::NeedsPassword)?;
        let identity = match &account {
            Some(account) => self.open_identity(&account.sealed_identity)?,
            None => AccountIdentity::generate(),
        };
        let sealed_identity = match &account {
            Some(account) => account.sealed_identity.clone(),
            None => SealedIdentity::new(identity.seal(master_key))
                .expect("a sealed identity has an allowed length"),
        };
        let pinned = self.with(|vault| read(vault, &own_key(self.me(), None)))?;
        if pinned.is_some_and(|key| key[..] != *identity.public_key().as_bytes()) {
            return Err(Error::UnexpectedAnswer);
        }

        let current = account
            .as_ref()
            .map(|a| parse(&a.device_list))
            .transpose()?;
        let address = server::address(self.me(), device)?;
        let now = self.now();
        let (made, prekeys, list) = self.sessions(|signal, sessions| {
            let made = signal.create_device(sessions, &address, &identity)?;
            if let Some(current) = &current {
                signal.update_devices(sessions, address.account(), current, now)?;
            }
            let prekeys = signal.create_prekeys(sessions, ONE_TIME_PREKEYS)?;
            let list = signal.add_this_device(sessions, &identity)?;
            Ok((made, prekeys, list))
        })?;
        let (signed, one_time) = server::prekeys(prekeys);
        let request = PublishDevicesRequest {
            device_list: server::device_list(&list),
            sealed_identity: account.is_none().then(|| sealed_identity.clone()),
            keys: Some(DeviceKeys {
                registration_id: made.registration_id,
                signed,
                one_time,
            }),
        };
        match self.ask(|server| server.publish_devices(&request))? {
            PublishDevicesResponse::Published => {
                let log = PrekeyLog {
                    made_at: seconds(now),
                    published: Vec::new(),
                };
                self.with(|vault| save(vault, vec![prekey_log(self.me(), Some(&log))]))?;
                self.is_listed(device, &list)?;
                self.state.checked_at = Some(now);
                Ok(Some(LetterAccount {
                    sealed_identity,
                    device_list: request.device_list,
                }))
            }
            PublishDevicesResponse::Changed { .. } => {
                self.forget_device()?;
                Ok(None)
            }
            PublishDevicesResponse::Unknown => Err(Error::UnexpectedAnswer),
        }
    }

    fn open_identity(&self, sealed: &SealedIdentity) -> Result<AccountIdentity> {
        let master_key = self.master_key.ok_or(Error::NeedsPassword)?;
        // The password was right, so it is the server's copy that is wrong.
        AccountIdentity::open(master_key, sealed.as_bytes()).map_err(|_| Error::UnexpectedAnswer)
    }

    fn is_listed(&mut self, device: u8, list: &SignedDeviceList) -> Result<()> {
        self.learn_own(list)?;
        let key = public_key(list.account_key());
        self.with(|vault| {
            let pin = own_key(self.me(), Some(&key));
            match read(vault, &pin)? {
                Some(_) => Ok(()),
                None => save(vault, vec![pin]),
            }
        })?;
        self.state.device = Some(device);
        Ok(())
    }

    fn learn_own(&mut self, list: &SignedDeviceList) -> Result<()> {
        let now = self.now();
        let update = self.with(|vault| trust::learn_own(vault, self.me(), list, now))?;
        if !update.first_seen {
            let this = self.this_device()?.map(|(device, _)| device);
            let added = update.added.iter().map(|added| added.device);
            let added = added.filter(|added| Some(*added) != this);
            self.report.added_macs.extend(added);
        }
        Ok(())
    }

    /// Deletes this device's keys, and the letters that were encrypted with them. The letters
    /// themselves stay in the outbox.
    fn forget_device(&mut self) -> Result<()> {
        self.state.device = None;
        self.with(|vault| {
            let prefix = prefix_of(self.me());
            let envelopes = vault.local_items(Area::Envelopes, &prefix)?;
            let mut items: Vec<_> = envelopes
                .into_iter()
                .map(|(name, _)| Change {
                    area: Area::Envelopes,
                    name,
                    contents: None,
                })
                .collect();
            items.push(prekey_log(self.me(), None));
            save(vault, items)?;
            Ok(SignalSessions.forget_device(&mut Sessions::new(vault, self.me()))?)
        })
    }

    /// Takes one of the account's Macs off its list, perhaps this one.
    pub fn remove_device(&mut self, device: u8) -> Result<()> {
        let mut account = self.register_again()?;
        for _ in 0..MAX_ROUNDS {
            let identity = self.open_identity(&account.sealed_identity)?;
            let list = self.with(|vault| {
                let sessions = Sessions::new(vault, self.me());
                match SignalSessions.remove_device(&sessions, &identity, device) {
                    Ok(list) => Ok(Some(list)),
                    // Another Mac did it.
                    Err(ProtocolError::UnverifiedDevice(_)) => Ok(None),
                    Err(e) => Err(e.into()),
                }
            })?;
            let Some(list) = list else {
                return Ok(());
            };
            let request = PublishDevicesRequest {
                device_list: server::device_list(&list),
                sealed_identity: None,
                keys: None,
            };
            match self.ask(|server| server.publish_devices(&request))? {
                PublishDevicesResponse::Published => {
                    self.learn_own(&list)?;
                    if self.state.device == Some(device) {
                        self.forget_device()?;
                    }
                    return Ok(());
                }
                PublishDevicesResponse::Changed { account: newer } => {
                    self.learn_own(&parse(&newer.device_list)?)?;
                    account = newer;
                }
                PublishDevicesResponse::Unknown => return Err(Error::UnexpectedAnswer),
            }
        }
        Err(Error::UnexpectedAnswer)
    }

    /// Now and then: looks who else is on the account's list, and keeps prekeys on the
    /// server. Too many requests are no reason to stop an exchange.
    pub(super) fn check(&mut self) -> Result<()> {
        let now = self.now();
        if !is_over(self.state.checked_at, CHECK_EVERY, now) {
            return Ok(());
        }
        match self.check_now() {
            Ok(()) => self.state.checked_at = Some(now),
            Err(Error::RateLimited { .. }) => {}
            Err(e) => return Err(e),
        }
        Ok(())
    }

    fn check_now(&mut self) -> Result<()> {
        let request = DevicesRequest {
            account_id: self.me().clone(),
        };
        if let Some(list) = self.ask(|server| server.devices(&request))?.device_list {
            self.learn_own(&parse(&list)?)?;
        }

        let nothing = UploadPrekeysRequest {
            signed: None,
            one_time: OneTimePrekeys {
                prekeys: Vec::new(),
                kem_prekeys: Vec::new(),
            },
        };
        let left = self.ask(|server| server.upload_prekeys(&nothing))?;
        let left = left.prekeys.min(left.kem_prekeys);
        let missing = if left < FEW_PREKEYS {
            ONE_TIME_PREKEYS - left as u16
        } else {
            0
        };

        let now = self.now();
        let mut log: PrekeyLog = self.with(|vault| {
            let stored = read(vault, &prekey_log(self.me(), None))?;
            let log = stored.and_then(|stored| serde_json::from_slice(&stored).ok());
            Ok(log.unwrap_or_default())
        })?;
        let made_at = std::time::UNIX_EPOCH + Duration::from_secs(log.made_at.min(u32::MAX.into()));
        if is_over(Some(made_at), PREKEY_LIFE, now) {
            let prekeys = self.sessions(|signal, s| signal.create_prekeys(s, missing))?;
            let id = prekeys.signed_prekey.id;
            let (signed, one_time) = server::prekeys(prekeys);
            let request = UploadPrekeysRequest {
                signed: Some(signed),
                one_time,
            };
            self.ask(|server| server.upload_prekeys(&request))?;
            log.made_at = seconds(now);
            log.published.push((id, seconds(now)));
            self.with(|vault| save(vault, vec![prekey_log(self.me(), Some(&log))]))?;
        } else if missing > 0 {
            let one_time = self.sessions(|signal, s| signal.create_one_time_prekeys(s, missing))?;
            let request = UploadPrekeysRequest {
                signed: None,
                one_time: server::one_time(one_time),
            };
            self.ask(|server| server.upload_prekeys(&request))?;
        }

        // Nobody has been given an older one than this for so long that no letter uses it.
        let long_ago = seconds(now).saturating_sub(KEEP_PREKEYS.as_secs());
        if let Some(at) = log.published.iter().rposition(|(_, at)| *at <= long_ago) {
            let (oldest, _) = log.published[at];
            self.sessions(|signal, s| signal.delete_prekeys_before(s, oldest))?;
            log.published.drain(..=at);
            self.with(|vault| save(vault, vec![prekey_log(self.me(), Some(&log))]))?;
        }
        Ok(())
    }

    /// Whether this refusal proves that the server did nothing with the request.
    pub(super) fn is_definite(error: &client::Error) -> bool {
        !matches!(
            error,
            client::Error::Connection(_)
                | client::Error::Unconfirmed
                | client::Error::UnexpectedAnswer
                | client::Error::Api(
                    ApiError::Unavailable | ApiError::Internal | ApiError::Unknown
                )
        )
    }
}

/// The Macs on the account's list, as this Mac knows it. None if this Mac isn't a device.
pub(crate) fn own_devices(vault: &mut Vault, me: &AccountId) -> Result<Vec<(u8, bool)>> {
    let sessions = Sessions::new(vault, me);
    let Some((_, this)) = SignalSessions.this_device(&sessions)? else {
        return Ok(Vec::new());
    };
    let list = SignalSessions.device_list(&sessions, &me.to_text())?;
    let is_this = |listed: &ListedDevice| this.identity_key == listed.identity_key;
    let devices = list.iter().flat_map(SignedDeviceList::devices);
    Ok(devices.map(|d| (d.device, is_this(d))).collect())
}
