//! Letters that are waiting on this Mac. See [`crate::outbox`].

use std::collections::HashSet;
use std::time::Duration;

use rolltop_protocol::{LetterSessions, ProtocolError, SignalSessions};
use rolltop_vault::SharedVault;
use rolltop_vault::local::Commit;
use rolltop_vault::mail::{Mailbox, NewContact, NewLetter};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::*;

use super::{MAX_ROUNDS, Run};
use crate::contents::{FORMAT, pack};
use crate::outbox::{self, Entry, Envelopes, Status, entry_change, envelopes_change, save};
use crate::sessions::Sessions;
use crate::trust::{self, Trust};
use crate::{Error, Result, Server, seconds, server};

/// How long to send the same envelopes again. Later they are made anew, because the
/// recipient doesn't keep the keys for them forever.
pub(super) const ENVELOPE_LIFE: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// How long to wait if the recipient has too many letters waiting.
const FULL_MAILBOX_WAIT: Duration = Duration::from_secs(15 * 60);

/// How an attempt to send a letter ended.
enum Attempt {
    Sent,
    /// Not sent, for this reason.
    Stays(Status),
    /// The user took it back, or the recipient's Macs have changed.
    Again,
}

impl<V: SharedVault, S: Server> Run<'_, V, S> {
    /// Sends everything that is due. A letter that can't be sent doesn't hold up the others.
    pub(super) fn send_all(&mut self) -> Result<()> {
        let mut tried = HashSet::new();
        let mut result = Ok(());
        // Looks again each time, for letters that the user has written meanwhile.
        loop {
            let now = seconds(self.now());
            let next = self.with(|vault| {
                let entries = outbox::list(vault, self.me())?;
                let mut due = entries.into_iter().filter(|(_, entry)| entry.is_due(now));
                Ok(due.find(|(id, _)| !tried.contains(id)))
            })?;
            let Some((id, _)) = next else {
                return result;
            };
            tried.insert(id.clone());
            match self.send(&id) {
                Ok(()) => {}
                // The server's answer about this one letter, or its recipient.
                Err(error @ (Error::UnexpectedAnswer | Error::Sessions(_))) => {
                    result = result.and(Err(error));
                }
                Err(error) => return Err(error),
            }
        }
    }

    fn send(&mut self, id: &LetterId) -> Result<()> {
        for _ in 0..MAX_ROUNDS {
            let address = self.letters.address.as_deref();
            let entry = self.with(|vault| outbox::load_to_send(vault, self.me(), id, address))?;
            let Some(entry) = entry else {
                return Ok(());
            };
            let status = match self.attempt(id, entry) {
                Ok(Attempt::Sent) => return Ok(()),
                Ok(Attempt::Again) => continue,
                Ok(Attempt::Stays(status)) => status,
                Err(Error::RateLimited {
                    retry_after_seconds,
                }) => Status::TooManyTries {
                    until: seconds(self.now()) + u64::from(retry_after_seconds),
                },
                Err(error) => return Err(error),
            };
            return self.update(id, |entry| entry.status = status);
        }
        Err(Error::UnexpectedAnswer)
    }

    /// Changes an entry, unless it is gone.
    fn update(&self, id: &LetterId, change: impl FnOnce(&mut Entry)) -> Result<()> {
        self.with(|vault| match outbox::load(vault, self.me(), id)? {
            Some(mut entry) => {
                change(&mut entry);
                save(vault, vec![entry_change(self.me(), id, Some(&entry))])
            }
            None => Ok(()),
        })
    }

    fn attempt(&mut self, id: &LetterId, entry: Entry) -> Result<Attempt> {
        let to = match (&entry.to, &entry.identity) {
            (Some(to), _) => to.clone(),
            (None, Some(identity)) => {
                let request = FindRecipientRequest {
                    identity: identity.clone(),
                };
                let found = self.ask(|server| server.find_recipient(&request))?;
                let Some(found) = found.recipient else {
                    return Ok(Attempt::Stays(Status::NoSuchPerson));
                };
                let to = found.account_id;
                if to == *self.me() {
                    return Err(Error::UnexpectedAnswer);
                }
                // The answer to `devices` would be the same.
                let trust = self.learn(&to, &found.device_list)?;
                self.update(id, |entry| entry.to = Some(to.clone()))?;
                if trust == Trust::KeyChanged {
                    return Ok(Attempt::Stays(Status::KeyChanged));
                }
                to
            }
            (None, None) => return Err(Error::Sessions("a letter has no recipient".into())),
        };

        // Before anything else, because the server may have accepted them already.
        let was_perhaps_sent = entry.may_be_sent;
        let ready = self.with(|vault| Ok(self.ready_envelopes(vault, id, &to)))?;
        let request = match ready {
            Some(envelopes) => envelopes.request,
            None => match self.make_envelopes(id, &to, &entry)? {
                Ok(request) => request,
                Err(attempt) => return Ok(attempt),
            },
        };
        if !was_perhaps_sent {
            // `make_envelopes` has saved this already, if it was called.
            self.update(id, |entry| entry.may_be_sent = true)?;
        }

        let answer = (self.server.send(&request)).inspect_err(|error| {
            self.is_refused |= matches!(
                error,
                rolltop_client::Error::Api(rolltop_wire::ApiError::InvalidRequest)
            );
        });
        let answer = match answer {
            Ok(answer) => answer,
            Err(error) => {
                if Self::is_definite(&error) && !was_perhaps_sent {
                    self.update(id, |entry| entry.may_be_sent = false)?;
                }
                return Err(error.into());
            }
        };
        match answer {
            SendResponse::Accepted => self.is_sent(id, to),
            // From here on, it is certain that no earlier attempt was accepted either: the
            // server looks for that first.
            SendResponse::DevicesChanged { device_list } => {
                self.is_refused_as_made(id, false)?;
                Ok(match self.learn(&to, &device_list)? {
                    Trust::KeyChanged => Attempt::Stays(Status::KeyChanged),
                    Trust::Current | Trust::Old => Attempt::Again,
                })
            }
            SendResponse::MailboxFull => {
                self.update(id, |entry| entry.may_be_sent = false)?;
                let until = seconds(self.now()) + FULL_MAILBOX_WAIT.as_secs();
                Ok(Attempt::Stays(Status::MailboxFull { until }))
            }
            SendResponse::NoRecipient => {
                self.is_refused_as_made(id, true)?;
                Ok(Attempt::Stays(Status::NoSuchPerson))
            }
            SendResponse::Unknown => Err(Error::UnexpectedAnswer),
        }
    }

    /// Deletes a letter's envelopes, which are of no use any more.
    fn is_refused_as_made(&self, id: &LetterId, is_nobody: bool) -> Result<()> {
        self.with(|vault| {
            let mut items = vec![envelopes_change(self.me(), id, None)];
            if let Some(mut entry) = outbox::load(vault, self.me(), id)? {
                entry.may_be_sent = false;
                if is_nobody && entry.identity.is_some() {
                    // Someone else may get the name and address.
                    entry.to = None;
                }
                items.push(entry_change(self.me(), id, Some(&entry)));
            }
            save(vault, items)
        })
    }

    /// The envelopes from an earlier attempt, unless they are too old, from another version of
    /// the app that wrote letters in another format, or for a device list that isn't the newest.
    fn ready_envelopes(
        &self,
        vault: &mut rolltop_vault::Vault,
        id: &LetterId,
        to: &AccountId,
    ) -> Option<Envelopes> {
        let envelopes = outbox::load_envelopes(vault, self.me(), id)?;
        let age = seconds(self.now()).checked_sub(envelopes.made_at)?;
        let sessions = Sessions::new(vault, self.me());
        let list = SignalSessions
            .device_list(&sessions, &to.to_text())
            .ok()??;
        let is_good = age < ENVELOPE_LIFE.as_secs()
            && envelopes.format == FORMAT
            && envelopes.request.to == *to
            && envelopes.request.list_version == list.version();
        is_good.then_some(envelopes)
    }

    /// Encrypts a letter, and its key for each of the recipient's Macs, and saves the request.
    /// The key is a new one each time, so a letter that is made again never shares one.
    fn make_envelopes(
        &mut self,
        id: &LetterId,
        to: &AccountId,
        entry: &Entry,
    ) -> Result<std::result::Result<SendRequest, Attempt>> {
        match self.ask_for_devices(to)? {
            Some(Trust::Current) => {}
            Some(Trust::KeyChanged) => return Ok(Err(Attempt::Stays(Status::KeyChanged))),
            Some(Trust::Old) => return Err(Error::UnexpectedAnswer),
            None => return Ok(Err(Attempt::Stays(Status::NoSuchPerson))),
        }
        let now = self.now();
        let text = to.to_text();
        let (list, new) = self.sessions(|signal, sessions| {
            let mut new = Vec::new();
            let list = signal.device_list(sessions, &text)?;
            for listed in list.iter().flat_map(|list| list.devices()) {
                let address = server::address(to, listed.device)?;
                if signal.needs_bundle(sessions, &address, now)? {
                    new.push(listed.device);
                }
            }
            Ok((list, new))
        })?;
        let list = list.ok_or(Error::UnexpectedAnswer)?;
        if list.devices().is_empty() {
            return Ok(Err(Attempt::Stays(Status::NoSuchPerson)));
        }

        let mut bundles = Vec::new();
        if !new.is_empty() {
            let request = BundlesRequest {
                account_id: to.clone(),
                list_version: list.version(),
                devices: new.clone(),
            };
            bundles = match self.ask(|server| server.bundles(&request))? {
                BundlesResponse::Bundles { bundles } => bundles,
                BundlesResponse::DevicesChanged { device_list } => {
                    return Ok(Err(match self.learn(to, &device_list)? {
                        Trust::KeyChanged => Attempt::Stays(Status::KeyChanged),
                        Trust::Current | Trust::Old => Attempt::Again,
                    }));
                }
                BundlesResponse::NoRecipient => {
                    return Ok(Err(Attempt::Stays(Status::NoSuchPerson)));
                }
                BundlesResponse::Unknown => return Err(Error::UnexpectedAnswer),
            };
            if !bundles.iter().map(|bundle| bundle.device).eq(new) {
                return Err(Error::UnexpectedAnswer);
            }
        }

        let plaintext = pack(entry.contents.as_bytes());
        let result = self.with(|vault| {
            let mut sessions = Sessions::new(vault, self.me());
            let made = (|| {
                for bundle in bundles {
                    let device = bundle.device;
                    let key = list.identity_key(device).cloned();
                    let address = server::address(to, device)?;
                    let key = key.ok_or(ProtocolError::UnverifiedDevice(address.clone()))?;
                    let bundle = server::bundle(bundle, key);
                    SignalSessions.start_session(&mut sessions, &address, &bundle, now)?;
                }
                let devices = list.devices().iter();
                let addresses = devices.map(|listed| server::address(to, listed.device));
                let addresses = addresses.collect::<rolltop_protocol::Result<Vec<_>>>()?;
                SignalSessions.encrypt(&mut sessions, &addresses, id.as_bytes(), &plaintext, now)
            })();
            let encrypted = match made {
                Ok(encrypted) => encrypted,
                Err(ProtocolError::IdentityChanged(_)) => {
                    trust::device_changed(vault, self.me(), to)?;
                    return Ok(Err(Attempt::Stays(Status::KeyChanged)));
                }
                Err(error) => return Err(error.into()),
            };
            let keys: Option<Vec<_>> = encrypted.envelopes.into_iter().map(server::key).collect();
            let request = SendRequest {
                letter_id: id.clone(),
                to: to.clone(),
                list_version: list.version(),
                // `write` prevents that it is too large.
                body: LetterBody::new(encrypted.body).ok_or(Error::TooLarge)?,
                keys: keys.ok_or(Error::UnexpectedAnswer)?,
            };
            let made = Envelopes {
                made_at: seconds(now),
                format: FORMAT,
                request,
            };
            // Unless the user took the letter back meanwhile.
            let Some(mut entry) = outbox::load(vault, self.me(), id)? else {
                return Ok(Err(Attempt::Again));
            };
            entry.may_be_sent = true;
            let items = vec![
                envelopes_change(self.me(), id, Some(&made)),
                entry_change(self.me(), id, Some(&entry)),
            ];
            save(vault, items)?;
            trust::wrote_to(vault, self.me(), to)?;
            Ok(Ok(made.request))
        })?;
        Ok(result)
    }

    /// Moves an accepted letter to Sent, and its recipient to the contacts.
    fn is_sent(&mut self, id: &LetterId, to: AccountId) -> Result<Attempt> {
        let now = self.now();
        let committed = self.with(|vault| {
            let Some(entry) = outbox::load(vault, self.me(), id)? else {
                return Ok(None);
            };
            let contents = entry.read_contents()?;
            let key = Sessions::new(vault, self.me()).trusted_key(&to)?;
            let committed = vault.commit(Commit {
                items: vec![
                    entry_change(self.me(), id, None),
                    envelopes_change(self.me(), id, None),
                ],
                letter: Some(NewLetter {
                    mailbox: Mailbox::Sent,
                    account: to.clone(),
                    name: entry.name.clone(),
                    title: contents.title,
                    body: contents.body,
                    date: now,
                    from_removed_device: false,
                    source: entry.contents.into_bytes(),
                }),
                contact: Some(NewContact {
                    account: to,
                    name: entry.name,
                    is_name_confirmed: entry.is_name_confirmed,
                    address: entry.address,
                    is_address_from_letter: false,
                    key,
                }),
            })?;
            Ok(Some(committed))
        })?;
        if let Some(committed) = committed {
            self.report.sent.extend(committed.letter);
            self.report.contacts.extend(committed.contact);
        }
        Ok(Attempt::Sent)
    }
}
