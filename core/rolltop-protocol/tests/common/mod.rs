//! Simulated devices, and the parts of the server that hand out prekeys.

// Each test file compiles its own copy of this module and uses only some of it.
#![allow(dead_code)]

use std::time::{Duration, SystemTime};

use rolltop_protocol::*;

pub const NOW: SystemTime = SystemTime::UNIX_EPOCH;

pub fn days(n: u64) -> SystemTime {
    NOW + Duration::from_secs(n * 24 * 60 * 60)
}

pub fn address(account: &str, device: u8) -> DeviceAddress {
    DeviceAddress::new(account, device).unwrap()
}

/// A Mac, with what it has published to the server.
pub struct Mac {
    pub address: DeviceAddress,
    pub storage: MemoryStorage,
    pub identity: DeviceIdentity,
    pub published: DevicePrekeys,
}

impl Mac {
    pub fn new(account: &str, device: u8, one_time: u16) -> Self {
        let address = address(account, device);
        let mut storage = MemoryStorage::default();
        let identity = SignalSessions
            .create_device(&mut storage, &address)
            .unwrap();
        let published = SignalSessions
            .create_prekeys(&mut storage, one_time)
            .unwrap();
        Self {
            address,
            storage,
            identity,
            published,
        }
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

    pub fn start_session(&mut self, to: &mut Mac) -> Result<Peer> {
        let bundle = to.bundle();
        SignalSessions.start_session(&mut self.storage, &to.address, &bundle, NOW)
    }

    pub fn encrypt(&mut self, to: &Mac, letter: &str) -> Result<Envelope> {
        let to = [to.address.clone()];
        let mut envelopes =
            SignalSessions.encrypt(&mut self.storage, &to, letter.as_bytes(), NOW)?;
        assert_eq!(envelopes.len(), 1);
        Ok(envelopes.remove(0))
    }

    pub fn decrypt(&mut self, envelope: &Envelope) -> Result<String> {
        let received = SignalSessions.decrypt(&mut self.storage, envelope)?;
        assert_eq!(received.letter.from, envelope.from);
        assert_eq!(self.storage.letters.last(), Some(&received.letter));
        Ok(String::from_utf8(received.letter.letter).unwrap())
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
    let mut ada = Mac::new("ada", 1, 5);
    let mut ben = Mac::new("ben", 1, 5);
    ada.start_session(&mut ben).unwrap();
    let hello = ada.encrypt(&ben, "hello").unwrap();
    ben.decrypt(&hello).unwrap();
    let answer = ben.encrypt(&ada, "hello back").unwrap();
    ada.decrypt(&answer).unwrap();
    (ada, ben)
}
