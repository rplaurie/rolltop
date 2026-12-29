//! Stores and serves each account's encrypted records. `rolltop-wire` documents the
//! protocol, and `migrations/` the tables.
//!
//! Every query names the session's account, and nothing else decides whose records a
//! request works on.

use std::collections::HashMap;

use rolltop_wire::ApiError;
use rolltop_wire::live::Event;
use rolltop_wire::vault::{
    Ciphertext, CursorTag, MAX_BATCH_BYTES, MAX_PULL_RECORDS, PullRequest, PullResponse,
    PushRecord, PushRequest, PushResponse, PushResult, Record, RecordId, STORED_OVERHEAD,
};
use serde::Deserialize;
use worker::wasm_bindgen::JsValue;

use crate::api::{ApiResult, Failure, Server};
use crate::db::{CurrentSession, Db, blob, row, rows, size_after};
use crate::space::quota;

pub async fn pull(
    server: &Server,
    session: CurrentSession,
    request: PullRequest,
) -> ApiResult<PullResponse> {
    let Page {
        last_seq,
        used,
        at_cursor,
        rows,
        size,
    } = server
        .db
        .changes(&session.account_id, request.cursor)
        .await?;
    if request.cursor > last_seq {
        return Err(ApiError::CursorAhead.into());
    }
    let cursor = rows.last().map_or(request.cursor, |row| row.seq);
    let records = rows
        .into_iter()
        .map(|row| {
            Some(Record {
                id: RecordId::from_bytes(row.record_id),
                version: row.version,
                deleted: row.deleted != 0,
                ciphertext: Ciphertext::from_text(&row.ciphertext)?,
            })
        })
        .collect::<Option<_>>()
        .ok_or_else(|| Failure::Internal("a stored ciphertext is malformed".into()))?;
    Ok(PullResponse {
        at_cursor,
        records,
        cursor,
        // The latest write is always in the table, so a page that stops before it is
        // not the last.
        more: cursor < last_seq,
        storage: Some(server.storage(&session, used, size)),
    })
}

pub async fn push(
    server: &Server,
    session: CurrentSession,
    request: PushRequest,
) -> ApiResult<PushResponse> {
    if !request.is_valid() {
        return Err(ApiError::InvalidRequest.into());
    }
    let account_id = &session.account_id;
    let before = server.db.stored(account_id, &request.records).await?;
    // Nothing may grow if the server is full, however much of the quota is left.
    let limit = if server.is_full_for(&session, before.size) {
        0
    } else {
        quota(session.age)
    };
    let pushed = request.records.iter().map(size_of).sum();
    let growth = growth(&request.records, &before, limit);
    server.count_push(&session, pushed, growth).await?;
    let (seqs, used) = server
        .db
        .store_records(account_id, &request.records, limit)
        .await?;

    let refused: Vec<_> = (request.records.iter().zip(&seqs))
        .filter_map(|(record, seq)| seq.is_none().then_some(record))
        .collect();
    let mut reasons = if refused.is_empty() {
        vec![]
    } else {
        let current = server.db.current_records(account_id, &refused).await?;
        (refused.iter().zip(current))
            .map(|(record, current)| why_refused(record, current))
            .collect()
    }
    .into_iter();
    let results: Vec<_> = (seqs.into_iter())
        .map(|seq| match seq {
            Some(seq) => PushResult::Accepted { seq },
            None => reasons.next().expect("one reason per refused record"),
        })
        .collect();
    // Also for a repeated push: the first may have ended before it got here.
    if (results.iter()).any(|result| matches!(result, PushResult::Accepted { .. })) {
        server.tell_other_macs(&session, Event::RecordsChanged);
    }
    Ok(PushResponse {
        results,
        storage: server.storage(&session, used, before.size),
    })
}

/// What a record counts for in the account's storage, in bytes.
fn size_of(record: &PushRecord) -> u64 {
    (record.ciphertext.len() + STORED_OVERHEAD) as u64
}

