//! Sending and receiving letters.
//!
//! [`Letters`] belongs to one signed-in account. The user writes with [`Letters::write`],
//! which needs no network, and [`Letters::exchange`] does the rest: it makes this Mac one of
//! the account's devices, saves what is waiting on the server, and sends what is waiting
//! here. Call it when the app starts, after `write`, and when the server says that something
//! is new. Nothing here runs by itself.
//!
//! `rolltop-vault` stores everything, `rolltop-protocol` encrypts, and the documentation of
//! `rolltop-wire` has the requests, under "Letters".
//!
//! # Where things are
//!
//! | What | Where | Reaches the user's other Macs |
//! |---|---|---|
//! | Letters in Inbox and Sent, contacts and the account keys to trust for them | Records of the vault | Yes, by syncing |
//! | This Mac's private keys, its sessions, device lists | `local_items` of the vault, encrypted | Never |
//! | Letters that haven't been sent | The same | Only once they are in Sent |
//!
//! A letter is encrypted once, with a key of its own, and each of the recipient's Macs gets that
//! key through its own session. So each saves the letter by itself. The record's id is computed from what the sender encrypted, with a random id in it, so the copies become
//! one record. The copy in Sent reaches the other Macs only by syncing.
//!
//! What is local belongs to an account as well as to a Mac:
//!
//! | The user | What happens |
//! |---|---|
//! | Signs out | Nothing is sent or received. Letters in the outbox wait. The Mac stays on the account's list, and letters to it wait on the server for up to 90 days |
//! | Signs out for good | Take this Mac off the list first, with [`Letters::remove_mac`]. Otherwise contacts go on sending to it, and each letter waits for 90 days |
//! | Signs in to the same account | The Mac goes on as the same device, without asking for the password again |
//! | Signs in to another account | It becomes a device of that account too, with other keys. What belongs to the first account rests until the user is back. Its waiting letters are never sent in the other's name |
//! | Changes the password | Nothing. The other Macs have to sign in again, and go on |
//! | Changes the vault's key, as signing in does | Everything local moves to the new key in the same transaction |
//! | Is taken off the list by another Mac | The server ends the session, and the next exchange deletes this Mac's keys. It needs the password to come back, as a new device |
//!
//! Letters and contacts are like notes: they stay in the vault whoever is signed in.
//!
//! # What a letter says
//!
//! The title, the Markdown, the writer's name and address, and a random id. It is padded, so its
//! size says little about its length. Letters from before the app kept the user's own address don't
//! have it, and older versions of the app ignore it.
//!
//! What a Mac gets through its session says which letter the key is for: its id, the account and
//! the device that it is from and to, and a hash of all that was encrypted. The server says these
//! too, and has to say the same. Otherwise it could make someone answer the wrong person, or give
//! them one letter for another. Such a letter isn't shown and nothing of it is saved. It stays on
//! the server and counts as [`Report::unverified`], or as [`Report::unreadable`] if what was
//! encrypted is missing or another. Those after it arrive as usual. The documentation of
//! `rolltop-wire` has the format and the order of the checks.
//!
//! The first versions of the app wrote letters without the two accounts. They can't be told from
//! forged ones, so they aren't shown either: see [`Report::too_old`]. The sender has to update the
//! app and send them again. In turn, those versions leave the letters of this one on the server
//! until they are updated.
//!
//! Anyone can write any name and address into a letter. The name shows at once. The address shows
//! and is kept in the writer's contact only after [`Letters::check_addresses`] has found out that
//! both lead to the account that sent the letter. An address that the user typed themselves isn't
//! replaced by it. `claims.rs` has the rules. The server only ever gets a hash of the address with
//! the name.
//!
//! # Once only, and never lost
//!
//! - **Receiving.** One commit saves the letter and uses up the key that read it. Only then
//!   is it acknowledged. If the app stops in between, the letter comes again, and its session
//!   knows it.
//! - **Sending.** The finished request is saved before the server first sees it, and is sent
//!   again as it is until there is an answer. The server accepts a letter id once. If the
//!   recipient's Macs change, the letter is encrypted again with another key, under the same id.
//!   When it is accepted, one commit moves the letter from the outbox to Sent.
//!
//! # What a letter costs
//!
//! Bytes in the first letter to someone, which starts a session with each Mac. In brackets, what
//! it was when the whole letter was encrypted for each Mac:
//!
//! | The recipient's Macs | Text | Uploaded | Stored on the server |
//! |---|---|---|---|
//! | 1 | 500 bytes | 8,216 (8,007) | 6,048 (5,895) |
//! | 2 | 500 bytes | 10,812 (15,915) | 7,959 (11,790) |
//! | 8 | 500 bytes | 26,388 (63,363) | 19,425 (47,160) |
//! | 1 | 1 MB | 1,444,547 (1,444,341) | 1,083,296 (1,083,145) |
//! | 2 | 1 MB | 1,447,143 (2,888,583) | 1,085,207 (2,166,290) |
//! | 8 | 1 MB | 1,462,719 (11,554,035) | 1,096,673 (8,665,160) |
//!
//! `tests/server.rs` prints them. Each Mac still downloads the whole letter.
//!
//! # Limits
//!
//! - A vault that is copied to another Mac or restored from a backup brings old session state
//!   with it. Two Macs that use the same keys disturb each other's sessions, and letters are
//!   then lost to one of them. Nothing notices that yet.
//! - The first letter to or from someone trusts the server for their account key. See
//!   `rolltop-protocol`. There is no way yet to compare keys outside Rolltop.
//! - The server sees who writes to whom and when, how many Macs they have, and about how long a
//!   letter is.
//! - If all eight places on the list are taken, only a Mac that is on it can free one.

