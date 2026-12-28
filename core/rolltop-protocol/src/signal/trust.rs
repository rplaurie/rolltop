//! Which devices may take part in a session, from the signed device lists.

use std::time::SystemTime;

use serde::{Deserialize, Serialize};

use super::batch::Batch;
use crate::{
    AccountKey, AccountKeyChange, DeviceAddress, DeviceListUpdate, IdentityKey, ListedDevice,
    ProtocolError, RecordName, Result, SignedDeviceList,
};

/// The `device-list` record: what is known of an account under one account key.
#[derive(Serialize, Deserialize)]
struct KnownDevices {
    /// The newest [`SignedDeviceList`].
    list: Vec<u8>,
    /// Devices that were on an earlier list and aren't on the newest.
    removed: Vec<RemovedDevice>,
}

#[derive(Serialize, Deserialize)]
struct RemovedDevice {
    device: u8,
    identity_key: Vec<u8>,
    /// When this device saw the first list without it, in seconds since 1970.
    since: u64,
}

/// What an account says about a device number together with an identity key.
pub(super) enum Standing {
    /// On the newest list.
    Listed,
    /// Only on an earlier list. The time is in seconds since 1970.
    Removed { since: u64 },
    /// On no list this device has accepted, or there is none.
    Unknown,
}

pub(super) fn seconds(time: SystemTime) -> u64 {
    time.duration_since(SystemTime::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

impl Batch<'_> {
    pub fn account_key(&self, account: &str) -> Result<Option<AccountKey>> {
        let record = self
            .get(&RecordName::account_key(account))
            .map_err(ProtocolError::Storage)?;
        record
            .map(|key| AccountKey::from_bytes(&key).map_err(damaged))
            .transpose()
    }

    pub fn put_account_key(&self, account: &str, key: &AccountKey) {
        self.put(RecordName::account_key(account), key.as_bytes().to_vec());
    }

    fn known_devices(&self, account: &str, key: &AccountKey) -> Result<Option<KnownDevices>> {
        let record = self
            .get(&RecordName::device_list(account, key))
            .map_err(ProtocolError::Storage)?;
        record
            .map(|known| serde_json::from_slice(&known).map_err(damaged))
            .transpose()
    }

    /// The newest list signed by the account key that is trusted now.
    pub fn device_list(&self, account: &str) -> Result<Option<SignedDeviceList>> {
        let Some(key) = self.account_key(account)? else {
            return Ok(None);
        };
        self.known_devices(account, &key)?
            .map(|known| SignedDeviceList::from_bytes(&known.list).map_err(damaged))
            .transpose()
    }

    /// The identity key that the account lists for a device now.
    pub fn listed_key(&self, address: &DeviceAddress) -> Result<Option<IdentityKey>> {
        let list = self.device_list(address.account())?;
        Ok(list.and_then(|list| list.identity_key(address.device()).cloned()))
    }

    pub fn standing(&self, address: &DeviceAddress, key: &IdentityKey) -> Result<Standing> {
        if self.listed_key(address)?.as_ref() == Some(key) {
            return Ok(Standing::Listed);
        }
        let Some(account_key) = self.account_key(address.account())? else {
            return Ok(Standing::Unknown);
        };
        let known = self.known_devices(address.account(), &account_key)?;
        let removed = known.iter().flat_map(|known| &known.removed);
        Ok(removed
            .filter(|r| r.device == address.device() && r.identity_key == key.0)
            .map(|r| Standing::Removed { since: r.since })
            .next()
            .unwrap_or(Standing::Unknown))
    }

    /// See [`LetterSessions::update_devices`](crate::LetterSessions::update_devices).
    pub fn update_devices(
        &self,
        account: &str,
        list: &SignedDeviceList,
        now: SystemTime,
    ) -> Result<DeviceListUpdate> {
        if list.account() != account {
            return Err(ProtocolError::InvalidDeviceList("it is another account's"));
        }
        let key = list.account_key();
        let trusted = self.account_key(account)?;
        match trusted {
            Some(trusted) if trusted != *key => {
                return Err(ProtocolError::AccountKeyChanged(Box::new(
                    AccountKeyChange {
                        account: account.into(),
                        known: trusted,
                        presented: *key,
                    },
                )));
            }
            Some(_) => {}
            None => self.put_account_key(account, key),
        }

        let known = self.device_list(account)?;
        if let Some(known) = &known {
            if known.same_contents(list) {
                return Ok(DeviceListUpdate::default());
            }
            if list.version() <= known.version() {
                return Err(ProtocolError::OldDeviceList {
                    known: known.version(),
                    presented: list.version(),
                });
            }
        }
        let before = known.as_ref().map_or(&[][..], SignedDeviceList::devices);
        let missing_from = |list: &[ListedDevice], devices: &[ListedDevice]| -> Vec<ListedDevice> {
            let missing = devices.iter().filter(|d| !list.contains(d));
            missing.cloned().collect()
        };
        let added = missing_from(before, list.devices());
        let gone = missing_from(list.devices(), before);

        let mut removed = self
            .known_devices(account, key)?
            .map_or(Vec::new(), |known| known.removed);
        removed.extend(gone.iter().map(|d| RemovedDevice {
            device: d.device,
            identity_key: d.identity_key.0.clone(),
            since: seconds(now),
        }));
        // A device can be added again.
        removed.retain(|r| list.identity_key(r.device).map(|key| &key.0) != Some(&r.identity_key));
        let known = KnownDevices {
            list: list.as_bytes().to_vec(),
            removed,
        };
        let json = serde_json::to_vec(&known).expect("KnownDevices is always valid JSON");
        self.put(RecordName::device_list(account, key), json);
        Ok(DeviceListUpdate {
            first_seen: trusted.is_none(),
            added,
            removed: gone,
        })
    }
}

fn damaged(error: impl ToString) -> ProtocolError {
    ProtocolError::Damaged(error.to_string())
}
