//! A server in memory that follows the protocol in `rolltop-wire`, and Macs with real
//! vaults on disk.

// Each test file is a crate of its own, and none uses everything here.
#![allow(dead_code)]

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rolltop_client::Error as ClientError;
use rolltop_sync::{Changes, Error, Report, Server, sync};
use rolltop_vault::sync::Backup;
use rolltop_vault::uuid::{Builder, Uuid};
use rolltop_vault::{Entry, Kind, Note, SharedVault, Vault, VaultError, VaultKey};
use rolltop_wire::ApiError;
use rolltop_wire::account::AccountId;
use rolltop_wire::vault::{
    PullResponse, PushRequest, PushResponse, PushResult, Record, RecordId, Storage, VaultId,
};
use tempfile::TempDir;

pub const KEY: [u8; 32] = [7; 32];

pub fn account(n: u8) -> AccountId {
    AccountId::from_bytes([n; 16])
}

/// Repeatable random numbers (SplitMix64).
#[derive(Clone)]
pub struct Random(pub u64);

impl Random {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub fn below(&mut self, limit: usize) -> usize {
        (self.next() % limit as u64) as usize
    }

    pub fn percent(&mut self, chance: usize) -> bool {
        self.below(100) < chance
    }

    pub fn pick<T: Clone>(&mut self, items: &[T]) -> Option<T> {
        (!items.is_empty()).then(|| items[self.below(items.len())].clone())
    }

    fn id(&mut self) -> Uuid {
        let bytes = u128::from(self.next()) << 64 | u128::from(self.next());
        Builder::from_random_bytes(bytes.to_be_bytes()).into_uuid()
    }
}

// ---- The server ----

#[derive(Clone)]
pub struct FakeServer {
    /// Every new one has its own. A clone is what a backup would be.
    pub vault_id: VaultId,
    pub records: HashMap<RecordId, (u64, Record)>,
    pub last_seq: u64,
    pub page_len: usize,
    pub limit: u64,
    pub is_full: bool,
    /// Whether it says with every pull how much there is room for.
    pub is_new: bool,
    /// Requests that got here, and pushed records that were stored.
    pub pulls: usize,
    pub pushes: usize,
    pub stored: usize,
}

impl FakeServer {
    pub fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let number = u128::from(NEXT.fetch_add(1, Ordering::Relaxed));
        Self {
            vault_id: VaultId::from_bytes(number.to_be_bytes()),
            records: HashMap::new(),
            last_seq: 0,
            page_len: 500,
            limit: u64::MAX,
            is_full: false,
            is_new: true,
            pulls: 0,
            pushes: 0,
            stored: 0,
        }
    }

    /// Loses everything, as if the account got a new vault.
    pub fn lose_vault(&mut self) {
        let new = Self::new();
        self.vault_id = new.vault_id;
        self.records = new.records;
        self.last_seq = 0;
    }

    fn used(&self) -> u64 {
        let sizes = self.records.values().map(|(_, r)| r.ciphertext.len() + 200);
        sizes.sum::<usize>() as u64
    }

    pub fn pull(&mut self, cursor: u64) -> Result<PullResponse, ClientError> {
        self.pulls += 1;
        let at_cursor = self
            .records
            .values()
            .find(|r| r.0 == cursor)
            .map(|r| r.1.ciphertext.cursor_tag());
        if cursor > self.last_seq {
            return Err(ClientError::Api(ApiError::CursorAhead));
        }
        let mut changed: Vec<_> = self.records.values().filter(|r| r.0 > cursor).collect();
        changed.sort_by_key(|(seq, _)| *seq);
        changed.truncate(self.page_len);
        let cursor = changed.last().map_or(cursor, |(seq, _)| *seq);
        Ok(PullResponse {
            vault_id: self.vault_id.clone(),
            at_cursor,
            records: changed.into_iter().map(|(_, r)| r.clone()).collect(),
            cursor,
            more: cursor < self.last_seq,
            storage: self.is_new.then(|| self.storage()),
        })
    }

    pub fn push(&mut self, request: &PushRequest) -> PushResponse {
        assert!(request.is_valid());
        self.pushes += 1;
        let results = request.records.iter().map(|pushed| {
            let old = self.records.get(&pushed.id);
            let version = old.map_or(0, |(_, record)| record.version);
            if version != pushed.base_version {
                return match old {
                    Some((seq, old))
                        if old.version == pushed.version && old.ciphertext == pushed.ciphertext =>
                    {
                        PushResult::Accepted { seq: *seq }
                    }
                    _ => PushResult::Stale {
                        current_version: version,
                    },
                };
            }
            let old_len = old.map_or(0, |(_, record)| record.ciphertext.len() + 200) as u64;
            let len = pushed.ciphertext.len() as u64 + 200;
            let limit = if self.is_full { 0 } else { self.limit };
            if !pushed.deleted && len > old_len && self.used() - old_len + len > limit {
                return PushResult::StorageFull;
            }
            self.last_seq += 1;
            self.stored += 1;
            let record = Record {
                id: pushed.id.clone(),
                version: pushed.version,
                deleted: pushed.deleted,
                ciphertext: pushed.ciphertext.clone(),
            };
            self.records
                .insert(pushed.id.clone(), (self.last_seq, record));
            PushResult::Accepted { seq: self.last_seq }
        });
        PushResponse {
            results: results.collect(),
            storage: self.storage(),
        }
    }

    fn storage(&self) -> Storage {
        Storage {
            used: self.used(),
            limit: self.limit,
            limit_grows_in_seconds: None,
            server_is_full: self.is_full,
        }
    }
}

