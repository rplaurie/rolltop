//! Syncing the vault with an account, for Swift. `rolltop-sync` has the rules.
//!
//! Swift decides when to sync. Each sync runs on a thread of its own and holds the vault
//! only while it reads or writes it, so the user can go on writing.

use std::sync::Arc;

use rolltop_client as client;
use rolltop_sync as core;
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{self as vault, sync::Changes};
use rolltop_wire::account::{AccountId, Session};

use crate::account::{AccountClient, AccountSession, in_background, token_of};
use crate::vault::{Vault, VaultError};

/// Why a sync stopped. What it did until then is kept, the next one goes on from there,
/// and nothing is lost.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum SyncError {
    /// No answer from the server. Normal without a connection.
    #[error("the server can't be reached: {message}")]
    Offline { message: String },
    /// The session has ended: the password was changed on another Mac, for example.
    #[error("the session has ended")]
    SignedOut,
    /// Don't try again before that.
    #[error("too many requests; wait {retry_after_seconds} seconds")]
    RateLimited { retry_after_seconds: u32 },
    /// The server has a problem.
    #[error("syncing isn't available right now")]
    Unavailable,
    /// The server's answer made no sense, perhaps because this app is too old.
    #[error("the server gave an unexpected answer")]
    UnexpectedAnswer,
    /// The observer asked for it, the vault was closed, or its key or account changed.
    #[error("the sync was stopped")]
    Stopped,
    /// The account's notes have another key than this vault.
    #[error("the vault has another key than the account")]
    WrongKey,
    /// The vault failed, for example because the disk is full.
    #[error("the vault failed: {message}")]
    Vault { message: String },
}

impl From<core::Error> for SyncError {
    fn from(error: core::Error) -> Self {
        use core::Error as E;
        match error {
            E::Offline(message) => Self::Offline { message },
            E::SignedOut => Self::SignedOut,
            E::RateLimited {
                retry_after_seconds,
            } => Self::RateLimited {
                retry_after_seconds,
            },
            E::Unavailable => Self::Unavailable,
            E::UnexpectedAnswer => Self::UnexpectedAnswer,
            E::Closed | E::Vault(vault::VaultError::NotSyncing) => Self::Stopped,
            E::Vault(vault::VaultError::WrongKey) => Self::WrongKey,
            E::Vault(error) => Self::Vault {
                message: error.to_string(),
            },
        }
    }
}

/// What is left to say after a sync that got through.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncReport {
    /// How far syncing has come.
    pub status: SyncStatus,
    /// There is no room in the account for some of the changes. `storage` says why.
    pub is_storage_full: bool,
    /// How many bytes the account stores and may store. Nil if an older server didn't say.
    pub storage: Option<AccountStorage>,
    /// The server had lost something, and this Mac has put back what it could.
    pub server_went_back: bool,
}

/// What a vault and its account's server don't share yet.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncStatus {
    /// How many of this Mac's changes the server doesn't have, whatever the reason.
    pub waiting: u32,
    /// Notes that can't sync because they are too large. Included in `waiting`.
    pub too_large: Vec<Uuid>,
    /// How many of the account's records this Mac can't read. They may be damaged, or
    /// from a newer version of the app.
    pub unreadable: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccountStorage {
    pub used: u64,
    pub limit: u64,
    /// When the limit will be higher. Nil if it stays as it is.
    pub limit_grows_in_seconds: Option<u32>,
    /// The whole server has no room for more, whatever the account's limit is.
    pub server_is_full: bool,
}

/// Follows a sync. The methods are called on the sync's thread.
#[uniffi::export(with_foreign)]
pub trait SyncObserver: Send + Sync {
    /// Another Mac's changes are in the vault: read the folders, notes and the open note
    /// again. Can be called several times, also before the sync fails.
    fn vault_changed(&self);
    /// Asked before each step, with the vault locked, so don't use the vault here. After `true`, the sync leaves the vault alone, sends
    /// nothing more and fails with `Stopped`. It may still wait for an answer first.
    fn should_stop(&self) -> bool;
}