mod claims;
mod contents;
mod exchange;
mod outbox;
mod server;
mod sessions;
mod trust;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use rolltop_crypto::AccountMasterKey;
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{SharedVault, Vault, VaultError};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::LetterId;
use rolltop_wire::{Address, ApiError, Identity, Name, RuleError};

use crate::exchange::{Run, State};
use crate::outbox::Writer;

pub use crate::claims::{Checked, tidy_address};
pub use crate::outbox::{Outbox, Status, To, Unsent, Waiting};
pub use crate::trust::KeyChange;
pub use rolltop_client::letters::Server;

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// Why something didn't work. None of these loses a letter.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// This Mac isn't one of the account's devices yet, or was taken off the list. That takes
    /// the account's master key, so the password. Letters wait meanwhile.
    #[error("turning on letters needs the password")]
    NeedsPassword,
    /// The account has as many devices as it can have. Take one off the list first, on a Mac
    /// that has letters turned on.
    #[error("the account has too many devices")]
    TooManyMacs,
    /// No answer from the server. Letters wait.
    #[error("the server can't be reached: {0}")]
    Offline(String),
    #[error("the session has ended")]
    SignedOut,
    #[error("too many requests; wait {retry_after_seconds} seconds")]
    RateLimited { retry_after_seconds: u32 },
    #[error("letters aren't available right now")]
    Unavailable,
    /// The server's answer made no sense, or tried to undo something. Perhaps this app is too
    /// old.
    #[error("the server gave an unexpected answer")]
    UnexpectedAnswer,
    #[error("the vault is closed")]
    Closed,
    #[error(transparent)]
    Vault(#[from] VaultError),
    #[error("the state of letters failed: {0}")]
    Sessions(String),

    /// The name or address can't be anyone's.
    #[error(transparent)]
    Rule(#[from] RuleError),
    /// A letter says where it is from, and the user signed in before the app kept that. Ask for
    /// their address, and make new [`Letters`] with it.
    #[error("the user's own address isn't known")]
    NeedsAddress,
    /// The recipient is the user.
    #[error("a letter can't go to its writer")]
    ToYourself,
    /// Letters have the same limit as notes.
    #[error("the letter is too large")]
    TooLarge,
    /// No such letter in the outbox, or the key has changed once more.
    #[error("there is nothing like that any more")]
    NotFound,
    /// The server may have the letter already. The next exchange finds out.
    #[error("the letter may have been sent already")]
    MayBeSent,
}

impl From<rolltop_client::Error> for Error {
    fn from(error: rolltop_client::Error) -> Self {
        use rolltop_client::Error as E;
        match error {
            E::Connection(message) => Self::Offline(message),
            E::Unconfirmed => Self::Offline(error.to_string()),
            E::Api(ApiError::Unauthorized) => Self::SignedOut,
            E::Api(ApiError::RateLimited {
                retry_after_seconds,
            }) => Self::RateLimited {
                retry_after_seconds,
            },
            E::Api(ApiError::Unavailable | ApiError::ServerFull | ApiError::Internal) => {
                Self::Unavailable
            }
            _ => Self::UnexpectedAnswer,
        }
    }
}

/// What an exchange did. Records are in the vault already.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Report {
    /// New letters in the Inbox.
    pub received: Vec<Uuid>,
    /// New copies in Sent.
    pub sent: Vec<Uuid>,
    /// Contacts that are new, or have a better name or an address.
    pub contacts: Vec<Uuid>,
    /// Numbers of Macs that have joined the account since this Mac last looked. Tell the user:
    /// they can read letters from now on.
    pub added_macs: Vec<u8>,
    /// Letters that made no sense although they were decrypted. They are gone.
    pub malformed: u32,
    pub(crate) left: exchange::Counts,
}

