//! The addresses that letters say their writers have.
//!
//! Anyone can write anyone's name and address into a letter, to look like them in the address
//! book. So what a letter says is only a claim. This Mac looks up the name and address on the
//! server, just as for a recipient that the user has typed. Only if they lead to the account
//! that sent the letter does the contact get the address, and the name counts as confirmed.
//!
//! - **A claim is saved with its letter,** in the same commit, and only among this Mac's local
//!   items. It isn't shown, doesn't sync and isn't in the contact. If the app stops, the check
//!   is made later. The answer and the end of the claim are one commit, too.
//! - **Once for a contact, not for each letter.** There is at most one claim for an account, and
//!   none for a contact that has an address: one that the user typed, for example.
//! - **A claim that isn't true is forgotten.** A letter that comes more than a day later can
//!   make another one.
//! - **The user needs the same lookups** to write to someone new, and the server allows
//!   [20 an hour](rolltop_wire). [`MAX_CHECKS`] leaves most of them, however many strangers
//!   write. The claims wait.
//!
//! **What the server learns:** the hash of a name and address, as for any recipient. If the claim
//! is true, it knows the account by that hash already, and has just delivered its letter. It isn't
//! told what the check is for.

use std::time::SystemTime;

use rolltop_client::{Error as ClientError, letters::Server};
use rolltop_vault::local::{Area, Change, Commit};
use rolltop_vault::mail::NewContact;
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{SharedVault, Vault};
use rolltop_wire::account::AccountId;
use rolltop_wire::identity::is_default_ignorable;
use rolltop_wire::letters::FindRecipientRequest;
use rolltop_wire::{Address, ApiError, Identity, Name};
use serde::{Deserialize, Serialize};

use crate::contents::{Contents, name_to_show};
use crate::outbox::{json, save};
use crate::sessions::prefix_of;
use crate::{Result, seconds, with};

/// An address with more lines gets the rest on the last one.
const MAX_LINES: usize = 8;
/// No real address is longer in a letter, so nothing goes through a longer one. In bytes.
const MAX_CLAIM_LEN: usize = 16 * 1024;
/// How many claims this Mac checks in an hour.
const MAX_CHECKS: usize = 5;
const HOUR: u64 = 60 * 60;
const DAY: u64 = 24 * HOUR;

/// An address as its owner typed it, without what only takes up room or can't be seen. It has
/// the same identity.
pub fn tidy_address(address: &str) -> String {
    let visible: String = address
        .chars()
        .filter(|c| !is_default_ignorable(*c))
        .collect();
    let lines = visible
        .lines()
        .map(|line| line.split_whitespace().collect::<Vec<_>>().join(" "));
    let mut lines: Vec<_> = lines.filter(|line| !line.is_empty()).collect();
    if lines.len() > MAX_LINES {
        let rest = lines.split_off(MAX_LINES - 1);
        lines.push(rest.join(" "));
    }
    lines.join("\n")
}

/// Characters that an address can have but that don't show, which [`tidy_address`] keeps because
/// they count.
fn is_hidden(c: char) -> bool {
    (c.is_control() && c != '\n') || matches!(c, '\u{2800}' | '\u{FFF9}'..='\u{FFFB}')
}

/// What a letter says that its writer's name and address are, ready to be shown if it is true.
/// `None` if it doesn't say so, or if no account can have them.
fn claimed(letter: &Contents) -> Option<(String, String)> {
    if letter.address.len() > MAX_CLAIM_LEN {
        return None;
    }
    let (name, address) = (name_to_show(&letter.name), tidy_address(&letter.address));
    let is_plain = !(name.chars().chain(address.chars())).any(is_hidden);
    // `name_to_show` has checked the name. Spaces are single now, so this also limits the length.
    let is_possible = is_plain && !name.is_empty() && Address::new(&address).is_ok();
    is_possible.then_some((name, address))
}

/// What is known of an account's claim.
#[derive(Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
enum Claim {
    Open {
        name: String,
        address: String,
        /// In Unix seconds, like the next one.
        since: u64,
    },
    /// It wasn't true.
    Refused { at: u64 },
}

/// The checks of the last hour, in Unix seconds.
#[derive(Default, Serialize, Deserialize)]
struct Checks {
    at: Vec<u64>,
    /// The server takes no more before.
    wait_until: u64,
}

impl Checks {
    /// How many seconds until the next one may be made.
    fn wait(&mut self, now: u64) -> u64 {
        // A time in the future is from when the clock was wrong.
        self.at.retain(|at| *at <= now && now - at < HOUR);
        let limited = match self.wait_until.saturating_sub(now) {
            wait if wait <= DAY => wait,
            _ => 0,
        };
        let full = match self.at.len().checked_sub(MAX_CHECKS) {
            Some(extra) => self.at[extra] + HOUR - now,
            None => 0,
        };
        limited.max(full)
    }
}

fn claims_prefix(me: &AccountId) -> String {
    format!("{}claim/", prefix_of(me))
}