/// The vault, until the observer wants to stop.
pub(crate) struct ObservedVault {
    pub vault: Arc<Vault>,
    pub observer: Arc<dyn SyncObserver>,
}

impl vault::SharedVault for ObservedVault {
    fn with<T>(&self, work: impl FnOnce(&mut vault::Vault) -> T) -> Option<T> {
        let mut vault = self.vault.lock_any();
        // Asked while the vault is locked: once the observer wants to stop and somebody
        // else has had the vault, this sync can't change it any more.
        if self.observer.should_stop() {
            return None;
        }
        vault.as_mut().map(work)
    }
}

#[uniffi::export]
impl AccountClient {
    /// Syncs `vault` with the session's account once. Only one sync of a vault may run at
    /// a time, not counting those that were told to stop: they can only wait for an answer
    /// that nobody needs any more.
    ///
    /// The vault must have the account's key. Closing it stops the sync.
    pub async fn sync(
        &self,
        vault: Arc<Vault>,
        session: AccountSession,
        observer: Arc<dyn SyncObserver>,
    ) -> Result<SyncReport, SyncError> {
        let client = self.client.clone();
        in_background(move || run(&client, vault, &session, observer)).await
    }
}

fn run(
    client: &client::Client,
    vault: Arc<Vault>,
    session: &AccountSession,
    observer: Arc<dyn SyncObserver>,
) -> Result<SyncReport, SyncError> {
    // The user must sign in again if the stored session can't be used.
    let session = Session {
        account_id: AccountId::from_text(&session.account_id).ok_or(SyncError::SignedOut)?,
        token: token_of(session).map_err(|_| SyncError::SignedOut)?,
    };
    let server = client::SignedInServer {
        client,
        session: &session,
    };
    let observed = ObservedVault {
        vault,
        observer: observer.clone(),
    };
    let on_change = |_: Changes| observer.vault_changed();
    let report = core::sync(&observed, &server, &session.account_id, on_change)?;
    Ok(SyncReport {
        status: SyncStatus {
            waiting: report.waiting,
            too_large: report.too_large,
            unreadable: report.unreadable,
        },
        is_storage_full: report.is_storage_full,
        storage: report.storage.map(|storage| AccountStorage {
            used: storage.used,
            limit: storage.limit,
            limit_grows_in_seconds: storage.limit_grows_in_seconds,
            server_is_full: storage.server_is_full,
        }),
        server_went_back: report.server_went_back,
    })
}

#[uniffi::export]
impl Vault {
    /// How far syncing with the account `account_id` has come, without asking the server.
    /// Nil if the vault never synced with it.
    pub fn sync_status(&self, account_id: String) -> Result<Option<SyncStatus>, VaultError> {
        let Some(account) = AccountId::from_text(&account_id) else {
            return Ok(None);
        };
        match self.lock()?.sync_status(&account) {
            Ok(status) => Ok(Some(SyncStatus {
                waiting: status.waiting,
                too_large: status.too_large,
                unreadable: status.unreadable,
            })),
            Err(vault::VaultError::NotSyncing) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::thread;

    use futures_executor::block_on;
    use rolltop_wire::ApiError;
    use rolltop_wire::account::SessionToken;
    use rolltop_wire::vault::{Ciphertext, PullResponse, Record, RecordId, VaultId};
    use tempfile::TempDir;

    use super::*;

    /// Wants to stop after this many steps.
    struct Observer {
        steps_left: AtomicU32,
    }

    impl SyncObserver for Observer {
        fn vault_changed(&self) {}
        fn should_stop(&self) -> bool {
            let next = |left: u32| left.checked_sub(1);
            let result = (self.steps_left).fetch_update(Ordering::Relaxed, Ordering::Relaxed, next);
            result.is_err()
        }
    }

    /// Wants to stop once the server has got a request, if `stops`.
    struct Late {
        vault: Arc<Vault>,
        requests: Arc<AtomicU32>,
        stops: bool,
    }

    impl SyncObserver for Late {
        fn vault_changed(&self) {}
        fn should_stop(&self) -> bool {
            assert!(self.vault.is_locked());
            self.stops && self.requests.load(Ordering::Relaxed) > 0
        }
    }

    /// Answers every request the same. Returns its address and how many it got.
    fn server(status: u16, body: &str) -> (String, Arc<AtomicU32>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let answer = format!(
            "HTTP/1.1 {status} Status\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        let count = Arc::new(AtomicU32::new(0));
        let counter = count.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                counter.fetch_add(1, Ordering::Relaxed);
                // A pull is short enough to come in one piece.
                let _ = stream.read(&mut [0; 4096]);
                let _ = stream.write_all(answer.as_bytes());
            }
        });
        (url, count)
    }

