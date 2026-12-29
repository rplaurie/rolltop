//! Letters that are waiting on the server.
//!
//! [`Sessions`] saves a letter in the same commit as the session that can't read it a second
//! time. Only after that is the letter acknowledged, and the server deletes it. If the app
//! stops in between, the letter comes again, and the session says that it was received.
//!
//! Letters that can't be read or trusted stay on the server, because that may change: the
//! user accepts a key, or updates the app. The server deletes them after 90 days.

use std::ops::AddAssign;
use std::time::SystemTime;

use rolltop_protocol::{LetterSessions, ProtocolError, SignalSessions};
use rolltop_sync::SharedVault;
use rolltop_vault::VaultError;
use rolltop_wire::letters::*;

use super::{CHECK_EVERY, Run, is_over};
use crate::sessions::Sessions;
use crate::trust::{self, Trust};
use crate::{Error, Result, Server, server};

/// What stays on the server, and how far this Mac has looked. Without this, every exchange
/// would download it again.
#[derive(Default)]
pub(crate) struct Left {
    /// The last letter that was looked at.
    after: u64,
    /// When this Mac last started from the beginning.
    since: Option<SystemTime>,
    pub counts: Counts,
}

/// How many letters stay on the server, and why.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Counts {
    pub unverified: u32,
    pub key_changed: u32,
    pub unreadable: u32,
    pub too_new: u32,
    pub too_old: u32,
}

impl AddAssign for Counts {
    fn add_assign(&mut self, other: Self) {
        self.unverified += other.unverified;
        self.key_changed += other.key_changed;
        self.unreadable += other.unreadable;
        self.too_new += other.too_new;
        self.too_old += other.too_old;
    }
}

/// What to do with a letter.
enum Fate {
    /// It is saved, or was before, or is no letter for the user.
    Done,
    Stays(fn(&mut Counts) -> &mut u32),
}

const UNVERIFIED: Fate = Fate::Stays(|counts| &mut counts.unverified);
const KEY_CHANGED: Fate = Fate::Stays(|counts| &mut counts.key_changed);
const UNREADABLE: Fate = Fate::Stays(|counts| &mut counts.unreadable);
const TOO_NEW: Fate = Fate::Stays(|counts| &mut counts.too_new);
const TOO_OLD: Fate = Fate::Stays(|counts| &mut counts.too_old);

impl<V: SharedVault, S: Server> Run<'_, V, S> {
    pub(super) fn receive(&mut self) -> Result<()> {
        let now = self.now();
        if self.is_recheck_wanted() || is_over(self.state.left.since, CHECK_EVERY, now) {
            self.state.left = Left {
                since: Some(now),
                ..Left::default()
            };
        }
        let result = self.receive_pages();
        self.report.left = self.state.left.counts;
        result
    }

    fn receive_pages(&mut self) -> Result<()> {
        loop {
            let after = self.state.left.after;
            let page = self.ask(|server| server.receive(&ReceiveRequest { after }))?;
            let mut last = after;
            let mut done = Vec::new();
            let mut counts = Counts::default();
            let mut result = Ok(());
            for letter in &page.letters {
                if letter.id <= last {
                    result = Err(Error::UnexpectedAnswer);
                    break;
                }
                match self.open(letter) {
                    Ok(Fate::Done) => done.push(letter.id),
                    Ok(Fate::Stays(count)) => *count(&mut counts) += 1,
                    Err(error) => {
                        result = Err(error);
                        break;
                    }
                }
                last = letter.id;
            }
            // Also if a later one failed: these are saved.
            if !done.is_empty() {
                let request = AcknowledgeRequest { ids: done };
                self.ask(|server| server.acknowledge(&request))?;
            }
            self.state.left.after = last;
            self.state.left.counts += counts;
            result?;
            if !page.more {
                return Ok(());
            }
            if page.letters.is_empty() {
                return Err(Error::UnexpectedAnswer);
            }
        }
    }

    /// Checks a letter, decrypts and saves it. Unless it is [`Fate::Done`], nothing is saved.
    fn open(&mut self, letter: &WaitingLetter) -> Result<Fate> {
        let from = &letter.from;
        let Some(device) = self.state.device else {
            return Err(Error::UnexpectedAnswer);
        };
        let to = server::address(self.me(), device)?;
        let Ok(envelope) = server::waiting(letter, to) else {
            return Ok(UNREADABLE);
        };
        let body = letter.body.as_ref().map(LetterBody::as_bytes);
        let now = self.now();
        let mut has_asked = false;
        loop {
            let (result, saved) = self.with(|vault| {
                let mut sessions = Sessions::receiving(vault, self.me(), letter.sent_at);
                let result =
                    SignalSessions.decrypt(&mut sessions, &envelope, body, now, LONGEST_WAIT);
                Ok((result, sessions.saved))
            })?;
            let error = match result {
                Ok(_) => {
                    match saved {
                        Some(saved) => {
                            self.report.received.extend(saved.letter);
                            self.report.contacts.extend(saved.contact);
                        }
                        // Its sender's app is broken. Nothing can be shown of it.
                        None => self.report.malformed += 1,
                    }
                    if letter.kind == EnvelopeKind::Handshake {
                        // It used up a prekey.
                        self.state.checked_at = None;
                    }
                    self.with(|vault| trust::heard_from(vault, self.me(), from))?;
                    return Ok(Fate::Done);
                }
                Err(error) => error,
            };
            let is_list_old = match &error {
                ProtocolError::AlreadyReceived | ProtocolError::RemovedDevice(_) => {
                    return Ok(Fate::Done);
                }
                ProtocolError::NewFormat => return Ok(TOO_NEW),
                ProtocolError::OldFormat => return Ok(TOO_OLD),
                // The server says that it is from someone else, or it wasn't meant for this
                // account.
                ProtocolError::Mislabelled => return Ok(UNVERIFIED),
                ProtocolError::UnverifiedDevice(_) => true,
                ProtocolError::IdentityChanged(change) if !change.listed => true,
                ProtocolError::IdentityChanged(_) => {
                    self.with(|vault| trust::device_changed(vault, self.me(), from))?;
                    return Ok(KEY_CHANGED);
                }
                ProtocolError::PrekeyGone
                | ProtocolError::NoSession(_)
                | ProtocolError::Undecryptable(_)
                | ProtocolError::WrongBody
                | ProtocolError::InvalidAddress
                | ProtocolError::Damaged(_) => return Ok(UNREADABLE),
                ProtocolError::Storage(e)
                    if matches!(e.downcast_ref(), Some(VaultError::Tampered(_))) =>
                {
                    return Ok(UNREADABLE);
                }
                _ => false,
            };
            if !is_list_old {
                return Err(error.into());
            }
            if has_asked || *from == *self.me() {
                return Ok(UNVERIFIED);
            }
            has_asked = true;
            match self.ask_for_devices(from) {
                Ok(Some(Trust::KeyChanged)) => return Ok(KEY_CHANGED),
                Ok(Some(Trust::Current | Trust::Old)) => {}
                // The server doesn't say who this is, or makes no sense.
                Ok(None) | Err(Error::RateLimited { .. } | Error::UnexpectedAnswer) => {
                    return Ok(UNVERIFIED);
                }
                Err(error) => return Err(error),
            }
        }
    }
}