fn change<T: Serialize>(name: String, contents: Option<&T>) -> Change {
    Change {
        area: Area::Notes,
        name,
        contents: contents.and_then(json),
    }
}

fn claim_change(me: &AccountId, account: &AccountId, claim: Option<&Claim>) -> Change {
    let name = format!("{}{}", claims_prefix(me), account.to_text());
    change(name, claim)
}

/// A damaged one is like none.
fn read<T: for<'a> Deserialize<'a>>(vault: &Vault, name: &str) -> Option<T> {
    let stored = vault.local_item(Area::Notes, name).ok()??;
    serde_json::from_slice(&stored).ok()
}

/// The change that keeps what a received letter says about its writer, if there is anything to
/// check. It belongs into the commit that saves the letter.
pub(crate) fn note(
    vault: &Vault,
    me: &AccountId,
    from: &AccountId,
    letter: &Contents,
    now: SystemTime,
) -> Option<Change> {
    let has_address = |contact: rolltop_vault::mail::Contact| contact.address.is_some();
    if vault.contact_of(from).is_some_and(has_address) {
        return None;
    }
    let (name, address) = claimed(letter)?;
    let now = seconds(now);
    let known = read(vault, &format!("{}{}", claims_prefix(me), from.to_text()));
    let since = match known {
        Some(Claim::Refused { at }) if at <= now && now - at < DAY => return None,
        // It keeps its turn.
        Some(Claim::Open { since, .. }) => since.min(now),
        _ => now,
    };
    let claim = Claim::Open {
        name,
        address,
        since,
    };
    Some(claim_change(me, from, Some(&claim)))
}

/// What [`Letters::check_addresses`](crate::Letters::check_addresses) did.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Checked {
    /// Contacts that have an address now.
    pub contacts: Vec<Uuid>,
    /// There are more to check, in this many seconds.
    pub wait_seconds: Option<u64>,
}

enum Next {
    Nothing,
    Wait(u64),
    Check {
        account: AccountId,
        name: String,
        address: String,
    },
}

/// Finds the claim that has waited longest, and counts the check. Deletes those that don't matter
/// any more.
fn next(vault: &mut Vault, me: &AccountId, now: u64) -> Result<Next> {
    let prefix = claims_prefix(me);
    let mut items = Vec::new();
    let mut oldest: Option<(u64, AccountId, String, String)> = None;
    for (item, stored) in vault.local_items(Area::Notes, &prefix)? {
        let account = AccountId::from_text(&item[prefix.len()..]);
        let claim = serde_json::from_slice(&stored).ok();
        match (account, claim) {
            (Some(_), Some(Claim::Refused { at })) if at <= now && now - at < DAY => {}
            (
                Some(account),
                Some(Claim::Open {
                    name,
                    address,
                    since,
                }),
            ) if (vault.contact_of(&account)).is_some_and(|c| c.address.is_none()) => {
                if (oldest.as_ref()).is_none_or(|(first, ..)| since < *first) {
                    oldest = Some((since, account, name, address));
                }
            }
            // The user has typed the address, or another of their Macs has checked it.
            _ => items.push(change::<Claim>(item, None)),
        }
    }
    let next = match oldest {
        None => Next::Nothing,
        Some((_, account, name, address)) => {
            let mut checks: Checks = read(vault, &checks_name(me)).unwrap_or_default();
            match checks.wait(now) {
                0 => {
                    // Before the request, so that one whose answer gets lost counts.
                    checks.at.push(now);
                    items.push(change(checks_name(me), Some(&checks)));
                    Next::Check {
                        account,
                        name,
                        address,
                    }
                }
                wait => Next::Wait(wait),
            }
        }
    };
    if !items.is_empty() {
        save(vault, items)?;
    }
    Ok(next)
}

fn checks_name(me: &AccountId) -> String {
    format!("{}claim-checks", prefix_of(me))
}

/// Gives a contact the address that has turned out to be theirs.
fn accept(
    vault: &mut Vault,
    me: &AccountId,
    account: &AccountId,
    name: String,
    address: String,
) -> Result<Option<Uuid>> {
    let contact = vault.contact_of(account).map(|contact| NewContact {
        account: account.clone(),
        name,
        is_name_confirmed: true,
        // Not if the user has typed it meanwhile: the vault sees to that.
        address: Some(address),
        is_address_from_letter: true,
        key: contact.key,
    });
    let committed = vault.commit(Commit {
        items: vec![claim_change(me, account, None)],
        letter: None,
        contact,
    })?;
    Ok(committed.contact)
}

pub(crate) fn check(
    vault: &impl SharedVault,
    server: &impl Server,
    me: &AccountId,
    now: impl Fn() -> SystemTime,
) -> (Checked, Result<()>) {
    let mut checked = Checked::default();
    let result = check_all(vault, server, me, now, &mut checked);
    (checked, result)
}