    fn sync(url: &str, vault: &Arc<Vault>, steps: u32) -> Result<SyncReport, SyncError> {
        let steps_left = AtomicU32::new(steps);
        sync_observed(url, vault, Arc::new(Observer { steps_left }))
    }

    fn sync_observed(
        url: &str,
        vault: &Arc<Vault>,
        observer: Arc<dyn SyncObserver>,
    ) -> Result<SyncReport, SyncError> {
        let client = AccountClient::with_server(url.into()).unwrap();
        let session = AccountSession {
            name: "Ada".into(),
            account_id: AccountId::from_bytes([1; 16]).to_text(),
            identity: "identity".into(),
            token: SessionToken::from_bytes([2; 32]).to_text(),
        };
        block_on(client.sync(vault.clone(), session, observer))
    }

    #[test]
    fn failures_and_stopping() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("vault").to_string_lossy().into_owned();
        let vault = Vault::open(path, vec![7; 32]).unwrap();
        vault.create_note(None, "T".into(), "B".into()).unwrap();
        let account = AccountId::from_bytes([1; 16]).to_text();
        let status = || vault.sync_status(account.clone()).unwrap();
        assert_eq!(status(), None);

        let offline = sync("http://127.0.0.1:1", &vault, u32::MAX);
        assert!(matches!(offline, Err(SyncError::Offline { .. })));
        assert_eq!(status().unwrap().waiting, 1);
        for (code, answer, expected) in [
            (401, ApiError::Unauthorized, SyncError::SignedOut),
            (
                429,
                ApiError::RateLimited {
                    retry_after_seconds: 7,
                },
                SyncError::RateLimited {
                    retry_after_seconds: 7,
                },
            ),
            (503, ApiError::Unavailable, SyncError::Unavailable),
        ] {
            let (url, count) = server(code, &serde_json::to_string(&answer).unwrap());
            // It stops before it sends anything, or it asks once.
            assert_eq!(sync(&url, &vault, 0), Err(SyncError::Stopped));
            assert_eq!(count.load(Ordering::Relaxed), 0);
            assert_eq!(sync(&url, &vault, u32::MAX), Err(expected));
            assert_eq!(count.load(Ordering::Relaxed), 1);
        }

        vault.close();
        let closed = sync("http://127.0.0.1:1", &vault, u32::MAX);
        assert_eq!(closed, Err(SyncError::Stopped));
    }

    /// The sync is stopped while it waits for the answer. Only the vault can tell that this one
    /// is about notes with another key.
    #[test]
    fn a_late_answer_does_not_reach_the_vault() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("vault").to_string_lossy().into_owned();
        let vault = Vault::open(path, vec![7; 32]).unwrap();
        let page = PullResponse {
            vault_id: VaultId::from_bytes([3; 16]),
            at_cursor: None,
            records: vec![Record {
                id: RecordId::from_bytes([4; 16]),
                version: 1,
                deleted: false,
                ciphertext: Ciphertext::new(vec![5; 100]).unwrap(),
            }],
            cursor: 1,
            more: false,
            storage: None,
        };
        let page = serde_json::to_string(&page).unwrap();
        for (stops, expected) in [(true, SyncError::Stopped), (false, SyncError::WrongKey)] {
            let (url, requests) = server(200, &page);
            let observer = Arc::new(Late {
                vault: vault.clone(),
                requests: requests.clone(),
                stops,
            });
            assert_eq!(sync_observed(&url, &vault, observer), Err(expected));
            assert_eq!(requests.load(Ordering::Relaxed), 1);
        }
    }
}