impl Report {
    /// Letters on the server whose sender can't be verified. Someone may be posing as them, so
    /// don't show these as letters.
    pub fn unverified(&self) -> u32 {
        self.left.unverified
    }

    /// Letters on the server that wait until the user accepts a [`KeyChange`].
    pub fn key_changed(&self) -> u32 {
        self.left.key_changed
    }

    /// Letters on the server that this Mac can't decrypt. Another of the user's Macs may be
    /// able to, and then they arrive by syncing.
    pub fn unreadable(&self) -> u32 {
        self.left.unreadable
    }

    /// Letters on the server that need a newer version of the app.
    pub fn too_new(&self) -> u32 {
        self.left.too_new
    }

    /// Letters on the server that an older version of the app wrote. They don't say whom they are
    /// from, so nobody can check what the server says about that. Don't name a sender.
    pub fn too_old(&self) -> u32 {
        self.left.too_old
    }
}

/// One of the account's Macs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mac {
    pub device: u8,
    pub is_this: bool,
}

/// Letters of one account on this Mac.
///
/// [`exchange`](Self::exchange) and [`remove_mac`](Self::remove_mac) wait for the network,
/// and for each other. They hold the vault only for moments. Everything else is quick.
pub struct Letters {
    account: AccountId,
    identity: Identity,
    name: String,
    /// The user's own, if it is known.
    address: Option<String>,
    clock: Box<dyn Fn() -> SystemTime + Send + Sync>,
    /// Locked during an exchange.
    state: Mutex<State>,
    /// The user has accepted a key, so what stayed on the server may be readable now.
    recheck: AtomicBool,
}

fn seconds(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .map_or(0, |time| time.as_secs())
}

fn with<T>(vault: &impl SharedVault, work: impl FnOnce(&mut Vault) -> Result<T>) -> Result<T> {
    vault.with(work).ok_or(Error::Closed)?
}

/// Every letter in the vault that hasn't been sent, oldest first. Needs no account: letters
/// of one that the user has signed out of are in it too.
pub fn unsent_letters(vault: &impl SharedVault) -> Result<Vec<Unsent>> {
    with(vault, |vault| outbox::unsent(vault))
}

/// Whether an account has this name and address.
pub fn is_identity_of(identity: &Identity, name: &str, address: &str) -> bool {
    matches!(
        (Name::new(name), Address::new(address)),
        (Ok(name), Ok(address)) if Identity::of(&name, &address) == *identity
    )
}

impl Letters {
    /// For a signed-in account. `name` and `address` are the user's own, as they typed them: they
    /// go into every letter. Without an address, or with one that isn't the account's, everything
    /// works except [`write`](Self::write).
    pub fn new(
        account: AccountId,
        identity: Identity,
        name: String,
        address: Option<String>,
    ) -> Self {
        Self::with_clock(account, identity, name, address, SystemTime::now)
    }

    /// For tests.
    #[doc(hidden)]
    pub fn with_clock(
        account: AccountId,
        identity: Identity,
        name: String,
        address: Option<String>,
        clock: impl Fn() -> SystemTime + Send + Sync + 'static,
    ) -> Self {
        let address = address.map(|address| tidy_address(&address));
        Self {
            address: address.filter(|address| is_identity_of(&identity, &name, address)),
            account,
            identity,
            name,
            clock: Box::new(clock),
            state: Mutex::default(),
            recheck: AtomicBool::default(),
        }
    }

