//! One `Vault` Durable Object per account: its encrypted records, how much they take up,
//! and the sequence numbers that say what is new. `rolltop-wire` documents the protocol.
//!
//! Only the Worker can reach it, and only after it has checked the session. It sends a
//! [`Command`]; see [`Vaults`]. The object is found by the account's id and nothing else, so
//! a request can't name another account's vault. An account has its own database here: what
//! it stores takes nothing away from the room in another one's.
//!
//! An object does one thing at a time, and a push is one transaction. So simultaneous
//! pushes can't get past the limit, or skip a sequence number.
//!
//! # A vault that is lost
//!
//! A new vault gets a random id, which a Mac keeps next to its cursor. If the account ever
//! gets an empty vault again, the id is another one, and every Mac sends what it has.
//! Whoever restores an object to an earlier state has to give it a new id too. A Mac also
//! compares the ciphertext at its cursor, but that doesn't show every restore.
//!
//! # Deleting
//!
//! D1 can't delete an object together with its account, so it remembers which are left, and
//! [`delete_vaults`] empties them. That can fail and be tried again. A request that was
//! let in just before the account was deleted can still arrive here later. So the object
//! remembers for good that it is deleted, and refuses everything. Account ids are random,
//! so no later account gets the same object.

use rolltop_wire::account::AccountId;
use rolltop_wire::vault::{
    Ciphertext, CursorTag, MAX_BATCH_BYTES, MAX_PULL_RECORDS, PushRecord, PushResult, Record,
    RecordId, STORED_OVERHEAD, VaultId,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use worker::wasm_bindgen::JsValue;
use worker::*;

use crate::api::{ApiResult, Failure};
use crate::db::Db;
use crate::random_bytes;

/// What the Worker asks a vault to do.
#[derive(Serialize, Deserialize)]
enum Command {
    Pull {
        cursor: u64,
    },
    /// How much the account's records count for.
    Used,
    Growth {
        records: Vec<NewSize>,
        limit: u64,
    },
    Push {
        records: Vec<PushRecord>,
        limit: u64,
    },
    Delete,
}

/// What a vault answers.
#[derive(Serialize, Deserialize)]
enum Reply<T> {
    Done(T),
    /// The account is gone.
    Deleted,
}

/// How large a pushed record will be.
#[derive(Serialize, Deserialize)]
struct NewSize {
    id: RecordId,
    deleted: bool,
    size: u64,
}

#[derive(Serialize, Deserialize)]
pub enum Pulled {
    Page(Page),
    /// The cursor is ahead of everything here.
    CursorAhead,
}

#[derive(Serialize, Deserialize)]
pub struct Page {
    pub vault_id: VaultId,
    pub at_cursor: Option<CursorTag>,
    pub records: Vec<Record>,
    pub cursor: u64,
    pub more: bool,
    /// How much the account's records count for.
    pub used: u64,
}

#[derive(Serialize, Deserialize)]
pub struct Pushed {
    pub results: Vec<PushResult>,
    /// How much the account's records count for now.
    pub used: u64,
    /// The size of the object's database, in bytes.
    pub database_size: u64,
}

/// What a record counts for in the account's storage, in bytes.
pub fn size_of(record: &PushRecord) -> u64 {
    (record.ciphertext.len() + STORED_OVERHEAD) as u64
}

// ---- The Worker's side ----

/// How the Worker reaches the accounts' vaults.
pub struct Vaults(ObjectNamespace);

impl Vaults {
    pub fn new(env: &Env) -> Result<Self> {
        Ok(Self(env.durable_object("VAULT")?))
    }

    /// The first page of records after `cursor`.
    pub async fn pull(&self, account: &AccountId, cursor: u64) -> ApiResult<Pulled> {
        self.call(account, &Command::Pull { cursor }).await
    }

    /// How much the account's records count for. A push compares the same number with the limit.
    pub async fn used(&self, account: &AccountId) -> ApiResult<u64> {
        self.call(account, &Command::Used).await
    }

    /// The most that a push can add to the vault, as far as can be told before it is stored.
    /// What can't fit doesn't count, or a full account that tries again would use up what
    /// its network can add.
    pub async fn growth(
        &self,
        account: &AccountId,
        records: &[PushRecord],
        limit: u64,
    ) -> ApiResult<u64> {
        let new_size = |record: &PushRecord| NewSize {
            id: record.id.clone(),
            deleted: record.deleted,
            size: size_of(record),
        };
        let records = records.iter().map(new_size).collect();
        self.call(account, &Command::Growth { records, limit })
            .await
    }

    /// Stores each record whose `base_version` is the current version and which the account
    /// has room for: it can't grow over `limit`.
    pub async fn push(
        &self,
        account: &AccountId,
        records: Vec<PushRecord>,
        limit: u64,
    ) -> ApiResult<Pushed> {
        self.call(account, &Command::Push { records, limit }).await
    }

    /// Deletes everything in the vault, for good. Doing it again does no harm.
    async fn delete(&self, account: &AccountId) -> ApiResult<()> {
        self.call(account, &Command::Delete).await
    }

    async fn call<A: DeserializeOwned>(
        &self,
        account: &AccountId,
        command: &Command,
    ) -> ApiResult<A> {
        let body = serde_json::to_string(command).map_err(Error::from)?;
        let mut init = RequestInit::new();
        init.with_method(Method::Post)
            .with_body(Some(JsValue::from_str(&body)));
        drop(body);
        // Durable Objects need a URL, but nothing looks at it.
        let request = Request::new_with_init("https://vault/", &init)?;
        let stub = self.0.get_by_name(&account.to_text())?;
        let mut response = stub.fetch_with_request(request).await?;
        if response.status_code() != 200 {
            let status = response.status_code();
            return Err(Failure::Internal(format!("a vault answered {status}")));
        }
        match from_json(&response.text().await?)? {
            Reply::Done(answer) => Ok(answer),
            // The account's sessions went with it.
            Reply::Deleted => Err(rolltop_wire::ApiError::Unauthorized.into()),
        }
    }
}

/// `Request::json` would read numbers as JavaScript does. serde's message could quote the
/// text, so it is dropped.
fn from_json<T: DeserializeOwned>(text: &str) -> Result<T> {
    serde_json::from_str(text).map_err(|_| "a message to or from a vault is malformed".into())
}

/// Deletes the vaults of deleted accounts. One that fails is tried again the next time.
pub async fn delete_vaults(db: &Db, vaults: &Vaults) -> ApiResult<()> {
    let mut failed = 0;
    for account in db.deleted_accounts().await? {
        // Only once the vault is empty. If it stops in between, emptying it again is fine.
        let result = match vaults.delete(&account).await {
            Ok(()) => db.forget_deleted_account(&account).await,
            error => error,
        };
        failed += u32::from(result.is_err());
    }
    if failed > 0 {
        console_error!("{failed} vaults of deleted accounts couldn't be deleted");
    }
    Ok(())
}

// ---- The vault ----

const TABLES: &str = "
    CREATE TABLE IF NOT EXISTS vault (
      only_row INTEGER PRIMARY KEY CHECK (only_row = 1),
      -- See `VaultId`.
      id BLOB NOT NULL CHECK (length(id) = 16),
      -- The sequence number of the latest write. The next one gets the next number.
      last_seq INTEGER NOT NULL DEFAULT 0,
      -- The sum of the records' `size`.
      used INTEGER NOT NULL DEFAULT 0,
      -- Whether the account is gone. Then there are no records, and never will be.
      is_deleted INTEGER NOT NULL DEFAULT 0 CHECK (is_deleted IN (0, 1))
    ) STRICT;
    -- The latest version of each record. A deleted one stays, as a marker: a Mac that was
    -- offline, for however long, has to find out about it. Nothing removes rows from here
    -- except deleting the account.
    CREATE TABLE IF NOT EXISTS records (
      -- Changes with every write to the record.
      seq INTEGER PRIMARY KEY,
      id BLOB NOT NULL UNIQUE CHECK (length(id) = 16),
      -- As the client sent it: the ciphertext opens only with this version.
      version INTEGER NOT NULL CHECK (version > 0),
      deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
      -- What the record counts for in the account's storage, in bytes.
      size INTEGER NOT NULL,
      ciphertext BLOB NOT NULL
    ) STRICT;
";

#[durable_object]
pub struct Vault {
    state: State,
}

/// The row of `vault`.
struct Totals {
    id: VaultId,
    last_seq: u64,
    used: u64,
    is_deleted: bool,
}

/// What the vault has for the id of a pushed record.
struct Current {
    version: u64,
    seq: u64,
    deleted: bool,
    size: u64,
    /// Only if the version is the pushed one.
    ciphertext: Option<Vec<u8>>,
}

impl DurableObject for Vault {
    fn new(state: State, _env: Env) -> Self {
        let sql = state.storage().sql();
        sql.exec(TABLES, None).expect("the tables can be created");
        sql.exec(
            "INSERT INTO vault (only_row, id) VALUES (1, ?) ON CONFLICT DO NOTHING",
            vec![random_bytes::<16>().to_vec().into()],
        )
        .expect("the vault can get an id");
        Self { state }
    }

    async fn fetch(&self, mut request: Request) -> Result<Response> {
        let command = from_json(&request.text().await?)?;
        // Nothing waits from here on, so no other request comes in between.
        if let Command::Delete = command {
            return reply(self.delete()?);
        }
        if self.totals()?.is_deleted {
            return Response::from_json(&Reply::<()>::Deleted);
        }
        match command {
            Command::Pull { cursor } => reply(self.pull(cursor)?),
            Command::Used => reply(self.totals()?.used),
            Command::Growth { records, limit } => reply(self.growth(&records, limit)?),
            Command::Push { records, limit } => reply(self.push(&records, limit)?),
            Command::Delete => unreachable!("handled above"),
        }
    }
}

fn reply(answer: impl Serialize) -> Result<Response> {
    Response::from_json(&Reply::Done(answer))
}

impl Vault {
    fn pull(&self, cursor: u64) -> Result<Pulled> {
        let totals = self.totals()?;
        if cursor > totals.last_seq {
            return Ok(Pulled::CursorAhead);
        }
        let at_cursor = self
            .sql(
                "SELECT substr(ciphertext, 1, ?) FROM records WHERE seq = ?",
                vec![number(CursorTag::LEN as u64), number(cursor)],
            )?
            .raw()
            .next()
            .transpose()?
            .map(|row| cursor_tag(row).ok_or_else(malformed))
            .transpose()?;
        // Works out where the page ends before it reads any ciphertext.
        let rows = self.sql(
            "WITH
               next AS (SELECT seq, size FROM records WHERE seq > ?1 ORDER BY seq LIMIT ?2),
               page AS (SELECT seq, size, sum(size) OVER (ORDER BY seq) AS total FROM next)
             SELECT seq, id, version, deleted, ciphertext FROM records
             WHERE seq IN (SELECT seq FROM page WHERE total <= ?3 OR total = size)
             ORDER BY seq",
            vec![
                number(cursor),
                number(MAX_PULL_RECORDS as u64),
                number(MAX_BATCH_BYTES as u64),
            ],
        )?;
        let mut last = cursor;
        let records = rows
            .raw()
            .map(|row| {
                let (seq, record) = record(row?).ok_or_else(malformed)?;
                last = seq;
                Ok(record)
            })
            .collect::<Result<_>>()?;
        Ok(Pulled::Page(Page {
            vault_id: totals.id,
            at_cursor,
            records,
            cursor: last,
            // The latest write is always in the table, so a page that stops before it is
            // not the last.
            more: last < totals.last_seq,
            used: totals.used,
        }))
    }

    fn growth(&self, records: &[NewSize], limit: u64) -> Result<u64> {
        let sizes = (records.iter())
            .map(|record| {
                let rows = self.sql(
                    "SELECT size FROM records WHERE id = ?",
                    vec![record.id.as_bytes().to_vec().into()],
                )?;
                let old = match rows.raw().next().transpose()?.as_deref() {
                    Some([SqlStorageValue::Integer(size)]) => unsigned(*size),
                    Some(_) => None,
                    None => Some(0),
                };
                Ok((record.deleted, record.size, old.ok_or_else(malformed)?))
            })
            .collect::<Result<Vec<_>>>()?;
        Ok(growth(&sizes, self.totals()?.used, limit))
    }

    fn push(&self, records: &[PushRecord], limit: u64) -> Result<Pushed> {
        let storage = self.state.storage();
        let (results, used) = storage.transaction_sync(|| {
            let mut totals = self.totals()?;
            let mut results = Vec::with_capacity(records.len());
            for record in records {
                let current = self.current(record)?;
                let refused = why_refused(record, current.as_ref(), totals.used, limit);
                results.push(match refused {
                    Some(result) => result,
                    None => {
                        totals.last_seq += 1;
                        let old = current.map_or(0, |current| current.size);
                        totals.used = totals.used.saturating_sub(old) + size_of(record);
                        self.store(record, totals.last_seq)?;
                        PushResult::Accepted {
                            seq: totals.last_seq,
                        }
                    }
                });
            }
            self.sql(
                "UPDATE vault SET last_seq = ?1, used = ?2 WHERE last_seq != ?1",
                vec![number(totals.last_seq), number(totals.used)],
            )?;
            Ok((results, totals.used))
        })?;
        Ok(Pushed {
            results,
            used,
            database_size: storage.sql().database_size() as u64,
        })
    }

    fn store(&self, record: &PushRecord, seq: u64) -> Result<()> {
        self.sql(
            "INSERT INTO records (seq, id, version, deleted, size, ciphertext)
             VALUES (?, ?, ?, ?, ?, ?)
             ON CONFLICT (id) DO UPDATE SET
               seq = excluded.seq, version = excluded.version, deleted = excluded.deleted,
               size = excluded.size, ciphertext = excluded.ciphertext",
            vec![
                number(seq),
                record.id.as_bytes().to_vec().into(),
                number(record.version),
                i32::from(record.deleted).into(),
                number(size_of(record)),
                record.ciphertext.as_bytes().to_vec().into(),
            ],
        )?;
        Ok(())
    }

    fn delete(&self) -> Result<()> {
        self.state.storage().transaction_sync(|| {
            self.sql("DELETE FROM records", vec![])?;
            self.sql(
                "UPDATE vault SET is_deleted = 1, used = 0 WHERE NOT is_deleted",
                vec![],
            )?;
            Ok(())
        })
    }

    fn totals(&self) -> Result<Totals> {
        use SqlStorageValue::{Blob, Integer};
        let rows = self.sql("SELECT id, last_seq, used, is_deleted FROM vault", vec![])?;
        let row = rows.raw().next().transpose()?.unwrap_or_default();
        let totals = match <[SqlStorageValue; 4]>::try_from(row) {
            Ok(
                [
                    Blob(id),
                    Integer(last_seq),
                    Integer(used),
                    Integer(is_deleted),
                ],
            ) => id
                .try_into()
                .ok()
                .zip(unsigned(last_seq).zip(unsigned(used)))
                .map(|(id, (last_seq, used))| Totals {
                    id: VaultId::from_bytes(id),
                    last_seq,
                    used,
                    is_deleted: is_deleted != 0,
                }),
            _ => None,
        };
        totals.ok_or_else(malformed)
    }

    fn current(&self, pushed: &PushRecord) -> Result<Option<Current>> {
        let rows = self.sql(
            "SELECT version, seq, deleted, size, CASE WHEN version = ? THEN ciphertext END
             FROM records WHERE id = ?",
            vec![number(pushed.version), pushed.id.as_bytes().to_vec().into()],
        )?;
        let row = rows.raw().next().transpose()?;
        row.map(|row| current(row).ok_or_else(malformed))
            .transpose()
    }

    fn sql(&self, query: &str, values: Vec<SqlStorageValue>) -> Result<SqlCursor> {
        self.state.storage().sql().exec(query, values)
    }
}

/// Why a record isn't stored, or that it already is. `None` if it can be stored.
fn why_refused(
    pushed: &PushRecord,
    current: Option<&Current>,
    used: u64,
    limit: u64,
) -> Option<PushResult> {
    let current_version = current.map_or(0, |current| current.version);
    if current_version != pushed.base_version {
        // Two Macs can pick the same version number, but never make the same ciphertext.
        let repeated = current.filter(|current| {
            current.version == pushed.version
                && current.deleted == pushed.deleted
                && current.ciphertext.as_deref() == Some(pushed.ciphertext.as_bytes())
        });
        return Some(match repeated {
            Some(current) => PushResult::Accepted { seq: current.seq },
            None => PushResult::Stale { current_version },
        });
    }
    let (new, old) = (size_of(pushed), current.map_or(0, |current| current.size));
    let fits = pushed.deleted || new <= old || used.saturating_sub(old) + new <= limit;
    (!fits).then_some(PushResult::StorageFull)
}

/// See [`Vaults::growth`]. For each record: whether it is a deletion, its new and its old
/// size.
fn growth(sizes: &[(bool, u64, u64)], used: u64, limit: u64) -> u64 {
    // A record that gets smaller makes room for others in the same push.
    let freed: u64 = (sizes.iter())
        .map(|(_, new, old)| old.saturating_sub(*new))
        .sum();
    let room = (limit + freed).saturating_sub(used);
    let (mut stored, mut deleted) = (0, 0);
    for (is_deleted, new, old) in sizes {
        let more = new.saturating_sub(*old);
        if *is_deleted {
            deleted += more;
        } else if more <= room {
            stored += more;
        }
    }
    stored.min(room) + deleted
}

fn cursor_tag(row: Vec<SqlStorageValue>) -> Option<CursorTag> {
    match <[SqlStorageValue; 1]>::try_from(row).ok()? {
        [SqlStorageValue::Blob(tag)] => Some(CursorTag::from_bytes(tag.try_into().ok()?)),
        _ => None,
    }
}

fn record(row: Vec<SqlStorageValue>) -> Option<(u64, Record)> {
    use SqlStorageValue::{Blob, Integer};
    let row: [SqlStorageValue; 5] = row.try_into().ok()?;
    let [
        Integer(seq),
        Blob(id),
        Integer(version),
        Integer(deleted),
        Blob(ciphertext),
    ] = row
    else {
        return None;
    };
    let record = Record {
        id: RecordId::from_bytes(id.try_into().ok()?),
        version: unsigned(version)?,
        deleted: deleted != 0,
        ciphertext: Ciphertext::new(ciphertext)?,
    };
    Some((unsigned(seq)?, record))
}

fn current(row: Vec<SqlStorageValue>) -> Option<Current> {
    use SqlStorageValue::{Blob, Integer, Null};
    let row: [SqlStorageValue; 5] = row.try_into().ok()?;
    let [
        Integer(version),
        Integer(seq),
        Integer(deleted),
        Integer(size),
        ciphertext,
    ] = row
    else {
        return None;
    };
    Some(Current {
        version: unsigned(version)?,
        seq: unsigned(seq)?,
        deleted: deleted != 0,
        size: unsigned(size)?,
        ciphertext: match ciphertext {
            Blob(ciphertext) => Some(ciphertext),
            Null => None,
            _ => return None,
        },
    })
}

/// Doesn't say what is wrong with it, because that ends up in the log.
fn malformed() -> Error {
    "a stored row is malformed".into()
}

fn unsigned(value: i64) -> Option<u64> {
    value.try_into().ok()
}

/// Clients can send any cursor. One that is too large for SQLite is larger than any there
/// is, and so is this. Versions aren't above `MAX_VERSION`, which is the same number.
fn number(value: u64) -> SqlStorageValue {
    SqlStorageValue::Integer(value.min((1 << 53) - 1) as i64)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pushed(base_version: u64, version: u64) -> PushRecord {
        PushRecord {
            id: RecordId::from_bytes([1; 16]),
            base_version,
            version,
            deleted: false,
            ciphertext: Ciphertext::new(vec![1; 100]).unwrap(),
        }
    }

    fn current(version: u64, ciphertext: Option<u8>) -> Option<Current> {
        Some(Current {
            version,
            seq: 9,
            deleted: false,
            size: 200,
            ciphertext: ciphertext.map(|byte| vec![byte; 100]),
        })
    }

    #[test]
    fn growth_is_what_will_be_stored() {
        // Whether it is a deletion, and its new and old size.
        let sizes = [
            (false, 350, 300),
            // Smaller than before.
            (false, 300, 700),
            // New.
            (false, 300, 0),
            // Goes over the limit, but nobody is kept from deleting.
            (false, 500, 0),
            (true, 500, 0),
        ];
        // 400 bytes of the second one become free.
        assert_eq!(growth(&sizes, 1000, 700), 50 + 500);
        assert_eq!(growth(&sizes, 1000, 1100), 500 + 500);
        assert_eq!(growth(&sizes, 1000, 5000), 50 + 300 + 500 + 500);
        assert_eq!(growth(&sizes, 1000, 0), 500);
    }

    #[test]
    fn reasons_for_refusing_a_record() {
        let stale = |current_version| Some(PushResult::Stale { current_version });
        let repeated = Some(PushResult::Accepted { seq: 9 });
        for (push, current, reason) in [
            (pushed(0, 1), None, None),
            (pushed(3, 4), None, stale(0)),
            (pushed(3, 4), current(3, None), None),
            (pushed(3, 4), current(5, None), stale(5)),
            (pushed(3, 4), current(2, None), stale(2)),
            (pushed(0, 4), current(2, None), stale(2)),
            // The same push again, and another Mac's with the same version.
            (pushed(3, 4), current(4, Some(1)), repeated),
            (pushed(3, 4), current(4, Some(2)), stale(4)),
        ] {
            let refused = why_refused(&push, current.as_ref(), 0, u64::MAX);
            assert_eq!(refused, reason);
        }
        let deletion = PushRecord {
            deleted: true,
            ..pushed(3, 4)
        };
        let refused = why_refused(&deletion, current(4, Some(1)).as_ref(), 0, u64::MAX);
        assert_eq!(refused, stale(4));
    }

    #[test]
    fn room_in_a_vault() {
        // The pushed record counts for 300 bytes, and what it replaces for 200.
        let full = Some(PushResult::StorageFull);
        let new = |used, limit| why_refused(&pushed(0, 1), None, used, limit);
        assert_eq!((new(700, 1000), new(701, 1000)), (None, full));
        let old = current(3, None);
        let larger = |used, limit| why_refused(&pushed(3, 4), old.as_ref(), used, limit);
        assert_eq!((larger(900, 1000), larger(901, 1000)), (None, full));
        // Over the limit, it can still get smaller or be deleted.
        let smaller = PushRecord {
            ciphertext: Ciphertext::new(vec![1; 50]).unwrap(),
            ..pushed(3, 4)
        };
        let old = Some(Current {
            size: 250,
            ..old.unwrap()
        });
        assert_eq!(why_refused(&smaller, old.as_ref(), 5000, 1000), None);
        let deletion = PushRecord {
            deleted: true,
            ..pushed(3, 4)
        };
        assert_eq!(why_refused(&deletion, old.as_ref(), 5000, 0), None);
        // A repeated push isn't refused for lack of room.
        let repeated = why_refused(&pushed(3, 4), current(4, Some(1)).as_ref(), 5000, 0);
        assert_eq!(repeated, Some(PushResult::Accepted { seq: 9 }));
    }
}