fn check_all(
    vault: &impl SharedVault,
    server: &impl Server,
    me: &AccountId,
    now: impl Fn() -> SystemTime,
    checked: &mut Checked,
) -> Result<()> {
    loop {
        let (account, name, address) = match with(vault, |vault| next(vault, me, seconds(now())))? {
            Next::Nothing => return Ok(()),
            Next::Wait(seconds) => {
                checked.wait_seconds = Some(seconds);
                return Ok(());
            }
            Next::Check {
                account,
                name,
                address,
            } => (account, name, address),
        };
        // Of exactly what would be shown.
        let identity = Identity::of(&Name::new(&name)?, &Address::new(&address)?);
        let found = match server.find_recipient(&FindRecipientRequest { identity }) {
            Ok(answer) => answer.recipient,
            Err(ClientError::Api(ApiError::RateLimited {
                retry_after_seconds,
            })) => {
                let wait = u64::from(retry_after_seconds).clamp(1, DAY);
                with(vault, |vault| {
                    let mut checks: Checks = read(vault, &checks_name(me)).unwrap_or_default();
                    checks.wait_until = seconds(now()) + wait;
                    save(vault, vec![change(checks_name(me), Some(&checks))])
                })?;
                checked.wait_seconds = Some(wait);
                return Ok(());
            }
            Err(error) => return Err(error.into()),
        };
        let is_true = found.is_some_and(|found| found.account_id == account);
        with(vault, |vault| {
            if is_true {
                checked
                    .contacts
                    .extend(accept(vault, me, &account, name, address)?);
                return Ok(());
            }
            let refused = Claim::Refused { at: seconds(now()) };
            save(vault, vec![claim_change(me, &account, Some(&refused))])
        })?;
    }
}

#[cfg(test)]
mod tests {
    use rolltop_wire::letters::LetterId;

    use super::*;

    fn claimed_address(address: &str) -> Option<String> {
        let letter = Contents {
            id: LetterId::from_bytes([1; 16]),
            name: "Ada Lovelace".into(),
            address: address.into(),
            title: String::new(),
            body: String::new(),
        };
        claimed(&letter).map(|(_, address)| address)
    }

    #[test]
    fn an_address_is_a_few_plain_lines() {
        let plain = "12 St James's Square\nLondon";
        for address in [
            plain,
            "  12  St\tJames's Square \r\n\n \u{2003}London\n",
            "12 St James\u{200B}'s Square\n\u{202E}London\u{2069}\u{FEFF}",
        ] {
            assert_eq!(claimed_address(address).as_deref(), Some(plain));
        }
        assert_eq!(
            claimed_address("東京都千代田区\n丸の内一丁目9番").as_deref(),
            Some("東京都千代田区\n丸の内一丁目9番")
        );
        let many: Vec<_> = (1..=20).map(|n| format!("Line {n}")).collect();
        let shown = claimed_address(&many.join("\n")).unwrap();
        assert_eq!(shown.lines().count(), MAX_LINES);
        assert!(shown.ends_with("\nLine 8 Line 9 Line 10 Line 11 Line 12 Line 13 Line 14 Line 15 Line 16 Line 17 Line 18 Line 19 Line 20"));

        for refused in [
            String::new(),
            "London".into(),
            "a".repeat(257),
            format!("12 St James's Square{}", " ".repeat(MAX_CLAIM_LEN)),
            "12 St James's\u{7} Square".into(),
            "12 St James's Square\u{2800}".into(),
            "12 St James's Square\0".into(),
        ] {
            assert_eq!(claimed_address(&refused), None, "{refused:?}");
        }
    }

    /// Otherwise the user's own address, once tidied, wouldn't be the one of their account.
    #[test]
    fn a_tidy_address_has_the_same_identity() {
        let identity = |address: &str| Address::new(address).map(|a| a.as_str().to_owned());
        for c in '\0'..=char::MAX {
            let address = format!("12 St James{c}\u{301}s Square\n{c}London");
            let tidy = tidy_address(&address);
            if tidy != address && identity(&address).is_ok() {
                assert_eq!(identity(&tidy), identity(&address), "{c:?}");
            }
        }
        let many = "Line of it\n".repeat(20);
        assert_eq!(identity(&tidy_address(&many)), identity(&many));
    }

    #[test]
    fn checks_are_spread_out() {
        let mut checks = Checks::default();
        for n in 0..5 {
            assert_eq!(checks.wait(1000 + n), 0);
            checks.at.push(1000 + n);
        }
        assert_eq!(checks.wait(1010), HOUR - 10);
        assert_eq!(checks.wait(1000 + HOUR), 0);
        assert_eq!(checks.at.len(), 4);
        checks.wait_until = 1000 + HOUR + 60;
        assert_eq!(checks.wait(1000 + HOUR), 60);
        // The clock was wrong, and is set back.
        assert_eq!(checks.wait(0), 1000 + HOUR + 60);
        checks.wait_until = 9 * DAY;
        assert_eq!(checks.wait(0), 0);
    }
}