/// The most that a push can add to the account, as far as can be told before it is stored.
/// What can't fit doesn't count, or a full account that tries again would use up what its
/// network can add.
fn growth(records: &[PushRecord], before: &Stored, limit: u64) -> u64 {
    let sizes = records.iter().map(|record| {
        let old = before.sizes.get(record.id.as_bytes()).copied();
        (record.deleted, size_of(record), old.unwrap_or(0))
    });
    // A record that gets smaller makes room for others in the same push.
    let freed: u64 = (sizes.clone())
        .map(|(_, new, old)| old.saturating_sub(new))
        .sum();
    let room = (limit + freed).saturating_sub(before.used);
    let (mut stored, mut deleted) = (0, 0);
    for (is_deleted, new, old) in sizes {
        let more = new.saturating_sub(old);
        if is_deleted {
            deleted += more;
        } else if more <= room {
            stored += more;
        }
    }
    stored.min(room) + deleted
}

/// Explains why a record wasn't stored, from what the table has for its id.
///
/// `current` is read after the write was refused, and the record may have changed in
/// between. That can't give a wrong answer, because a record never goes back to an
/// earlier version and never disappears.
fn why_refused(pushed: &PushRecord, current: Option<CurrentRecord>) -> PushResult {
    let Some(current) = current else {
        return if pushed.base_version == 0 {
            PushResult::StorageFull
        } else {
            PushResult::Stale { current_version: 0 }
        };
    };
    if current.version == pushed.base_version {
        return PushResult::StorageFull;
    }
    // Two Macs can pick the same version number, but never make the same ciphertext.
    let is_repeat = current.version == pushed.version
        && (current.deleted != 0) == pushed.deleted
        && current.ciphertext == Some(pushed.ciphertext.to_text());
    if is_repeat {
        PushResult::Accepted { seq: current.seq }
    } else {
        PushResult::Stale {
            current_version: current.version,
        }
    }
}

/// What an account stores, before a push.
struct Stored {
    used: u64,
    /// The size of those of the pushed records that the account has.
    sizes: HashMap<[u8; 16], u64>,
    /// The size of the whole database.
    size: u64,
}

/// What a pull reads, all from the same moment.
struct Page {
    /// The account's last sequence number.
    last_seq: u64,
    used: u64,
    at_cursor: Option<CursorTag>,
    rows: Vec<ChangedRecord>,
    /// The size of the whole database.
    size: u64,
}

#[derive(Deserialize)]
struct ChangedRecord {
    record_id: [u8; 16],
    version: u64,
    seq: u64,
    deleted: u8,
    ciphertext: String,
}

#[derive(Deserialize)]
struct CurrentRecord {
    version: u64,
    seq: u64,
    deleted: u8,
    /// Only if the version is the pushed one.
    ciphertext: Option<String>,
}

/// Exact up to `MAX_VERSION`. D1 doesn't take larger integers.
fn number(value: u64) -> JsValue {
    JsValue::from_f64(value as f64)
}

impl Db {
    async fn stored(&self, account_id: &[u8; 16], records: &[PushRecord]) -> ApiResult<Stored> {
        #[derive(Deserialize)]
        struct Vault {
            used: u64,
        }
        #[derive(Deserialize)]
        struct Size {
            record_id: [u8; 16],
            size: u64,
        }
        // A query can't have a parameter for each of 100 records and one more.
        let ids: Vec<String> = (records.iter())
            .map(|record| {
                let id = record.id.as_bytes().iter();
                id.map(|byte| format!("{byte:02x}")).collect()
            })
            .collect();
        let ids = serde_json::to_string(&ids).map_err(worker::Error::from)?;
        let results = self
            .batch(vec![
                self.statement(
                    "SELECT used FROM vaults WHERE account_id = ?1",
                    &[blob(account_id)],
                )?,
                self.statement(
                    "SELECT record_id, size FROM vault_records
                     WHERE account_id = ?1
                       AND record_id IN (SELECT unhex(value) FROM json_each(?2))",
                    &[blob(account_id), ids.into()],
                )?,
            ])
            .await?;
        Ok(Stored {
            used: row::<Vault>(&results, 0)?.map_or(0, |vault| vault.used),
            sizes: (rows::<Size>(&results, 1)?.into_iter())
                .map(|row| (row.record_id, row.size))
                .collect(),
            size: size_after(&results)?,
        })
    }