pub fn offline() -> ClientError {
    ClientError::Connection("the test cut the connection".into())
}

/// The server with a good connection.
pub struct Online(RefCell<FakeServer>);

impl Online {
    pub fn new() -> Self {
        Self(RefCell::new(FakeServer::new()))
    }
}

impl std::ops::Deref for Online {
    type Target = RefCell<FakeServer>;
    fn deref(&self) -> &RefCell<FakeServer> {
        &self.0
    }
}

impl Server for Online {
    fn pull(&self, cursor: u64) -> Result<PullResponse, ClientError> {
        self.borrow_mut().pull(cursor)
    }

    fn push(&self, request: &PushRequest) -> Result<PushResponse, ClientError> {
        Ok(self.borrow_mut().push(request))
    }
}

/// A connection that a test tampers with: its functions get the server and the request.
pub struct Link<'a, L, P> {
    pub server: &'a Online,
    pub pull: L,
    pub push: P,
}

impl<L, P> Server for Link<'_, L, P>
where
    L: Fn(&Online, u64) -> Result<PullResponse, ClientError>,
    P: Fn(&Online, &PushRequest) -> Result<PushResponse, ClientError>,
{
    fn pull(&self, cursor: u64) -> Result<PullResponse, ClientError> {
        (self.pull)(self.server, cursor)
    }

    fn push(&self, request: &PushRequest) -> Result<PushResponse, ClientError> {
        (self.push)(self.server, request)
    }
}

// ---- The Macs ----

/// The right time, in milliseconds. Every Mac's clock is off by its own amount.
#[derive(Clone)]
pub struct Time(Arc<AtomicU64>);

impl Time {
    pub fn new() -> Self {
        Self(Arc::new(AtomicU64::new(1_800_000_000_000)))
    }

    pub fn pass(&self, millis: u64) {
        self.0.fetch_add(millis, Ordering::Relaxed);
    }

    pub fn now(&self) -> SystemTime {
        clock(self, 0)
    }
}

/// Everything a user can see of a note or folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    pub entry: Entry,
    pub body: String,
}

pub struct Mac {
    _dir: TempDir,
    pub path: std::path::PathBuf,
    vault: RefCell<Option<Vault>>,
    time: Time,
    pub clock_error: i64,
    ids: Random,
}

impl SharedVault for Mac {
    fn with<T>(&self, work: impl FnOnce(&mut Vault) -> T) -> Option<T> {
        self.vault.borrow_mut().as_mut().map(work)
    }
}

impl Mac {
    pub fn new(time: &Time, seed: u64) -> Self {
        Self::with_clock_error(time, seed, 0)
    }

    pub fn with_clock_error(time: &Time, seed: u64, clock_error: i64) -> Self {
        let dir = TempDir::new().unwrap();
        let mut mac = Self {
            path: dir.path().join("vault.sqlite"),
            _dir: dir,
            vault: RefCell::default(),
            time: time.clone(),
            clock_error,
            ids: Random(seed),
        };
        mac.restart();
        mac
    }

