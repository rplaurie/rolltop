//! Whose keys to trust.
//!
//! The contact in the vault says which account key the user trusts, on all of their Macs.
//! What the sessions have is brought in line with it before each device list. Someone who
//! isn't a contact yet has only the key that came with their first list.

use std::time::SystemTime;

use rolltop_protocol::{
    AccountKey, DeviceAddress, DeviceListUpdate, LetterSessions, ProtocolError, SignalSessions,
    SignedDeviceList,
};
use rolltop_vault::Vault;
use rolltop_vault::local::{Area, Change, Secret};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::DeviceList;

use crate::outbox::{self, Status, entry_change, save};
use crate::sessions::{Sessions, prefix_of, public_key};
use crate::{Error, Result, server};

/// Someone's key isn't the one that the user trusts: they have set up their account's letters
/// anew, or someone is posing as them. Nothing is sent to them or shown from them until the
/// user has accepted it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyChange {
    pub account: AccountId,
    /// The contact's name. Empty if there is no contact yet.
    pub name: String,
    kind: Kind,
    list: DeviceList,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    /// The account's key.
    Account = 0,
    /// Only the key of one of their Macs, which their account has signed.
    Device = 1,
}

/// What became of a device list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Trust {
    /// It is the account's newest.
    Current,
    /// A newer one is known. That one still counts.
    Old,
    /// It is signed with another key. A [`KeyChange`] is waiting for the user.
    KeyChanged,
}

fn note_name(me: &AccountId, account: &AccountId) -> String {
    format!("{}key-change/{}", prefix_of(me), account.to_text())
}

fn note(me: &AccountId, account: &AccountId, change: Option<(Kind, &[u8])>) -> Change {
    let contents = change.map(|(kind, list)| Secret::new([&[kind as u8], list].concat()));
    Change {
        area: Area::Notes,
        name: note_name(me, account),
        contents,
    }
}

fn read_note(vault: &Vault, me: &AccountId, account: &AccountId) -> Option<(Kind, DeviceList)> {
    let stored = vault.local_item(Area::Notes, &note_name(me, account));
    parse_note(&stored.ok()??)
}

fn parse_note(stored: &[u8]) -> Option<(Kind, DeviceList)> {
    let (kind, list) = stored.split_first()?;
    let kind = match kind {
        0 => Kind::Account,
        1 => Kind::Device,
        _ => return None,
    };
    Some((kind, DeviceList::new(list.to_vec())?))
}

fn parse(list: &DeviceList) -> Result<SignedDeviceList> {
    Ok(SignedDeviceList::from_bytes(list.as_bytes())?)
}

pub(crate) fn has_changed(vault: &Vault, me: &AccountId, account: &AccountId) -> bool {
    read_note(vault, me, account).is_some()
}

/// Takes in the device list that the server gave for somebody else.
pub(crate) fn learn(
    vault: &mut Vault,
    me: &AccountId,
    account: &AccountId,
    list: &DeviceList,
    now: SystemTime,
) -> Result<Trust> {
    let signed = parse(list)?;
    let text = account.to_text();
    let contact = vault.contact_of(account);
    let trusted = contact.and_then(|c| AccountKey::from_bytes(c.key.as_bytes()).ok());
    let mut sessions = Sessions::new(vault, me);
    let known = SignalSessions.account_key(&sessions, &text)?;
    let mut is_replaced = false;
    if let Some(trusted) = trusted.filter(|trusted| known.as_ref() != Some(trusted)) {
        SignalSessions.accept_account_key(&mut sessions, &text, &trusted)?;
        is_replaced = known.is_some();
    }
    match SignalSessions.update_devices(&mut sessions, &text, &signed, now) {
        Ok(_) => {
            if is_replaced {
                accept_devices(&mut sessions, account)?;
            }
            if matches!(read_note(vault, me, account), Some((Kind::Account, _))) {
                save(vault, vec![note(me, account, None)])?;
            }
            Ok(Trust::Current)
        }
        Err(ProtocolError::AccountKeyChanged(_)) => {
            let change = (Kind::Account, list.as_bytes());
            save(vault, vec![note(me, account, Some(change))])?;
            Ok(Trust::KeyChanged)
        }
        Err(ProtocolError::OldDeviceList { .. }) => Ok(Trust::Old),
        Err(e) => Err(e.into()),
    }
}

/// The user trusts the account's key, so also what it has signed.
fn accept_devices(sessions: &mut Sessions<'_>, account: &AccountId) -> Result<()> {
    let list = SignalSessions.device_list(sessions, &account.to_text())?;
    for listed in list.iter().flat_map(SignedDeviceList::devices) {
        let address: DeviceAddress = server::address(account, listed.device)?;
        SignalSessions.accept_identity(sessions, &address, &listed.identity_key)?;
    }
    Ok(())
}