    /// The first page of records after `cursor`.
    async fn changes(&self, account_id: &[u8; 16], cursor: u64) -> ApiResult<Page> {
        #[derive(Deserialize)]
        struct Vault {
            last_seq: u64,
            used: u64,
            at_cursor: Option<CursorTag>,
        }
        let results = self
            .batch(vec![
                self.statement(
                    "SELECT last_seq, used,
                        (SELECT substr(ciphertext, 1, 32) FROM vault_records
                         WHERE account_id = ?1 AND seq = ?2) AS at_cursor
                     FROM vaults WHERE account_id = ?1",
                    &[blob(account_id), number(cursor)],
                )?,
                // Works out where the page ends before it reads any ciphertext.
                self.statement(
                    "WITH
                       next AS (
                         SELECT seq, size FROM vault_records
                         WHERE account_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3
                       ),
                       page AS (
                         SELECT seq, size, sum(size) OVER (ORDER BY seq) AS total FROM next
                       )
                     SELECT record_id, version, seq, deleted, ciphertext FROM vault_records
                     WHERE account_id = ?1 AND seq IN (
                       SELECT seq FROM page WHERE total <= ?4 OR total = size
                     )
                     ORDER BY seq",
                    &[
                        blob(account_id),
                        number(cursor),
                        number(MAX_PULL_RECORDS as u64),
                        number(MAX_BATCH_BYTES as u64),
                    ],
                )?,
            ])
            .await?;
        let vault = row::<Vault>(&results, 0)?;
        Ok(Page {
            last_seq: vault.as_ref().map_or(0, |vault| vault.last_seq),
            used: vault.as_ref().map_or(0, |vault| vault.used),
            at_cursor: vault.and_then(|vault| vault.at_cursor),
            rows: rows(&results, 1)?,
            size: size_after(&results)?,
        })
    }

    /// Stores each record whose `base_version` is the current version and which the
    /// account has room for: it can't grow over `limit`. Returns the sequence number of
    /// each, or `None` if it wasn't stored, and how much the account now stores.
    async fn store_records(
        &self,
        account_id: &[u8; 16],
        records: &[PushRecord],
        limit: u64,
    ) -> ApiResult<(Vec<Option<u64>>, u64)> {
        let mut statements = vec![self.statement(
            "INSERT INTO vaults (account_id) VALUES (?1) ON CONFLICT DO NOTHING",
            &[blob(account_id)],
        )?];
        for record in records {
            // One statement, so nothing can come between the checks and the write.
            // Triggers then update the row in `vaults`, before the next statement.
            statements.push(self.statement(
                "INSERT INTO vault_records
                   (account_id, record_id, version, seq, deleted, size, ciphertext)
                 SELECT vaults.account_id, ?2, ?4, vaults.last_seq + 1, ?5, ?6, ?7
                 FROM vaults LEFT JOIN vault_records AS old
                   ON old.account_id = vaults.account_id AND old.record_id = ?2
                 WHERE vaults.account_id = ?1
                   AND coalesce(old.version, 0) = ?3
                   AND (?5 = 1 OR ?6 <= coalesce(old.size, 0)
                     OR vaults.used - coalesce(old.size, 0) + ?6 <= ?8)
                 ON CONFLICT (account_id, record_id) DO UPDATE SET
                   version = excluded.version, seq = excluded.seq, deleted = excluded.deleted,
                   size = excluded.size, ciphertext = excluded.ciphertext
                 RETURNING seq",
                &[
                    blob(account_id),
                    blob(record.id.as_bytes()),
                    number(record.base_version),
                    number(record.version),
                    u32::from(record.deleted).into(),
                    number(size_of(record)),
                    record.ciphertext.to_text().into(),
                    number(limit),
                ],
            )?);
        }
        statements.push(self.statement(
            "SELECT used FROM vaults WHERE account_id = ?1",
            &[blob(account_id)],
        )?);
        let results = self.batch(statements).await?;

        #[derive(Deserialize)]
        struct Accepted {
            seq: u64,
        }
        #[derive(Deserialize)]
        struct Vault {
            used: u64,
        }
        let seqs = (1..=records.len())
            .map(|statement| Ok(row::<Accepted>(&results, statement)?.map(|row| row.seq)))
            .collect::<ApiResult<_>>()?;
        let used = row::<Vault>(&results, records.len() + 1)?.map_or(0, |vault| vault.used);
        Ok((seqs, used))
    }