    /// Quits the app without warning and opens it again.
    pub fn restart(&mut self) {
        self.vault.take();
        let mut vault = Vault::open(&self.path, VaultKey::from_bytes(KEY)).unwrap();
        // Every launch gets ids of its own.
        let mut ids = Random(self.ids.next());
        let (time, clock_error) = (self.time.clone(), self.clock_error);
        vault.replace_clock_and_ids(move || clock(&time, clock_error), move || ids.id());
        self.vault = RefCell::new(Some(vault));
    }

    /// Replaces `other`'s vault with a copy of this one, as moving to a new Mac does.
    pub fn copy_to(&mut self, other: &mut Mac) {
        self.close();
        other.close();
        std::fs::copy(&self.path, &other.path).unwrap();
        self.restart();
        other.restart();
    }

    pub fn close(&self) {
        self.vault.take();
    }

    /// Replaces the vault with the one in a file, as an older version of the app left it.
    pub fn open_copy_of(&mut self, vault: &std::path::Path) {
        self.close();
        std::fs::copy(vault, &self.path).unwrap();
        self.restart();
    }

    /// Uses the vault as the app does.
    pub fn app<T>(&self, work: impl FnOnce(&mut Vault) -> rolltop_vault::Result<T>) -> T {
        self.with(work).unwrap().unwrap()
    }

    pub fn note(&self, title: &str) -> Note {
        self.app(|v| v.create_note(None, title, &body(title)))
    }

    pub fn edit(&self, id: Uuid, title: &str) -> Note {
        self.app(|v| v.update_note(id, title, &body(title)))
    }

    pub fn sync(&self, server: &impl Server) -> Result<Report, Error> {
        sync(self, server, &account(1), |_| {})
    }

    /// What the server has. Checks that as much waits as `sync` says, which counts it in the
    /// database.
    pub fn backup(&self) -> Backup {
        self.app(|vault| {
            let backup = vault.backup(&account(1))?;
            match vault.sync_status(&account(1)) {
                Ok(status) => assert_eq!(backup.waiting, status.waiting),
                Err(VaultError::NotSyncing) => assert_eq!(backup, vault.nothing_backed_up()),
                Err(error) => return Err(error),
            }
            Ok(backup)
        })
    }

    /// Syncs and returns everything that `sync` told the app.
    pub fn sync_changes(&self, server: &impl Server) -> (Report, Changes) {
        let all = RefCell::new(Changes::default());
        let report = sync(self, server, &account(1), |changes| {
            let mut all = all.borrow_mut();
            all.changed.extend(changes.changed);
            all.rewritten.extend(changes.rewritten);
            all.deleted.extend(changes.deleted);
            all.conflicts.extend(changes.conflicts);
            all.lost_names.extend(changes.lost_names);
            all.letters.extend(changes.letters);
            all.contacts.extend(changes.contacts);
            all.drafts.extend(changes.drafts);
        });
        (report.unwrap(), all.into_inner())
    }

    /// Every note and folder, as the sidebar shows them, sorted by id. Checks that all of
    /// them can be reached.
    pub fn everything(&self) -> Vec<Seen> {
        self.app(|vault| {
            let mut folders = vec![None];
            let mut seen = Vec::new();
            while let Some(folder) = folders.pop() {
                for entry in vault.list_children(folder)? {
                    let body = match entry.kind {
                        Kind::Folder => {
                            folders.push(Some(entry.id));
                            String::new()
                        }
                        Kind::Note => vault.get_note(entry.id)?.body,
                    };
                    seen.push(Seen { entry, body });
                }
            }
            assert!(vault.unreadable_records().is_empty());
            let notes = seen.iter().filter(|s| s.entry.kind == Kind::Note).count();
            assert_eq!(notes, vault.recent_notes(usize::MAX).len(), "all reachable");
            seen.sort_by_key(|seen| seen.entry.id);
            Ok(seen)
        })
    }

    /// The titles of all notes, sorted.
    pub fn notes(&self) -> Vec<String> {
        let mut titles: Vec<_> = (self.everything().into_iter())
            .filter(|seen| seen.entry.kind == Kind::Note)
            .map(|seen| {
                assert_eq!(seen.body, body(&seen.entry.title));
                seen.entry.title
            })
            .collect();
        titles.sort();
        titles
    }
}

pub fn body(title: &str) -> String {
    format!("# {title}\n\ntext")
}

fn clock(time: &Time, error: i64) -> SystemTime {
    let now = time.0.load(Ordering::Relaxed);
    UNIX_EPOCH + Duration::from_millis(now.saturating_add_signed(error))
}
