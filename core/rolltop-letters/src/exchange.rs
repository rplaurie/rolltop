//! One exchange with the server: this Mac's place on the device list first, then what is
//! waiting there, then what is waiting here.

mod device;
mod receive;
mod send;

use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::time::{Duration, SystemTime};

use rolltop_client as client;
use rolltop_crypto::AccountMasterKey;
use rolltop_protocol::{IdentityKey, LetterSessions, SignalSessions};
use rolltop_sync::SharedVault;
use rolltop_vault::Vault;
use rolltop_wire::ApiError;
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::{DeviceList, DevicesRequest};

pub(crate) use self::device::own_devices;
pub(crate) use self::receive::Counts;
use self::receive::Left;
use crate::sessions::Sessions;
use crate::trust::{self, Trust};
use crate::{Error, Letters, Report, Result, Server};

/// How often to start again because another Mac was faster, or the recipient's Macs changed.
const MAX_ROUNDS: usize = 5;
/// How often to look at what rarely changes: letters that couldn't be read, prekeys, and the
/// user's own list of Macs.
const CHECK_EVERY: Duration = Duration::from_secs(60 * 60);

/// What [`Letters`] remembers in memory between exchanges.
#[derive(Default)]
pub(crate) struct State {
    /// This Mac's device number, once the server has confirmed it for this session.
    device: Option<u8>,
    left: Left,
    /// When prekeys and the list of Macs were last looked at.
    checked_at: Option<SystemTime>,
}

pub(crate) struct Run<'a, V, S> {
    pub vault: &'a V,
    pub server: &'a S,
    pub letters: &'a Letters,
    pub master_key: Option<&'a AccountMasterKey>,
    pub state: &'a mut State,
    pub report: Report,
    /// Whose device list this exchange has asked for, and what became of it.
    asked: HashMap<AccountId, Option<Trust>>,
    /// The server refused a request, perhaps because this session isn't a device any more.
    is_refused: bool,
}

/// Whether `then` is so long ago that it is time again. Also if the clock went back.
fn is_over(then: Option<SystemTime>, wait: Duration, now: SystemTime) -> bool {
    then.is_none_or(|then| {
        now.duration_since(then).is_ok_and(|passed| passed >= wait) || then > now
    })
}

impl<'a, V: SharedVault, S: Server> Run<'a, V, S> {
    pub fn new(
        vault: &'a V,
        server: &'a S,
        letters: &'a Letters,
        master_key: Option<&'a AccountMasterKey>,
        state: &'a mut State,
    ) -> Self {
        Self {
            vault,
            server,
            letters,
            master_key,
            state,
            report: Report::default(),
            asked: HashMap::new(),
            is_refused: false,
        }
    }

    /// Runs `work`, and once more if this session turns out not to be a device any more: the
    /// Mac was taken off the list, or this is another session than before.
    pub fn retrying<T>(&mut self, work: impl Fn(&mut Self) -> Result<T>) -> Result<T> {
        let was_registered = self.state.device.is_some();
        let result = work(self);
        if result.is_err() && self.is_refused && was_registered {
            self.is_refused = false;
            self.state.device = None;
            self.asked.clear();
            return work(self);
        }
        result
    }

    pub fn exchange(&mut self) -> Result<()> {
        self.register()?;
        self.receive()?;
        self.check()?;
        self.send_all()
    }

    fn me(&self) -> &'a AccountId {
        &self.letters.account
    }

    fn now(&self) -> SystemTime {
        self.letters.now()
    }

    fn with<T>(&self, work: impl FnOnce(&mut Vault) -> Result<T>) -> Result<T> {
        self.vault.with(work).ok_or(Error::Closed)?
    }

    /// Uses the sessions, and nothing else of the vault.
    fn sessions<T>(
        &self,
        work: impl FnOnce(&SignalSessions, &mut Sessions<'_>) -> rolltop_protocol::Result<T>,
    ) -> Result<T> {
        self.with(|vault| {
            Ok(work(
                &SignalSessions,
                &mut Sessions::new(vault, &self.letters.account),
            )?)
        })
    }

    fn ask<T>(&mut self, request: impl FnOnce(&S) -> client::Result<T>) -> Result<T> {
        request(self.server).map_err(|error| {
            if matches!(error, client::Error::Api(ApiError::InvalidRequest)) {
                self.is_refused = true;
            }
            error.into()
        })
    }

    fn learn(&mut self, account: &AccountId, list: &DeviceList) -> Result<Trust> {
        let now = self.now();
        let trust = self.with(|vault| trust::learn(vault, self.me(), account, list, now))?;
        self.asked.insert(account.clone(), Some(trust));
        Ok(trust)
    }

    /// Asks for somebody's device list, once per exchange. `None` if they have none.
    fn ask_for_devices(&mut self, account: &AccountId) -> Result<Option<Trust>> {
        if let Some(answer) = self.asked.get(account) {
            return Ok(*answer);
        }
        let request = DevicesRequest {
            account_id: account.clone(),
        };
        match self.ask(|server| server.devices(&request))?.device_list {
            Some(list) => self.learn(account, &list).map(Some),
            None => {
                self.asked.insert(account.clone(), None);
                Ok(None)
            }
        }
    }

    fn this_device(&self) -> Result<Option<(u8, IdentityKey)>> {
        let device = self.sessions(|signal, sessions| signal.this_device(sessions))?;
        Ok(device.map(|(address, identity)| (address.device(), identity.identity_key)))
    }

    /// The accepted-key flag is outside the state, so that accepting doesn't wait for an
    /// exchange to end.
    fn is_recheck_wanted(&self) -> bool {
        self.letters.recheck.swap(false, Ordering::Relaxed)
    }
}