    /// What the table has for each record's id.
    async fn current_records(
        &self,
        account_id: &[u8; 16],
        records: &[&PushRecord],
    ) -> ApiResult<Vec<Option<CurrentRecord>>> {
        let statements = (records.iter())
            .map(|record| {
                self.statement(
                    "SELECT version, seq, deleted,
                       CASE WHEN version = ?3 THEN ciphertext END AS ciphertext
                     FROM vault_records WHERE account_id = ?1 AND record_id = ?2",
                    &[
                        blob(account_id),
                        blob(record.id.as_bytes()),
                        number(record.version),
                    ],
                )
            })
            .collect::<ApiResult<_>>()?;
        let results = self.batch(statements).await?;
        (0..records.len())
            .map(|statement| row(&results, statement))
            .collect()
    }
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
            ciphertext: Ciphertext::new(vec![1; 41]).unwrap(),
        }
    }

    fn current(version: u64, ciphertext: Option<u8>) -> Option<CurrentRecord> {
        Some(CurrentRecord {
            version,
            seq: 9,
            deleted: 0,
            ciphertext: ciphertext.map(|b| Ciphertext::new(vec![b; 41]).unwrap().to_text()),
        })
    }

    #[test]
    fn growth_is_what_will_be_stored() {
        let record = |id, len, deleted| PushRecord {
            id: RecordId::from_bytes([id; 16]),
            deleted,
            ciphertext: Ciphertext::new(vec![1; len]).unwrap(),
            ..pushed(1, 2)
        };
        let before = Stored {
            used: 1000,
            sizes: [([1; 16], 300), ([2; 16], 700)].into(),
            size: 0,
        };
        let records = [
            record(1, 150, false),
            // Smaller than before.
            record(2, 100, false),
            // New.
            record(3, 100, false),
            // Goes over the limit, but nobody is kept from deleting.
            record(4, 300, false),
            record(5, 300, true),
        ];
        // 400 bytes of the second one become free.
        assert_eq!(growth(&records, &before, 700), 50 + 500);
        assert_eq!(growth(&records, &before, 1100), 500 + 500);
        assert_eq!(growth(&records, &before, 5000), 50 + 300 + 500 + 500);
        assert_eq!(growth(&records, &before, 0), 500);
    }

    #[test]
    fn reasons_for_refusing_a_record() {
        let stale = |current_version| PushResult::Stale { current_version };
        for (push, current, reason) in [
            (pushed(0, 1), None, PushResult::StorageFull),
            (pushed(3, 4), None, stale(0)),
            (pushed(3, 4), current(3, None), PushResult::StorageFull),
            (pushed(3, 4), current(5, None), stale(5)),
            (pushed(3, 4), current(2, None), stale(2)),
            // The same push again, and another Mac's with the same version.
            (
                pushed(3, 4),
                current(4, Some(1)),
                PushResult::Accepted { seq: 9 },
            ),
            (pushed(3, 4), current(4, Some(2)), stale(4)),
        ] {
            assert_eq!(why_refused(&push, current), reason);
        }
        let deletion = PushRecord {
            deleted: true,
            ..pushed(3, 4)
        };
        assert_eq!(why_refused(&deletion, current(4, Some(1))), stale(4));
    }
}