/// Takes in the device list of the user's own account, and returns what it changed.
pub(crate) fn learn_own(
    vault: &mut Vault,
    me: &AccountId,
    list: &SignedDeviceList,
    now: SystemTime,
) -> Result<DeviceListUpdate> {
    let mut sessions = Sessions::new(vault, me);
    Ok(SignalSessions.update_devices(&mut sessions, &me.to_text(), list, now)?)
}

/// Remembers that one of somebody's Macs has another key than before.
pub(crate) fn device_changed(vault: &mut Vault, me: &AccountId, account: &AccountId) -> Result<()> {
    let list = SignalSessions.device_list(&Sessions::new(vault, me), &account.to_text())?;
    match list {
        Some(list) => {
            let change = (Kind::Device, list.as_bytes());
            save(vault, vec![note(me, account, Some(change))])
        }
        None => Err(Error::UnexpectedAnswer),
    }
}

/// Forgets a change that turned out not to be one: a letter to all of somebody's Macs could be
/// encrypted.
pub(crate) fn wrote_to(vault: &mut Vault, me: &AccountId, account: &AccountId) -> Result<()> {
    if has_changed(vault, me, account) {
        save(vault, vec![note(me, account, None)])?;
    }
    Ok(())
}

/// The same after reading a letter with the account key that the user trusts. That says
/// nothing about the person's other Macs.
pub(crate) fn heard_from(vault: &mut Vault, me: &AccountId, account: &AccountId) -> Result<()> {
    match read_note(vault, me, account) {
        Some((Kind::Account, _)) => save(vault, vec![note(me, account, None)]),
        _ => Ok(()),
    }
}

pub(crate) fn changes(vault: &Vault, me: &AccountId) -> Result<Vec<KeyChange>> {
    let prefix = format!("{}key-change/", prefix_of(me));
    let notes = vault.local_items(Area::Notes, &prefix)?;
    let changes = notes.into_iter().filter_map(|(name, stored)| {
        let account = AccountId::from_text(&name[prefix.len()..])?;
        let (kind, list) = parse_note(&stored)?;
        let contact = vault.contact_of(&account);
        // Accepted on another Mac. The next exchange tidies up.
        if kind == Kind::Account {
            let new = parse(&list).ok()?;
            let trusted = contact.as_ref().map(|contact| &contact.key);
            if trusted == Some(&public_key(new.account_key())) {
                return None;
            }
        }
        Some(KeyChange {
            account,
            name: contact.map(|contact| contact.name).unwrap_or_default(),
            kind,
            list,
        })
    });
    Ok(changes.collect())
}

/// Trusts the new key. Fails if it has changed once more since the user was asked.
pub(crate) fn accept(
    vault: &mut Vault,
    me: &AccountId,
    change: &KeyChange,
    now: SystemTime,
) -> Result<()> {
    let account = &change.account;
    let (kind, list) = read_note(vault, me, account).ok_or(Error::NotFound)?;
    let signed = parse(&list)?;
    let is_same = match kind {
        Kind::Account => *signed.account_key() == *parse(&change.list)?.account_key(),
        Kind::Device => list == change.list,
    };
    if kind != change.kind || !is_same {
        return Err(Error::NotFound);
    }
    // First, because the rest follows from it: if the app stops here, the next exchange
    // brings the sessions in line.
    if let (Kind::Account, Some(contact)) = (kind, vault.contact_of(account)) {
        vault.change_contact_key(contact.id, &public_key(signed.account_key()))?;
    }
    let mut sessions = Sessions::new(vault, me);
    // Without a device there are no sessions to bring in line.
    if SignalSessions.this_device(&sessions)?.is_some() {
        if kind == Kind::Account {
            let text = account.to_text();
            SignalSessions.accept_account_key(&mut sessions, &text, signed.account_key())?;
            match SignalSessions.update_devices(&mut sessions, &text, &signed, now) {
                Ok(_) | Err(ProtocolError::OldDeviceList { .. }) => {}
                Err(e) => return Err(e.into()),
            }
        }
        accept_devices(&mut sessions, account)?;
    }
    let mut items = vec![note(me, account, None)];
    for (id, mut entry) in outbox::list(vault, me)? {
        if entry.to.as_ref() == Some(account) && entry.status == Status::KeyChanged {
            entry.status = Status::Waiting;
            items.push(entry_change(me, &id, Some(&entry)));
        }
    }
    save(vault, items)
}