    fn now(&self) -> SystemTime {
        (self.clock)()
    }

    /// Puts a letter in the outbox, with this title and Markdown. The next exchange sends it.
    pub fn write(
        &self,
        vault: &impl SharedVault,
        to: &To,
        title: &str,
        body: &str,
    ) -> Result<LetterId> {
        let writer = Writer {
            account: &self.account,
            identity: &self.identity,
            name: &self.name,
            address: self.address.as_deref(),
        };
        let now = self.now();
        with(vault, |vault| {
            outbox::write(vault, &writer, to, title, body, now)
        })
    }

    /// The letters that haven't been sent.
    pub fn outbox(&self, vault: &impl SharedVault) -> Result<Outbox> {
        with(vault, |vault| outbox::waiting(vault, &self.account))
    }

    /// The Markdown of a letter in the outbox.
    pub fn outbox_body(&self, vault: &impl SharedVault, id: &LetterId) -> Result<String> {
        with(vault, |vault| outbox::body(vault, &self.account, id))
    }

    /// Deletes a letter from the outbox. Fails with [`Error::MayBeSent`] if it may be too late.
    pub fn discard(&self, vault: &impl SharedVault, id: &LetterId) -> Result<()> {
        with(vault, |vault| outbox::discard(vault, &self.account, id))
    }

    /// Lets the next exchange try a letter again, whatever its [`Status`].
    pub fn retry(&self, vault: &impl SharedVault, id: &LetterId) -> Result<()> {
        with(vault, |vault| outbox::retry(vault, &self.account, id))
    }

    /// Whose key has changed, for the user to decide.
    pub fn key_changes(&self, vault: &impl SharedVault) -> Result<Vec<KeyChange>> {
        with(vault, |vault| trust::changes(vault, &self.account))
    }

    /// Trusts someone's new key, on all of the user's Macs. The next exchange sends and
    /// receives what waited for this.
    pub fn accept_key(&self, vault: &impl SharedVault, change: &KeyChange) -> Result<()> {
        let now = self.now();
        with(vault, |vault| {
            trust::accept(vault, &self.account, change, now)
        })?;
        self.recheck.store(true, Ordering::Relaxed);
        Ok(())
    }

    /// The Macs that get the account's letters, as far as this one knows. Empty if letters
    /// aren't turned on here.
    pub fn macs(&self, vault: &impl SharedVault) -> Result<Vec<Mac>> {
        let macs = with(vault, |vault| exchange::own_devices(vault, &self.account))?;
        let macs = macs.into_iter();
        Ok(macs
            .map(|(device, is_this)| Mac { device, is_this })
            .collect())
    }

    /// Exchanges letters with the server once. What it did until an error is kept and is in
    /// the report. `master_key` is needed only if this Mac isn't one of the account's devices
    /// yet: see [`Error::NeedsPassword`].
    pub fn exchange(
        &self,
        vault: &impl SharedVault,
        server: &impl Server,
        master_key: Option<&AccountMasterKey>,
    ) -> (Report, Result<()>) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let mut run = Run::new(vault, server, self, master_key, &mut state);
        let result = run.retrying(Run::exchange);
        (run.report, result)
    }

    /// Finds out whether the addresses in letters are their writers', and adds those that are to the
    /// contacts. Call it after an [`exchange`](Self::exchange), and again when it says so. Letters
    /// don't wait for it, and it doesn't hold up an exchange. What it did until an error is kept.
    pub fn check_addresses(
        &self,
        vault: &impl SharedVault,
        server: &impl Server,
    ) -> (Checked, Result<()>) {
        claims::check(vault, server, &self.account, || self.now())
    }

    /// Takes one of the user's Macs off the list. It gets no more letters, and its session
    /// ends. If it is this Mac, its letter keys are deleted and it stays signed in. The next
    /// exchange with the master key would turn on letters again.
    pub fn remove_mac(
        &self,
        vault: &impl SharedVault,
        server: &impl Server,
        master_key: &AccountMasterKey,
        device: u8,
    ) -> Result<()> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let mut run = Run::new(vault, server, self, Some(master_key), &mut state);
        run.retrying(|run| run.remove_device(device))
    }
}
